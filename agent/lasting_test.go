package main

import (
	"errors"
	"net"
	"strings"
	"testing"
	"time"
)

func edit(t *testing.T, s *server, fn func(*device)) {
	t.Helper()
	if err := s.st.editDevices(func(ds []device) ([]device, error) { fn(&ds[0]); return ds, nil }); err != nil {
		t.Fatal(err)
	}
}

func TestMonthlyRenewal(t *testing.T) {
	s, _, addr, _ := start(t)
	p := mustPair(t, s, addr, "full")
	if r := p.auth(dial(t, addr), "control"); r["renew"] == nil {
		t.Fatal("the phone is not told when to renew", r)
	}
	edit(t, s, func(d *device) { d.Created = time.Now().Add(-renewEvery - time.Hour) })
	if r := p.resume(dial(t, addr), "control"); r["err"] == nil {
		t.Fatal("an open session outlived the month")
	}
	if r := p.auth(dial(t, addr), "control"); r["err"] != errRenew.Error() {
		t.Fatal("a device past its month got in", r)
	}
	tk, _ := s.st.newTicket("full", time.Minute)
	if r := p.pair(dial(t, addr), tk); r["ok"] != true {
		t.Fatal("renewing failed", r)
	}
	if r := p.auth(dial(t, addr), "control"); r["ok"] != true {
		t.Fatal("not renewed", r)
	}
}

func TestTrustedForGood(t *testing.T) {
	s, _, addr, _ := start(t)
	p := mustPair(t, s, addr, "full")
	l := dial(t, addr)
	p.auth(l, "control")
	if _, e := p.approve(l, "device.trust", map[string]any{"id": p.id, "on": true}); e != "" {
		t.Fatal(e)
	}
	edit(t, s, func(d *device) { d.Created = time.Now().Add(-10 * renewEvery) })
	if r := p.auth(dial(t, addr), "control"); r["ok"] != true || r["renew"] != nil {
		t.Fatal("a trusted device was asked to renew", r)
	}
	if _, e := p.approve(l, "device.trust", map[string]any{"id": p.id, "on": false}); e != "" {
		t.Fatal(e)
	}
	if r := p.auth(dial(t, addr), "control"); r["ok"] != true || r["renew"] == nil {
		t.Fatal("the month does not start again", r)
	}
	v := mustPair(t, s, addr, "view")
	w := dial(t, addr)
	v.auth(w, "control")
	if _, e := v.approve(w, "device.trust", map[string]any{"id": p.id, "on": true}); e == "" {
		t.Fatal("a device that may only look changed the trust")
	}
	if _, e := p.approve(l, "device.trust", map[string]any{"id": v.id, "on": true}); e == "" {
		t.Fatal("a device that may only look was trusted for good")
	}
}

func TestSessionsSurviveARestart(t *testing.T) {
	s, _, addr, node := start(t)
	p := mustPair(t, s, addr, "full")
	p.auth(dial(t, addr), "control")
	s.auth.save()
	again := func() *auth { a := newAuth(s.st, s.fp); a.restore(); return a }
	if a := again(); a.sessions[p.session] == nil {
		t.Fatal("the restart signed the phone out")
	}
	s.auth.mu.Lock()
	s.auth.sessions, s.auth.dirty = map[string]*session{}, false
	s.auth.mu.Unlock()
	s.auth.restore()
	if r := p.resume(dial(t, addr), "control"); r["ok"] != true {
		t.Fatal("the phone could not go on after the restart", r)
	}
	*node = "node-B"
	if r := p.resume(dial(t, addr), "control"); r["err"] == nil {
		t.Fatal("a session was picked up from another Tailscale machine")
	}
	*node = "node-A"
	s.auth.save()
	edit(t, s, func(d *device) { d.Revoked = true })
	if a := again(); len(a.sessions) != 0 {
		t.Fatal("a removed device came back with the restart")
	}
	edit(t, s, func(d *device) { d.Revoked = false })
	for _, c := range []struct {
		trusted bool
		away    time.Duration
		in      bool
	}{{false, 9 * time.Minute, true}, {false, 11 * time.Minute, false}, {true, 5 * time.Hour, true}, {true, 25 * time.Hour, false}} {
		edit(t, s, func(d *device) { d.Trusted = c.trusted })
		a := newAuth(s.st, s.fp)
		a.now = func() time.Time { return time.Now().Add(c.away) }
		a.restore()
		if (a.sessions[p.session] != nil) != c.in {
			t.Errorf("trusted %v, away %v: want in=%v", c.trusted, c.away, c.in)
		}
	}
}

