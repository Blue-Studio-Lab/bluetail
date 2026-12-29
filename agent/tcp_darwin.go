package main

import (
	"net"
	"syscall"
	"time"
)

// Keep little unsent data in the kernel: old pictures waiting there are only delay.
func tuneTCP(c *net.TCPConn) {
	_ = c.SetKeepAliveConfig(net.KeepAliveConfig{Enable: true, Idle: 15 * time.Second, Interval: 5 * time.Second, Count: 4})
	if rc, err := c.SyscallConn(); err == nil {
		_ = rc.Control(func(fd uintptr) { _ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_TCP, 0x201, 64<<10) }) // TCP_NOTSENT_LOWAT
	}
}
