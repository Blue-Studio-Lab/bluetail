package main

import (
	"crypto/ecdsa"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"errors"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

/*
How a phone gets in. It speaks first to nobody: the tunnel (Tailscale) must be up, then

  host → phone  hello  {host, nonce}
  phone → host  auth   {device, purpose, sig}      signed in the Secure Enclave after Face ID
             or pair   {ticket, name, pub, mac, sig}
             or resume {session, purpose, mac}      more connections of a session already open

Every proof covers the host's certificate, a fresh nonce and this TLS connection's exporter value,
so it is worthless on any other host, a second time, or through a machine in the middle.
*/

const (
	sessionLife = 8 * time.Hour
	sessionIdle = 10 * time.Minute
	approveLife = 60 * time.Second
	trustedLife = 30 * 24 * time.Hour // of a device trusted for good
	trustedIdle = 24 * time.Hour
)

func (d device) limits() (life, idle time.Duration) {
	if d.Trusted && d.Role == "full" {
		return trustedLife, trustedIdle
	}
	return sessionLife, sessionIdle
}

// errLookup is a fault of ours (Tailscale did not answer), so it never counts against the phone.
var errLookup = errors.New("Tailscale could not confirm this device; try again")

const consoleGrace = 2 * time.Minute

var errRenew = errors.New("a month has passed: pair this device again with a new code to renew it")

type helloMsg struct {
	V     int    `json:"v"`
	Host  string `json:"host"`
	Name  string `json:"name"`
	Kind  string `json:"kind"`
	Nonce string `json:"nonce"`
}

type proofMsg struct {
	M       string `json:"m"`
	Device  string `json:"device,omitempty"`
	Purpose string `json:"purpose,omitempty"`
	Session string `json:"session,omitempty"`
	Ticket  string `json:"ticket,omitempty"`
	Name    string `json:"name,omitempty"`
	Model   string `json:"model,omitempty"`
	Pub     string `json:"pub,omitempty"`
	Mac     string `json:"mac,omitempty"`
	Sig     string `json:"sig,omitempty"`
}

type session struct {
	id, secret string
	dev        device
	born       time.Time
	seen       time.Time
	open       int
	console    time.Time // until when the server's own screen may be opened, after a Face ID signature
}

type approval struct {
	id, nonce, method, text string
	params                  json.RawMessage
	dev                     string
	until                   time.Time
}

type auth struct {
	st       *store
	host     string
	mu       sync.Mutex
	sessions map[string]*session
	asks     map[string]*approval
	now      func() time.Time
	dirty    bool
	saving   sync.Mutex
}

// Sessions are kept on disk, so a power cut or an update does not sign anybody out. The file is as
// private as this computer's own key, which sits next to it.
type savedSession struct {
	ID, Secret, Device string
	Born, Seen         time.Time
}

func (a *auth) save() {
	a.saving.Lock() // snapshot and file in the same order
	defer a.saving.Unlock()
	a.mu.Lock()
	if !a.dirty {
		a.mu.Unlock()
		return
	}
	a.dirty = false
	out := []savedSession{}
	for _, s := range a.sessions {
		out = append(out, savedSession{s.id, s.secret, s.dev.ID, s.born, s.seen})
	}
	a.mu.Unlock()
	if err := a.st.withLock(func() error { return writeJSON(filepath.Join(a.st.dir, "sessions.json"), out) }); err != nil {
		logf("sessions: %v", err)
	}
}

func (a *auth) restore() {
	var in []savedSession
	if err := readJSON(filepath.Join(a.st.dir, "sessions.json"), &in); err != nil {
		logf("sessions: %v", err)
		return
	}
	for _, v := range in {
		if d, ok := a.st.find(v.Device); ok && v.ID != "" && v.Secret != "" {
			s := &session{id: v.ID, secret: v.Secret, dev: d, born: v.Born, seen: v.Seen}
			a.mu.Lock()
			a.sessions[v.ID] = s
			a.mu.Unlock()
			a.alive(s) // drops it if its time is over; counts as seen now if not
		}
	}
}

func newAuth(st *store, host string) *auth {
	return &auth{st: st, host: host, sessions: map[string]*session{}, asks: map[string]*approval{}, now: time.Now}
}

func exporter(c *tls.Conn) (string, error) {
	st := c.ConnectionState()
	b, err := st.ExportKeyingMaterial("EXPORTER-bluetail-1", nil, 32)
	return b64.EncodeToString(b), err
}

func proofText(kind string, parts ...string) []byte {
	return []byte("BLUETAIL/1 " + kind + "\n" + strings.Join(parts, "\n"))
}

func macOf(secret string, text []byte) []byte {
	k, _ := b64.DecodeString(secret)
	m := hmac.New(sha256.New, k)
	m.Write(text)
	return m.Sum(nil)
}

func macOK(secret, given string, text []byte) bool {
	g, err := b64.DecodeString(given)
	return err == nil && secret != "" && hmac.Equal(g, macOf(secret, text))
}

func sigOK(pub, sig string, text []byte) bool {
	k, err := parsePub(pub)
	if err != nil {
		return false
	}
	s, err := base64.RawURLEncoding.DecodeString(sig)
	if err != nil {
		return false
	}
	h := sha256.Sum256(text)
	return ecdsa.VerifyASN1(k, h[:], s)
}

var errDenied = errors.New("this device is not allowed here")

func validPurpose(p string) bool {
	return p == "control" || p == "screen" || p == "term" || p == "relay"
}

// prove turns a phone's answer into a session, or refuses. peer is where Tailscale says it comes from.
func (a *auth) prove(p proofMsg, nonce, ekm string, peer func() (node, login string, err error)) (*session, bool, error) {
	switch p.M {
	case "auth":
		if !validPurpose(p.Purpose) {
			return nil, false, errDenied
		}
		d, ok := a.st.find(p.Device)
		if !ok || d.out(a.now()) || !sigOK(d.Pub, p.Sig, proofText("auth", a.host, nonce, ekm, d.ID, p.Purpose)) {
			return nil, false, errDenied
		}
		node, _, err := peer()
		if err != nil {
			return nil, false, errLookup
		}
		if node != d.Node {
			return nil, false, errors.New("this device is on a different Tailscale machine than the one that was paired")
		}
		if d.lapsed(a.now()) {
			return nil, false, errRenew
		}
		return a.open(d), false, nil
	case "resume":
		if !validPurpose(p.Purpose) {
			return nil, false, errDenied
		}
		a.mu.Lock()
		s := a.sessions[p.Session]
		a.mu.Unlock()
		if s == nil || !macOK(s.secret, p.Mac, proofText("resume", a.host, nonce, ekm, p.Session, p.Purpose)) || !a.alive(s) {
			return nil, false, errors.New("session ended")
		}
		if node, _, err := peer(); err != nil {
			return nil, false, errLookup
		} else if node != s.dev.Node {
			return nil, false, errDenied
		}
		return s, false, nil
	case "pair":
		name := cleanName(p.Name)
		text := proofText("pair", a.host, nonce, ekm, p.Ticket, p.Pub, p.Name)
		if name == "" || !sigOK(p.Pub, p.Sig, text) {
			return nil, false, errDenied
		}
		node, login, err := peer() // before the code is spent
		if err != nil {
			return nil, false, errLookup
		}
		t, err := a.st.useTicket(p.Ticket, func(t ticket) bool { return macOK(t.Secret, p.Mac, text) })
		if err != nil {
			return nil, false, err
		}
		if t.Email != "" && !strings.EqualFold(t.Email, login) {
			return nil, false, errors.New("this invitation is for another account")
		}
		sum := sha256.Sum256([]byte(p.Pub))
		d := device{ID: b64.EncodeToString(sum[:12]), Name: name, Model: cleanName(p.Model), Pub: p.Pub, Role: t.Role, Can: t.Can, Until: t.Until,
			Node: node, Login: login, Created: a.now().UTC(), LastSeen: a.now().UTC()}
		err = a.st.editDevices(func(ds []device) ([]device, error) {
			out := ds[:0]
			for _, o := range ds {
				if o.ID != d.ID {
					out = append(out, o)
				} else if !o.Revoked && d.Role == "full" {
					d.Trusted = o.Trusted
				}
			}
			return append(out, d), nil
		})
		if err != nil {
			return nil, false, err
		}
		a.endAll(d.ID)
		return a.open(d), true, nil
	}
	return nil, false, errDenied
}

func cleanName(s string) string {
	s = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f || (r >= 0x202a && r <= 0x202e) || (r >= 0x2066 && r <= 0x2069) {
			return -1
		}
		return r
	}, s)
	if r := []rune(strings.TrimSpace(s)); len(r) > 40 {
		return string(r[:40])
	} else {
		return string(r)
	}
}

