package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"
)

var (
	tailV4 = netip.MustParsePrefix("100.64.0.0/10")
	tailV6 = netip.MustParsePrefix("fd7a:115c:a1e0::/48")
)

func inTailnet(a netip.Addr) bool {
	a = a.Unmap()
	return tailV4.Contains(a) || tailV6.Contains(a)
}

func remoteAddr(c net.Conn) (netip.AddrPort, bool) {
	ap, err := netip.ParseAddrPort(c.RemoteAddr().String())
	return ap, err == nil
}

func tailscaleBin() string {
	for _, p := range []string{"/usr/bin/tailscale", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"} {
		if _, err := os.Stat(p); err == nil {
			return p
		}
	}
	return "tailscale"
}

func run(ctx context.Context, name string, args ...string) (string, error) {
	c := exec.CommandContext(ctx, name, args...)
	c.WaitDelay = 2 * time.Second
	c.Env = append(os.Environ(), "TAILSCALE_BE_CLI=1") // away from a terminal, the Mac app's program would open its window instead
	var errb strings.Builder
	c.Stderr = &errb
	out, err := c.Output()
	if err != nil {
		if m := strings.TrimSpace(errb.String()); m != "" {
			err = errors.New(lastLine(m))
		}
	}
	return string(out), err
}

func lastLine(s string) string {
	if i := strings.LastIndexByte(s, '\n'); i >= 0 {
		s = s[i+1:]
	}
	if len(s) > 300 {
		s = s[:300]
	}
	return s
}

// tailnetIP returns this machine's Tailscale IPv4, only if the address is really up on an interface.
func tailnetIP() (netip.Addr, error) {
	ifs, err := net.InterfaceAddrs()
	if err != nil {
		return netip.Addr{}, err
	}
	for _, i := range ifs {
		if p, err := netip.ParsePrefix(i.String()); err == nil && p.Addr().Is4() && tailV4.Contains(p.Addr()) && p.Bits() == 32 {
			return p.Addr(), nil
		}
	}
	return netip.Addr{}, errors.New("Tailscale is not up")
}

type whoisCache struct {
	mu sync.Mutex
	m  map[netip.Addr]whoisHit
}
type whoisHit struct {
	node, login string
	at          time.Time
}

// whois asks the local Tailscale daemon which machine and which person own an address. The answer
// comes from WireGuard keys, so it cannot be faked by the caller.
func (w *whoisCache) lookup(ap netip.AddrPort) (string, string, error) {
	a := ap.Addr().Unmap()
	w.mu.Lock()
	h, ok := w.m[a]
	w.mu.Unlock()
	if ok && time.Since(h.at) < time.Minute {
		return h.node, h.login, nil
	}
	ctx, stop := context.WithTimeout(context.Background(), 5*time.Second)
	defer stop()
	out, err := run(ctx, tailscaleBin(), "whois", "--json", ap.String())
	if err != nil {
		return "", "", err
	}
	var r struct {
		Node        struct{ StableID string }
		UserProfile struct{ LoginName string }
	}
	if err := json.Unmarshal([]byte(out), &r); err != nil {
		return "", "", err
	}
	if r.Node.StableID == "" {
		return "", "", errors.New("unknown Tailscale machine")
	}
	w.mu.Lock()
	if w.m == nil || len(w.m) > 200 {
		w.m = map[netip.Addr]whoisHit{}
	}
	w.m[a] = whoisHit{r.Node.StableID, r.UserProfile.LoginName, time.Now()}
	w.mu.Unlock()
	return r.Node.StableID, r.UserProfile.LoginName, nil
}
