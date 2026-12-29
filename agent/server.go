package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"sync"
	"time"
)

const version = "0.1.0"

func logf(f string, a ...any) { fmt.Fprintf(os.Stderr, "bluetaild: "+f+"\n", a...) }

type config struct {
	Name     string               `json:"name"`
	Port     int                  `json:"port"`
	Services map[string]string    `json:"services,omitempty"`
	Guests   map[string]guestConf `json:"guests,omitempty"`
	Mac      *macConf             `json:"mac,omitempty"`
	Door     *doorConf            `json:"door,omitempty"`
	// Proxmox: the storage for backups made from the phone ("local" if empty), and the folder where its files are.
	BackupStorage string `json:"backupStorage,omitempty"`
	BackupDir     string `json:"backupDir,omitempty"`
}

type guestConf struct {
	Label    string   `json:"label"`
	Note     string   `json:"note,omitempty"`
	Critical bool     `json:"critical,omitempty"`
	Services []string `json:"services,omitempty"`
}

type macConf struct {
	User string   `json:"user"`
	IPs  []string `json:"ips"`
	MACs []string `json:"macs"`
}

type server struct {
	cfg     config
	st      *store
	auth    *auth
	log     *auditLog
	who     whoisCache
	terms   terminals
	host    hostOps
	fp      string
	cert    tls.Certificate
	limMu   sync.Mutex
	lim     map[netip.Addr]*bucket
	pre     chan struct{}
	preDoor chan struct{} // the guests' door waits in its own line
	connMu  sync.Mutex
	conns   map[*client]struct{}
	peerFor func(net.Conn) (string, string, error) // replaced in tests
}

type bucket struct {
	tokens float64
	at     time.Time
	fails  int
	until  time.Time
	wait   int // connections that have not proved anything yet
}

// client is one authenticated connection.
type client struct {
	*frameConn
	s     *session
	srv   *server
	stop  context.CancelFunc
	ctx   context.Context
	subMu sync.Mutex
	unsub context.CancelFunc
}

// hostOps is what differs between the Mac and the Proxmox server.
type hostOps interface {
	kind() string
	call(c *client, m string, p json.RawMessage) (any, error)              // reads and harmless actions
	ask(m string, p json.RawMessage) (text string, note string, err error) // describe an action that needs Face ID
	do(c *client, m string, p json.RawMessage) (any, error)                // run it after Face ID
	status(ctx context.Context) (any, error)
	shell(target string) (title string, argv, env []string, dir string, err error)
	screen(c *client) error
	relay(target string) (string, error)
}

func newServer(dir string, cfg config, h hostOps) (*server, error) {
	st := &store{dir: dir}
	cert, fp, err := st.identity(cfg.Name)
	if err != nil {
		return nil, err
	}
	s := &server{cfg: cfg, st: st, auth: newAuth(st, fp), log: openAudit(filepath.Join(dir, "activity.jsonl")), host: h, fp: fp,
		cert: cert, lim: map[netip.Addr]*bucket{}, pre: make(chan struct{}, 16), preDoor: make(chan struct{}, 8), conns: map[*client]struct{}{}}
	s.peerFor = func(c net.Conn) (string, string, error) {
		ap, ok := remoteAddr(c)
		if !ok {
			return "", "", errDenied
		}
		return s.who.lookup(ap)
	}
	return s, nil
}

// allow is a small per-address brake: 30 connections at once, one more per second, and ten
// minutes out after eight failed proofs.
func (s *server) allow(a netip.Addr) bool {
	s.limMu.Lock()
	defer s.limMu.Unlock()
	n := time.Now()
	b := s.lim[a]
	if b == nil {
		if len(s.lim) > 4096 {
			for k, v := range s.lim {
				if v.wait == 0 && n.After(v.until) {
					delete(s.lim, k)
				}
			}
		}
		b = &bucket{tokens: 30, at: n}
		s.lim[a] = b
	}
	b.tokens = min(30, b.tokens+n.Sub(b.at).Seconds())
	b.at = n
	if n.Before(b.until) || b.tokens < 1 {
		return false
	}
	b.tokens--
	return true
}

