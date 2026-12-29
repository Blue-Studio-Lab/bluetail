package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/user"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

func stateDir() string {
	h, _ := os.UserHomeDir()
	return filepath.Join(h, "Library", "Application Support", "BLUETAIL")
}

func defaultConfig() config {
	n, _ := os.Hostname()
	if n, _, _ = strings.Cut(n, "."); n == "" {
		n = "Mac"
	}
	return config{Name: n, Port: 7480}
}

// engine is the Swift app that owns the screen and keyboard permissions. It starts this program and
// they talk over its stdin and stdout, so there is no socket another program could open.
type engine struct {
	f       *frameConn
	mu      sync.Mutex
	next    int
	wait    map[int]chan engineReply
	screens map[uint32]*screenFeed
	sid     uint32
}

type engineReply struct {
	Re  int             `json:"re"`
	M   string          `json:"m"`
	Sid uint32          `json:"sid"`
	R   json.RawMessage `json:"r"`
	E   string          `json:"e"`
}

type screenFeed struct {
	ch   chan []byte // first byte is the frame type
	skip bool
	stop func()
}

type stdio struct{}

func (stdio) Read(b []byte) (int, error)  { return os.Stdin.Read(b) }
func (stdio) Write(b []byte) (int, error) { return os.Stdout.Write(b) }
func (stdio) Close() error                { return os.Stdin.Close() }

func startEngine(rw io.ReadWriteCloser, gone func()) *engine {
	e := &engine{f: newFrameConn(rw, maxEngine), wait: map[int]chan engineReply{}, screens: map[uint32]*screenFeed{}}
	go func() {
		for {
			t, b, err := e.f.read()
			if err != nil {
				gone()
				return
			}
			switch t {
			case tJSON:
				var r engineReply
				if json.Unmarshal(b, &r) != nil {
					continue
				}
				if r.M == "screen.lost" { // the display went away, or somebody at the Mac cut it
					e.mu.Lock()
					s := e.screens[r.Sid]
					e.mu.Unlock()
					if s != nil && s.stop != nil {
						s.stop()
					}
				}
				if r.Re > 0 {
					e.mu.Lock()
					ch := e.wait[r.Re]
					delete(e.wait, r.Re)
					e.mu.Unlock()
					if ch != nil {
						ch <- r
					}
				}
			case tVideo, tCursor, tSound:
				if len(b) < 4 {
					continue
				}
				id := binary.BigEndian.Uint32(b)
				e.mu.Lock()
				s := e.screens[id]
				e.mu.Unlock()
				if s == nil {
					continue
				}
				b[3] = t
				if t == tVideo && s.skip && len(b) > 20 && b[4+16]&1 == 0 {
					continue // a frame was lost before this one: wait for a whole picture
				}
				select {
				case s.ch <- b[3:]:
					if t == tVideo {
						s.skip = false
					}
				default:
					if t == tVideo {
						s.skip = true
						go e.tell("screen.key", map[string]any{"sid": id})
					}
				}
			}
		}
	}()
	return e
}

// The app stops reading at 2 MB; nothing longer may reach it, or it would close.
func (e *engine) put(v map[string]any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	if len(b) > 1900<<10 {
		return errors.New("that is too long")
	}
	return e.f.write(tJSON, b)
}

func (e *engine) tell(m string, p any) { _ = e.put(map[string]any{"m": m, "p": p}) }

func (e *engine) call(ctx context.Context, m string, p any) (json.RawMessage, error) {
	if e == nil {
		return nil, errors.New("the BLUETAIL app is not running on this Mac")
	}
	ch := make(chan engineReply, 1)
	e.mu.Lock()
	e.next++
	id := e.next
	e.wait[id] = ch
	e.mu.Unlock()
	if err := e.put(map[string]any{"id": id, "m": m, "p": p}); err != nil {
		e.mu.Lock()
		delete(e.wait, id)
		e.mu.Unlock()
		return nil, err
	}
	wait := 8 * time.Second
	if m == "unlock" {
		wait = 30 * time.Second // it may type the password up to three times
	}
	select {
	case r := <-ch:
		if r.E != "" {
			return nil, errors.New(r.E)
		}
		return r.R, nil
	case <-ctx.Done():
	case <-time.After(wait):
	}
	e.mu.Lock()
	delete(e.wait, id)
	e.mu.Unlock()
	return nil, errors.New("this Mac took too long to answer")
}

