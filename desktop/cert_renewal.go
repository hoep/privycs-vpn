package main

import (
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"time"
)

// Renewal of client certificates in profiles that came from the gateway.
//
// The gateway issues a new certificate 30 days before the old one ends and
// keeps the old one valid until then. The profile stored here has to be
// refreshed for that to help. This only ever changes the stored text: the
// protocol handler reads it on the next connect, so a running tunnel is not
// touched.

const (
	certRenewBefore  = 30 * 24 * time.Hour
	certWarnBefore   = 7 * 24 * time.Hour
	certAskAgain     = 24 * time.Hour   // after the gateway answered
	certOfflineRetry = time.Hour        // after it could not be reached
	certForcePause   = time.Minute      // between attempts caused by failed connects
	certCheckEvery   = time.Hour        // how often stored certificates are looked at
	certFetchTimeout = 15 * time.Second // in the background
	certFetchConnect = 8 * time.Second  // while the user waits for a connect
)

// apiStatusError is an answer from the gateway with an error status.
type apiStatusError struct {
	Code int
	msg  string
}

func (e *apiStatusError) Error() string { return e.msg }

// CertificateNotice tells the UI about a certificate that needs the user.
// Kind is a stable key, translated in the frontend.
type CertificateNotice struct {
	Kind      string `json:"kind"` // expiring, expired, auth_failed, access_denied, not_found
	Name      string `json:"name"` // connection or pool
	Protocol  string `json:"protocol"`
	ExpiresAt string `json:"expires_at"` // RFC 3339
}

// certAttempt is what is remembered per gateway config id between starts.
type certAttempt struct {
	Next    time.Time `json:"next"`
	Problem string    `json:"problem,omitempty"`
}

type certRenewer struct {
	registry  *ConnectionRegistry
	pools     func() []*Pool
	appLock   *sync.RWMutex // App.mu: readers of the registry's pointers hold it
	fetch     func(protocol string, id int, timeout time.Duration) (string, error)
	access    func() string // changes with gateway and API key; empty when fetching is not possible
	now       func() time.Time
	statePath string

	runMu sync.Mutex // one run at a time

	mu         sync.Mutex // everything below
	attempts   map[string]certAttempt
	forced     map[string]time.Time
	offlineTil time.Time
	notices    []CertificateNotice
	lastCheck  time.Time
	connected  bool
	lastAccess *string // nil until the first check
	seen       int64   // registry.changes the notices were made from
}

func newCertRenewer(a *App) *certRenewer {
	r := &certRenewer{
		registry: a.connections,
		pools:    a.pools.List,
		appLock:  &a.mu,
		fetch:    a.fetchConfig,
		access: func() string {
			a.mu.RLock()
			defer a.mu.RUnlock()
			if !IsProUnlocked(a.entitlement) || a.settings.GatewayURL == "" || a.settings.APIKey == "" {
				return ""
			}
			return a.settings.GatewayURL + " " + a.settings.APIKey
		},
		now:       time.Now,
		statePath: filepath.Join(appDataDir(), "cert_renewal.json"),
	}
	r.loadState()
	return r
}

func (r *certRenewer) loadState() {
	r.attempts, r.forced = map[string]certAttempt{}, map[string]time.Time{}
	if data, err := os.ReadFile(r.statePath); err == nil {
		if json.Unmarshal(data, &r.attempts) != nil || r.attempts == nil {
			r.attempts = map[string]certAttempt{}
		}
	}
}

func (r *certRenewer) record(id string, a certAttempt) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.attempts[id] = a
	data, err := json.Marshal(r.attempts)
	if err == nil {
		err = atomicWriteFile(r.statePath, data, 0600)
	}
	if err != nil {
		log.Printf("Certificates: state not saved: %v", err)
	}
}

// storedCert is one profile with a readable client certificate.
type storedCert struct {
	connID, connName, configID, protocol, content string
	gatewayID                                     int // 0: not from the gateway
	expiresAt                                     time.Time
}