func (s *server) proofResult(a netip.Addr, ok bool) {
	s.limMu.Lock()
	defer s.limMu.Unlock()
	if b := s.lim[a]; b != nil {
		if ok {
			b.fails = 0
		} else if b.fails++; b.fails >= 8 {
			b.fails, b.until = 0, time.Now().Add(10*time.Minute)
		}
	}
}

func (s *server) tls() *tls.Config {
	return &tls.Config{Certificates: []tls.Certificate{s.cert}, MinVersion: tls.VersionTLS13, NextProtos: []string{"bluetail/1"}, SessionTicketsDisabled: true}
}

func (s *server) serve(ln net.Listener, onlyTailnet bool) error {
	tc := s.tls()
	for {
		c, err := ln.Accept()
		if err != nil {
			return err
		}
		ap, ok := remoteAddr(c)
		if !ok || (onlyTailnet && !inTailnet(ap.Addr())) || !s.allow(ap.Addr().Unmap()) {
			c.Close()
			continue
		}
		if !s.enter(s.pre, ap.Addr().Unmap()) {
			c.Close()
			continue
		}
		go s.greet(tls.Server(c, tc), ap.Addr().Unmap(), func() (string, string, error) { return s.peerFor(c) }, false)
	}
}

// enter gives a place in the line of connections that have not proved anything yet: few in all, and
// at most three for one address, so nobody can take the line for themselves.
func (s *server) enter(line chan struct{}, a netip.Addr) bool {
	s.limMu.Lock()
	defer s.limMu.Unlock()
	b := s.lim[a]
	if b == nil || b.wait >= 3 {
		return false
	}
	select {
	case line <- struct{}{}:
		b.wait++
		return true
	default:
		return false
	}
}

func (s *server) leave(line chan struct{}, a netip.Addr) {
	<-line
	s.limMu.Lock()
	if b := s.lim[a]; b != nil && b.wait > 0 {
		b.wait--
	}
	s.limMu.Unlock()
}

