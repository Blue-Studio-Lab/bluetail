package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"time"
)

var b64 = base64.RawURLEncoding

func randB64(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b) // never fails since Go 1.24
	return b64.EncodeToString(b)
}

type device struct {
	ID       string    `json:"id"`
	Name     string    `json:"name"`
	Model    string    `json:"model,omitempty"`
	Pub      string    `json:"pub"` // P-256, uncompressed point; the private half never leaves the phone's Secure Enclave
	Role     string    `json:"role"`
	Node     string    `json:"node,omitempty"` // Tailscale machine it paired from
	Login    string    `json:"login,omitempty"`
	Created  time.Time `json:"created"`
	LastSeen time.Time `json:"lastSeen"`
	Revoked  bool      `json:"revoked,omitempty"`
	Can      []string  `json:"can,omitempty"`     // what a guest may use; see guest.go
	Until    time.Time `json:"until,omitzero"`    // a guest's last day
	Trusted  bool      `json:"trusted,omitempty"` // ours for good: no monthly renewal, and it stays signed in
}

type ticket struct {
	ID      string    `json:"id"`
	Secret  string    `json:"secret"`
	Role    string    `json:"role"`
	Expires time.Time `json:"expires"`
	Tries   int       `json:"tries"`
	Email   string    `json:"email,omitempty"` // only this Tailscale account may use it
	Can     []string  `json:"can,omitempty"`
	Until   time.Time `json:"until,omitzero"`
}

type store struct {
	mu  sync.Mutex
	dir string
}

// withLock serialises the service and the command line tool.
func (s *store) withLock(fn func() error) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	f, err := os.OpenFile(filepath.Join(s.dir, ".lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	defer f.Close()
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	return fn()
}

func readJSON(path string, v any) error {
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	return json.Unmarshal(b, v)
}

func writeJSON(path string, v any) error {
	b, err := json.MarshalIndent(v, "", " ")
	if err != nil {
		return err
	}
	tmp := path + ".new"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func (s *store) devices() ([]device, error) {
	var ds []device
	err := readJSON(filepath.Join(s.dir, "devices.json"), &ds)
	return ds, err
}

func (s *store) editDevices(fn func([]device) ([]device, error)) error {
	return s.withLock(func() error {
		ds, err := s.devices()
		if err != nil {
			return err
		}
		if ds, err = fn(ds); err != nil {
			return err
		}
		return writeJSON(filepath.Join(s.dir, "devices.json"), ds)
	})
}

func (s *store) find(id string) (device, bool) {
	ds, err := s.devices()
	if err != nil {
		logf("devices: %v", err)
		return device{}, false
	}
	for _, d := range ds {
		if d.ID == id {
			return d, true
		}
	}
	return device{}, false
}

func (s *store) newTicket(role string, life time.Duration) (ticket, error) {
	return s.addTicket(ticket{Role: role}, life)
}

func (s *store) addTicket(t ticket, life time.Duration) (ticket, error) {
	t.ID, t.Secret, t.Expires = randB64(9), randB64(32), time.Now().Add(life).UTC()
	err := s.withLock(func() error {
		var ts []ticket
		p := filepath.Join(s.dir, "tickets.json")
		if err := readJSON(p, &ts); err != nil {
			return err
		}
		keep := ts[:0]
		for _, o := range ts {
			if time.Now().Before(o.Expires) {
				keep = append(keep, o)
			}
		}
		return writeJSON(p, append(keep, t))
	})
	return t, err
}

// useTicket checks a pairing attempt. A ticket works once, and dies after five wrong tries.
func (s *store) useTicket(id string, check func(ticket) bool) (ticket, error) {
	var got ticket
	bad := errors.New("this pairing code is not valid any more")
	err := s.withLock(func() error {
		var ts []ticket
		p := filepath.Join(s.dir, "tickets.json")
		if err := readJSON(p, &ts); err != nil {
			return err
		}
		for i := range ts {
			if ts[i].ID != id {
				continue
			}
			if time.Now().After(ts[i].Expires) {
				return bad
			}
			if !check(ts[i]) {
				if ts[i].Tries++; ts[i].Tries >= 5 {
					ts = append(ts[:i], ts[i+1:]...)
				}
				_ = writeJSON(p, ts)
				return bad
			}
			got = ts[i]
			return writeJSON(p, append(ts[:i], ts[i+1:]...))
		}
		return bad
	})
	return got, err
}

// identity loads this host's TLS key, or makes it on the first run. Phones pin the certificate's
// SHA-256, learned while pairing, so no authority and no DNS name takes part.
func (s *store) identity(name string) (tls.Certificate, string, error) {
	crt, key := filepath.Join(s.dir, "identity.crt"), filepath.Join(s.dir, "identity.key")
	if _, err := os.Stat(key); errors.Is(err, os.ErrNotExist) {
		pk, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			return tls.Certificate{}, "", err
		}
		serial, _ := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 120))
		tpl := &x509.Certificate{SerialNumber: serial, Subject: pkix.Name{CommonName: "BLUETAIL " + name},
			NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().AddDate(10, 0, 0),
			KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
			DNSNames: []string{"bluetail"}, BasicConstraintsValid: true}
		der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &pk.PublicKey, pk)
		if err != nil {
			return tls.Certificate{}, "", err
		}
		kb, err := x509.MarshalPKCS8PrivateKey(pk)
		if err != nil {
			return tls.Certificate{}, "", err
		}
		if err := os.WriteFile(crt, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600); err != nil {
			return tls.Certificate{}, "", err
		}
		if err := os.WriteFile(key, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: kb}), 0o600); err != nil {
			return tls.Certificate{}, "", err
		}
	}
	c, err := tls.LoadX509KeyPair(crt, key)
	if err != nil {
		return c, "", err
	}
	fp := sha256.Sum256(c.Certificate[0])
	return c, b64.EncodeToString(fp[:]), nil
}

func parsePub(s string) (*ecdsa.PublicKey, error) {
	b, err := b64.DecodeString(s)
	if err != nil {
		return nil, err
	}
	k, err := ecdsa.ParseUncompressedPublicKey(elliptic.P256(), b)
	if err != nil {
		return nil, fmt.Errorf("not a P-256 key: %w", err)
	}
	return k, nil
}
