//go:build linux

package main

import (
	"os"
	"strings"
	"testing"
	"time"
)

// Run by hand on the server: BLUETAIL_REAL=1. It types one letter on the real console and erases it.
func TestRealConsole(t *testing.T) {
	if os.Getenv("BLUETAIL_REAL") == "" {
		t.Skip("needs the real server")
	}
	see := func() string {
		a, _ := os.ReadFile("/dev/vcsa")
		u, _ := os.ReadFile("/dev/vcsu")
		f, ok := readConsole(a, u)
		if !ok {
			t.Fatal("cannot read the console")
		}
		return strings.TrimRight(f.line[f.y], " ")
	}
	before := see()
	k, err := newKeyboard()
	if err != nil {
		t.Fatal(err)
	}
	defer k.close()
	k.press(nil, 30)
	time.Sleep(200 * time.Millisecond)
	with := see()
	k.press(nil, 14)
	time.Sleep(200 * time.Millisecond)
	after := see()
	if with != before+" a" && with != before+"a" || after != before {
		t.Fatalf("before %q, with %q, after %q", before, with, after)
	}
	t.Logf("typed on %q", before)
}
