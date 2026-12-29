package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/aes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/md5"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"math/big"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// A phone in software: the same steps as the iPhone app, with a key we can misuse.
type phone struct {
	k            *ecdsa.PrivateKey
	pub, id      string
	session, sec string
}

func newPhone(t *testing.T) *phone {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := k.PublicKey.Bytes()
	p := b64.EncodeToString(b)
	h := sha256.Sum256([]byte(p))
	return &phone{k: k, pub: p, id: b64.EncodeToString(h[:12])}
}

func (p *phone) sign(text []byte) string {
	h := sha256.Sum256(text)
	s, _ := ecdsa.SignASN1(rand.Reader, p.k, h[:])
	return b64.EncodeToString(s)
}

type line struct {
	t *testing.T
	*frameConn
	hello helloMsg
	ekm   string
	n     int
}

func dial(t *testing.T, addr string) *line {
	t.Helper()
	c, err := tls.Dial("tcp", addr, &tls.Config{InsecureSkipVerify: true, MinVersion: tls.VersionTLS13, NextProtos: []string{"bluetail/1"}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	_ = c.SetDeadline(time.Now().Add(20 * time.Second))
	l := &line{t: t, frameConn: newFrameConn(c, maxClient)}
	l.ekm, _ = exporter(c)
	_, b, err := l.read()
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(b, &l.hello); err != nil {
		t.Fatal(err)
	}
	return l
}

func (l *line) say(v any) map[string]any {
	l.t.Helper()
	if err := l.writeJSON(v); err != nil {
		return map[string]any{"err": "closed"}
	}
	return l.hear()
}

func (l *line) hear() map[string]any {
	_, b, err := l.read()
	if err != nil {
		return map[string]any{"err": "closed"}
	}
	var m map[string]any
	_ = json.Unmarshal(b, &m)
	return m
}

func (l *line) rpc(m string, p any) (map[string]any, string) {
	l.t.Helper()
	l.n++
	r := l.say(map[string]any{"id": l.n, "m": m, "p": p})
	if e, _ := r["e"].(string); e != "" {
		return nil, e
	}
	if e, _ := r["err"].(string); e != "" {
		return nil, e
	}
	v, _ := r["r"].(map[string]any)
	return v, ""
}

func (p *phone) pair(l *line, tk ticket) map[string]any {
	text := proofText("pair", l.hello.Host, l.hello.Nonce, l.ekm, tk.ID, p.pub, "iPhone de prueba")
	return l.say(proofMsg{M: "pair", Ticket: tk.ID, Name: "iPhone de prueba", Pub: p.pub, Mac: b64.EncodeToString(macOf(tk.Secret, text)), Sig: p.sign(text)})
}

func (p *phone) auth(l *line, purpose string) map[string]any {
	r := l.say(proofMsg{M: "auth", Device: p.id, Purpose: purpose, Sig: p.sign(proofText("auth", l.hello.Host, l.hello.Nonce, l.ekm, p.id, purpose))})
	p.session, _ = r["session"].(string)
	p.sec, _ = r["secret"].(string)
	return r
}

func (p *phone) resume(l *line, purpose string) map[string]any {
	return l.say(proofMsg{M: "resume", Session: p.session, Purpose: purpose, Mac: b64.EncodeToString(macOf(p.sec, proofText("resume", l.hello.Host, l.hello.Nonce, l.ekm, p.session, purpose)))})
}

func (p *phone) approve(l *line, m string, params any) (map[string]any, string) {
	a, e := l.rpc("op.request", map[string]any{"m": m, "p": params})
	if e != "" {
		return nil, e
	}
	return l.rpc("op.confirm", map[string]any{"id": a["id"], "sig": p.sign(proofText("approve", l.hello.Host, a["nonce"].(string), a["id"].(string), m, a["text"].(string)))})
}

type fakeHost struct{ ran []string }

func (h *fakeHost) kind() string { return "mac" }
func (h *fakeHost) call(_ *client, m string, _ json.RawMessage) (any, error) {
	return nil, errors.New("unknown request")
}
func (h *fakeHost) ask(m string, _ json.RawMessage) (string, string, error) {
	if m == "svc.restart" {
		return "Restart Something", "careful", nil
	}
	return "", "", errors.New("unknown request")
}
func (h *fakeHost) do(_ *client, m string, _ json.RawMessage) (any, error) {
	h.ran = append(h.ran, m)
	return nil, nil
}
func (h *fakeHost) status(context.Context) (any, error) { return map[string]any{"cpu": 0.5}, nil }
func (h *fakeHost) shell(string) (string, []string, []string, string, error) {
	return "Test", []string{"/bin/sh", "-c", `printf 'ready\n'; read a; printf 'got:%s\n' "$a"; exit 7`}, []string{"PATH=/bin:/usr/bin"}, "/", nil
}
func (h *fakeHost) screen(*client) error         { return errors.New("no screen here") }
func (h *fakeHost) relay(string) (string, error) { return "", errors.New("unknown service") }

func start(t *testing.T) (*server, *fakeHost, string, *string) {
	t.Helper()
	h, node := &fakeHost{}, "node-A"
	s, err := newServer(t.TempDir(), config{Name: "Test Mac", Port: 1}, h)
	if err != nil {
		t.Fatal(err)
	}
	s.peerFor = func(net.Conn) (string, string, error) { return node, "sam@example.test", nil }
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() { _ = s.serve(ln, false) }()
	return s, h, ln.Addr().String(), &node
}

func mustPair(t *testing.T, s *server, addr, role string) *phone {
	t.Helper()
	p := newPhone(t)
	tk, err := s.st.newTicket(role, time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	if r := p.pair(dial(t, addr), tk); r["ok"] != true {
		t.Fatalf("pair: %v", r)
	}
	return p
}

func TestPairSignInAndResume(t *testing.T) {
	s, _, addr, _ := start(t)
	p := mustPair(t, s, addr, "full")
	l := dial(t, addr)
	if l.hello.Host != s.fp {
		t.Fatal("hello names another host")
	}
	if r := p.auth(l, "control"); r["ok"] != true || r["role"] != "full" {
		t.Fatalf("auth: %v", r)
	}
	if v, e := l.rpc("info", nil); e != "" || v["name"] != "Test Mac" {
		t.Fatal(v, e)
	}
	if r := p.resume(dial(t, addr), "screen"); r["ok"] != true || r["secret"] != nil {
		t.Fatalf("resume: %v", r)
	}
	if _, e := l.rpc("signout", nil); e != "" {
		t.Fatal(e)
	}
	if r := p.resume(dial(t, addr), "control"); r["err"] == nil {
		t.Fatal("a closed session still opens connections")
	}
}

func TestNobodyElseGetsIn(t *testing.T) {
	s, _, addr, node := start(t)
	p := mustPair(t, s, addr, "full")
	denied := func(name string, r map[string]any) {
		t.Helper()
		if r["ok"] == true || r["err"] == nil {
			t.Errorf("%s got in: %v", name, r)
		}
		s.limMu.Lock() // each case on its own, without the brake
		clear(s.lim)
		s.limMu.Unlock()
	}
	denied("unknown phone", newPhone(t).auth(dial(t, addr), "control"))
	thief := newPhone(t)
	thief.id = p.id
	denied("right name, wrong key", thief.auth(dial(t, addr), "control"))
	denied("invented purpose", p.auth(dial(t, addr), "root"))

	a, b := dial(t, addr), dial(t, addr)
	sig := func(host, nonce, ekm, purpose string) string {
		return p.sign(proofText("auth", host, nonce, ekm, p.id, purpose))
	}
	denied("proof of another connection", b.say(proofMsg{M: "auth", Device: p.id, Purpose: "control", Sig: sig(a.hello.Host, a.hello.Nonce, a.ekm, "control")}))
	c := dial(t, addr)
	denied("relayed by a machine in the middle", c.say(proofMsg{M: "auth", Device: p.id, Purpose: "control", Sig: sig(c.hello.Host, c.hello.Nonce, a.ekm, "control")}))
	c = dial(t, addr)
	denied("proof for another host", c.say(proofMsg{M: "auth", Device: p.id, Purpose: "control", Sig: sig("other", c.hello.Nonce, c.ekm, "control")}))
	c = dial(t, addr)
	denied("proof for another purpose", c.say(proofMsg{M: "auth", Device: p.id, Purpose: "relay", Sig: sig(c.hello.Host, c.hello.Nonce, c.ekm, "control")}))
	c = dial(t, addr)
	denied("no proof", c.say(map[string]any{"m": "auth", "device": p.id, "purpose": "control"}))
	c = dial(t, addr)
	denied("rpc before proof", c.say(map[string]any{"id": 1, "m": "devices"}))
	c = dial(t, addr)
	denied("resume of nothing", c.say(map[string]any{"m": "resume", "session": "", "purpose": "control", "mac": ""}))
	p.auth(dial(t, addr), "control")
	good := p.sec
	p.sec = randB64(32)
	denied("resume with a guessed secret", p.resume(dial(t, addr), "control"))
	p.sec = good

	*node = "node-B"
	denied("the key on another Tailscale machine", p.auth(dial(t, addr), "control"))
	*node = "node-A"
	if err := s.revoke(p.id); err != nil {
		t.Fatal(err)
	}
	denied("revoked, new proof", p.auth(dial(t, addr), "control"))
	denied("revoked, open session", p.resume(dial(t, addr), "control"))
}

func TestTickets(t *testing.T) {
	s, _, addr, _ := start(t)
	tk, _ := s.st.newTicket("full", time.Minute)
	if r := newPhone(t).pair(dial(t, addr), tk); r["ok"] != true {
		t.Fatal(r)
	}
	if r := newPhone(t).pair(dial(t, addr), tk); r["ok"] == true {
		t.Fatal("a pairing code worked twice")
	}
	old, _ := s.st.newTicket("full", -time.Second)
	if r := newPhone(t).pair(dial(t, addr), old); r["ok"] == true {
		t.Fatal("an expired code worked")
	}
	tk, _ = s.st.newTicket("full", time.Minute)
	bad := tk
	bad.Secret = randB64(32)
	for range 5 {
		if r := newPhone(t).pair(dial(t, addr), bad); r["ok"] == true {
			t.Fatal("a wrong code worked")
		}
	}
	if r := newPhone(t).pair(dial(t, addr), tk); r["ok"] == true {
		t.Fatal("the code should die after five wrong tries")
	}
}

func TestBrakeAfterWrongProofs(t *testing.T) {
	s, _, addr, _ := start(t)
	p := mustPair(t, s, addr, "full")
	for range 8 {
		newPhone(t).auth(dial(t, addr), "control")
	}
	c, err := tls.Dial("tcp", addr, &tls.Config{InsecureSkipVerify: true})
	if err == nil {
		c.Close()
		t.Fatal("still listening to an address that failed eight times")
	}
	_ = p
}

func TestApprovals(t *testing.T) {
	s, h, addr, _ := start(t)
	p := mustPair(t, s, addr, "full")
	l := dial(t, addr)
	p.auth(l, "control")
	if _, e := p.approve(l, "svc.restart", nil); e != "" || len(h.ran) != 1 {
		t.Fatal(e, h.ran)
	}
	a, _ := l.rpc("op.request", map[string]any{"m": "svc.restart"})
	sig := func(text string) string {
		return p.sign(proofText("approve", l.hello.Host, a["nonce"].(string), a["id"].(string), "svc.restart", text))
	}
	if _, e := l.rpc("op.confirm", map[string]any{"id": a["id"], "sig": sig("Something nicer")}); e == "" {
		t.Fatal("ran an action whose text is not what was signed")
	}
	if _, e := l.rpc("op.confirm", map[string]any{"id": a["id"], "sig": sig(a["text"].(string))}); e == "" {
		t.Fatal("an approval had a second try")
	}
	if _, e := l.rpc("svc.restart", nil); e == "" {
		t.Fatal("an action ran without Face ID")
	}
	a, _ = l.rpc("op.request", map[string]any{"m": "svc.restart"})
	s.auth.mu.Lock()
	for _, q := range s.auth.asks {
		q.until = time.Now().Add(-time.Second)
	}
	s.auth.mu.Unlock()
	if _, e := l.rpc("op.confirm", map[string]any{"id": a["id"], "sig": sig(a["text"].(string))}); e == "" {
		t.Fatal("an expired approval ran")
	}
	// Another paired phone cannot confirm what this one asked for.
	q := mustPair(t, s, addr, "full")
	m := dial(t, addr)
	q.auth(m, "control")
	a, _ = l.rpc("op.request", map[string]any{"m": "svc.restart"})
	if _, e := m.rpc("op.confirm", map[string]any{"id": a["id"], "sig": q.sign(proofText("approve", l.hello.Host, a["nonce"].(string), a["id"].(string), "svc.restart", a["text"].(string)))}); e == "" {
		t.Fatal("another phone confirmed it")
	}
	if len(h.ran) != 1 {
		t.Fatalf("ran %d actions, wanted 1", len(h.ran))
	}
}

func TestViewOnly(t *testing.T) {
	s, _, addr, _ := start(t)
	p := mustPair(t, s, addr, "view")
	l := dial(t, addr)
	p.auth(l, "control")
	for _, m := range []string{"svc.restart", "term.open", "pair.create", "device.revoke"} {
		if _, e := l.rpc("op.request", map[string]any{"m": m, "p": map[string]any{"target": "host", "id": p.id}}); e != errScope.Error() {
			t.Errorf("%s: %q", m, e)
		}
	}
	for _, purpose := range []string{"screen", "relay"} {
		c := dial(t, addr)
		p.resume(c, purpose)
		if r := c.say(map[string]any{"target": "screen-sharing"}); r["ok"] == true {
			t.Errorf("view only opened %s", purpose)
		}
	}
}

func TestInviteFromThePhone(t *testing.T) {
	s, _, addr, _ := start(t)
	p := mustPair(t, s, addr, "full")
	l := dial(t, addr)
	p.auth(l, "control")
	v, e := p.approve(l, "pair.create", map[string]any{"role": "view"})
	if e != "" {
		t.Fatal(e)
	}
	q := newPhone(t)
	if r := q.pair(dial(t, addr), ticket{ID: v["t"].(string), Secret: v["s"].(string)}); r["ok"] != true || r["role"] != "view" {
		t.Fatal(r)
	}
	if _, e := p.approve(l, "device.revoke", map[string]any{"id": q.id}); e != "" {
		t.Fatal(e)
	}
	if r := q.auth(dial(t, addr), "control"); r["ok"] == true {
		t.Fatal("removed phone still gets in")
	}
}

func TestTerminalSurvivesALostSignal(t *testing.T) {
	s, _, addr, _ := start(t)
	p := mustPair(t, s, addr, "full")
	l := dial(t, addr)
	p.auth(l, "control")
	v, e := p.approve(l, "term.open", map[string]any{"target": "host", "cols": 80, "rows": 24})
	if e != "" {
		t.Fatal(e)
	}
	open := func(who *phone) (*line, map[string]any) {
		c := dial(t, addr)
		who.resume(c, "term")
		_ = c.writeJSON(map[string]any{"id": v["id"]})
		return c, nil
	}
	want := func(c *line, text string) {
		t.Helper()
		got := ""
		for !strings.Contains(got, text) {
			k, b, err := c.read()
			if err != nil {
				t.Fatalf("closed with %q, wanted %q", got, text)
			}
			if k == tTerm {
				got += string(b)
			}
		}
	}
	c, _ := open(p)
	want(c, "ready")
	c.close() // the phone lost its signal
	time.Sleep(50 * time.Millisecond)
	c, _ = open(p)
	want(c, "ready") // what was on the screen comes back

	q := mustPair(t, s, addr, "full")
	q.auth(dial(t, addr), "control")
	o, _ := open(q)
	if r := o.hear(); r["ev"] != "exit" {
		t.Fatalf("another phone reached this terminal: %v", r)
	}
	_ = c.write(tTerm, []byte("hola\r"))
	want(c, "got:hola")
	for {
		k, b, err := c.read()
		if err != nil {
			t.Fatal("no exit code")
		}
		if k == tJSON {
			if !strings.Contains(string(b), `"code":7`) {
				t.Fatalf("exit: %s", b)
			}
			break
		}
	}
}

func TestSessionEnds(t *testing.T) {
	s, _, addr, _ := start(t)
	p := mustPair(t, s, addr, "full")
	l := dial(t, addr)
	p.auth(l, "control")
	s.auth.mu.Lock()
	s.auth.now = func() time.Time { return time.Now().Add(sessionLife + time.Minute) }
	s.auth.mu.Unlock()
	s.sweepClients()
	if _, _, err := l.read(); err == nil {
		t.Fatal("a connection outlived its session")
	}
}

func TestGarbageBeforeSignIn(t *testing.T) {
	_, _, addr, _ := start(t)
	for _, b := range [][]byte{{0xff, 0xff, 0xff, 0xff, 1}, {0, 0, 0, 0}, {0, 0, 0x20, 1, 1}, []byte("GET / HTTP/1.1\r\n\r\n")} {
		c, err := tls.Dial("tcp", addr, &tls.Config{InsecureSkipVerify: true, NextProtos: []string{"bluetail/1"}})
		if err != nil {
			t.Fatal(err)
		}
		_ = c.SetDeadline(time.Now().Add(3 * time.Second))
		_, _ = c.Write(b)
		rest, _ := io.ReadAll(c)
		if n := bytes.Count(rest, []byte(`"nonce"`)); n != 1 || len(rest) > 400 {
			t.Fatalf("%q got %d bytes back", b, len(rest))
		}
		c.Close()
	}
}

func TestActivityLogShowsTampering(t *testing.T) {
	p := filepath.Join(t.TempDir(), "a.jsonl")
	a := openAudit(p)
	for i := range 5 {
		a.add("x", "y", map[string]any{"i": i, "text": "ñ <>& ok"})
	}
	openAudit(p).add("from another process", "z", nil)
	if n, bad, err := a.verify(); n != 6 || bad != 0 || err != nil {
		t.Fatal(n, bad, err)
	}
	b, _ := os.ReadFile(p)
	_ = os.WriteFile(p, bytes.Replace(b, []byte(`"i":2`), []byte(`"i":9`), 1), 0o600)
	if _, bad, _ := a.verify(); bad != 3 {
		t.Fatalf("edited line not noticed: %d", bad)
	}
	ls := bytes.SplitAfter(b, []byte("\n"))
	_ = os.WriteFile(p, bytes.Join(append(ls[:1:1], ls[2:]...), nil), 0o600)
	if _, bad, _ := a.verify(); bad != 2 {
		t.Fatalf("missing line not noticed: %d", bad)
	}
}

func TestProxmoxFigures(t *testing.T) {
	n, gs := parseRRD("pve-node-9.0/vps:100:0:1:0.52:8:0.031:0.001:33000:21000:8000:5:99000:82000:1:2:0\n"+
		"pve-vm-9.0/100:500:media:running:0:1:4:0.02:8000:3000:64000:40000:1:2:3:4\npve-vm-9.0/104:U:sandbox:stopped:0:1:2:U:4000:U:32000:U:U:U:U:U\n"+
		"pve-storage-9.0/vps/local:1:100:78\npve-storage-9.0/vps/off:1:0:0\npve-vm-9.0/bad:x\n\x00", "vps")
	if n.Uptime != 100 || n.Cores != 8 || n.CPU != 0.031 || n.Mem != 21000 || n.Disk != 82000 || len(n.Storages) != 1 {
		t.Fatalf("%+v", n)
	}
	if g := gs[100]; !g.Up || g.Name != "media" || g.Cores != 4 || g.Mem != 3000 || g.MaxDisk != 64000 {
		t.Fatalf("%+v", g)
	}
	if g := gs[104]; g.Up || g.Uptime != 0 || g.MaxMem != 4000 {
		t.Fatalf("%+v", g)
	}
	if c := parseConf("onboot: 1\nlock: suspended\n[bluetail_1]\nonboot: 0\n"); c["onboot"] != "1" || c["lock"] != "suspended" {
		t.Fatal(c)
	}
}

func TestWhatThePhoneMayRunOnAMachine(t *testing.T) {
	g := guest{ID: 100, Type: "lxc", Label: "Media", Up: true, Critical: true}
	conf := guestConf{Note: "Everyone is out.", Services: []string{"media"}}
	for op, want := range map[string]string{
		"guest.shutdown": "/usr/sbin/pct shutdown 100 --timeout 90", "guest.reboot": "/usr/sbin/pct reboot 100 --timeout 90", "guest.stop": "/usr/sbin/pct stop 100",
		"guest.start": "", "guest.destroy": "", "guest.delsnapshot": "", "guest.rollback": "",
		"guest.backup": "/usr/bin/vzdump 100 --storage nas --mode snapshot --compress zstd --remove 0 --notes-template BLUETAIL: J",
	} {
		argv, text, note := guestCommand(op, g, guestAsk{}, conf, "s", "J", "nas")
		if got := strings.Join(argv, " "); got != want {
			t.Errorf("%s: %q", op, got)
		}
		if want != "" && text == "" {
			t.Errorf("%s has no text", op)
		}
		if op == "guest.reboot" && note == "" {
			t.Error("no warning for a machine people depend on")
		}
	}
	for unit, ok := range map[string]bool{"media": true, "nginx": false, "media; reboot": false, "--help": false, "": false} {
		argv, _, _ := guestCommand("guest.service", g, guestAsk{Unit: unit}, conf, "", "", "")
		if (argv != nil) != ok {
			t.Errorf("unit %q: %v", unit, argv)
		}
	}
}

// fakeScreenSharing is the server half of Apple's sign-in, enough to read what gets typed.
func fakeScreenSharing(t *testing.T, user, pass string, typed chan<- string) string {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		r := bufio.NewReader(c)
		_, _ = c.Write([]byte("RFB 003.889\n"))
		_, _ = io.ReadFull(r, make([]byte, 12))
		_, _ = c.Write([]byte{4, 30, 33, 36, 35})
		_, _ = r.ReadByte()
		p, _ := new(big.Int).SetString("FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF", 16)
		priv, _ := rand.Int(rand.Reader, p)
		h := binary.BigEndian.AppendUint16(binary.BigEndian.AppendUint16(nil, 2), 128)
		_, _ = c.Write(append(append(h, p.FillBytes(make([]byte, 128))...), new(big.Int).Exp(big.NewInt(2), priv, p).FillBytes(make([]byte, 128))...))
		in := make([]byte, 256)
		_, _ = io.ReadFull(r, in)
		key := md5.Sum(new(big.Int).Exp(new(big.Int).SetBytes(in[128:]), priv, p).FillBytes(make([]byte, 128)))
		b, _ := aes.NewCipher(key[:])
		for i := 0; i < 128; i += 16 {
			b.Decrypt(in[i:], in[i:])
		}
		str := func(b []byte) string { return string(b[:bytes.IndexByte(b, 0)]) }
		if str(in[:64]) != user || str(in[64:128]) != pass {
			_, _ = c.Write([]byte{0, 0, 0, 1})
			return
		}
		_, _ = c.Write([]byte{0, 0, 0, 0})
		_, _ = r.ReadByte()
		_, _ = c.Write(append(make([]byte, 20), 0, 0, 0, 3, 'M', 'a', 'c'))
		got, shift := "", false
		for {
			ev := make([]byte, 8)
			if _, err := io.ReadFull(r, ev); err != nil {
				typed <- got
				return
			}
			sym, down := binary.BigEndian.Uint32(ev[4:]), ev[1] == 1
			switch {
			case sym == 0xffe1:
				shift = down
			case !down:
			case sym == 0xff0d:
				got += "⏎"
			default:
				if up := strings.ContainsRune(shifted, rune(sym)) || (sym >= 'A' && sym <= 'Z'); up != shift {
					got += "[shift?]"
				}
				got += string(rune(sym &^ 0x01000000))
			}
		}
	}()
	return ln.Addr().String()
}

func TestUnlockTypesThePassword(t *testing.T) {
	const pass = `Ab1!ñ_~z{"€`
	typed := make(chan string, 1)
	if err := typeOnLockScreen(fakeScreenSharing(t, "sam", pass, typed), "sam", pass, time.Millisecond, locked); err != nil {
		t.Fatal(err)
	}
	if got := <-typed; got != pass+"⏎" {
		t.Fatalf("typed %q", got)
	}
	if err := typeOnLockScreen(fakeScreenSharing(t, "sam", pass, typed), "sam", "wrong", time.Millisecond, locked); err == nil || !strings.Contains(err.Error(), "not the password") {
		t.Fatal(err)
	}
}

func FuzzFrames(f *testing.F) {
	f.Add([]byte{0, 0, 0, 2, 1, 65})
	f.Add([]byte{0xff, 0xff, 0xff, 0xff})
	f.Fuzz(func(t *testing.T, b []byte) {
		c := newFrameConn(struct {
			io.Reader
			io.Writer
			io.Closer
		}{bytes.NewReader(b), io.Discard, io.NopCloser(nil)}, maxHello)
		for {
			_, p, err := c.read()
			if err != nil {
				return
			}
			if len(p) >= maxHello {
				t.Fatal("frame over the limit")
			}
		}
	})
}

func TestGuestGetsOnlyWhatWasGiven(t *testing.T) {
	s, h, addr, _ := start(t)
	s.cfg.Guests = map[string]guestConf{"100": {Label: "Media"}}
	boss := mustPair(t, s, addr, "full")
	l := dial(t, addr)
	boss.auth(l, "control")
	ask := func(email string, can ...string) (map[string]any, string) {
		return boss.approve(l, "pair.create", map[string]any{"role": "guest", "email": email, "can": can, "days": 7})
	}
	for _, bad := range [][]string{{"no email", "screen"}, {"a@b.ca"}, {"a@b.ca", "root"}, {"a@b.ca", "guest:999"}, {"a@b.ca", "screen"}, {"a@b.ca", "terminal"}, {"a@b.ca", "look", "terminal"}} {
		if _, e := ask(bad[0], bad[1:]...); e == "" {
			t.Errorf("made an invitation from %v", bad)
		}
	}
	v, e := ask("other@example.test", "look")
	if e != "" {
		t.Fatal(e)
	}
	if r := newPhone(t).pair(dial(t, addr), ticket{ID: v["t"].(string), Secret: v["s"].(string)}); r["ok"] == true {
		t.Fatal("an invitation worked for another account")
	}
	v, e = ask("Sam@example.test", "services", "guest:100")
	if e != "" {
		t.Fatal(e)
	}
	g := newPhone(t)
	if r := g.pair(dial(t, addr), ticket{ID: v["t"].(string), Secret: v["s"].(string)}); r["role"] != "guest" {
		t.Fatal(r)
	}
	m := dial(t, addr)
	g.auth(m, "control")
	if _, e := g.approve(m, "svc.restart", nil); e != "" || len(h.ran) != 1 {
		t.Fatal("a guest could not use what they were given:", e)
	}
	for _, q := range []string{"term.open", "pair.create", "device.revoke", "node.reboot", "guest.shutdown", "guest.stop", "guest.snapshot", "guest.backup", "something.new"} {
		if _, e := m.rpc("op.request", map[string]any{"m": q, "p": map[string]any{"target": "host", "id": 100}}); e == "" {
			t.Errorf("a guest was offered %s", q)
		}
	}
	if _, e := m.rpc("op.request", map[string]any{"m": "guest.reboot", "p": map[string]any{"id": 101}}); e != errScope.Error() {
		t.Error("a guest reached another machine:", e)
	}
	for _, q := range []string{"devices", "activity", "unlock", "lock", "clip.get", "desktop.go", "screen.thumb", "tasks", "mac.recover", "something.new"} {
		if _, e := m.rpc(q, map[string]any{}); e != errScope.Error() {
			t.Errorf("%s answered a guest: %q", q, e)
		}
	}
	for _, purpose := range []string{"screen", "relay"} {
		c := dial(t, addr)
		g.resume(c, purpose)
		if r := c.say(map[string]any{"target": "screen-sharing"}); r["ok"] == true || r["err"] == nil {
			t.Errorf("a guest opened %s: %v", purpose, r)
		}
	}
	_ = s.st.editDevices(func(ds []device) ([]device, error) {
		for i := range ds {
			if ds[i].ID == g.id {
				ds[i].Until = time.Now().Add(-time.Minute)
			}
		}
		return ds, nil
	})
	s.sweepClients()
	if _, _, err := m.read(); err == nil {
		t.Fatal("still in after the last day")
	}
	if r := g.auth(dial(t, addr), "control"); r["ok"] == true {
		t.Fatal("signed in after the last day")
	}
}

func locked() error { return nil }

func TestPasswordIsNotTypedIntoAnOpenMac(t *testing.T) {
	typed := make(chan string, 1)
	err := typeOnLockScreen(fakeScreenSharing(t, "sam", "Secret1", typed), "sam", "Secret1", time.Millisecond, func() error { return errOpen })
	if !errors.Is(err, errOpen) {
		t.Fatal(err)
	}
	select {
	case s := <-typed:
		if strings.Trim(s, "\x00") != "" {
			t.Fatalf("typed %q into an open Mac", s)
		}
	case <-time.After(300 * time.Millisecond):
	}
	var w lastWord
	_, _ = w.Write([]byte("open\nlog"))
	if w.get() != "open" {
		t.Fatal(w.get())
	}
	_, _ = w.Write([]byte("in\n"))
	if w.get() != "login" {
		t.Fatal(w.get())
	}
	w.at = time.Now().Add(-2 * time.Second)
	if w.get() != "" {
		t.Fatal("an old answer was trusted")
	}
}

func TestSilentConnectionsDoNotTakeTheLine(t *testing.T) {
	s := &server{lim: map[netip.Addr]*bucket{}, pre: make(chan struct{}, 16)}
	bad, good := netip.MustParseAddr("100.64.0.9"), netip.MustParseAddr("100.64.0.1")
	n := 0
	for range 20 {
		if s.allow(bad) && s.enter(s.pre, bad) {
			n++
		}
	}
	if n != 3 {
		t.Fatalf("one address holds %d places", n)
	}
	if !s.allow(good) || !s.enter(s.pre, good) {
		t.Fatal("the owner was left out")
	}
	s.leave(s.pre, bad)
	if !s.enter(s.pre, bad) {
		t.Fatal("a place was not given back")
	}
}

func TestNobodyFloodsTheActivityLog(t *testing.T) {
	s, _, addr, _ := start(t)
	for range 5 {
		l := dial(t, addr)
		l.say(map[string]any{"m": strings.Repeat("a", 7000)})
	}
	s.log.add("x", "me", map[string]any{"what": strings.Repeat("<", 1<<20)})
	if ls := s.log.tail(6); len(ls) != 6 {
		t.Fatalf("only %d entries can be read", len(ls))
	}
	if _, bad, err := s.log.verify(); bad != 0 || err != nil {
		t.Fatal(bad, err)
	}
}

func TestLessAccessClosesWhatWasOpen(t *testing.T) {
	s, _, addr, _ := start(t)
	p := mustPair(t, s, addr, "full")
	l := dial(t, addr)
	p.auth(l, "control")
	open := func() string {
		v, e := p.approve(l, "term.open", map[string]any{"target": "host", "cols": 80, "rows": 24})
		if e != "" {
			t.Fatal(e)
		}
		return v["id"].(string)
	}
	id := open()
	boss := mustPair(t, s, addr, "full")
	b := dial(t, addr)
	boss.auth(b, "control")
	v, e := boss.approve(b, "pair.create", map[string]any{"role": "guest", "email": "sam@example.test", "can": []string{"look"}, "days": 7})
	if e != "" {
		t.Fatal(e)
	}
	if r := p.pair(dial(t, addr), ticket{ID: v["t"].(string), Secret: v["s"].(string)}); r["role"] != "guest" {
		t.Fatal(r)
	}
	for i := 0; i < 100 && s.terms.get(p.id, id) != nil; i++ {
		time.Sleep(20 * time.Millisecond) // the shell takes a moment to end
	}
	if s.terms.get(p.id, id) != nil {
		t.Error("the terminal of a device with full control is still there for the guest it became")
	}
	// Even one that was left behind does not open for a guest.
	tm, err := s.terms.start(p.id, "host", "Test", []string{"/bin/cat"}, nil, "/", 80, 24, func(*terminal) {})
	if err != nil {
		t.Fatal(err)
	}
	c := dial(t, addr)
	p.auth(c, "term")
	_ = c.writeJSON(map[string]any{"id": tm.ID})
	if r := c.hear(); r["ev"] != "exit" {
		t.Errorf("a guest reached a terminal of the owner: %v", r)
	}
	s.terms.killAll(p.id)
}