type macHost struct {
	cfg     *config
	eng     *engine
	vnc     string
	unlock  sync.Mutex
	badTry  []time.Time
	settle  time.Duration
	uid     int
	usrName string
}

func newHost(cfg *config, withEngine bool) hostOps {
	h := &macHost{cfg: cfg, vnc: "127.0.0.1:5900", settle: 1200 * time.Millisecond, uid: os.Getuid()}
	if u, err := user.Current(); err == nil {
		h.usrName = u.Username
	}
	if withEngine {
		h.eng = startEngine(stdio{}, func() { os.Exit(0) }) // the app is gone; launchd brings both back
	}
	return h
}

func (h *macHost) kind() string { return "mac" }

func (h *macHost) status(ctx context.Context) (any, error) { return h.eng.call(ctx, "stats", nil) }

func (h *macHost) call(c *client, m string, p json.RawMessage) (any, error) {
	switch m {
	case "svc.list":
		return h.services(c.ctx)
	case "svc.log":
		var a struct{ Label string }
		_ = json.Unmarshal(p, &a)
		return h.serviceLog(a.Label)
	case "proc.top":
		return h.top(c.ctx)
	case "screen.info", "screen.thumb", "clip.get", "clip.set", "lock", "desktop.go", "desktop.add":
		return h.eng.call(c.ctx, m, p)
	case "unlock":
		var a struct{ Password string }
		if json.Unmarshal(p, &a) != nil || a.Password == "" {
			return nil, errors.New("type the Mac's password")
		}
		err := h.unlockScreen(c.ctx, a.Password)
		d := map[string]any{"what": "Unlock the Mac"}
		if err != nil {
			d["error"] = err.Error()
		}
		c.srv.log.add("unlock", c.s.dev.Name, d)
		return nil, err
	}
	return nil, errors.New("unknown request")
}

func (h *macHost) locked(ctx context.Context) (bool, error) {
	b, err := h.eng.call(ctx, "locked", nil)
	if err != nil {
		return false, err
	}
	var r struct{ Locked bool }
	return r.Locked, json.Unmarshal(b, &r)
}

func (h *macHost) unlockScreen(ctx context.Context, pass string) error {
	h.unlock.Lock()
	defer h.unlock.Unlock()
	recent := h.badTry[:0]
	for _, t := range h.badTry {
		if time.Since(t) < 10*time.Minute {
			recent = append(recent, t)
		}
	}
	if h.badTry = recent; len(recent) >= 4 {
		return errors.New("too many wrong passwords; wait 10 minutes")
	}
	if on, err := h.locked(ctx); err != nil {
		return err
	} else if !on {
		return nil
	}
	// First the app itself, which macOS lets type on the lock screen; Screen Sharing only if that fails.
	b, err := h.eng.call(ctx, "unlock", map[string]string{"password": pass})
	if err != nil {
		return err
	}
	var r struct{ R string }
	_ = json.Unmarshal(b, &r)
	switch r.R {
	case "open":
		return nil
	case "wrong":
		h.badTry = append(h.badTry, time.Now())
		return errNotPassword
	}
	h.eng.tell("wake", nil)
	if err := typeOnLockScreen(h.vnc, h.usrName, pass, h.settle, func() error {
		if on, err := h.locked(ctx); err != nil {
			return err
		} else if !on {
			return errOpen
		}
		return nil
	}); err != nil {
		if errors.Is(err, errOpen) {
			return nil // somebody unlocked it meanwhile; nothing was typed
		}
		switch {
		case r.R == "blocked":
			return errors.New("Accessibility is off for BLUETAIL on this Mac, so it cannot type the password")
		case r.R == "stuck":
			return errors.New("the password is right, but the lock screen did not take it: open the screen and type it there")
		case errors.Is(err, errNotPassword):
			h.badTry = append(h.badTry, time.Now())
		}
		return err
	}
	for range 24 {
		time.Sleep(250 * time.Millisecond)
		if on, err := h.locked(ctx); err == nil && !on {
			return nil
		}
	}
	return errors.New("the password was typed but the Mac is still locked; open the screen to see why")
}

