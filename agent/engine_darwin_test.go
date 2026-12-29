package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"net"
	"strings"
	"testing"
	"time"
)

// The Swift app's half of the pipe, in a few lines.
func fakeEngine(t *testing.T, c net.Conn, handle func(m string, p map[string]any) any) *frameConn {
	f := newFrameConn(c, maxEngine)
	go func() {
		for {
			k, b, err := f.read()
			if err != nil {
				return
			}
			if k != tJSON {
				continue
			}
			var r struct {
				ID int
				M  string
				P  map[string]any
			}
			_ = json.Unmarshal(b, &r)
			v := handle(r.M, r.P)
			if r.ID > 0 {
				_ = f.writeJSON(map[string]any{"re": r.ID, "r": v})
			}
		}
	}()
	return f
}

func picture(sid, seq uint32, key bool) []byte {
	b := binary.BigEndian.AppendUint32(nil, sid)
	b = binary.BigEndian.AppendUint32(b, seq)
	b = binary.BigEndian.AppendUint32(b, 1)
	b = binary.BigEndian.AppendUint64(b, 0)
	if key {
		return append(b, 1, 0)
	}
	return append(b, 0, 0)
}

func TestLostPictureWaitsForAWholeOne(t *testing.T) {
	a, b := net.Pipe()
	e := startEngine(a, func() {})
	keys := make(chan struct{}, 9)
	f := fakeEngine(t, b, func(m string, _ map[string]any) any {
		if m == "screen.key" {
			keys <- struct{}{}
		}
		return map[string]any{"locked": true}
	})
	feed := &screenFeed{ch: make(chan []byte, 2)}
	e.mu.Lock()
	e.screens[7] = feed
	e.mu.Unlock()
	for i := uint32(1); i <= 4; i++ { // the phone reads nothing: 3 does not fit, 4 depends on 3
		_ = f.write(tVideo, picture(7, i, i == 1))
	}
	<-keys
	if _, err := e.call(context.Background(), "locked", nil); err != nil { // everything above was handled
		t.Fatal(err)
	}
	seq := func() uint32 { b := <-feed.ch; return binary.BigEndian.Uint32(b[1:]) }
	if seq() != 1 || seq() != 2 {
		t.Fatal("wrong order")
	}
	_ = f.write(tVideo, picture(7, 5, false))
	_ = f.write(tVideo, picture(7, 6, true))
	if n := seq(); n != 6 {
		t.Fatalf("sent %d to a phone that was missing a picture", n)
	}
	h := &macHost{eng: e}
	if on, err := h.locked(context.Background()); err != nil || !on {
		t.Fatal(on, err)
	}
}

func TestOnlyFullControlHearsTheMac(t *testing.T) {
	for _, full := range []bool{true, false} {
		v := map[string]any{"sound": "phone", "w": 1280}
		onlyFullHears(full, v)
		if _, ok := v["sound"]; ok != full || v["w"] != 1280 {
			t.Fatal(full, v)
		}
	}
}

// A packet of sound reaches the phone's queue as it came, and a full queue drops it without asking for a picture.
func TestSoundReachesTheScreenThatAskedForIt(t *testing.T) {
	a, b := net.Pipe()
	defer b.Close()
	e := startEngine(a, func() {})
	feed := &screenFeed{ch: make(chan []byte, 1)}
	e.mu.Lock()
	e.screens[7] = feed
	e.mu.Unlock()
	app := newFrameConn(b, maxEngine)
	for i := byte(1); i < 4; i++ {
		if err := app.write(tSound, []byte{0, 0, 0, 7}, []byte{0, 0, 0, i, 0xaa}); err != nil {
			t.Fatal(err)
		}
	}
	if err := app.write(tSound, []byte{0, 0, 0, 9}, []byte{1}); err != nil { // nobody's
		t.Fatal(err)
	}
	if g := <-feed.ch; string(g) != string([]byte{tSound, 0, 0, 0, 1, 0xaa}) || feed.skip {
		t.Fatal(g, feed.skip)
	}
}

func TestMacServicesAreAnAllowList(t *testing.T) {
	c := config{Services: map[string]string{"com.example.web": "Website"}}
	h := &macHost{cfg: &c}
	for l, ok := range map[string]bool{"com.example.web": true, "com.apple.Finder": false, "com.example.web; reboot": false, "../../x": false, "": false} {
		if _, _, err := h.ask("svc.restart", []byte(`{"label":"`+l+`"}`)); (err == nil) != ok {
			t.Errorf("%q: %v", l, err)
		}
		if !ok {
			if _, err := h.serviceLog(l); err == nil {
				t.Errorf("read the log of %q", l)
			}
		}
	}
	ctx, stop := context.WithTimeout(context.Background(), 5*time.Second)
	defer stop()
	if _, err := h.services(ctx); err != nil {
		t.Fatal(err)
	}
}

func TestNothingTooLongReachesTheApp(t *testing.T) {
	a, b := net.Pipe()
	defer a.Close()
	defer b.Close()
	e := &engine{f: newFrameConn(a, maxEngine), wait: map[int]chan engineReply{}}
	ctx, stop := context.WithTimeout(context.Background(), 2*time.Second)
	defer stop()
	_, err := e.call(ctx, "clip.set", map[string]string{"text": strings.Repeat("<", 900<<10)})
	if err == nil || err.Error() != "that is too long" || len(e.wait) != 0 {
		t.Fatal("a frame the app cannot read was sent:", err, len(e.wait))
	}
}