func (s *server) greet(c *tls.Conn, from netip.Addr, peer func() (string, string, error), guests bool) {
	held := true
	line := s.pre
	if guests {
		line = s.preDoor
	}
	free := func() {
		if held {
			held = false
			s.leave(line, from)
		}
	}
	defer free()
	defer c.Close()
	defer func() {
		if r := recover(); r != nil {
			logf("panic: %v", r)
		}
	}()
	_ = c.SetDeadline(time.Now().Add(15 * time.Second))
	ctx, stop := context.WithTimeout(context.Background(), 4*time.Second)
	err := c.HandshakeContext(ctx)
	stop()
	if err != nil {
		return
	}
	ekm, err := exporter(c)
	if err != nil {
		return
	}
	f := newFrameConn(c, maxHello)
	nonce := randB64(32)
	if f.writeJSON(helloMsg{V: 1, Host: s.fp, Name: s.cfg.Name, Kind: s.host.kind(), Nonce: nonce}) != nil {
		return
	}
	t, b, err := f.read()
	if err != nil || t != tJSON {
		return
	}
	var p proofMsg
	if json.Unmarshal(b, &p) != nil {
		return
	}
	ses, paired, err := s.auth.prove(p, nonce, ekm, peer)
	if err == nil && guests && s.auth.role(ses) != "guest" {
		s.auth.end(ses.id)
		err = errors.New("this door is only for guests")
	}
	if err != errLookup {
		s.proofResult(from, err == nil)
	}
	if err != nil {
		how := p.M
		if how != "auth" && how != "resume" && how != "pair" {
			how = "?"
		}
		s.log.add("denied", from.String(), map[string]any{"how": how, "why": err.Error()})
		_ = f.writeJSON(map[string]any{"err": err.Error()})
		return
	}
	free()
	if paired {
		// Whatever this device had open came with its old access.
		s.kick(ses.dev.ID)
		s.log.add("paired", ses.dev.Name, map[string]any{"role": ses.dev.Role, "from": from.String()})
		p.Purpose = "control"
	}
	_ = c.SetDeadline(time.Time{})
	f.max, f.limit = maxClient, 20*time.Second
	if tcp, ok := c.NetConn().(*net.TCPConn); ok {
		tuneTCP(tcp)
	}
	x, cancel := context.WithCancel(context.Background())
	cl := &client{frameConn: f, s: ses, srv: s, ctx: x, stop: cancel}
	s.auth.hold(ses, 1)
	s.connMu.Lock()
	s.conns[cl] = struct{}{}
	s.connMu.Unlock()
	defer func() {
		cancel()
		s.connMu.Lock()
		delete(s.conns, cl)
		s.connMu.Unlock()
		s.auth.hold(ses, -1)
	}()
	go func() { <-x.Done(); c.Close() }()
	ok := map[string]any{"ok": true, "device": ses.dev.ID, "role": s.auth.role(ses), "session": ses.id, "version": version, "can": s.auth.scopes(ses)}
	if t := s.auth.renewBy(ses); !t.IsZero() {
		ok["renew"] = t.Unix()
	}
	if p.M != "resume" {
		ok["secret"] = ses.secret
	}
	if f.writeJSON(ok) != nil {
		return
	}
	if p.M == "auth" {
		s.log.add("signed-in", ses.dev.Name, map[string]any{"from": from.String()})
	}
	switch p.Purpose {
	case "control":
		cl.control()
	case "term":
		cl.terminal()
	case "screen":
		if !cl.full() && !cl.can("look") {
			_ = f.writeJSON(map[string]any{"err": errScope.Error()})
			return
		}
		if err := s.host.screen(cl); err != nil {
			_ = f.writeJSON(map[string]any{"err": err.Error()})
		}
	case "relay":
		cl.relay()
	}
}

// kick closes every connection of a phone at once (revoked, or signed out).
func (s *server) kick(dev string) {
	s.connMu.Lock()
	for c := range s.conns {
		if c.s.dev.ID == dev {
			c.stop()
		}
	}
	s.connMu.Unlock()
	s.terms.killAll(dev)
}

type rpc struct {
	ID int             `json:"id"`
	M  string          `json:"m"`
	P  json.RawMessage `json:"p"`
}

func (c *client) control() {
	slots := make(chan struct{}, 8)
	for {
		// The phone pings every 20 s while it is open; a dead radio is noticed here.
		if nc, ok := c.rw.(net.Conn); ok {
			_ = nc.SetReadDeadline(time.Now().Add(70 * time.Second))
		}
		t, b, err := c.read()
		if err != nil {
			return
		}
		switch t {
		case tPing:
			_ = c.write(tPong, b)
		case tJSON:
			var r rpc
			if json.Unmarshal(b, &r) != nil {
				return
			}
			slots <- struct{}{}
			go func() {
				defer func() { <-slots }()
				defer func() {
					if e := recover(); e != nil {
						logf("panic in %s: %v", r.M, e)
						_ = c.writeJSON(map[string]any{"id": r.ID, "e": "internal error"})
					}
				}()
				if !c.srv.auth.alive(c.s) {
					_ = c.writeJSON(map[string]any{"id": r.ID, "e": "session ended"})
					c.stop()
					return
				}
				v, err := c.dispatch(r.M, r.P)
				if err != nil {
					_ = c.writeJSON(map[string]any{"id": r.ID, "e": err.Error()})
					return
				}
				if v == nil {
					v = map[string]any{}
				}
				_ = c.writeJSON(map[string]any{"id": r.ID, "r": v})
			}()
		default:
			return
		}
	}
}

