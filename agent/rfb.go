package main

import (
	"bufio"
	"crypto/aes"
	"crypto/md5"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"io"
	"math/big"
	"net"
	"strings"
	"time"
)

// Typing the password on the Mac's lock screen. macOS only takes input there from its own Screen
// Sharing service, so the agent signs in to that service on this same machine (loopback), with the
// password the person just typed on the phone, and types it. The password is never written anywhere.

const shifted = `~!@#$%^&*()_+{}|:"<>?`

func ardLogin(c net.Conn, r *bufio.Reader, user, pass string) error {
	ver := make([]byte, 12)
	if _, err := io.ReadFull(r, ver); err != nil || !strings.HasPrefix(string(ver), "RFB ") {
		return errors.New("Screen Sharing does not answer")
	}
	if _, err := c.Write([]byte("RFB 003.008\n")); err != nil {
		return err
	}
	n, err := r.ReadByte()
	if err != nil || n == 0 {
		return errors.New("Screen Sharing refused the connection")
	}
	types := make([]byte, n)
	if _, err := io.ReadFull(r, types); err != nil {
		return err
	}
	if !strings.Contains(string(types), string([]byte{30})) {
		return errors.New("Screen Sharing on this Mac has no password sign-in")
	}
	if _, err := c.Write([]byte{30}); err != nil {
		return err
	}
	var h [4]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return err
	}
	size := int(binary.BigEndian.Uint16(h[2:]))
	if size < 64 || size > 1024 {
		return errors.New("Screen Sharing sent an unexpected key size")
	}
	buf := make([]byte, size*2)
	if _, err := io.ReadFull(r, buf); err != nil {
		return err
	}
	g, p, peer := new(big.Int).SetBytes(h[:2]), new(big.Int).SetBytes(buf[:size]), new(big.Int).SetBytes(buf[size:])
	if p.Sign() == 0 {
		return errors.New("Screen Sharing sent an empty key")
	}
	priv, err := rand.Int(rand.Reader, p)
	if err != nil {
		return err
	}
	pub, shared := new(big.Int).Exp(g, priv, p), new(big.Int).Exp(peer, priv, p)
	key := md5.Sum(shared.FillBytes(make([]byte, size))) // fixed by Apple's protocol; it never leaves loopback
	block, err := aes.NewCipher(key[:])
	if err != nil {
		return err
	}
	if len(user) > 63 || len(pass) > 63 {
		return errors.New("that password is too long for Screen Sharing")
	}
	cred := make([]byte, 128)
	_, _ = rand.Read(cred)
	copy(cred, user)
	cred[len(user)] = 0
	copy(cred[64:], pass)
	cred[64+len(pass)] = 0
	for i := 0; i < 128; i += 16 {
		block.Encrypt(cred[i:], cred[i:])
	}
	if _, err := c.Write(append(cred, pub.FillBytes(make([]byte, size))...)); err != nil {
		return err
	}
	var res [4]byte
	if _, err := io.ReadFull(r, res[:]); err != nil || binary.BigEndian.Uint32(res[:]) != 0 {
		return errNotPassword
	}
	if _, err := c.Write([]byte{1}); err != nil { // shared: nobody else is thrown out
		return err
	}
	var si [24]byte
	if _, err := io.ReadFull(r, si[:]); err != nil {
		return err
	}
	_, err = io.CopyN(io.Discard, r, int64(min(binary.BigEndian.Uint32(si[20:]), 4096)))
	return err
}

// Screen Sharing answers the same to a wrong password and to a user it does not let in.
var errNotPassword = errors.New("that is not the password of the Mac")

var errOpen = errors.New("the Mac is already unlocked; nothing was typed")

func typeOnLockScreen(addr, user, pass string, settle time.Duration, ready func() error) error {
	c, err := net.DialTimeout("tcp", addr, 5*time.Second)
	if err != nil {
		return errors.New("Screen Sharing is off on this Mac")
	}
	defer c.Close()
	return typeOver(c, user, pass, settle, ready)
}

func typeOver(c net.Conn, user, pass string, settle time.Duration, ready func() error) error {
	_ = c.SetDeadline(time.Now().Add(25 * time.Second))
	if err := ardLogin(c, bufio.NewReader(c), user, pass); err != nil {
		return err
	}
	var werr error
	key := func(sym uint32, down bool) {
		b := make([]byte, 8)
		b[0] = 4
		if down {
			b[1] = 1
		}
		binary.BigEndian.PutUint32(b[4:], sym)
		if _, err := c.Write(b); err != nil {
			werr = err
		}
		time.Sleep(14 * time.Millisecond)
	}
	const shift, enter = 0xffe1, 0xff0d
	key(shift, true) // wakes the lock screen without typing anything
	key(shift, false)
	time.Sleep(settle)
	// The password must never land in an open app: look again right before the first letter.
	if err := ready(); err != nil {
		return err
	}
	for _, r := range pass {
		sym := uint32(r)
		if r > 0xff {
			sym |= 0x01000000
		}
		up := (r >= 'A' && r <= 'Z') || strings.ContainsRune(shifted, r)
		if up {
			key(shift, true)
		}
		key(sym, true)
		key(sym, false)
		if up {
			key(shift, false)
		}
	}
	key(enter, true)
	key(enter, false)
	time.Sleep(settle / 3)
	return werr
}
