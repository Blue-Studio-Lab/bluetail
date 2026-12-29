package main

import (
	"bufio"
	"crypto"
	"crypto/rsa"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"
)

/*
The guests' door, for people without Tailscale. Off unless config.json has "door".

	phone ── HTTPS ── Cloudflare Access (is this email on the list?) ── cloudflared ── 127.0.0.1 ── here

Cloudflare signs who the person is; that signature is checked again here. Then, inside the WebSocket,
the phone speaks the very same pinned TLS and proofs as over Tailscale, so Cloudflare carries bytes it
cannot read, and passing Cloudflare is not enough to get in. Only guests may use this door: a phone
with full control is refused here even with everything else right.
*/
type doorConf struct {
	Listen string `json:"listen"` // loopback only
	Host   string `json:"host"`   // public name
	Team   string `json:"team"`   // https://<team>.cloudflareaccess.com
	Aud    string `json:"aud"`    // the Access application
}

type door struct {
	s    *server
	c    doorConf
	mu   sync.Mutex
	keys map[string]*rsa.PublicKey
	at   time.Time
	get  func(string) (*http.Response, error)
}

func (s *server) openDoor() error {
	c := *s.cfg.Door
	a, err := netip.ParseAddrPort(c.Listen)
	if err != nil || !a.Addr().IsLoopback() || c.Host == "" || c.Aud == "" || !strings.HasPrefix(c.Team, "https://") {
		return errors.New("door: needs a loopback listen address, host, team and aud")
	}
	ln, err := net.Listen("tcp", c.Listen)
	if err != nil {
		return err
	}
	logf("guests' door open for %s", c.Host)
	d := &door{s: s, c: c, get: (&http.Client{Timeout: 8 * time.Second}).Get}
	return (&http.Server{Handler: d, ReadHeaderTimeout: 8 * time.Second, IdleTimeout: time.Minute, MaxHeaderBytes: 32 << 10}).Serve(ln)
}

func (d *door) key(kid string) *rsa.PublicKey {
	d.mu.Lock()
	defer d.mu.Unlock()
	if k := d.keys[kid]; k != nil && time.Since(d.at) < time.Hour {
		return k
	}
	if time.Since(d.at) < 20*time.Second { // made-up key names must not turn into requests
		return d.keys[kid]
	}
	d.at = time.Now()
	r, err := d.get(d.c.Team + "/cdn-cgi/access/certs")
	if err != nil {
		logf("door: %v", err)
		return d.keys[kid]
	}
	defer r.Body.Close()
	var v struct {
		Keys []struct{ Kid, Kty, N, E string }
	}
	if r.StatusCode != 200 || json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&v) != nil {
		return d.keys[kid]
	}
	m := map[string]*rsa.PublicKey{}
	for _, k := range v.Keys {
		n, e1 := b64.DecodeString(k.N)
		e, e2 := b64.DecodeString(k.E)
		if k.Kty == "RSA" && e1 == nil && e2 == nil && len(n) >= 256 && len(e) > 0 && len(e) <= 4 {
			m[k.Kid] = &rsa.PublicKey{N: new(big.Int).SetBytes(n), E: int(new(big.Int).SetBytes(e).Int64())}
		}
	}
	d.keys = m
	return m[kid]
}

// who returns the email Cloudflare vouches for, after checking its signature, audience, issuer and dates.
func (d *door) who(tok string) (string, error) {
	bad := errors.New("not signed in")
	p := strings.Split(tok, ".")
	if len(p) != 3 {
		return "", bad
	}
	var h struct{ Alg, Kid string }
	var c struct {
		Aud      json.RawMessage
		Iss      string
		Email    string
		Exp, Nbf int64
	}
	hb, e1 := b64.DecodeString(p[0])
	cb, e2 := b64.DecodeString(p[1])
	sig, e3 := b64.DecodeString(p[2])
	if e1 != nil || e2 != nil || e3 != nil || json.Unmarshal(hb, &h) != nil || json.Unmarshal(cb, &c) != nil || h.Alg != "RS256" {
		return "", bad
	}
	k := d.key(h.Kid)
	if k == nil {
		return "", bad
	}
	sum := sha256.Sum256([]byte(p[0] + "." + p[1]))
	if rsa.VerifyPKCS1v15(k, crypto.SHA256, sum[:], sig) != nil {
		return "", bad
	}
	var many []string
	var one string
	if json.Unmarshal(c.Aud, &many) != nil && json.Unmarshal(c.Aud, &one) == nil {
		many = []string{one}
	}
	ours := false
	for _, a := range many {
		ours = ours || a == d.c.Aud
	}
	now := time.Now().Unix()
	if !ours || c.Iss != d.c.Team || now >= c.Exp || now < c.Nbf-60 || !strings.Contains(c.Email, "@") {
		return "", bad
	}
	return strings.ToLower(c.Email), nil
}

