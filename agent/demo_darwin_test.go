package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// The demo: the real service and the real protocol over loopback, with a made-up Mac and a made-up
// server behind them, for the iPhone app in the simulator. tools/demo.sh starts it. Nothing here
// reads, shows or changes the computer it runs on, except that it draws a picture and opens a port.
type demoMac struct {
	hostOps // the screen engine, which draws an invented desktop in demo mode
	locked  atomic.Bool
}

func (h *demoMac) status(context.Context) (any, error) {
	return map[string]any{"cpu": 0.18, "cores": 10, "load": 1.7, "mem": 11 << 30, "maxmem": 24 << 30, "disk": 212 << 30, "maxdisk": 512 << 30, "uptime": 1234567, "os": "macOS 26",
		"locked": h.locked.Load(), "canSee": true, "canType": true, "desktops": 3, "desktop": 1}, nil
}

func (h *demoMac) call(_ *client, m string, p json.RawMessage) (any, error) {
	switch m {
	case "svc.list":
		return []map[string]any{{"label": "com.example.web", "name": "Website", "up": true}, {"label": "com.example.db", "name": "Database", "up": true}, {"label": "com.example.sync", "name": "Photo sync", "up": true}}, nil
	case "proc.top":
		return []map[string]any{{"name": "Editor", "cpu": 12.4, "mb": 840}, {"name": "Browser", "cpu": 6.1, "mb": 1310}, {"name": "Database", "cpu": 1.8, "mb": 420}}, nil
	case "svc.log":
		return map[string]string{"text": "12:00:01 ready\n12:00:07 GET / 200\n"}, nil
	case "lock":
		h.locked.Store(true)
		return nil, nil
	case "unlock":
		var a struct{ Password string }
		if _ = json.Unmarshal(p, &a); a.Password != "demo" {
			return nil, errNotPassword
		}
		time.Sleep(700 * time.Millisecond)
		h.locked.Store(false)
		return nil, nil
	case "clip.get":
		return map[string]string{"text": "Hello from BLUETAIL"}, nil
	}
	return map[string]any{}, nil
}

func (h *demoMac) ask(string, json.RawMessage) (string, string, error) {
	return "Restart Website", "", nil
}
func (h *demoMac) do(*client, string, json.RawMessage) (any, error) { return nil, nil }

// demoShell answers a few fixed words; it is not a shell and runs nothing.
const demoShell = `p() { printf '\033[1;34mdemo\033[0m:\033[36m~\033[0m$ '; }
printf '\033[2mBLUETAIL demo terminal. Try: status, uptime, help\033[0m\r\n'; p
while IFS= read -r l; do case "$l" in
status) printf '\033[32m●\033[0m website   running   12 days\r\n\033[32m●\033[0m database  running   12 days\r\n\033[33m●\033[0m backups   last night, 9 of 9\r\n' ;;
uptime) echo "up 14 days,  load 0.42 0.38 0.35" ;;
help) echo "status  uptime  help" ;;
"") ;;
*) echo "demo: only status, uptime and help" ;;
esac; p; done`

func demoTerminal(name string) (string, []string, []string, string, error) {
	return name, []string{"/bin/sh", "-c", demoShell}, []string{"TERM=xterm-256color", "PATH=/usr/bin:/bin"}, "/", nil
}

func (h *demoMac) shell(string) (string, []string, []string, string, error) {
	return demoTerminal("Studio Mac")
}

type demoServer struct {
	fakeHost
	off atomic.Bool
}

func (h *demoServer) kind() string { return "server" }
func (h *demoServer) shell(string) (string, []string, []string, string, error) {
	return demoTerminal("Home server")
}
func (h *demoServer) status(context.Context) (any, error) {
	g := func(id int, l string, up bool, cpu float64) guest {
		return guest{ID: id, Type: "lxc", Label: l, Up: up, CPU: cpu, Cores: 4, Mem: 3 << 30, MaxMem: 8 << 30, Disk: 21 << 30, MaxDisk: 64 << 30, Uptime: 90000, OnBoot: up}
	}
	return map[string]any{"node": map[string]any{"uptime": 1209600, "cpu": 0.12, "cores": 16, "load": 0.42, "mem": 21 << 30, "maxmem": 64 << 30, "disk": 60 << 30, "maxdisk": 240 << 30, "temp": 46},
		"storages": []any{map[string]any{"name": "local", "used": 78 << 30, "total": 240 << 30}, map[string]any{"name": "backups", "used": 1100 << 30, "total": 4000 << 30}},
		"guests":   []guest{g(100, "Media", true, 0.09), g(101, "Home automation", true, 0.03), g(102, "Website", !h.off.Load(), 0.02), g(103, "Sandbox", false, 0)}}, nil
}
func (h *demoServer) call(_ *client, m string, _ json.RawMessage) (any, error) {
	if m == "guest.detail" {
		return map[string]any{"services": []any{map[string]any{"unit": "nginx", "up": true}, map[string]any{"unit": "app", "up": true}}, "backup": time.Now().Add(-9 * time.Hour).Unix()}, nil
	}
	return []any{}, nil
}
func (h *demoServer) ask(string, json.RawMessage) (string, string, error) {
	return "Restart Website", "It goes offline for a few seconds.", nil
}
func (h *demoServer) do(*client, string, json.RawMessage) (any, error) { return nil, nil }

const demoConsole = "\x1b[2J\x1b[H\r\n  Welcome to the \x1b[1;34mHome server\x1b[0m console\r\n\r\n  This is what the HDMI output shows,\r\n  with or without a monitor connected.\r\n\r\nhomeserver login: "

func (h *demoServer) screen(c *client) error {
	if !c.srv.auth.consoleAllowed(c.s) {
		return errors.New("Face ID is needed to open this screen")
	}
	_ = c.writeJSON(map[string]any{"cols": 80, "rows": 25})
	_ = c.write(tTerm, []byte(demoConsole))
	for {
		t, b, err := c.read()
		if err != nil {
			return nil
		}
		var k struct{ Text string }
		if t == tJSON && json.Unmarshal(b, &k) == nil {
			_ = c.write(tTerm, []byte(strings.ReplaceAll(k.Text, "\r", "\r\nhomeserver login: ")))
		}
	}
}

// TestDemo runs only when BLUETAIL_DEMO names the file where the pairing codes go.
func TestDemo(t *testing.T) {
	out := os.Getenv("BLUETAIL_DEMO")
	if out == "" {
		t.Skip("only for the simulator: see tools/demo.sh")
	}
	var codes []invite
	c := config{Name: "Studio Mac", Port: 7480}
	for _, h := range []hostOps{&demoMac{hostOps: newHost(&c, true)}, &demoServer{}} {
		name := map[string]string{"mac": "Studio Mac", "server": "Home server"}[h.kind()]
		s, err := newServer(t.TempDir(), config{Name: name, Guests: map[string]guestConf{"100": {Label: "Media"}, "102": {Label: "Website"}}}, h)
		if err != nil {
			t.Fatal(err)
		}
		s.peerFor = func(net.Conn) (string, string, error) { return "sim", "sim@example.test", nil }
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		tk, _ := s.st.newTicket("full", time.Hour)
		i := s.invite(tk)
		i.Addr = ln.Addr().String()
		codes = append(codes, i)
		go func() { _ = s.serve(ln, false) }()
	}
	b, _ := json.Marshal(codes)
	_ = os.WriteFile(out, b, 0o600)
	time.Sleep(50 * time.Minute)
}
