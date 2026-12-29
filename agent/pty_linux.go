package main

import (
	"fmt"
	"os"
	"syscall"
	"unsafe"
)

const tiocswinsz = 0x5414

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
	var n uint32
	var zero int32
	if err = ioctl(m.Fd(), 0x80045430, unsafe.Pointer(&n)); err == nil { // TIOCGPTN
		err = ioctl(m.Fd(), 0x40045431, unsafe.Pointer(&zero)) // TIOCSPTLCK
	}
	if err == nil {
		s, err = os.OpenFile(fmt.Sprintf("/dev/pts/%d", n), os.O_RDWR|syscall.O_NOCTTY, 0)
	}
	if err != nil {
		m.Close()
		return nil, nil, err
	}
	return m, s, nil
}
