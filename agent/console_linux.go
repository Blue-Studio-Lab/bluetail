package main

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"net"
	"os"
	"syscall"
	"time"
	"unsafe"
)

// screen shows what the server sends to its HDMI or DisplayPort output, with or without a monitor
// plugged in, and types on it like a keyboard connected to the machine.
func (h *pveHost) screen(c *client) error {
	if !c.full() {
		return errScope
	}
	if !c.srv.auth.consoleAllowed(c.s) {
		return errors.New("Face ID is needed to open this screen")
	}
	// One at a time: the newest takes over, so two keyboards never hold keys together.
	h.conMu.Lock()
	if h.conStop != nil {
		h.conStop()
		<-h.conDone
	}
	done := make(chan struct{})
	h.conStop, h.conDone = func() { c.stop(); c.close() }, done
	h.conMu.Unlock()
	defer close(done)
	attr, err := os.Open("/dev/vcsa")
	if err != nil {
		return errors.New("this server has no console")
	}
	defer attr.Close()
	uni, err := os.Open("/dev/vcsu")
	if err != nil {
		return errors.New("this server has no console")
	}
	defer uni.Close()
	kb, err := newKeyboard()
	if err != nil {
		return errors.New("the server did not accept a keyboard: " + err.Error())
	}
	defer kb.close()
	c.srv.log.add("screen", c.s.dev.Name, nil)
	started := time.Now()
	defer func() {
		c.srv.log.add("screen.end", c.s.dev.Name, map[string]any{"minutes": int(time.Since(started).Minutes())})
	}()

	go func() {
		defer c.stop()
		var last consoleFrame
		ab, ub := make([]byte, 4+2*255*255), make([]byte, 4*255*255)
		pace := time.NewTicker(80 * time.Millisecond)
		defer pace.Stop()
		for {
			n, _ := attr.ReadAt(ab, 0)
			m, _ := uni.ReadAt(ub, 0)
			if f, ok := readConsole(ab[:n], ub[:m]); ok {
				if f.rows != last.rows || f.cols != last.cols {
					if c.writeJSON(map[string]any{"cols": f.cols, "rows": f.rows}) != nil {
						return
					}
				}
				if d := f.since(last); d != nil && c.write(tTerm, d) != nil {
					return
				}
				last = f
			}
			c.srv.auth.allowConsole(c.s) // a dropped connection may come back within the grace time
			select {
			case <-c.ctx.Done():
				return
			case <-pace.C:
			}
		}
	}()

	for {
		if nc, ok := c.rw.(net.Conn); ok {
			_ = nc.SetReadDeadline(time.Now().Add(70 * time.Second)) // the phone pings every 20 s
		}
		t, b, err := c.read()
		if err != nil {
			return nil
		}
		switch t {
		case tPing:
			_ = c.write(tPong, b)
		case tJSON:
			var k struct {
				Text  string  `json:"text"`
				Key   *uint16 `json:"key"`
				Flags uint32  `json:"f"`
				VT    int     `json:"vt"`
			}
			if len(b) > 16<<10 || json.Unmarshal(b, &k) != nil {
				continue
			}
			if !c.full() || !c.srv.auth.alive(c.s) {
				return nil
			}
			switch {
			case k.VT >= 1 && k.VT <= 6:
				if f, err := os.OpenFile("/dev/tty0", os.O_WRONLY|syscall.O_NOCTTY, 0); err == nil {
					_, _, _ = syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), 0x5606, uintptr(k.VT)) // VT_ACTIVATE
					f.Close()
				}
			case k.Key != nil:
				if hold, key, ok := chordFor(*k.Key, k.Flags); ok {
					kb.press(hold, key)
				}
			default:
				for _, r := range []rune(k.Text)[:min(len([]rune(k.Text)), 4096)] {
					if c.ctx.Err() != nil || !c.full() {
						return nil
					}
					if code, shift, ok := usKey(r); ok {
						var hold []uint16
						if shift {
							hold = []uint16{42}
						}
						kb.press(hold, code)
					}
				}
			}
		}
	}
}

// keyboard is a virtual one, made for as long as the screen is open.
type keyboard struct{ f *os.File }

func newKeyboard() (*keyboard, error) {
	f, err := os.OpenFile("/dev/uinput", os.O_WRONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	set := func(req, v uintptr) error {
		if _, _, e := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), req, v); e != 0 {
			return e
		}
		return nil
	}
	err = set(0x40045564, 1) // UI_SET_EVBIT, EV_KEY
	for k := uintptr(1); k <= 111 && err == nil; k++ {
		if k != 99 { // never SysRq
			err = set(0x40045565, k) // UI_SET_KEYBIT
		}
	}
	if err == nil {
		var u [92]byte                               // struct uinput_setup
		binary.NativeEndian.PutUint16(u[0:], 6)      // BUS_VIRTUAL
		binary.NativeEndian.PutUint16(u[2:], 0x4d43) // vendor
		copy(u[8:87], "BLUETAIL keyboard")
		err = ioctl(f.Fd(), 0x405c5503, unsafe.Pointer(&u)) // UI_DEV_SETUP
	}
	if err == nil {
		err = set(0x5501, 0) // UI_DEV_CREATE
	}
	if err != nil {
		f.Close()
		return nil, err
	}
	time.Sleep(250 * time.Millisecond) // the console needs a moment to notice it
	return &keyboard{f}, nil
}

func (k *keyboard) event(kind, code uint16, v int32) {
	var e [24]byte
	binary.NativeEndian.PutUint16(e[16:], kind)
	binary.NativeEndian.PutUint16(e[18:], code)
	binary.NativeEndian.PutUint32(e[20:], uint32(v))
	_, _ = k.f.Write(e[:])
}

func (k *keyboard) press(hold []uint16, key uint16) {
	for _, h := range hold {
		k.event(1, h, 1)
	}
	k.event(1, key, 1)
	k.event(0, 0, 0)
	k.event(1, key, 0)
	for _, h := range hold {
		k.event(1, h, 0)
	}
	k.event(0, 0, 0)
	time.Sleep(2 * time.Millisecond)
}

func (k *keyboard) close() {
	_, _, _ = syscall.Syscall(syscall.SYS_IOCTL, k.f.Fd(), 0x5502, 0) // UI_DEV_DESTROY
	k.f.Close()
}