func (c *client) dispatch(m string, p json.RawMessage) (any, error) {
	s := c.srv
	if need := scopeOf(m, p); need != "" && !c.can(need) {
		return nil, errScope
	}
	switch m {
	case "info":
		return map[string]any{"name": s.cfg.Name, "kind": s.host.kind(), "version": version, "host": s.fp, "device": map[string]any{"id": c.s.dev.ID, "name": c.s.dev.Name, "role": s.auth.role(c.s)}, "terms": s.terms.list(c.s.dev.ID)}, nil
	case "status":
		return c.status(c.ctx)
	case "status.sub":
		var a struct {
			Every int `json:"every"`
		}
		_ = json.Unmarshal(p, &a)
		c.subscribe(time.Duration(min(max(a.Every, 2), 60)) * time.Second)
		return nil, nil
	case "status.unsub":
		c.subscribe(0)
		return nil, nil
	case "terms":
		return s.terms.list(c.s.dev.ID), nil
	case "term.close":
		var a struct {
			ID string `json:"id"`
		}
		_ = json.Unmarshal(p, &a)
		if t := s.terms.get(c.s.dev.ID, a.ID); t != nil {
			t.kill()
		}
		return nil, nil
	case "devices":
		ds, err := s.st.devices()
		out := []device{}
		for _, d := range ds {
			if !d.Revoked {
				d.Pub = ""
				out = append(out, d)
			}
		}
		return out, err
	case "activity":
		var a struct {
			N int `json:"n"`
		}
		_ = json.Unmarshal(p, &a)
		ls := s.log.tail(min(max(a.N, 1), 200))
		for i, j := 0, len(ls)-1; i < j; i, j = i+1, j-1 {
			ls[i], ls[j] = ls[j], ls[i]
		}
		return ls, nil
	case "signout":
		s.auth.end(c.s.id)
		time.AfterFunc(300*time.Millisecond, c.stop) // after the answer is out
		return nil, nil
	case "op.request":
		return c.request(p)
	case "op.confirm":
		return c.confirm(p)
	}
	return s.host.call(c, m, p)
}

func (c *client) subscribe(every time.Duration) {
	c.subMu.Lock()
	defer c.subMu.Unlock()
	if c.unsub != nil {
		c.unsub()
		c.unsub = nil
	}
	if every == 0 {
		return
	}
	ctx, stop := context.WithCancel(c.ctx)
	c.unsub = stop
	go func() {
		t := time.NewTicker(every)
		defer t.Stop()
		for {
			if v, err := c.status(ctx); err == nil && ctx.Err() == nil {
				if c.writeJSON(map[string]any{"ev": "status", "d": v}) != nil {
					return
				}
			}
			select {
			case <-ctx.Done():
				return
			case <-t.C:
			}
		}
	}()
}

type opReq struct {
	M string          `json:"m"`
	P json.RawMessage `json:"p"`
}

func (c *client) request(p json.RawMessage) (any, error) {
	var r opReq
	if json.Unmarshal(p, &r) != nil {
		return nil, errors.New("bad request")
	}
	if !c.mayAsk(r.M, r.P) {
		return nil, errScope
	}
	var text, note string
	var err error
	switch r.M {
	case "term.open":
		var a struct {
			Target string `json:"target"`
		}
		_ = json.Unmarshal(r.P, &a)
		var title string
		if title, _, _, _, err = c.srv.host.shell(a.Target); err == nil {
			text = "Open a terminal on " + title
		}
	case "pair.create":
		text, err = c.srv.inviteText(r.P)
	case "console.open":
		if c.srv.host.kind() != "server" {
			return nil, errors.New("this computer has no console")
		}
		text = "Open the screen and keyboard of " + c.srv.cfg.Name
	case "device.trust":
		d, on, e := c.srv.trustAsk(r.P)
		if err = e; e != nil {
			break
		}
		if on {
			text = "Trust " + d.Name + " (" + d.Login + ") on " + c.srv.cfg.Name + " for good"
			note = "It will not need the monthly renewal and stays signed in for up to 30 days while it is in use. If you lose it, remove it from this list."
		} else {
			text = "Renew " + d.Name + " (" + d.Login + ") on " + c.srv.cfg.Name + " every month"
		}
	case "device.revoke":
		var a struct {
			ID string `json:"id"`
		}
		_ = json.Unmarshal(r.P, &a)
		d, ok := c.srv.st.find(a.ID)
		if !ok {
			return nil, errors.New("that device is not on the list")
		}
		who := d.Login
		if who == "" {
			who = d.ID[:min(len(d.ID), 6)]
		}
		text = "Remove " + d.Name + " (" + who + ", " + d.Role + ") from " + c.srv.cfg.Name
	default:
		text, note, err = c.srv.host.ask(r.M, r.P)
	}
	if err != nil {
		return nil, err
	}
	a := c.srv.auth.ask(c.s, r.M, r.P, text)
	return map[string]any{"id": a.id, "nonce": a.nonce, "text": text, "note": note}, nil
}