func (a *auth) open(d device) *session {
	n := a.now()
	s := &session{id: randB64(12), secret: randB64(32), dev: d, born: n, seen: n}
	a.mu.Lock()
	for id, o := range a.sessions {
		if _, idle := o.dev.limits(); o.open == 0 && n.Sub(o.seen) > idle {
			delete(a.sessions, id)
		}
	}
	a.sessions[s.id] = s
	a.dirty = true
	a.mu.Unlock()
	a.save()
	_ = a.st.editDevices(func(ds []device) ([]device, error) {
		for i := range ds {
			if ds[i].ID == d.ID {
				ds[i].LastSeen = n.UTC()
			}
		}
		return ds, nil
	})
	return s
}

// alive also re-reads the device list, so a revoked phone is out at once, not when its session ends.
func (a *auth) alive(s *session) bool {
	n := a.now()
	d, ok := a.st.find(s.dev.ID)
	a.mu.Lock()
	defer a.mu.Unlock()
	life, idle := d.limits()
	if a.sessions[s.id] != s { // signed out, removed or paired anew: open channels end too
		return false
	}
	if !ok || d.out(n) || d.lapsed(n) || d.Pub != s.dev.Pub || n.Sub(s.born) > life || (s.open == 0 && n.Sub(s.seen) > idle) {
		delete(a.sessions, s.id)
		a.dirty = true
		return false
	}
	s.dev.Role, s.dev.Can, s.dev.Trusted = d.Role, d.Can, d.Trusted
	s.seen, a.dirty = n, true
	return true
}