var safeLabel = regexp.MustCompile(`^[A-Za-z0-9@._-]{3,120}$`)

func (h *macHost) name(label string) (string, bool) {
	n, ok := h.cfg.Services[label]
	return n, ok && safeLabel.MatchString(label)
}

func (h *macHost) services(ctx context.Context) (any, error) {
	out, err := run(ctx, "/bin/launchctl", "list")
	if err != nil {
		return nil, err
	}
	type svc struct {
		Label string `json:"label"`
		Name  string `json:"name"`
		Up    bool   `json:"up"`
		PID   int    `json:"pid,omitempty"`
		Exit  int    `json:"exit"`
	}
	list := []svc{}
	for _, l := range strings.Split(out, "\n") {
		f := strings.Fields(l)
		if len(f) != 3 {
			continue
		}
		n, ok := h.name(f[2])
		if !ok {
			continue
		}
		pid, _ := strconv.Atoi(f[0])
		exit, _ := strconv.Atoi(f[1])
		list = append(list, svc{f[2], n, pid > 0, pid, exit})
	}
	sort.Slice(list, func(i, j int) bool {
		if list[i].Up != list[j].Up {
			return !list[i].Up
		}
		return strings.ToLower(list[i].Name) < strings.ToLower(list[j].Name)
	})
	return list, nil
}

func (h *macHost) serviceLog(label string) (any, error) {
	if _, ok := h.name(label); !ok {
		return nil, errors.New("that service is not on the list")
	}
	home, _ := os.UserHomeDir()
	pl := filepath.Join(home, "Library", "LaunchAgents", label+".plist")
	ctx, stop := context.WithTimeout(context.Background(), 4*time.Second)
	defer stop()
	text := ""
	for _, k := range []string{"StandardErrorPath", "StandardOutPath"} {
		out, err := run(ctx, "/usr/bin/plutil", "-extract", k, "raw", pl)
		path := strings.TrimSpace(out)
		if err != nil || path == "" {
			continue
		}
		if f, err := os.Open(path); err == nil {
			if st, err := f.Stat(); err == nil && st.Mode().IsRegular() && st.Size() > 0 {
				n := min(st.Size(), 12<<10)
				b := make([]byte, n)
				_, _ = f.ReadAt(b, st.Size()-n)
				text += strings.ToValidUTF8(string(b), "·")
			}
			f.Close()
		}
		if text != "" {
			break
		}
	}
	return map[string]string{"text": text}, nil
}

func (h *macHost) top(ctx context.Context) (any, error) {
	out, err := run(ctx, "/bin/ps", "-Aceo", "pcpu=,rss=,comm=", "-r")
	if err != nil {
		return nil, err
	}
	list := []map[string]any{}
	for _, l := range strings.Split(out, "\n") {
		f := strings.Fields(l)
		if len(f) < 3 || len(list) == 8 {
			continue
		}
		cpu, _ := strconv.ParseFloat(f[0], 64)
		rss, _ := strconv.Atoi(f[1])
		list = append(list, map[string]any{"name": strings.Join(f[2:], " "), "cpu": cpu, "mb": rss / 1024})
	}
	return list, nil
}

func (h *macHost) ask(m string, p json.RawMessage) (string, string, error) {
	if m == "svc.restart" {
		var a struct{ Label string }
		_ = json.Unmarshal(p, &a)
		if n, ok := h.name(a.Label); ok {
			return "Restart " + n, "", nil
		}
		return "", "", errors.New("that service is not on the list")
	}
	return "", "", errors.New("unknown request")
}

