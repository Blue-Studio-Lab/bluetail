package main

import (
	"bytes"
	"os"
	"syscall"
	"unsafe"
)

const tiocswinsz = 0x80087467

func ioctl(fd uintptr, req uintptr, p unsafe.Pointer) error {
	if _, _, e := syscall.Syscall(syscall.SYS_IOCTL, fd, req, uintptr(p)); e != 0 {
		return e
	}
	return nil
}

func openPTY() (m, s *os.File, err error) {
	m, err = os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_NOCTTY|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, nil, err
	}
	var name [128]byte
	if err = ioctl(m.Fd(), 0x20007454, nil); err == nil { // TIOCPTYGRANT
		if err = ioctl(m.Fd(), 0x20007452, nil); err == nil { // TIOCPTYUNLK
			err = ioctl(m.Fd(), 0x40807453, unsafe.Pointer(&name[0])) // TIOCPTYGNAME
		}
	}
	if err == nil {
		s, err = os.OpenFile(string(name[:bytes.IndexByte(name[:], 0)]), os.O_RDWR|syscall.O_NOCTTY, 0)
	}
	if err != nil {
		m.Close()
		return nil, nil, err
	}
	return m, s, nil
}