func (c *client) confirm(p json.RawMessage) (any, error) {
	var r struct{ ID, Sig string }
	if json.Unmarshal(p, &r) != nil {
		return nil, errors.New("bad request")
	}
	a, err := c.srv.auth.confirm(c.s, r.ID, r.Sig)
	if err != nil {
		c.srv.log.add("denied", c.s.dev.Name, map[string]any{"how": "approve", "why": err.Error()})
		return nil, err
	}
	s := c.srv
	var v any
	switch a.method {
	case "term.open":
		v, err = c.openTerm(a.params)
	case "pair.create":
		v, err = s.makeInvite(a.params)
	case "console.open":
		s.auth.allowConsole(c.s)
	case "device.trust":
		err = s.trust(a.params)
	case "device.revoke":
		var q struct {
			ID string `json:"id"`
		}
		_ = json.Unmarshal(a.params, &q)
		err = s.revoke(q.ID)
	default:
		v, err = s.host.do(c, a.method, a.params)
	}
	d := map[string]any{"what": a.text}
	if err != nil {
		d["error"] = err.Error()
	}
	s.log.add(a.method, c.s.dev.Name, d)
	return v, err
}

func (s *server) trustAsk(p json.RawMessage) (device, bool, error) {
	var a struct {
		ID string `json:"id"`
		On bool   `json:"on"`
	}
	_ = json.Unmarshal(p, &a)
	d, ok := s.st.find(a.ID)
	if !ok || d.out(time.Now()) || d.Role != "full" {
		return d, false, errors.New("only a device with full control can be trusted for good")
	}
	return d, a.On, nil
}

func (s *server) trust(p json.RawMessage) error {
	d, on, err := s.trustAsk(p)
	if err != nil {
		return err
	}
	return s.st.editDevices(func(ds []device) ([]device, error) {
		for i := range ds {
			if ds[i].ID == d.ID {
				if ds[i].Trusted && !on {
					ds[i].Created = time.Now().UTC() // the month starts now
				}
				ds[i].Trusted = on
			}
		}
		return ds, nil
	})
}

func (s *server) revoke(id string) error {
	err := s.st.editDevices(func(ds []device) ([]device, error) {
		for i := range ds {
			if ds[i].ID == id {
				ds[i].Revoked = true
				return ds, nil
			}
		}
		return nil, errors.New("that device is not on the list")
	})
	if err == nil {
		s.auth.endAll(id)
		time.AfterFunc(300*time.Millisecond, func() { s.kick(id) })
	}
	return err
}

type invite struct {
	Name   string `json:"n"`
	Kind   string `json:"k"`
	Addr   string `json:"a"`
	Host   string `json:"h"`
	Ticket string `json:"t"`
	Secret string `json:"s"`
	Until  int64  `json:"x"`
	Door   string `json:"w,omitempty"` // for people without Tailscale
}

