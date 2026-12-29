package main

import (
	"context"
	"errors"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const macKey = "/var/lib/bluetail/mac_key"

// macSSH prepares a connection to the Mac that only trusts the Mac's own host key.
func (h *pveHost) macSSH(ctx context.Context, ip string, opts ...string) *exec.Cmd {
	a := []string{"-F", "none", "-T", "-o", "UserKnownHostsFile=/var/lib/bluetail/known_hosts", "-o", "GlobalKnownHostsFile=none", "-o", "StrictHostKeyChecking=yes",
		"-o", "HostKeyAlias=bluetail-mac", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3"}
	c := exec.CommandContext(ctx, "/usr/bin/ssh", append(a, opts...)...)
	c.Env = []string{"PATH=/usr/bin:/bin", "HOME=/root"}
	c.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	c.WaitDelay = 2 * time.Second
	return c
}

// macDoor uses the recovery key, which can ask the Mac for two things only: "state" and "screen".
func (h *pveHost) macDoor(ctx context.Context, ip, what string) *exec.Cmd {
	return h.macSSH(ctx, ip, "-i", macKey, "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "PreferredAuthentications=publickey", h.cfg.Mac.User+"@"+ip, what)
}

// macState starts watching the Mac's state. The error says why the Mac did not answer.
func (h *pveHost) macState(ctx context.Context, ip string) (*lastWord, string, error) {
	var said strings.Builder
	w := &lastWord{}
	c := h.macDoor(ctx, ip, "state")
	c.Stdout, c.Stderr = w, &said
	if err := c.Start(); err != nil {
		return nil, "", err
	}
	done := make(chan struct{})
	go func() { _ = c.Wait(); close(done) }()
	for {
		select {
		case <-done:
			return nil, said.String(), errors.New("no answer")
		case <-time.After(100 * time.Millisecond):
			if w.get() != "" {
				return w, "", nil
			}
		}
	}
}

var errImpostor = errors.New("the machine that answered is not our Mac; nothing was sent to it")

// recoverMac brings the Mac back after a restart or a power cut, when nothing of ours runs there
// yet. Two stages, with the same password:
//  1. the disk is still locked (FileVault): the Mac refuses keys and takes only the password over SSH;
//     that unlocks the disk, and macOS closes the connection and goes on starting;
//  2. the Mac waits at its sign-in window: the recovery key works, and through it the password is typed
//     in that window. Signing in starts Tailscale and BLUETAIL.
func (h *pveHost) recoverMac(ctx context.Context, pass string) (string, error) {
	if h.cfg.Mac == nil {
		return "", errors.New("this server does not know the Mac")
	}
	h.recovering.Lock()
	defer h.recovering.Unlock()
	if time.Now().Before(h.recoverAfter) {
		return "", errors.New("too many wrong passwords; wait 10 minutes")
	}
	ip := h.findMac(ctx)
	if ip == "" {
		return "", errors.New("the Mac does not answer on the local network; it may be off or still starting")
	}
	ctx, stop := context.WithTimeout(ctx, 60*time.Second)
	defer stop()
	state, why, err := h.macState(ctx, ip)
	switch {
	case err == nil:
		return h.signIn(ctx, ip, pass, state)
	case strings.Contains(why, "Host key verification failed"):
		return "", errImpostor
	case strings.Contains(why, "Permission denied"):
		return h.openDisk(ctx, ip, pass)
	}
	return "", errors.New("the Mac did not accept the connection: " + lastLine(strings.TrimSpace(why)))
}

func (h *pveHost) wrongPassword() error {
	if h.wrong++; h.wrong >= 4 {
		h.wrong, h.recoverAfter = 0, time.Now().Add(10*time.Minute)
	}
	return errors.New("that is not the password of the Mac")
}

func (h *pveHost) openDisk(ctx context.Context, ip, pass string) (string, error) {
	sweepRun()
	dir, err := os.MkdirTemp("/run", "bluetail-")
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(dir)
	ask := filepath.Join(dir, "a")
	if err := os.WriteFile(ask, []byte(pass), 0o600); err != nil {
		return "", err
	}
	self, _ := os.Executable()
	c := h.macSSH(ctx, ip, "-o", "NumberOfPasswordPrompts=1", "-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive", h.cfg.Mac.User+"@"+ip, "true")
	c.Env = append(c.Env, "SSH_ASKPASS="+self, "SSH_ASKPASS_REQUIRE=force", "BLUETAIL_ASK="+ask)
	out, _ := c.CombinedOutput()
	m := string(out)
	_, left := os.Stat(ask)
	switch used := left != nil; {
	case strings.Contains(m, "Host key verification failed"):
		return "", errImpostor
	case !used && strings.Contains(m, "Permission denied"):
		return "", errors.New("the Mac has started but refused the recovery key; the password was not sent")
	case !used:
		return "", errors.New("the Mac did not accept the connection: " + lastLine(strings.TrimSpace(m)))
	case strings.Contains(m, "Permission denied"):
		return "", h.wrongPassword()
	}
	if ctx.Err() != nil || strings.Contains(m, "timed out") {
		return "", errors.New("the Mac stopped answering after the password was sent; wait two minutes and press Recover again")
	}
	h.wrong = 0
	return "The disk is unlocked and the Mac is starting. Wait two minutes and press Recover again to sign in.", nil
}

func (h *pveHost) signIn(ctx context.Context, ip, pass string, state *lastWord) (string, error) {
	if state.get() == "open" {
		return "", errors.New("the Mac is on and unlocked, so nothing was typed; if it does not answer here, Tailscale or BLUETAIL is not running on it")
	}
	u, err := h.macScreen(ctx, ip)
	if err != nil {
		return "", err
	}
	defer u.Close()
	err = typeOver(u, h.cfg.Mac.User, pass, 2500*time.Millisecond, func() error {
		if s := state.get(); s != "login" && s != "locked" {
			return errOpen
		}
		return nil
	})
	if err != nil {
		if strings.Contains(err.Error(), "not the password") {
			_ = h.wrongPassword()
			return "", errors.New("the Mac refused: wrong password, or Remote Management does not let this user in")
		}
		return "", err
	}
	h.wrong = 0
	return "The password was typed at the Mac's sign-in window. The Mac should appear here in about a minute.", nil
}

// macScreen is the Mac's Screen Sharing, through the recovery key.
func (h *pveHost) macScreen(ctx context.Context, ip string) (net.Conn, error) {
	c := h.macDoor(ctx, ip, "screen")
	in, err := c.StdinPipe()
	if err != nil {
		return nil, err
	}
	near, far := net.Pipe()
	c.Stdout = far
	if err := c.Start(); err != nil {
		return nil, err
	}
	go func() { _, _ = io.Copy(in, far); in.Close() }()
	go func() { _ = c.Wait(); far.Close() }()
	return near, nil
}

// checkMac tells, without any password, whether a recovery would find what it needs.
func (h *pveHost) checkMac() string {
	ctx, stop := context.WithTimeout(context.Background(), 20*time.Second)
	defer stop()
	ip := h.findMac(ctx)
	if ip == "" {
		return "the Mac does not answer on the local network"
	}
	st, why, err := h.macState(ctx, ip)
	if err != nil {
		return "the recovery key does not work: " + lastLine(strings.TrimSpace(why))
	}
	u, err := h.macScreen(ctx, ip)
	if err != nil {
		return err.Error()
	}
	defer u.Close()
	_ = u.SetDeadline(time.Now().Add(8 * time.Second))
	b := make([]byte, 12)
	if _, err := io.ReadFull(u, b); err != nil || string(b[:4]) != "RFB " {
		return "the Mac's Screen Sharing does not answer"
	}
	return "recovery ready; the Mac is " + st.get()
}
