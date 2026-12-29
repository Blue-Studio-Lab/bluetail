package main

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"sync"
	"syscall"
	"time"
)

// Append-only activity log. Every line carries the hash of the one before it, so a line that is
// edited, or taken out of the middle, breaks the chain and shows in `bluetaild activity`.
type auditLog struct {
	mu   sync.Mutex
	path string
	last string
}

type auditLine struct {
	T    string         `json:"t"`
	Ev   string         `json:"ev"`
	Who  string         `json:"who,omitempty"`
	D    map[string]any `json:"d,omitempty"`
	Prev string         `json:"p"`
	Hash string         `json:"h,omitempty"`
}

func (l auditLine) sum() string {
	l.Hash = ""
	b, _ := json.Marshal(l)
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:16])
}

func openAudit(path string) *auditLog {
	a := &auditLog{path: path}
	if ls := a.tail(1); len(ls) == 1 {
		a.last = ls[0].Hash
	}
	return a
}

func (a *auditLog) add(ev, who string, d map[string]any) {
	a.mu.Lock()
	defer a.mu.Unlock()
	f, err := os.OpenFile(a.path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		logf("activity log: %v", err)
		return
	}
	defer f.Close()
	// The pairing command runs as its own process and writes here too: continue from what is on disk.
	_ = syscall.Flock(int(f.Fd()), syscall.LOCK_EX)
	if ls := a.tail(1); len(ls) == 1 {
		a.last = ls[0].Hash
	}
	if x, _ := json.Marshal(d); len(x) > 2000 { // one entry can never push the others out of sight
		d = map[string]any{"what": "entry too long"}
	}
	l := auditLine{T: time.Now().UTC().Format(time.RFC3339), Ev: ev, Who: who, D: d, Prev: a.last}
	l.Hash = l.sum()
	b, err := json.Marshal(l)
	if err != nil {
		return
	}
	if _, err := f.Write(append(b, '\n')); err == nil {
		a.last = l.Hash
	}
}

func (a *auditLog) tail(n int) []auditLine {
	f, err := os.Open(a.path)
	if err != nil {
		return nil
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return nil
	}
	size := int64(n)*600 + 4096
	if size > st.Size() {
		size = st.Size()
	}
	b := make([]byte, size)
	if _, err := f.ReadAt(b, st.Size()-size); err != nil && size > 0 {
		return nil
	}
	var out []auditLine
	for _, line := range bytes.Split(b, []byte{'\n'}) {
		var l auditLine
		if len(line) > 0 && json.Unmarshal(line, &l) == nil && l.Hash != "" {
			out = append(out, l)
		}
	}
	if len(out) > n {
		out = out[len(out)-n:]
	}
	return out
}

func (a *auditLog) verify() (lines int, brokenAt int, err error) {
	f, err := os.Open(a.path)
	if err != nil {
		return 0, 0, err
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64<<10), 1<<20)
	prev := ""
	for sc.Scan() {
		lines++
		var l auditLine
		if json.Unmarshal(sc.Bytes(), &l) != nil || l.Prev != prev || l.sum() != l.Hash {
			return lines, lines, nil
		}
		prev = l.Hash
	}
	return lines, 0, sc.Err()
}
