package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/mail"
	"os"
	"strconv"
	"strings"
	"time"
)

/*
Who may do what. full = everything. view = read figures, change nothing. guest = only what the
invitation lists, until its last day, and only from the Tailscale account it was made for:

  look       see the Mac's screen, without touching it
  services   the Mac's named services and their logs
  guest:100  one machine of the server: its state, start it, restart it, its services
  terminal   with guest:N, a terminal inside that machine

Nobody but the owner's own devices controls the Mac's screen or opens a terminal on it: both run as the
owner's user, so a guest could give themselves full access and stay after their last day.

It is decided here for every request; what the app hides is only courtesy.
*/

var errScope = errors.New("your access does not include this")

// A device of ours is paired again every month, unless somebody with full control trusts it for good.
const renewEvery = 30 * 24 * time.Hour

func (d device) renewBy() time.Time {
	if d.Role == "guest" || d.Trusted {
		return time.Time{}
	}
	return d.Created.Add(renewEvery)
}

func (d device) lapsed(now time.Time) bool { t := d.renewBy(); return !t.IsZero() && now.After(t) }

func (d device) out(now time.Time) bool {
	return d.Revoked || (!d.Until.IsZero() && now.After(d.Until))
}

func (a *auth) scopes(s *session) []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]string{}, s.dev.Can...)
}

func (c *client) full() bool { return c.srv.auth.role(c.s) == "full" }

// can takes one need, or several joined by | when any of them is enough.
func (c *client) can(what string) bool {
	if a, b, ok := strings.Cut(what, "|"); ok {
		return c.can(a) || c.can(b)
	}
	switch c.srv.auth.role(c.s) {
	case "full":
		return true
	case "view":
		return what == "read"
	case "guest":
		for _, s := range c.srv.auth.scopes(c.s) {
			if s == what {
				return true
			}
		}
	}
	return false
}

func guestScope(p json.RawMessage) string {
	var a guestAsk
	_ = json.Unmarshal(p, &a)
	return "guest:" + strconv.Itoa(a.ID)
}

// scopeOf names what a direct request needs. "" = anybody who is in; an unknown name needs full.
func scopeOf(m string, p json.RawMessage) string {
	switch m {
	case "info", "status", "status.sub", "status.unsub", "terms", "term.close", "signout", "op.request", "op.confirm":
		return ""
	case "devices", "activity", "tasks", "mac.find", "proc.top":
		return "read"
	case "svc.list":
		return "services|read"
	case "svc.log":
		return "services"
	case "guest.detail":
		return guestScope(p) + "|read"
	}
	return "full"
}

func (c *client) mayAsk(m string, p json.RawMessage) bool {
	switch m {
	case "term.open":
		var a struct{ Target string }
		_ = json.Unmarshal(p, &a)
		if strings.HasPrefix(a.Target, "guest:") {
			id, err := strconv.Atoi(strings.TrimPrefix(a.Target, "guest:"))
			return err == nil && c.can("terminal") && c.can("guest:"+strconv.Itoa(id))
		}
		// A shell on the Mac or on the server itself can change this very list.
		return c.full()
	case "svc.restart":
		return c.can("services")
	case "guest.start", "guest.reboot", "guest.service":
		return c.can(guestScope(p))
	}
	return c.full()
}

func (c *client) status(ctx context.Context) (any, error) {
	v, err := c.srv.host.status(ctx)
	if err != nil || c.srv.host.kind() == "mac" || c.can("read") {
		return v, err
	}
	// The server's own figures are not for guests: only their machines.
	m, _ := v.(map[string]any)
	gs, _ := m["guests"].([]guest)
	mine := []guest{}
	for _, g := range gs {
		if c.can("guest:" + strconv.Itoa(g.ID)) {
			mine = append(mine, g)
		}
	}
	return map[string]any{"node": map[string]any{}, "storages": []storage{}, "guests": mine}, nil
}

type inviteAsk struct {
	Role  string   `json:"role"`
	Email string   `json:"email"`
	Can   []string `json:"can"`
	Days  int      `json:"days"`
}

func (s *server) readInvite(p json.RawMessage) (inviteAsk, string, error) {
	var q inviteAsk
	if json.Unmarshal(p, &q) != nil {
		return q, "", errors.New("bad request")
	}
	if q.Role != "guest" {
		if q.Role != "view" {
			q.Role = "full"
			return q, "Let another device control all of " + s.cfg.Name, nil
		}
		return q, "Let another device look at " + s.cfg.Name, nil
	}
	a, err := mail.ParseAddress(q.Email)
	if err != nil || a.Name != "" || len(q.Email) > 120 {
		return q, "", errors.New("write the person's email")
	}
	q.Email = strings.ToLower(a.Address)
	names := map[string]string{"look": "see the screen", "services": "services"}
	if s.host.kind() != "mac" {
		names = map[string]string{"terminal": "a terminal inside those machines"}
	}
	var what []string
	for _, c := range q.Can {
		n, ok := names[c]
		if id, isGuest := strings.CutPrefix(c, "guest:"); isGuest {
			n, ok = s.cfg.Guests[id].Label, s.cfg.Guests[id].Label != ""
		}
		if !ok {
			return q, "", errors.New("unknown access: " + cleanName(c))
		}
		what = append(what, n)
	}
	if len(what) == 0 || (len(what) == 1 && q.Can[0] == "terminal") {
		return q, "", errors.New("choose at least one thing")
	}
	q.Days = min(max(q.Days, 1), 365)
	return q, "Invite " + q.Email + " for " + strconv.Itoa(q.Days) + " days to: " + strings.Join(what, ", "), nil
}

func (s *server) inviteText(p json.RawMessage) (string, error) {
	_, t, err := s.readInvite(p)
	return t, err
}

func (s *server) makeInvite(p json.RawMessage) (any, error) {
	q, _, err := s.readInvite(p)
	if err != nil {
		return nil, err
	}
	t, life := ticket{Role: q.Role}, 10*time.Minute
	if q.Role == "guest" {
		// The link travels by message, so it lives longer; it opens nothing for any other account.
		t.Email, t.Can, t.Until, life = q.Email, q.Can, time.Now().AddDate(0, 0, q.Days).UTC(), 24*time.Hour
	}
	if t, err = s.st.addTicket(t, life); err != nil {
		return nil, err
	}
	return s.invite(t), nil
}

// askpass lets ssh ask this same program for the password a person just typed on the phone. It waits
// in a file in memory (/run) that is erased as it is read.
func askpass() bool {
	p := os.Getenv("BLUETAIL_ASK")
	if p == "" {
		return false
	}
	b, err := os.ReadFile(p)
	_ = os.Remove(p)
	if err != nil {
		os.Exit(1)
	}
	_, _ = os.Stdout.Write(append(b, '\n'))
	return true
}