// stored lists the certificates of all saved connections, or of one.
func (r *certRenewer) stored(connID string) []storedCert {
	var list []storedCert
	r.appLock.RLock()
	for _, conn := range r.registry.List() {
		count := map[string]int{}
		for _, pc := range conn.Protocols {
			count[pc.Protocol]++
		}
		if connID != "" && conn.ID != connID {
			continue
		}
		for _, pc := range conn.Protocols {
			if pc.Protocol != "openvpn" && pc.Protocol != "ipsec" {
				continue
			}
			gatewayID, _ := gatewayConfigID(pc.ID, pc.Protocol)
			name := conn.Name
			if count[pc.Protocol] > 1 { // say which one
				if pc.Nickname != "" {
					name += " – " + pc.Nickname
				} else if pc.Filename != "" {
					name += " – " + pc.Filename
				}
			}
			list = append(list, storedCert{
				connID: conn.ID, connName: name, configID: pc.ID,
				protocol: pc.Protocol, content: pc.ConfigContent, gatewayID: gatewayID,
			})
		}
	}
	r.appLock.RUnlock()

	// Parsed outside the lock: opening a PKCS#12 takes a moment.
	readable := list[:0]
	for _, c := range list {
		if cert, err := profileClientCert(c.protocol, c.content); err == nil {
			c.expiresAt = cert.NotAfter
			readable = append(readable, c)
		}
	}
	return readable
}

// renew fetches new profiles for certificates that are due. force ignores the
// once-a-day limit; it is used when a connection depends on the result.
func (r *certRenewer) renew(connID string, force bool, timeout time.Duration) {
	r.runMu.Lock()
	defer r.runMu.Unlock()

	if r.checkAccess() {
		due := map[string][]storedCert{} // the same id can be saved in several connections
		var ids []string
		for _, c := range r.stored(connID) {
			if c.gatewayID == 0 || c.expiresAt.Sub(r.now()) > certRenewBefore {
				continue
			}
			if due[c.configID] == nil {
				ids = append(ids, c.configID)
			}
			due[c.configID] = append(due[c.configID], c)
		}
		for _, id := range ids {
			if r.mayTry(id, force) && !r.renewOne(due[id], timeout) {
				break // no connection to the gateway: the others would fail too
			}
		}
	}
	r.updateNotices()
}

// checkAccess reports whether fetching is possible. With another key or
// gateway, what the old one answered no longer counts.
func (r *certRenewer) checkAccess() bool {
	access := r.access()
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.lastAccess != nil && *r.lastAccess != access {
		r.attempts = map[string]certAttempt{}
		r.offlineTil = time.Time{}
	}
	r.lastAccess = &access
	return access != ""
}

func (r *certRenewer) mayTry(id string, force bool) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := r.now()
	if force {
		if last, ok := r.forced[id]; ok && now.Sub(last) >= 0 && now.Sub(last) < certForcePause {
			return false
		}
		r.forced[id] = now
		return true
	}
	next := r.attempts[id].Next
	// A date further ahead than one pause comes from a clock that was wrong.
	waiting := now.Before(next) && next.Sub(now) <= certAskAgain
	return !waiting && !now.Before(r.offlineTil)
}

// renewOne reports false when the gateway could not be reached.
func (r *certRenewer) renewOne(copies []storedCert, timeout time.Duration) bool {
	c := copies[0]
	fetched, err := r.fetch(c.protocol, c.gatewayID, timeout)
	next := certAttempt{Next: r.now().Add(certAskAgain)}

	var status *apiStatusError
	if errors.As(err, &status) {
		switch status.Code {
		case http.StatusUnauthorized:
			next.Problem = "auth_failed"
		case http.StatusForbidden:
			next.Problem = "access_denied"
		case http.StatusNotFound:
			next.Problem = "not_found"
		}
		// Only the code: the body of an answer does not belong in the log.
		log.Printf("Certificates: %s not renewed, gateway answered HTTP %d", c.configID, status.Code)
		r.record(c.configID, next)
		return true
	}
	if err != nil {
		log.Printf("Certificates: %s not renewed, gateway not reachable", c.configID)
		r.mu.Lock()
		r.offlineTil = r.now().Add(certOfflineRetry)
		r.mu.Unlock()
		return false
	}

	for _, c := range copies {
		merged, cert, err := renewedProfile(c.protocol, c.content, fetched)
		if err == nil {
			r.appLock.Lock()
			err = r.registry.ReplaceConfigContent(c.connID, c.configID, c.content, merged)
			r.appLock.Unlock()
		}
		if err != nil {
			log.Printf("Certificates: %s kept as it is: %v", c.configID, err)
			continue
		}
		log.Printf("Certificates: %s renewed, valid until %s; used from the next connect",
			c.configID, cert.NotAfter.Format("2006-01-02"))
	}
	r.record(c.configID, next)
	return true
}