func (s *server) invite(t ticket) invite {
	ip, _ := tailnetIP()
	door := ""
	if t.Role == "guest" && s.cfg.Door != nil {
		door = s.cfg.Door.Host
	}
	return invite{Door: door, Name: s.cfg.Name, Kind: s.host.kind(), Addr: netip.AddrPortFrom(ip, uint16(s.cfg.Port)).String(), Host: s.fp, Ticket: t.ID, Secret: t.Secret, Until: t.Expires.Unix()}
}

func (c *client) openTerm(p json.RawMessage) (any, error) {
	var a struct {
		Target string `json:"target"`
		Cols   int    `json:"cols"`
		Rows   int    `json:"rows"`
	}
	if json.Unmarshal(p, &a) != nil {
		return nil, errors.New("bad request")
	}
	title, argv, env, dir, err := c.srv.host.shell(a.Target)
	if err != nil {
		return nil, err
	}
	if h, ok := c.srv.host.(interface{ contained(string) error }); ok && !c.full() {
		if err := h.contained(a.Target); err != nil {
			return nil, err
		}
	}
	who := c.s.dev.Name
	t, err := c.srv.terms.start(c.s.dev.ID, a.Target, title, argv, env, dir, a.Cols, a.Rows, func(t *terminal) {
		c.srv.log.add("term.end", who, map[string]any{"what": t.Title, "minutes": int(time.Since(t.Started).Minutes())})
	})
	if err != nil {
		return nil, err
	}
	return map[string]any{"id": t.ID, "title": title}, nil
}

func (c *client) terminal() {
	t, b, err := c.read()
	var a struct{ ID string }
	if err != nil || t != tJSON || json.Unmarshal(b, &a) != nil {
		return
	}
	tm := c.srv.terms.get(c.s.dev.ID, a.ID)
	if tm != nil { // what this device may open today, not when the terminal was opened
		if p, _ := json.Marshal(map[string]string{"target": tm.Target}); !c.mayAsk("term.open", p) {
			tm = nil
		}
	}
	if tm == nil {
		_ = c.writeJSON(map[string]any{"ev": "exit", "code": -1})
		return
	}
	tm.attach(c.frameConn)
	defer tm.detach(c.frameConn)
	for {
		if nc, ok := c.rw.(net.Conn); ok {
			_ = nc.SetReadDeadline(time.Now().Add(70 * time.Second))
		}
		t, b, err := c.read()
		if err != nil {
			return
		}
		switch t {
		case tTerm:
			if _, err := tm.pty.Write(b); err != nil {
				return
			}
		case tPing:
			_ = c.write(tPong, b)
		case tJSON:
			var z struct{ Cols, Rows int }
			if json.Unmarshal(b, &z) == nil && z.Cols > 0 {
				winsize(tm.pty, z.Cols, z.Rows)
			}
		}
	}
}

func (c *client) relay() {
	t, b, err := c.read()
	var a struct{ Target string }
	if err != nil || t != tJSON || json.Unmarshal(b, &a) != nil {
		return
	}
	if !c.full() {
		_ = c.writeJSON(map[string]any{"err": errScope.Error()})
		return
	}
	addr, err := c.srv.host.relay(a.Target)
	if err != nil {
		_ = c.writeJSON(map[string]any{"err": err.Error()})
		return
	}
	d := net.Dialer{Timeout: 6 * time.Second}
	up, err := d.DialContext(c.ctx, "tcp", addr)
	if err != nil {
		_ = c.writeJSON(map[string]any{"err": "it does not answer"})
		return
	}
	defer up.Close()
	c.srv.log.add("relay", c.s.dev.Name, map[string]any{"what": a.Target})
	if c.writeJSON(map[string]any{"ok": true}) != nil {
		return
	}
	go func() {
		defer c.stop()
		buf := make([]byte, 64<<10)
		for {
			n, err := up.Read(buf)
			if n > 0 && c.write(tRelay, buf[:n]) != nil {
				return
			}
			if err != nil {
				return
			}
		}
	}()
	for {
		t, b, err := c.read()
		if err != nil {
			return
		}
		if t == tRelay {
			if _, err := up.Write(b); err != nil {
				return
			}
		}
	}
}