func TestConsolePicture(t *testing.T) {
	attr, uni := []byte{2, 3, 1, 1}, []byte{}
	for i, r := range "ab\x1bcñ│" {
		_ = i
		a := byte(7)
		if r == 'c' {
			a = 0x1c // bright red on blue
		}
		attr = append(attr, '?', a)
		uni = append(uni, byte(r), byte(r>>8), byte(r>>16), 0)
	}
	f, ok := readConsole(attr, uni)
	if !ok || f.cols != 3 || f.rows != 2 {
		t.Fatal(f, ok)
	}
	if got := string(f.since(consoleFrame{})); got != "\x1b[1;1H\x1b[0mab \x1b[2;1H\x1b[0;91;44mc\x1b[0mñ│\x1b[2;2H" {
		t.Fatalf("%q", got)
	}
	if f.since(f) != nil {
		t.Fatal("an unchanged screen was sent again")
	}
	g := f
	g.line = []string{f.line[0], "x"}
	if got := string(g.since(f)); strings.Contains(got, "[1;1H") || !strings.Contains(got, "[2;1Hx") {
		t.Fatalf("%q", got)
	}
	if _, ok := readConsole(attr, uni[:5]); ok {
		t.Fatal("a cut picture was accepted")
	}
}

func TestConsoleKeys(t *testing.T) {
	for r, want := range map[rune]struct {
		c uint16
		s bool
	}{'a': {30, false}, 'Z': {44, true}, '0': {11, false}, '!': {2, true}, '|': {43, true}, '~': {41, true}, '?': {53, true}, '/': {53, false}, ' ': {57, false}, '\n': {28, false}, '"': {40, true}, '_': {12, true}} {
		if c, s, ok := usKey(r); !ok || c != want.c || s != want.s {
			t.Errorf("%q: %v %v %v", r, c, s, ok)
		}
	}
	if len(plainCodes) != len(plainKeys) {
		t.Fatal("the key table is out of step", len(plainCodes), len(plainKeys))
	}
	for r := rune(0x20); r < 0x7f; r++ {
		if _, _, ok := usKey(r); !ok {
			t.Errorf("no key for %q", r)
		}
	}
	if _, _, ok := usKey('ñ'); ok {
		t.Fatal("ñ is not on a US keyboard")
	}
	if _, _, ok := chordFor(117, 2|4); ok {
		t.Fatal("Control-Alt-Delete must not reach the server")
	}
	if h, k, ok := chordFor(8, 2); !ok || k != 46 || len(h) != 1 || h[0] != 29 {
		t.Fatal("Control-C", h, k, ok)
	}
}

func TestConsoleNeedsItsOwnFaceID(t *testing.T) {
	a := newAuth(&store{dir: t.TempDir()}, "h")
	now := time.Now()
	a.now = func() time.Time { return now }
	s := &session{}
	if a.consoleAllowed(s) {
		t.Fatal("a session alone opened the console")
	}
	a.allowConsole(s)
	if !a.consoleAllowed(s) {
		t.Fatal("not allowed after the signature")
	}
	now = now.Add(consoleGrace + time.Second)
	if a.consoleAllowed(s) {
		t.Fatal("the permission did not end")
	}
}

func TestTailscaleFaultsDoNotLockThePhoneOut(t *testing.T) {
	s, _, addr, _ := start(t)
	p := mustPair(t, s, addr, "full")
	p.auth(dial(t, addr), "control")
	good := s.peerFor
	tk, _ := s.st.newTicket("full", time.Minute)
	s.peerFor = func(net.Conn) (string, string, error) { return "", "", errors.New("starting") }
	for range 12 {
		if r := p.resume(dial(t, addr), "control"); r["err"] != errLookup.Error() {
			t.Fatal(r)
		}
	}
	if r := p.pair(dial(t, addr), tk); r["err"] != errLookup.Error() {
		t.Fatal(r)
	}
	s.peerFor = good
	if r := p.resume(dial(t, addr), "control"); r["ok"] != true {
		t.Fatal("locked out by our own fault", r)
	}
	if r := p.pair(dial(t, addr), tk); r["ok"] != true {
		t.Fatal("the fault spent the pairing code", r)
	}
	if r := p.resume(dial(t, addr), "control"); r["err"] == nil {
		t.Fatal("an old session outlived a new pairing")
	}
	p.auth(dial(t, addr), "control")
	s.auth.mu.Lock()
	open := s.auth.sessions[p.session]
	s.auth.mu.Unlock()
	if !s.auth.alive(open) {
		t.Fatal("a good session is not alive")
	}
	s.auth.end(p.session)
	if s.auth.alive(open) {
		t.Fatal("a channel outlived its session")
	}
	p.auth(dial(t, addr), "control")
	if err := s.revoke(p.id); err != nil {
		t.Fatal(err)
	}
	s.auth.mu.Lock()
	n := len(s.auth.sessions)
	s.auth.mu.Unlock()
	if n != 0 {
		t.Fatal("a removed device keeps a session")
	}
}
