package main

import (
	"bytes"
	"os"
	"path/filepath"
	"sync"
	"time"
)

// lastWord keeps the last complete line, and forgets it when it is old.
type lastWord struct {
	mu   sync.Mutex
	part []byte
	word string
	at   time.Time
}

func (l *lastWord) Write(b []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.part = append(l.part, b...)
	if i := bytes.LastIndexByte(l.part, '\n'); i >= 0 {
		done := bytes.TrimSpace(l.part[:i])
		l.word, l.at = string(done[bytes.LastIndexByte(done, '\n')+1:]), time.Now()
		l.part = append([]byte(nil), l.part[i+1:]...)
	}
	if len(l.part) > 4096 {
		l.part = nil
	}
	return len(b), nil
}

func (l *lastWord) get() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	if time.Since(l.at) > 1500*time.Millisecond {
		return ""
	}
	return l.word
}

// sweepRun erases what a crash may have left of a recovery.
func sweepRun() {
	old, _ := filepath.Glob("/run/bluetail-*")
	for _, o := range old {
		_ = os.RemoveAll(o)
	}
}