const joinPage = `<!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width"><title>BLUETAIL</title>
<style>body{font:17px -apple-system,sans-serif;background:#F9FAFB;color:#12171B;max-width:26rem;margin:18vh auto;padding:0 24px}a{display:block;text-align:center;background:#0B63F6;color:#fff;padding:16px;border-radius:12px;text-decoration:none;font-weight:600;margin-top:28px}</style>
<h1>BLUETAIL</h1><p>You have been invited. Open this page on the iPhone or iPad where BLUETAIL is installed.</p><a id=a href="#">Open BLUETAIL</a>
<script>var c=location.hash.slice(1),a=document.getElementById("a");if(c)a.href="bluetail://pair?c="+encodeURIComponent(c);else{a.remove();document.querySelector("p").textContent="You are signed in. Go back to your message and open the invitation link once more."}</script>`

func (d *door) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("X-Frame-Options", "DENY")
	tok := r.Header.Get("Cf-Access-Jwt-Assertion")
	email, err := d.who(tok)
	if err != nil || r.Method != "GET" || r.Host != d.c.Host {
		http.Error(w, "Not found", http.StatusNotFound)
		return
	}
	switch r.URL.Path {
	case "/join":
		h.Set("Content-Type", "text/html; charset=utf-8")
		_, _ = io.WriteString(w, joinPage)
	case "/enter": // the app's sign-in window ends here and hands the app its own Access token
		http.Redirect(w, r, "bluetail://door?t="+tok, http.StatusFound)
	case "/link":
		d.link(w, r, email)
	default:
		http.Error(w, "Not found", http.StatusNotFound)
	}
}

func (d *door) link(w http.ResponseWriter, r *http.Request, email string) {
	k := r.Header.Get("Sec-WebSocket-Key")
	hj, ok := w.(http.Hijacker)
	if !ok || k == "" || !strings.EqualFold(r.Header.Get("Upgrade"), "websocket") || r.Header.Get("Origin") != "" {
		http.Error(w, "Not found", http.StatusNotFound)
		return
	}
	// Each account has a brake of its own.
	sum := sha256.Sum256([]byte(email))
	sum[0] = 0xfd
	from := netip.AddrFrom16([16]byte(sum[:16]))
	if !d.s.allow(from) {
		http.Error(w, "Too many tries", http.StatusTooManyRequests)
		return
	}
	if !d.s.enter(d.s.preDoor, from) {
		http.Error(w, "Busy", http.StatusServiceUnavailable)
		return
	}
	c, rw, err := hj.Hijack()
	if err != nil {
		d.s.leave(d.s.preDoor, from)
		return
	}
	_ = c.SetDeadline(time.Time{})
	acc := sha1.Sum([]byte(k + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")) // fixed by the WebSocket standard
	_, _ = io.WriteString(c, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: "+base64.StdEncoding.EncodeToString(acc[:])+"\r\n\r\n")
	d.s.greet(tls.Server(&wsConn{Conn: c, r: rw.Reader}, d.s.tls()), from, func() (string, string, error) { return "access:" + email, email, nil }, true)
}

// wsConn turns the binary messages of a WebSocket into a plain stream of bytes.
type wsConn struct {
	net.Conn
	r    *bufio.Reader
	left uint64
	mask [4]byte
	at   int
	wmu  sync.Mutex
}

func (w *wsConn) Read(b []byte) (int, error) {
	for w.left == 0 {
		var h [2]byte
		if _, err := io.ReadFull(w.r, h[:]); err != nil {
			return 0, err
		}
		n := uint64(h[1] & 127)
		switch n {
		case 126:
			var x [2]byte
			if _, err := io.ReadFull(w.r, x[:]); err != nil {
				return 0, err
			}
			n = uint64(binary.BigEndian.Uint16(x[:]))
		case 127:
			var x [8]byte
			if _, err := io.ReadFull(w.r, x[:]); err != nil {
				return 0, err
			}
			n = binary.BigEndian.Uint64(x[:])
		}
		if h[1]&128 == 0 || n > 4<<20 {
			return 0, errFrame
		}
		if _, err := io.ReadFull(w.r, w.mask[:]); err != nil {
			return 0, err
		}
		w.at = 0
		switch h[0] & 15 {
		case 0, 2:
			w.left = n
		case 8:
			return 0, io.EOF
		case 9, 10:
			if n > 125 {
				return 0, errFrame
			}
			p := make([]byte, n)
			if _, err := io.ReadFull(w.r, p); err != nil {
				return 0, err
			}
			for i := range p {
				p[i] ^= w.mask[i&3]
			}
			if h[0]&15 == 9 {
				if err := w.frame(10, p); err != nil {
					return 0, err
				}
			}
		default:
			return 0, errFrame
		}
	}
	if uint64(len(b)) > w.left {
		b = b[:w.left]
	}
	n, err := w.r.Read(b)
	for i := range b[:n] {
		b[i] ^= w.mask[w.at&3]
		w.at++
	}
	w.left -= uint64(n)
	return n, err
}

func (w *wsConn) frame(op byte, b []byte) error {
	w.wmu.Lock()
	defer w.wmu.Unlock()
	h := []byte{128 | op}
	switch n := len(b); {
	case n < 126:
		h = append(h, byte(n))
	case n < 65536:
		h = binary.BigEndian.AppendUint16(append(h, 126), uint16(n))
	default:
		h = binary.BigEndian.AppendUint64(append(h, 127), uint64(n))
	}
	_, err := w.Conn.Write(append(h, b...))
	return err
}

func (w *wsConn) Write(b []byte) (int, error) {
	if err := w.frame(2, b); err != nil {
		return 0, err
	}
	return len(b), nil
}
