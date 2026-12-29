package main

import (
	"bufio"
	"bytes"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// wsClient masks what it sends, as a phone must.
type wsClient struct {
	net.Conn
	r    *bufio.Reader
	left int
}

func (w *wsClient) Write(b []byte) (int, error) {
	h := binary.BigEndian.AppendUint16([]byte{0x82, 0xfe}, uint16(len(b)))
	h = append(h, 1, 2, 3, 4)
	for i, x := range b {
		h = append(h, x^byte(i&3+1))
	}
	_, err := w.Conn.Write(h)
	return len(b), err
}
func (w *wsClient) Read(b []byte) (int, error) {
	if w.left == 0 {
		h := make([]byte, 2)
		if _, err := io.ReadFull(w.r, h); err != nil {
			return 0, err
		}
		if w.left = int(h[1]); w.left == 126 {
			if _, err := io.ReadFull(w.r, h); err != nil {
				return 0, err
			}
			w.left = int(binary.BigEndian.Uint16(h))
		}
	}
	n, err := w.r.Read(b[:min(len(b), w.left)])
	w.left -= n
	return n, err
}

func TestGuestsDoor(t *testing.T) {
	s, _, addr, _ := start(t)
	k, _ := rsa.GenerateKey(rand.Reader, 2048)
	evil, _ := rsa.GenerateKey(rand.Reader, 2048)
	conf := doorConf{Host: "remote.test", Team: "https://t.cloudflareaccess.com", Aud: "ours"}
	s.cfg.Door = &conf
	d := &door{s: s, c: conf, get: func(string) (*http.Response, error) {
		b, _ := json.Marshal(map[string]any{"keys": []any{map[string]string{"kid": "1", "kty": "RSA", "n": b64.EncodeToString(k.N.Bytes()), "e": b64.EncodeToString(big.NewInt(int64(k.E)).Bytes())}}})
		return &http.Response{StatusCode: 200, Body: io.NopCloser(bytes.NewReader(b))}, nil
	}}
	web := httptest.NewServer(d)
	defer web.Close()
	token := func(key *rsa.PrivateKey, alg string, edit map[string]any) string {
		c := map[string]any{"aud": []string{"ours"}, "iss": conf.Team, "email": "Ana@example.test", "exp": time.Now().Add(time.Hour).Unix(), "nbf": time.Now().Unix()}
		for a, b := range edit {
			c[a] = b
		}
		h, _ := json.Marshal(map[string]string{"alg": alg, "kid": "1"})
		b, _ := json.Marshal(c)
		m := b64.EncodeToString(h) + "." + b64.EncodeToString(b)
		sum := sha256.Sum256([]byte(m))
		sig, _ := rsa.SignPKCS1v15(rand.Reader, key, crypto.SHA256, sum[:])
		return m + "." + b64.EncodeToString(sig)
	}
	open := func(tok, host string) (*wsClient, int) {
		c, err := net.Dial("tcp", strings.TrimPrefix(web.URL, "http://"))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		_ = c.SetDeadline(time.Now().Add(10 * time.Second))
		_, _ = io.WriteString(c, "GET /link HTTP/1.1\r\nHost: "+host+"\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: x\r\nCf-Access-Jwt-Assertion: "+tok+"\r\n\r\n")
		r := bufio.NewReader(c)
		res, err := http.ReadResponse(r, nil)
		if err != nil {
			t.Fatal(err)
		}
		return &wsClient{Conn: c, r: r}, res.StatusCode
	}
	good := token(k, "RS256", nil)
	for name, tok := range map[string]string{"nothing": "", "another key": token(evil, "RS256", nil), "no algorithm": token(k, "none", nil), "another application": token(k, "RS256", map[string]any{"aud": "theirs"}),
		"another team": token(k, "RS256", map[string]any{"iss": "https://x"}), "expired": token(k, "RS256", map[string]any{"exp": 5}), "no email": token(k, "RS256", map[string]any{"email": ""})} {
		if _, code := open(tok, conf.Host); code != 404 {
			t.Errorf("%s: %d", name, code)
		}
	}
	if _, code := open(good, "other.test"); code != 404 {
		t.Error("answered to another name")
	}
	through := func() *line {
		w, code := open(good, conf.Host)
		if code != 101 {
			t.Fatal(code)
		}
		c := tls.Client(w, &tls.Config{InsecureSkipVerify: true, MinVersion: tls.VersionTLS13, NextProtos: []string{"bluetail/1"}})
		if err := c.Handshake(); err != nil {
			t.Fatal(err)
		}
		l := &line{t: t, frameConn: newFrameConn(c, maxClient)}
		l.ekm, _ = exporter(c)
		_, b, err := l.read()
		if err != nil {
			t.Fatal(err)
		}
		_ = json.Unmarshal(b, &l.hello)
		return l
	}
	tk, _ := s.st.addTicket(ticket{Role: "guest", Email: "someone@else.test", Can: []string{"look"}}, time.Minute)
	if r := newPhone(t).pair(through(), tk); r["ok"] == true {
		t.Fatal("an invitation for another email worked")
	}
	tk, _ = s.st.addTicket(ticket{Role: "guest", Email: "ana@example.test", Can: []string{"look"}, Until: time.Now().Add(time.Hour)}, time.Minute)
	if s.invite(tk).Door != conf.Host {
		t.Fatal("the invitation does not say where the door is")
	}
	g := newPhone(t)
	if r := g.pair(through(), tk); r["ok"] != true || r["role"] != "guest" {
		t.Fatal(r)
	}
	l := through()
	if r := g.auth(l, "control"); r["ok"] != true {
		t.Fatal(r)
	}
	if _, e := l.rpc("info", nil); e != "" {
		t.Fatal(e)
	}
	// Nobody gets full control through here, however good the rest is.
	tk, _ = s.st.newTicket("full", time.Minute)
	if r := newPhone(t).pair(through(), tk); r["ok"] == true {
		t.Fatal("full control through the guests' door")
	}
	boss := mustPair(t, s, addr, "full")
	if r := boss.auth(through(), "control"); r["ok"] == true {
		t.Fatal("full control through the guests' door")
	}
}
