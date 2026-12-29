package main

import (
	"errors"
	"os"
	"os/exec"
	"sort"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

// A terminal keeps running on the host when the phone locks or loses signal, and the phone picks it
// up where it was. It ends by itself after termLinger without anybody attached.
const (
	termLinger = 30 * time.Minute
	termMax    = 16
	termEach   = 6 // for one device
	termRing   = 512 << 10
)

type terminal struct {
	ID, Target, Title, dev string
	Started                time.Time
	cmd                    *exec.Cmd
	pty                    *os.File
	mu                     sync.Mutex
	ring                   []byte
	sub                    *frameConn
	left                   time.Time
	done                   bool
	code                   int
}

type terminals struct {
	mu sync.Mutex
	m  map[string]*terminal
}

func winsize(f *os.File, cols, rows int) {
	ws := [4]uint16{uint16(min(max(rows, 4), 400)), uint16(min(max(cols, 10), 600)), 0, 0}
	_ = ioctl(f.Fd(), tiocswinsz, unsafe.Pointer(&ws))
}

func (ts *terminals) start(dev, target, title string, argv, env []string, dir string, cols, rows int, onEnd func(*terminal)) (*terminal, error) {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	if ts.m == nil {
		ts.m = map[string]*terminal{}
	}
	mine := 0
	for _, t := range ts.m {
		if t.dev == dev {
			mine++
		}
	}
	if len(ts.m) >= termMax || mine >= termEach {
		return nil, errors.New("there are too many terminals open; close one first")
	}
	m, s, err := openPTY()
	if err != nil {
		return nil, err
	}
	winsize(m, cols, rows)
	c := exec.Command(argv[0], argv[1:]...)
	c.Stdin, c.Stdout, c.Stderr = s, s, s
	c.Env, c.Dir = env, dir
	c.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true}
	if err := c.Start(); err != nil {
		m.Close()
		s.Close()
		return nil, err
	}
	s.Close()
	t := &terminal{ID: randB64(9), Target: target, Title: title, dev: dev, Started: time.Now().UTC(), cmd: c, pty: m, left: time.Now()}
	ts.m[t.ID] = t
	go func() {
		buf := make([]byte, 32<<10)
		for {
			n, err := m.Read(buf)
			if n > 0 {
				t.feed(buf[:n])
			}
			if err != nil {
				break
			}
		}
		_ = c.Wait()
		t.mu.Lock()
		t.done, t.code = true, c.ProcessState.ExitCode()
		if t.sub != nil {
			_ = t.sub.writeJSON(map[string]any{"ev": "exit", "code": t.code})
			t.sub.close()
		}
		t.mu.Unlock()
		m.Close()
		ts.mu.Lock()
		delete(ts.m, t.ID)
		ts.mu.Unlock()
		onEnd(t)
	}()
	return t, nil
}

func (t *terminal) feed(b []byte) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.ring = append(t.ring, b...)
	if len(t.ring) > termRing*2 {
		t.ring = append([]byte(nil), t.ring[len(t.ring)-termRing:]...)
	}
	if t.sub != nil && t.sub.write(tTerm, b) != nil {
		t.sub.close()
		t.sub, t.left = nil, time.Now()
	}
}

func (t *terminal) attach(f *frameConn) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.sub != nil {
		t.sub.close()
	}
	old := t.ring
	if len(old) > termRing {
		old = old[len(old)-termRing:]
	}
	for len(old) > 0 {
		n := min(len(old), 64<<10)
		if f.write(tTerm, old[:n]) != nil {
			return
		}
		old = old[n:]
	}
	t.sub = f
}

func (t *terminal) detach(f *frameConn) {
	t.mu.Lock()
	if t.sub == f {
		t.sub, t.left = nil, time.Now()
	}
	t.mu.Unlock()
}

func (t *terminal) kill() {
	if p := t.cmd.Process; p != nil {
		_ = syscall.Kill(-p.Pid, syscall.SIGHUP)
		time.AfterFunc(2*time.Second, func() {
			t.mu.Lock()
			done := t.done
			t.mu.Unlock()
			if !done {
				_ = syscall.Kill(-p.Pid, syscall.SIGKILL)
			}
		})
	}
}

// Each phone sees and touches only the terminals it opened.
func (ts *terminals) get(dev, id string) *terminal {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	if t := ts.m[id]; t != nil && t.dev == dev {
		return t
	}
	return nil
}

func (ts *terminals) list(dev string) []map[string]any {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	out := []map[string]any{}
	for _, t := range ts.m {
		if t.dev == dev {
			out = append(out, map[string]any{"id": t.ID, "target": t.Target, "title": t.Title, "started": t.Started.Unix()})
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i]["started"].(int64) < out[j]["started"].(int64) })
	return out
}

func (ts *terminals) sweep() {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	for _, t := range ts.m {
		t.mu.Lock()
		old := t.sub == nil && time.Since(t.left) > termLinger
		t.mu.Unlock()
		if old {
			t.kill()
		}
	}
}

func (ts *terminals) killAll(dev string) {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	for _, t := range ts.m {
		if dev == "" || t.dev == dev {
			t.kill()
		}
	}
}
