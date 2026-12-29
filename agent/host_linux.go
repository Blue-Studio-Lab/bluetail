package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

func stateDir() string { return "/var/lib/bluetail" }

func defaultConfig() config { return config{Name: "Home server", Port: 7480} }

type pveHost struct {
	cfg          *config
	node         string
	recovering   sync.Mutex
	wrong        int
	recoverAfter time.Time
	conMu        sync.Mutex // the screen that is open now, if any
	conStop      func()
	conDone      chan struct{}
}

func newHost(cfg *config, _ bool) hostOps {
	n, _ := os.Hostname()
	return &pveHost{cfg: cfg, node: n}
}

func (h *pveHost) backupStorage() string {
	if h.cfg.BackupStorage != "" {
		return h.cfg.BackupStorage
	}
	return "local"
}

func (h *pveHost) kind() string { return "server" }

func readText(p string) string { b, _ := os.ReadFile(p); return string(b) }

func (h *pveHost) guests() (nodeStat, []guest) {
	n, gs := parseRRD(readText("/etc/pve/.rrd"), h.node)
	out := []guest{}
	for id, t := range parseVMList(readText("/etc/pve/.vmlist")) {
		dir := map[string]string{"lxc": "lxc", "qemu": "qemu-server"}[t]
		c := parseConf(readText(fmt.Sprintf("/etc/pve/%s/%d.conf", dir, id)))
		g := gs[id]
		g.ID, g.Type, g.OnBoot, g.Lock = id, t, c["onboot"] == "1", c["lock"]
		if g.Name == "" {
			g.Name = c["hostname"] + c["name"]
		}
		k := h.cfg.Guests[strconv.Itoa(id)]
		if g.Label, g.Note, g.Critical = k.Label, k.Note, k.Critical; g.Label == "" {
			g.Label = g.Name
		}
		out = append(out, g)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	for _, p := range globs("/sys/class/hwmon/hwmon*/temp1_input") {
		if v, err := strconv.ParseFloat(strings.TrimSpace(readText(p)), 64); err == nil && v/1000 > n.Temp && v < 125000 {
			n.Temp = v / 1000
		}
	}
	return n, out
}

func globs(p string) []string { m, _ := filepath.Glob(p); return m }

func (h *pveHost) status(context.Context) (any, error) {
	n, gs := h.guests()
	if n.Cores == 0 {
		return nil, errors.New("Proxmox is not reporting yet")
	}
	return map[string]any{"node": n, "storages": n.Storages, "guests": gs}, nil
}

func (h *pveHost) guest(id int) (guest, guestConf, error) {
	_, gs := h.guests()
	for _, g := range gs {
		if g.ID == id {
			return g, h.cfg.Guests[strconv.Itoa(id)], nil
		}
	}
	return guest{}, guestConf{}, errors.New("that machine is not on this server")
}

func (h *pveHost) call(c *client, m string, p json.RawMessage) (any, error) {
	switch m {
	case "guest.detail":
		var a guestAsk
		_ = json.Unmarshal(p, &a)
		return h.detail(c.ctx, a.ID)
	case "tasks":
		return h.tasks(c.ctx)
	case "mac.recover":
		var a struct{ Password string }
		if json.Unmarshal(p, &a) != nil || a.Password == "" {
			return nil, errors.New("type the Mac's password")
		}
		said, err := h.recoverMac(c.ctx, a.Password)
		d := map[string]any{"what": "Recover the Mac"}
		if err != nil {
			d["error"] = err.Error()
		}
		c.srv.log.add("recover", c.s.dev.Name, d)
		return map[string]any{"text": said}, err
	case "mac.find":
		ip := h.findMac(c.ctx)
		return map[string]any{"ip": ip, "ssh": ip != "" && answers(ip, 22), "screen": ip != "" && answers(ip, 5900)}, nil
	}
	return nil, errors.New("unknown request")
}

func (h *pveHost) detail(ctx context.Context, id int) (any, error) {
	g, conf, err := h.guest(id)
	if err != nil {
		return nil, err
	}
	ctx, stop := context.WithTimeout(ctx, 12*time.Second)
	defer stop()
	svcs := []map[string]any{}
	if g.Up && g.Type == "lxc" && len(conf.Services) > 0 {
		out, _ := run(ctx, "/usr/sbin/pct", append([]string{"exec", strconv.Itoa(id), "--", "systemctl", "is-active"}, conf.Services...)...)
		st := strings.Fields(out) // one word per unit, in order; the exit code is not zero when any is down
		for i, u := range conf.Services {
			s := "unknown"
			if len(st) == len(conf.Services) {
				s = st[i]
			}
			svcs = append(svcs, map[string]any{"unit": u, "state": s, "up": s == "active"})
		}
	}
	backup := int64(0)
	for _, f := range globs(filepath.Join(h.cfg.BackupDir, fmt.Sprintf("vzdump-*-%d-*.*.zst", id))) {
		if st, err := os.Stat(f); err == nil && st.ModTime().Unix() > backup {
			backup = st.ModTime().Unix()
		}
	}
	return map[string]any{"guest": g, "services": svcs, "backup": backup}, nil
}

func (h *pveHost) tasks(ctx context.Context) (any, error) {
	ctx, stop := context.WithTimeout(ctx, 12*time.Second)
	defer stop()
	out, err := run(ctx, "/usr/bin/pvesh", "get", "/nodes/"+h.node+"/tasks", "--limit", "60", "--source", "all", "--output-format", "json")
	if err != nil {
		return nil, err
	}
	var ts []struct {
		Type, ID, User, Status string
		StartTime, EndTime     int64
	}
	if err := json.Unmarshal([]byte(out), &ts); err != nil {
		return nil, err
	}
	list := []map[string]any{}
	for _, t := range ts {
		if t.Type == "push_file" { // one line per copied file would bury the rest
			continue
		}
		label := h.cfg.Guests[t.ID].Label
		if label == "" {
			label = t.ID
		}
		list = append(list, map[string]any{"type": t.Type, "on": label, "start": t.StartTime, "end": t.EndTime, "ok": t.Status == "OK", "status": t.Status, "running": t.EndTime == 0})
	}
	return list, nil
}

func (h *pveHost) ask(m string, p json.RawMessage) (string, string, error) {
	if m == "node.reboot" {
		return "Restart the whole server", "Every machine on it goes offline until it is back.", nil
	}
	var a guestAsk
	_ = json.Unmarshal(p, &a)
	g, conf, err := h.guest(a.ID)
	if err != nil {
		return "", "", err
	}
	argv, text, note := guestCommand(m, g, a, conf, "", "", h.backupStorage())
	if argv == nil {
		return "", "", errors.New("that is not possible right now for " + g.Label)
	}
	return text, note, nil
}

func (h *pveHost) do(c *client, m string, p json.RawMessage) (any, error) {
	if m == "node.reboot" {
		time.AfterFunc(time.Second, func() { _ = exec.Command("/usr/bin/systemctl", "reboot").Run() })
		return nil, nil
	}
	var a guestAsk
	_ = json.Unmarshal(p, &a)
	g, conf, err := h.guest(a.ID)
	if err != nil {
		return nil, err
	}
	argv, text, _ := guestCommand(m, g, a, conf, time.Now().Format("20060102_150405"), c.s.dev.Name, h.backupStorage())
	if argv == nil {
		return nil, errors.New("that is not possible right now for " + g.Label)
	}
	if m == "guest.backup" {
		// Own unit: a backup of several minutes must not depend on this service staying up.
		argv = append([]string{"/usr/bin/systemd-run", "--collect", "--quiet", "--unit", "bluetail-backup-" + strconv.Itoa(g.ID)}, argv...)
	}
	ctx, stop := context.WithTimeout(context.Background(), 3*time.Minute)
	defer stop()
	if _, err := run(ctx, argv[0], argv[1:]...); err != nil {
		return nil, fmt.Errorf("%s: %w", text, err)
	}
	return nil, nil
}

func (h *pveHost) shell(target string) (string, []string, []string, string, error) {
	env := []string{"HOME=/root", "USER=root", "LOGNAME=root", "SHELL=/bin/bash", "TERM=xterm-256color", "COLORTERM=truecolor", "LANG=C.UTF-8",
		"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"}
	// A scope of its own keeps the shell out of this service's memory and restart.
	scope := []string{"/usr/bin/systemd-run", "--scope", "--quiet", "--collect"}
	if target == "host" {
		return h.cfg.Name, append(scope, "/bin/bash", "-l"), env, "/root", nil
	}
	if s, ok := strings.CutPrefix(target, "guest:"); ok {
		id, _ := strconv.Atoi(s)
		g, _, err := h.guest(id)
		if err != nil {
			return "", nil, nil, "", err
		}
		if g.Type != "lxc" || !g.Up {
			return "", nil, nil, "", errors.New(g.Label + " has no terminal right now")
		}
		return g.Label, append(scope, "/usr/sbin/pct", "enter", strconv.Itoa(id)), env, "/root", nil
	}
	if target == "mac" && h.cfg.Mac != nil {
		ctx, stop := context.WithTimeout(context.Background(), 6*time.Second)
		defer stop()
		ip := h.findMac(ctx)
		if ip == "" {
			return "", nil, nil, "", errors.New("the Mac does not answer on the local network")
		}
		return "Mac, through the server", append(scope, "/usr/bin/ssh", "-o", "UserKnownHostsFile=/var/lib/bluetail/known_hosts", "-o", "StrictHostKeyChecking=yes", "-o", "HostKeyAlias=bluetail-mac",
			"-o", "PreferredAuthentications=password,keyboard-interactive", "-o", "PubkeyAuthentication=no", h.cfg.Mac.User+"@"+ip), env, "/root", nil
	}
	return "", nil, nil, "", errors.New("unknown terminal")
}

// contained says no to a guest's terminal in a privileged container: root there can reach the server.
func (h *pveHost) contained(target string) error {
	b, err := os.ReadFile("/etc/pve/lxc/" + filepath.Base(strings.TrimPrefix(target, "guest:")) + ".conf")
	if err != nil || parseConf(string(b))["unprivileged"] != "1" {
		return errors.New("guests can open a terminal only in an unprivileged container")
	}
	return nil
}

func answers(ip string, port int) bool {
	c, err := net.DialTimeout("tcp", net.JoinHostPort(ip, strconv.Itoa(port)), 700*time.Millisecond)
	if err != nil {
		return false
	}
	c.Close()
	return true
}

// findMac looks for the Mac where it usually is and, if it woke up with another address, by the
// hardware address of its network card.
func (h *pveHost) findMac(ctx context.Context) string {
	if h.cfg.Mac == nil {
		return ""
	}
	for _, ip := range h.cfg.Mac.IPs {
		if answers(ip, 22) || answers(ip, 5900) {
			return ip
		}
	}
	ifs, err := net.InterfaceByName("vmbr0")
	if err != nil {
		return ""
	}
	as, _ := ifs.Addrs()
	for _, a := range as {
		n, ok := a.(*net.IPNet)
		if !ok || n.IP.To4() == nil {
			continue
		}
		if ones, _ := n.Mask.Size(); ones != 24 {
			continue
		}
		ip := n.IP.To4().Mask(n.Mask)
		for i := 1; i < 255; i++ { // one empty packet each, only so the network resolves the addresses
			if c, err := net.Dial("udp4", fmt.Sprintf("%d.%d.%d.%d:9", ip[0], ip[1], ip[2], i)); err == nil {
				_, _ = c.Write([]byte{0})
				c.Close()
			}
		}
	}
	select {
	case <-ctx.Done():
		return ""
	case <-time.After(1200 * time.Millisecond):
	}
	for _, l := range strings.Split(readText("/proc/net/arp"), "\n") {
		f := strings.Fields(l)
		if len(f) < 4 {
			continue
		}
		for _, m := range h.cfg.Mac.MACs {
			if strings.EqualFold(f[3], m) && (answers(f[0], 22) || answers(f[0], 5900)) {
				return f[0]
			}
		}
	}
	return ""
}

func (h *pveHost) relay(string) (string, error) { return "", errors.New("unknown service") }
