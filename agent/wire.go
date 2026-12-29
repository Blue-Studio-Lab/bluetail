package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"sync"
	"time"
)

// One frame = u32 big-endian length (type byte + payload) | type byte | payload.
const (
	tJSON   byte = 0x01
	tVideo  byte = 0x10 // host → phone: one encoded frame
	tCursor byte = 0x11 // host → phone: pointer position or shape
	tInput  byte = 0x12 // phone → host: pointer and keyboard events
	tAck    byte = 0x13 // phone → host: "frame N is on the glass"
	tSound  byte = 0x14 // host → phone: 20 ms of what the Mac plays
	tTerm   byte = 0x20 // both ways: terminal bytes
	tRelay  byte = 0x30 // both ways: bytes of an allow-listed LAN service
	tPing   byte = 0x40
	tPong   byte = 0x41
)

const (
	maxHello  = 8 << 10  // before the phone has proved who it is
	maxClient = 1 << 20  // from a trusted phone
	maxEngine = 24 << 20 // from our own screen engine
)

var errFrame = errors.New("frame length out of range")

type frameConn struct {
	rw    io.ReadWriteCloser
	r     *bufio.Reader
	max   uint32
	wmu   sync.Mutex
	wbuf  []byte
	limit time.Duration // write deadline; 0 = none
}

func newFrameConn(rw io.ReadWriteCloser, max uint32) *frameConn {
	return &frameConn{rw: rw, r: bufio.NewReaderSize(rw, 32<<10), max: max}
}

func (f *frameConn) read() (byte, []byte, error) {
	var h [5]byte
	if _, err := io.ReadFull(f.r, h[:]); err != nil {
		return 0, nil, err
	}
	n := binary.BigEndian.Uint32(h[:4])
	if n < 1 || n > f.max {
		return 0, nil, errFrame
	}
	p := make([]byte, n-1)
	if _, err := io.ReadFull(f.r, p); err != nil {
		return 0, nil, err
	}
	return h[4], p, nil
}

func (f *frameConn) write(t byte, parts ...[]byte) error {
	f.wmu.Lock()
	defer f.wmu.Unlock()
	n := 1
	for _, p := range parts {
		n += len(p)
	}
	b := f.wbuf[:0]
	b = binary.BigEndian.AppendUint32(b, uint32(n))
	b = append(b, t)
	for _, p := range parts {
		b = append(b, p...)
	}
	if cap(b) <= 512<<10 {
		f.wbuf = b
	}
	if c, ok := f.rw.(net.Conn); ok && f.limit > 0 {
		_ = c.SetWriteDeadline(time.Now().Add(f.limit))
	}
	_, err := f.rw.Write(b)
	return err
}

func (f *frameConn) writeJSON(v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return f.write(tJSON, b)
}

func (f *frameConn) close() { _ = f.rw.Close() }
