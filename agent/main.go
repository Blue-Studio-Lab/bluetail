package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"time"
)

func usage() {
	fmt.Fprint(os.Stderr, `BLUETAIL service `+version+`

  bluetaild serve            run the service (launchd / systemd do this)
  bluetaild pair [--view]    make a pairing code for one iPhone (10 minutes, one use)
  bluetaild devices          iPhones that can get in
  bluetaild revoke ID        take an iPhone out, at once
  bluetaild activity         last things that happened, and whether the log was tampered with
  bluetaild check            is it up, and where
`)
	os.Exit(2)
}

func main() {
	if askpass() {
		return
	}
	if len(os.Args) < 2 {
		usage()
	}
	fs := flag.NewFlagSet(os.Args[1], flag.ExitOnError)
	dir := fs.String("dir", stateDir(), "state folder")
	eng := fs.Bool("engine", false, "stdin/stdout is the screen engine")
	view := fs.Bool("view", false, "view only")
	minutes := fs.Int("minutes", 10, "life of the pairing code")
	addr := fs.String("addr", "", "listen here instead of the Tailscale address (tests only)")
	_ = fs.Parse(os.Args[2:])
	if err := os.MkdirAll(*dir, 0o700); err != nil {
		fail(err)
	}
	_ = os.Chmod(*dir, 0o700)
	cfg := defaultConfig()
	cp := filepath.Join(*dir, "config.json")
	if _, err := os.Stat(cp); errors.Is(err, os.ErrNotExist) {
		if err := writeJSON(cp, cfg); err != nil {
			fail(err)
		}
	} else {
		cfg = config{}
		if err := readJSON(cp, &cfg); err != nil {
			fail(fmt.Errorf("config.json: %w", err))
		}
	}
	if cfg.Port == 0 {
		cfg.Port = 7480
	}
	switch os.Args[1] {
	case "serve":
		sweepRun()
		h := newHost(&cfg, *eng)
		s, err := newServer(*dir, cfg, h)
		if err != nil {
			fail(err)
		}
		if cfg.Door != nil {
			go func() {
				for {
					logf("guests' door: %v", s.openDoor())
					time.Sleep(30 * time.Second)
				}
			}()
		}
		s.runForever(*addr)
	case "pair":
		s, err := newServer(*dir, cfg, nil)
		if err != nil {
			fail(err)
		}
		role := "full"
		if *view {
			role = "view"
		}
		t, err := s.st.newTicket(role, time.Duration(min(max(*minutes, 1), 24*60))*time.Minute)
		if err != nil {
			fail(err)
		}
		s.host = newHost(&cfg, false)
		s.log.add("pair-code", "command line", map[string]any{"role": role, "minutes": *minutes})
		_ = json.NewEncoder(os.Stdout).Encode(s.invite(t))
	case "devices":
		ds, err := (&store{dir: *dir}).devices()
		if err != nil {
			fail(err)
		}
		for _, d := range ds {
			state := "active"
			if d.Revoked {
				state = "removed"
			} else if d.Trusted {
				state = "trusted"
			} else if d.lapsed(time.Now()) {
				state = "renew"
			}
			fmt.Printf("%s  %-8s %-5s %-24s last seen %s\n", d.ID, state, d.Role, d.Name, d.LastSeen.Local().Format("2006-01-02 15:04"))
		}
	case "revoke":
		if fs.NArg() != 1 {
			usage()
		}
		s, err := newServer(*dir, cfg, nil)
		if err != nil {
			fail(err)
		}
		if err := s.revoke(fs.Arg(0)); err != nil {
			fail(err)
		}
		s.log.add("device.revoke", "command line", map[string]any{"what": fs.Arg(0)})
		fmt.Println("removed")
	case "activity":
		a := openAudit(filepath.Join(*dir, "activity.jsonl"))
		for _, l := range a.tail(40) {
			d, _ := json.Marshal(l.D)
			fmt.Printf("%s  %-14s %-22s %s\n", l.T, l.Ev, l.Who, d)
		}
		n, bad, err := a.verify()
		if err != nil {
			fail(err)
		}
		if bad > 0 {
			fmt.Printf("\nWARNING: line %d of the log was changed after it was written\n", bad)
			os.Exit(1)
		}
		fmt.Printf("\n%d lines, chain intact\n", n)
	case "check":
		ip, err := tailnetIP()
		if err != nil {
			fail(err)
		}
		a := netip.AddrPortFrom(ip, uint16(cfg.Port)).String()
		c, err := net.DialTimeout("tcp", a, 2*time.Second)
		if err != nil {
			fail(fmt.Errorf("not running on %s", a))
		}
		c.Close()
		fmt.Println("up on", a)
		if _, _, err := new(whoisCache).lookup(netip.AddrPortFrom(ip, 1)); err != nil {
			fail(fmt.Errorf("Tailscale does not say who a device is: %w", err))
		}
		fmt.Println("Tailscale identifies devices")
		if h, ok := newHost(&cfg, false).(interface{ checkMac() string }); ok {
			fmt.Println(h.checkMac())
		}
	default:
		usage()
	}
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, "bluetaild:", err)
	os.Exit(1)
}

// sweepClients closes connections whose iPhone was removed from the command line, or whose session is
// over: a screen left open does not outlive the eight hours of its Face ID.
func (s *server) sweepClients() {
	s.connMu.Lock()
	var all []*client
	for c := range s.conns {
		all = append(all, c)
	}
	s.connMu.Unlock()
	for _, c := range all {
		if d, ok := s.st.find(c.s.dev.ID); !ok || d.out(time.Now()) || d.lapsed(time.Now()) {
			s.kick(c.s.dev.ID)
		} else if !s.auth.alive(c.s) {
			c.stop()
		}
	}
}

// runForever listens on the Tailscale address only, and follows it if Tailscale restarts.
func (s *server) runForever(fixed string) {
	s.auth.restore()
	go func() {
		for range time.Tick(10 * time.Second) {
			s.terms.sweep()
			s.sweepClients()
			s.auth.save()
		}
	}()
	said := ""
	say := func(m string) {
		if m != said {
			said = m
			logf("%s", m)
		}
	}
	for {
		addr := fixed
		if addr == "" {
			ip, err := tailnetIP()
			if err != nil {
				say("waiting: " + err.Error())
				time.Sleep(3 * time.Second)
				continue
			}
			addr = netip.AddrPortFrom(ip, uint16(s.cfg.Port)).String()
		}
		ln, err := net.Listen("tcp", addr)
		if err != nil {
			say("cannot listen on " + addr + ": " + err.Error())
			time.Sleep(3 * time.Second)
			continue
		}
		say("listening on " + addr + ", host " + s.fp)
		stop := make(chan struct{})
		if fixed == "" {
			go func() {
				for {
					select {
					case <-stop:
						return
					case <-time.After(10 * time.Second):
					}
					if ip, err := tailnetIP(); err == nil && netip.AddrPortFrom(ip, uint16(s.cfg.Port)).String() != addr {
						ln.Close()
						return
					}
				}
			}()
		}
		err = s.serve(ln, fixed == "")
		close(stop)
		ln.Close()
		say("listener stopped: " + err.Error())
		time.Sleep(time.Second)
	}
}
