package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

// User name and password for OpenVPN profiles with `auth-user-pass`.
//
// Saved credentials live inside the profile text as a standard
// <auth-user-pass> block, so they share its encryption, backup and deletion.
// Credentials the user did not want saved stay in memory (App.sessionCreds).
// Neither ever reaches the file OpenVPN reads: they are handed over on the
// local management connection. Android (OvpnCredentials.kt) and iOS
// (OvpnCredentials.swift) read and write the same block.

const ovpnAuthTag = "auth-user-pass"

type ovpnAuth struct {
	needed     bool
	user, pass string
	file       string // argument of the directive
}

// missing reports that the user has to be asked before connecting.
func (a ovpnAuth) missing() bool { return a.needed && a.user == "" && !a.fromFile() }

// fromFile: the profile names a credentials file that exists. OpenVPN reads
// it by itself, as it always did.
func (a ovpnAuth) fromFile() bool {
	if a.user != "" || !filepath.IsAbs(a.file) {
		return false
	}
	_, err := os.Stat(a.file)
	return err == nil
}

// splitOvpnAuth returns the profile with a bare directive in place of whatever
// it says about the login, and what it said.
func splitOvpnAuth(content string) (string, ovpnAuth) {
	var auth ovpnAuth
	var out, inline []string
	block := ""
	found := func() {
		if !auth.needed {
			out = append(out, ovpnAuthTag)
		}
		auth.needed = true
	}
	for _, raw := range strings.Split(content, "\n") {
		line := strings.TrimSpace(raw)
		if block != "" {
			closed := line == "</"+block+">"
			if block != ovpnAuthTag {
				out = append(out, raw)
			} else if !closed {
				inline = append(inline, strings.TrimSuffix(raw, "\r"))
			}
			if closed {
				block = ""
			}
			continue
		}
		if strings.HasPrefix(line, "<") && strings.HasSuffix(line, ">") && !strings.HasPrefix(line, "</") {
			block = line[1 : len(line)-1]
			if block == ovpnAuthTag {
				found()
				continue
			}
		} else if f := strings.Fields(line); len(f) > 0 && f[0] == ovpnAuthTag {
			found()
			if arg := strings.Trim(strings.TrimSpace(line[len(ovpnAuthTag):]), `"'`); arg != "[inline]" {
				auth.file = arg
			}
			continue
		}
		out = append(out, raw)
	}
	if len(inline) >= 2 && inline[0] != "" {
		auth.user, auth.pass = inline[0], inline[1]
	}
	return strings.Join(out, "\n"), auth
}

// withOvpnAuth puts credentials into a profile that asks for them.
func withOvpnAuth(content, user, pass string) string {
	bare, auth := splitOvpnAuth(content)
	if !auth.needed || user == "" {
		return bare
	}
	lines := strings.Split(bare, "\n")
	for i, l := range lines {
		if l == ovpnAuthTag {
			lines[i] = "<" + ovpnAuthTag + ">\n" + user + "\n" + pass + "\n</" + ovpnAuthTag + ">"
			break
		}
	}
	return strings.Join(lines, "\n")
}

// keepOvpnAuth carries saved credentials over to a new version of a profile
// that still asks for them and brings none.
func keepOvpnAuth(old, updated string) string {
	_, before := splitOvpnAuth(old)
	if _, now := splitOvpnAuth(updated); before.user == "" || !now.needed || now.user != "" {
		return updated
	}
	return withOvpnAuth(updated, before.user, before.pass)
}

// sameOvpnProfile compares profiles regardless of saved credentials.
func sameOvpnProfile(a, b string) bool {
	if a == b {
		return true
	}
	bareA, authA := splitOvpnAuth(a)
	bareB, authB := splitOvpnAuth(b)
	return authA.needed && authB.needed && bareA == bareB
}

// ---- handing them to OpenVPN ----

// Stable keys, translated by the frontend.
var errCredentialsMissing = errors.New("credentials_missing")
var errCredentialsRejected = errors.New("credentials_rejected")

func isCredentialError(err error) bool {
	return errors.Is(err, errCredentialsMissing) || errors.Is(err, errCredentialsRejected)
}

// freeManagementPort: a port nobody can guess in advance, because whoever
// listens there first would be handed the password.
func freeManagementPort() (string, error) {
	l, err := net.Listen("tcp", net.JoinHostPort(ovpnMgmtHost, "0"))
	if err != nil {
		return "", err
	}
	defer l.Close()
	return strconv.Itoa(l.Addr().(*net.TCPAddr).Port), nil
}

func ovpnQuote(s string) string {
	return `"` + strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(s) + `"`
}