func (h *macHost) do(c *client, m string, p json.RawMessage) (any, error) {
	if m == "svc.restart" {
		var a struct{ Label string }
		_ = json.Unmarshal(p, &a)
		if _, ok := h.name(a.Label); !ok {
			return nil, errors.New("that service is not on the list")
		}
		ctx, stop := context.WithTimeout(context.Background(), 20*time.Second)
		defer stop()
		_, err := run(ctx, "/bin/launchctl", "kickstart", "-k", fmt.Sprintf("gui/%d/%s", h.uid, a.Label))
		return nil, err
	}
	return nil, errors.New("unknown request")
}

func (h *macHost) shell(target string) (string, []string, []string, string, error) {
	home, _ := os.UserHomeDir()
	env := []string{"HOME=" + home, "USER=" + h.usrName, "LOGNAME=" + h.usrName, "SHELL=/bin/zsh", "TERM=xterm-256color", "COLORTERM=truecolor",
		"LANG=en_US.UTF-8", "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "TERM_PROGRAM=BLUETAIL"}
	switch target {
	case "host":
		return h.cfg.Name, []string{"/bin/zsh", "-l"}, env, home, nil
	case "restart":
		return h.cfg.Name + ", to restart it", []string{"/bin/zsh", "-lc",
			`print -P "%BRestart this Mac%b\nmacOS asks for your Mac password. The disk stays unlocked for this one restart.\nThen the Mac waits at its sign-in window: open Server > Recover the Mac.\nPress Control-C to leave it as it is.\n"; sudo fdesetup authrestart; exec zsh -l`}, env, home, nil
	}
	return "", nil, nil, "", errors.New("unknown terminal")
}

func (h *macHost) relay(target string) (string, error) {
	if target == "screen-sharing" {
		return h.vnc, nil
	}
	return "", errors.New("unknown service")
}

// onlyFullHears: a guest who may look at the screen neither hears the Mac nor silences its speakers.
func onlyFullHears(full bool, view map[string]any) {
	if !full {
		delete(view, "sound")
	}
}

const maxView = 4 << 10 // what a phone may say about its view

func (h *macHost) screen(c *client) error {
	if h.eng == nil {
		return errors.New("the BLUETAIL app is not running on this Mac")
	}
	t, b, err := c.read()
	if err != nil || t != tJSON {
		return errors.New("bad request")
	}
	var view map[string]any
	if len(b) > maxView || json.Unmarshal(b, &view) != nil || view == nil {
		return errors.New("bad request")
	}
	onlyFullHears(c.full(), view)
	e := h.eng
	feed := &screenFeed{ch: make(chan []byte, 48), stop: c.stop}
	e.mu.Lock()
	e.sid++
	id := e.sid
	e.screens[id] = feed
	e.mu.Unlock()
	started := time.Now()
	defer func() {
		e.mu.Lock()
		delete(e.screens, id)
		e.mu.Unlock()
		e.tell("screen.stop", map[string]any{"sid": id})
		c.srv.log.add("screen.end", c.s.dev.Name, map[string]any{"minutes": int(time.Since(started).Minutes())})
	}()
	view["sid"], view["who"] = id, c.s.dev.Name
	r, err := e.call(c.ctx, "screen.start", view)
	if err != nil {
		return err
	}
	c.srv.log.add("screen", c.s.dev.Name, nil)
	if err := c.writeJSON(map[string]any{"ok": true, "screen": r}); err != nil {
		return nil
	}
	go func() {
		defer c.stop()
		for {
			select {
			case <-c.ctx.Done():
				return
			case b := <-feed.ch:
				if c.write(b[0], b[1:]) != nil {
					return
				}
			}
		}
	}()
	var sid [4]byte
	binary.BigEndian.PutUint32(sid[:], id)
	for {
		t, b, err := c.read()
		if err != nil {
			return nil
		}
		switch t {
		case tInput, tAck:
			if t == tInput && !c.full() {
				continue // a guest who may only look
			}
			if e.f.write(t, sid[:], b) != nil {
				return nil
			}
		case tPing:
			_ = c.write(tPong, b)
		case tJSON:
			var v map[string]any
			if len(b) <= maxView && json.Unmarshal(b, &v) == nil && v != nil {
				v["sid"] = id
				onlyFullHears(c.full(), v)
				e.tell("screen.view", v)
			}
		}
	}
}
