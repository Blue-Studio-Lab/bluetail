package main

import (
	"encoding/json"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// Proxmox keeps live figures of the server and every machine in /etc/pve/.rrd (refreshed every ten
// seconds by its own daemon). Reading that file costs nothing; asking its API costs a second of CPU.

type guest struct {
	ID       int     `json:"id"`
	Type     string  `json:"type"` // lxc | qemu
	Name     string  `json:"name"`
	Label    string  `json:"label"`
	Note     string  `json:"note,omitempty"`
	Critical bool    `json:"critical,omitempty"`
	Up       bool    `json:"up"`
	Lock     string  `json:"lock,omitempty"`
	CPU      float64 `json:"cpu"`
	Cores    int     `json:"cores"`
	Mem      int64   `json:"mem"`
	MaxMem   int64   `json:"maxmem"`
	Disk     int64   `json:"disk"`
	MaxDisk  int64   `json:"maxdisk"`
	Uptime   int64   `json:"uptime"`
	OnBoot   bool    `json:"onboot"`
}

type storage struct {
	Name  string `json:"name"`
	Total int64  `json:"total"`
	Used  int64  `json:"used"`
}

type nodeStat struct {
	Name     string  `json:"name"`
	Uptime   int64   `json:"uptime"`
	Load     float64 `json:"load"`
	CPU      float64 `json:"cpu"`
	Cores    int     `json:"cores"`
	Mem      int64   `json:"mem"`
	MaxMem   int64   `json:"maxmem"`
	Disk     int64   `json:"disk"`
	MaxDisk  int64   `json:"maxdisk"`
	Temp     float64 `json:"temp,omitempty"`
	Storages []storage
}

func num(f []string, i int) int64 {
	if i >= len(f) {
		return 0
	}
	n, _ := strconv.ParseInt(f[i], 10, 64)
	return n
}

func flo(f []string, i int) float64 {
	if i >= len(f) {
		return 0
	}
	n, _ := strconv.ParseFloat(f[i], 64)
	return n
}

// parseRRD reads the figures of one node. Fields that Proxmox marks "U" (unknown) become zero.
func parseRRD(text, node string) (nodeStat, map[int]guest) {
	n, gs := nodeStat{Name: node}, map[int]guest{}
	for _, l := range strings.Split(strings.ReplaceAll(text, "\x00", ""), "\n") {
		key, rest, ok := strings.Cut(l, ":")
		if !ok {
			continue
		}
		f := strings.Split(rest, ":")
		kind, who, _ := strings.Cut(key, "/")
		switch {
		case strings.HasPrefix(kind, "pve-node") || strings.HasPrefix(kind, "pve2-node"):
			if who == node {
				n.Uptime, n.Load, n.Cores, n.CPU = num(f, 0), flo(f, 3), int(num(f, 4)), flo(f, 5)
				n.MaxMem, n.Mem, n.MaxDisk, n.Disk = num(f, 7), num(f, 8), num(f, 11), num(f, 12)
			}
		case strings.HasPrefix(kind, "pve-vm") || strings.HasPrefix(kind, "pve2-vm") || strings.HasPrefix(kind, "pve2.3-vm"):
			id, err := strconv.Atoi(who)
			if err != nil || len(f) < 11 {
				continue
			}
			gs[id] = guest{ID: id, Uptime: num(f, 0), Name: f[1], Up: f[2] == "running", Cores: int(num(f, 5)), CPU: flo(f, 6),
				MaxMem: num(f, 7), Mem: num(f, 8), MaxDisk: num(f, 9), Disk: num(f, 10)}
		case strings.HasPrefix(kind, "pve-storage") || strings.HasPrefix(kind, "pve2-storage"):
			if w, name, ok := strings.Cut(who, "/"); ok && w == node && num(f, 1) > 0 {
				n.Storages = append(n.Storages, storage{name, num(f, 1), num(f, 2)})
			}
		}
	}
	sort.Slice(n.Storages, func(i, j int) bool { return n.Storages[i].Name < n.Storages[j].Name })
	return n, gs
}

func parseVMList(text string) map[int]string {
	var v struct {
		IDs map[string]struct{ Node, Type string } `json:"ids"`
	}
	_ = json.Unmarshal([]byte(text), &v)
	m := map[int]string{}
	for k, g := range v.IDs {
		if id, err := strconv.Atoi(k); err == nil && (g.Type == "lxc" || g.Type == "qemu") {
			m[id] = g.Type
		}
	}
	return m
}

// parseConf reads the current settings of a machine, not those of its snapshots ([name] sections).
func parseConf(text string) map[string]string {
	m := map[string]string{}
	for _, l := range strings.Split(text, "\n") {
		if strings.HasPrefix(l, "[") {
			break
		}
		if k, v, ok := strings.Cut(l, ":"); ok && !strings.HasPrefix(l, "#") {
			m[strings.TrimSpace(k)] = strings.TrimSpace(v)
		}
	}
	return m
}

var unitName = regexp.MustCompile(`^[A-Za-z0-9@._-]{2,80}$`)

type guestAsk struct {
	ID   int    `json:"id"`
	Unit string `json:"unit"`
}

// guestCommand is the whole list of what the phone may run on a machine. Nothing here deletes, and
// backups never prune older ones (--remove 0).
func guestCommand(op string, g guest, a guestAsk, conf guestConf, stamp, who, backupTo string) ([]string, string, string) {
	tool := map[string]string{"lxc": "/usr/sbin/pct", "qemu": "/usr/sbin/qm"}[g.Type]
	id := strconv.Itoa(g.ID)
	if tool == "" {
		return nil, "", ""
	}
	note := ""
	if g.Critical {
		note = conf.Note
	}
	switch op {
	case "guest.start":
		if !g.Up {
			return []string{tool, "start", id}, "Start " + g.Label, ""
		}
	case "guest.shutdown":
		if g.Up {
			return []string{tool, "shutdown", id, "--timeout", "90"}, "Shut down " + g.Label, note
		}
	case "guest.reboot":
		if g.Up {
			return []string{tool, "reboot", id, "--timeout", "90"}, "Restart " + g.Label, note
		}
	case "guest.stop":
		if g.Up {
			return []string{tool, "stop", id}, "Force off " + g.Label, "It is like pulling the plug: what was not saved is lost."
		}
	case "guest.snapshot":
		name := "bluetail_" + stamp
		return []string{tool, "snapshot", id, name, "--description", "BLUETAIL: " + who}, "Save a snapshot of " + g.Label, ""
	case "guest.backup":
		if backupTo != "" {
			return []string{"/usr/bin/vzdump", id, "--storage", backupTo, "--mode", "snapshot", "--compress", "zstd", "--remove", "0", "--notes-template", "BLUETAIL: " + who}, "Back up " + g.Label + " now", "It runs in the background; follow it in Activity."
		}
	case "guest.service":
		if g.Up && g.Type == "lxc" && unitName.MatchString(a.Unit) {
			for _, u := range conf.Services {
				if u == a.Unit {
					return []string{tool, "exec", id, "--", "systemctl", "restart", a.Unit}, "Restart " + a.Unit + " in " + g.Label, note
				}
			}
		}
	}
	return nil, "", ""
}