// answerOvpnLogin serves OpenVPN's questions for the login until it ends.
// One connection for the whole session: OpenVPN asks again after a reconnect,
// and its Windows build crashes on many short ones.
func answerOvpnLogin(ctx context.Context, port, user, pass string, rejected func()) {
	dialer := net.Dialer{Timeout: 2 * time.Second}
	for deadline := time.Now().Add(20 * time.Second); ctx.Err() == nil; time.Sleep(100 * time.Millisecond) {
		conn, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(ovpnMgmtHost, port))
		if err == nil && serveOvpnLogin(ctx, conn, user, pass, rejected) {
			return
		}
		if time.Now().After(deadline) {
			log.Printf("OpenVPN login: no answer on the management port: %v", err)
			return
		}
	}
}

// serveOvpnLogin returns false if OpenVPN never said anything.
func serveOvpnLogin(ctx context.Context, conn net.Conn, user, pass string, rejected func()) bool {
	defer conn.Close()
	defer context.AfterFunc(ctx, func() { conn.Close() })()

	served, refused := false, false
	lines := bufio.NewScanner(conn)
	for lines.Scan() {
		served = true
		switch line := lines.Text(); {
		case strings.HasPrefix(line, ">PASSWORD:Verification Failed: 'Auth'"):
			refused = true
			rejected()
		case strings.HasPrefix(line, ">PASSWORD:Need 'Auth'") && !refused:
			fmt.Fprintf(conn, "username \"Auth\" %s\npassword \"Auth\" %s\n", ovpnQuote(user), ovpnQuote(pass))
		}
	}
	return served
}

// ---- asking the user ----

// CredentialRequest is shown as a dialog by the frontend. Kind is
// "connection" or "pool"; the password is never part of it.
type CredentialRequest struct {
	Kind     string `json:"kind"`
	ID       string `json:"id"`
	ConfigID string `json:"config_id"`
	Name     string `json:"name"`
	Username string `json:"username"`
	Rejected bool   `json:"rejected"`
	Connect  bool   `json:"connect"` // connect once answered
	Auto     bool   `json:"auto"`    // nobody is watching: notify
}

type credentialStore struct {
	mu      sync.Mutex
	session map[string][2]string // config or pool id -> not saved, until the app ends
	pending *CredentialRequest
	auto    bool                 // the current connect was not started by the user
	refused map[string][2]string // what the server rejected last
	hidden  map[string]bool      // closed by the user without an answer
}

func (r *CredentialRequest) key() string {
	if r.Kind == "pool" {
		return r.ID
	}
	return r.ConfigID
}

// request opens the dialog. An automatic connect does not reopen one the user
// has closed.
func (s *credentialStore) request(r *CredentialRequest) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.auto && s.hidden[r.key()] {
		return
	}
	r.Auto = s.auto
	s.pending = r
}

// close ends the dialog.
func (s *credentialStore) close(answered bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.pending == nil {
		return
	}
	if s.hidden == nil {
		s.hidden = map[string]bool{}
	}
	s.hidden[s.pending.key()] = !answered
	s.pending = nil
}

func (s *credentialStore) setAuto(auto bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.auto = auto
}

func (s *credentialStore) markRefused(key string, auth ovpnAuth) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.refused == nil {
		s.refused = map[string][2]string{}
	}
	s.refused[key] = [2]string{auth.user, auth.pass}
}

// refusedBefore: an automatic connect must not repeat a login the server has
// rejected, or it would lock the account.
func (s *credentialStore) refusedBefore(key string, auth ovpnAuth) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	c, ok := s.refused[key]
	return ok && s.auto && c == [2]string{auth.user, auth.pass}
}

func (s *credentialStore) current() *CredentialRequest {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.pending
}

func (s *credentialStore) remember(key, user, pass string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.session == nil {
		s.session = map[string][2]string{}
	}
	if user == "" {
		delete(s.session, key)
	} else {
		s.session[key] = [2]string{user, pass}
	}
}

// fill adds credentials entered for this session only.
func (s *credentialStore) fill(key, protocol, content string) string {
	if protocol != "openvpn" {
		return content
	}
	s.mu.Lock()
	c, ok := s.session[key]
	s.mu.Unlock()
	if !ok {
		return content
	}
	return withOvpnAuth(content, c[0], c[1])
}

// credentialError says whether a profile can be connected with what is known,
// and asks the user if not. content already went through fill.
func (a *App) credentialError(kind, id, configID, name, protocol, content string) error {
	if protocol != "openvpn" {
		return nil
	}
	key := (&CredentialRequest{Kind: kind, ID: id, ConfigID: configID}).key()
	_, auth := splitOvpnAuth(content)
	if auth.missing() {
		return a.askForCredentials(kind, id, configID, name, content, false)
	}
	if auth.needed && a.credentials.refusedBefore(key, auth) {
		return a.askForCredentials(kind, id, configID, name, content, true)
	}
	return nil
}

// askForCredentials records what the user has to enter.
func (a *App) askForCredentials(kind, id, configID, name, content string, rejected bool) error {
	_, auth := splitOvpnAuth(content)
	req := &CredentialRequest{
		Kind: kind, ID: id, ConfigID: configID, Name: name, Username: auth.user, Rejected: rejected, Connect: true,
	}
	a.credentials.request(req)
	if rejected {
		a.credentials.markRefused(req.key(), auth)
		return errCredentialsRejected
	}
	return errCredentialsMissing
}