func (a *auth) renewBy(s *session) time.Time {
	a.mu.Lock()
	defer a.mu.Unlock()
	return s.dev.renewBy()
}

func (a *auth) role(s *session) string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return s.dev.Role
}

func (a *auth) hold(s *session, by int) {
	a.mu.Lock()
	s.open += by
	s.seen, a.dirty = a.now(), true
	a.mu.Unlock()
}

// endAll forgets every session of a device: it was removed, or paired anew.
func (a *auth) endAll(dev string) {
	a.mu.Lock()
	for id, s := range a.sessions {
		if s.dev.ID == dev {
			delete(a.sessions, id)
			a.dirty = true
		}
	}
	a.mu.Unlock()
	a.save()
}

func (a *auth) allowConsole(s *session) {
	a.mu.Lock()
	s.console = a.now().Add(consoleGrace)
	a.mu.Unlock()
}

func (a *auth) consoleAllowed(s *session) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.now().Before(s.console)
}

func (a *auth) end(id string) {
	a.mu.Lock()
	delete(a.sessions, id)
	a.dirty = true
	a.mu.Unlock()
	a.save()
}

// ask records something that changes the server. It only runs after a new Face ID signature over
// exactly this request (confirm). The phone shows text, which is written here and not by the phone.
func (a *auth) ask(s *session, method string, params json.RawMessage, text string) *approval {
	p := &approval{id: randB64(9), nonce: randB64(32), method: method, params: params, text: text, dev: s.dev.ID, until: a.now().Add(approveLife)}
	a.mu.Lock()
	for id, o := range a.asks {
		if a.now().After(o.until) {
			delete(a.asks, id)
		}
	}
	a.asks[p.id] = p
	a.mu.Unlock()
	return p
}

func (a *auth) confirm(s *session, id, sig string) (*approval, error) {
	a.mu.Lock()
	p := a.asks[id]
	delete(a.asks, id) // one try
	a.mu.Unlock()
	if p == nil || p.dev != s.dev.ID || a.now().After(p.until) {
		return nil, errors.New("this approval expired; try again")
	}
	if !sigOK(s.dev.Pub, sig, proofText("approve", a.host, p.nonce, p.id, p.method, p.text)) {
		return nil, errDenied
	}
	return p, nil
}