func (r *certRenewer) updateNotices() {
	now := r.now()
	r.mu.Lock()
	problems := map[string]string{}
	for id, a := range r.attempts {
		problems[id] = a.Problem
	}
	r.mu.Unlock()

	kind := func(expiresAt time.Time, problem string) string {
		left := expiresAt.Sub(now)
		switch {
		case problem != "" && left <= certRenewBefore:
			return problem
		case left <= 0:
			return "expired"
		case left <= certWarnBefore:
			return "expiring"
		}
		return ""
	}
	var notices []CertificateNotice
	add := func(name, protocol string, expiresAt time.Time, problem string) {
		if k := kind(expiresAt, problem); k != "" {
			notices = append(notices, CertificateNotice{Kind: k, Name: name, Protocol: protocol, ExpiresAt: expiresAt.Format(time.RFC3339)})
		}
	}
	for _, c := range r.stored("") {
		problem := ""
		if c.gatewayID != 0 {
			problem = problems[c.configID]
		}
		add(c.connName, c.protocol, c.expiresAt, problem)
	}
	// Pool members come from files, so they are only watched. One notice per
	// pool and protocol, with the date that comes first.
	for _, pool := range r.pools() {
		first := map[string]time.Time{}
		for _, m := range pool.Members {
			if m == nil || m.Config == nil {
				continue
			}
			cert, err := profileClientCert(m.Config.Protocol, m.Config.ConfigContent)
			if err != nil {
				continue
			}
			if t, ok := first[m.Config.Protocol]; !ok || cert.NotAfter.Before(t) {
				first[m.Config.Protocol] = cert.NotAfter
			}
		}
		for protocol, expiresAt := range first {
			add(pool.Name, protocol, expiresAt, "")
		}
	}
	sort.Slice(notices, func(i, j int) bool {
		return notices[i].ExpiresAt+notices[i].Name+notices[i].Protocol < notices[j].ExpiresAt+notices[j].Name+notices[j].Protocol
	})
	r.mu.Lock()
	r.notices = notices
	r.mu.Unlock()
}

func (r *certRenewer) Notices() []CertificateNotice {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.notices
}

// tick is called by the status loop. It starts a check at app start, every
// certCheckEvery and after a tunnel came up, because the gateway may only be
// reachable through it.
func (r *certRenewer) tick(connected bool) {
	r.mu.Lock()
	now := r.now()
	cameUp := connected && !r.connected
	r.connected = connected
	if cameUp {
		r.offlineTil = time.Time{}
	}
	since := now.Sub(r.lastCheck)
	start := cameUp || since >= certCheckEvery || since < 0
	if start {
		r.lastCheck = now
	}
	changes := r.registry.changes.Load()
	changed := changes != r.seen
	r.seen = changes
	r.mu.Unlock()
	if start {
		go r.renew("", false, certFetchTimeout)
	} else if changed {
		// A profile was imported, replaced or deleted: do not keep a warning
		// that no longer applies until the next check.
		go func() {
			r.runMu.Lock()
			defer r.runMu.Unlock()
			r.updateNotices()
		}()
	}
}

// ensureCertForConnect runs before a connect. When the active certificate has
// ended it tries to renew it and returns the stable error key if that did not
// help. Caller holds a.mu; it is released while the gateway is asked.
func (a *App) ensureCertForConnect(conn *SavedConnection) error {
	expired := func() (time.Time, bool) {
		cfg := conn.GetActiveConfig()
		if cfg == nil {
			return time.Time{}, false
		}
		return profileCertExpired(cfg.Protocol, cfg.ConfigContent, time.Now())
	}
	if _, bad := expired(); !bad {
		return nil
	}
	a.mu.Unlock()
	a.certs.renew(conn.ID, true, certFetchConnect)
	a.mu.Lock()
	if expiresAt, bad := expired(); bad {
		return certExpiredError(expiresAt)
	}
	return nil
}

// renewCertAfterFailure asks for a new profile when a connect failed. It does
// nothing unless a certificate of the connection is due.
func (a *App) renewCertAfterFailure() {
	if conn := a.connections.Active(); conn != nil && a.activePoolID == "" {
		go a.certs.renew(conn.ID, true, certFetchTimeout)
	}
}