// activeCredentialError asks for the credentials of the active target again.
// Caller holds a.mu.
func (a *App) activeCredentialError() error {
	if pool := a.pools.Get(a.activePoolID); a.activePoolID != "" && pool != nil {
		for _, m := range pool.Members {
			if m.Config != nil && m.Config.Protocol == "openvpn" {
				content := a.credentials.fill(pool.ID, "openvpn", m.Config.ConfigContent)
				if _, auth := splitOvpnAuth(content); auth.needed {
					return a.askForCredentials("pool", pool.ID, "", pool.Name, content, true)
				}
			}
		}
		return errCredentialsRejected
	}
	if conn := a.connections.Active(); conn != nil {
		if cfg := conn.GetActiveConfig(); cfg != nil {
			return a.askForCredentials("connection", conn.ID, cfg.ID, conn.Name,
				a.credentials.fill(cfg.ID, cfg.Protocol, cfg.ConfigContent), true)
		}
	}
	return errCredentialsRejected
}

// RequestCredentials opens the dialog to change credentials. For a
// connection without a config id the first OpenVPN profile that wants a login
// is used. Returns false when nothing there wants one.
func (a *App) RequestCredentials(kind, id, configID string) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	try := func(key string, cfg *ProtocolConfig, cfgID, name string) bool {
		if cfg == nil || cfg.Protocol != "openvpn" {
			return false
		}
		content := a.credentials.fill(key, cfg.Protocol, cfg.ConfigContent)
		if _, auth := splitOvpnAuth(content); !auth.needed || auth.fromFile() {
			return false
		}
		_, auth := splitOvpnAuth(content)
		a.credentials.request(&CredentialRequest{Kind: kind, ID: id, ConfigID: cfgID, Name: name, Username: auth.user})
		return true
	}
	if kind == "pool" {
		if pool := a.pools.Get(id); pool != nil {
			for _, m := range pool.Members {
				if try(pool.ID, m.Config, "", pool.Name) {
					return true
				}
			}
		}
		return false
	}
	if conn := a.connections.Get(id); conn != nil {
		for _, cfg := range conn.Protocols {
			if (configID == "" || cfg.ID == configID) && try(cfg.ID, cfg, cfg.ID, conn.Name) {
				return true
			}
		}
	}
	return false
}

// ShowNotification shows a text the frontend has translated.
func (a *App) ShowNotification(title, body string) { Notify(title, body, NotifyWarning) }

// CancelCredentials closes the dialog without a change.
func (a *App) CancelCredentials() { a.credentials.close(false) }

// SetCredentials stores what the user entered: in the profile, or only until
// the app ends. A pool has one login for all its OpenVPN servers.
func (a *App) SetCredentials(kind, id, configID, user, pass string, save bool) error {
	if user == "" || strings.ContainsAny(user+pass, "\r\n\x00") {
		return fmt.Errorf("invalid user name or password")
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	stored := func(content string) string {
		if save {
			return withOvpnAuth(content, user, pass)
		}
		return withOvpnAuth(content, "", "")
	}
	key := configID
	if kind == "pool" {
		key = id
		pool := a.pools.Get(id)
		if pool == nil {
			return fmt.Errorf("pool not found")
		}
		if err := a.pools.updateOvpnProfiles(id, stored); err != nil {
			return err
		}
	} else {
		conn := a.connections.Get(id)
		if conn == nil {
			return fmt.Errorf("connection not found")
		}
		cfg := conn.GetConfigByID(configID)
		if cfg == nil {
			return fmt.Errorf("profile not found")
		}
		if content := stored(cfg.ConfigContent); content != cfg.ConfigContent {
			if err := a.connections.ReplaceConfigContent(id, configID, cfg.ConfigContent, content); err != nil {
				return err
			}
		}
	}
	if save {
		a.credentials.remember(key, "", "")
	} else {
		a.credentials.remember(key, user, pass)
	}
	a.credentials.close(true)
	return nil
}

// updateOvpnProfiles rewrites the profiles that want a login, all or none.
func (r *PoolRegistry) updateOvpnProfiles(poolID string, change func(string) string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	pool := r.findLocked(poolID)
	if pool == nil {
		return fmt.Errorf("pool not found")
	}
	before := map[*ProtocolConfig]string{}
	for _, m := range pool.Members {
		if m.Config == nil || m.Config.Protocol != "openvpn" {
			continue
		}
		if _, auth := splitOvpnAuth(m.Config.ConfigContent); !auth.needed || auth.fromFile() {
			continue
		}
		before[m.Config] = m.Config.ConfigContent
		m.Config.ConfigContent = change(m.Config.ConfigContent)
	}
	if err := r.saveLocked(); err != nil {
		for cfg, content := range before {
			cfg.ConfigContent = content
		}
		return err
	}
	return nil
}
