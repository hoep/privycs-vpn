package main

import (
	"encoding/json"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
)

// ProtocolConfig holds a single protocol's configuration for a connection
type ProtocolConfig struct {
	// ID — stable per-config UUID. Drives the "multi-config-per-
	// protocol-per-connection" model: a SavedConnection may hold
	// any number of ProtocolConfigs (including multiples of the
	// same protocol type, e.g. two WireGuard endpoints UDP+TCP),
	// and SavedConnection.ActiveConfigID names the one the
	// connect path uses. Empty for legacy persisted data; the
	// load-time heal assigns a fresh UUID.
	ID            string `json:"id,omitempty"`
	Protocol      string `json:"protocol"`       // wireguard, amneziawg, openvpn, ipsec
	ConfigContent string `json:"config_content"` // raw config file content
	Filename      string `json:"filename"`       // original filename
	// Nickname — user-editable label, shown in the pill row when
	// a connection has multiple configs of the same protocol
	// type ("Home WG UDP" vs "Home WG TCP"). Empty → fall back
	// to filename / protocol label.
	Nickname      string `json:"nickname,omitempty"`
	ServerAddress string `json:"server_address"` // extracted endpoint
	LocalAddress  string `json:"local_address"`  // VPN IP (if parseable)
	AddedAt       string `json:"added_at"`
	// WindowsRoutesScript — IPSec only, optional. Server-generated
	// PowerShell .cmd content carrying explicit Add-VpnConnectionRoute
	// directives for excluded-networks / bypass routing on Windows.
	// Empty for non-IPSec protocols and for IPSec profiles imported
	// from a non-Privycs gateway (hand-pasted .mobileconfig). When
	// non-empty, the Windows IPSec connect path parses out the
	// -DestinationPrefix CIDRs after a successful rasdial and asks
	// the helper to install them via the ipsec_install_windows_routes
	// IPC command. Workaround for: Windows IKEv2 with MachineCertificate
	// only honours the FIRST traffic-selector from the server (a
	// 0.0.0.0/0 default), so IPv6 routing + bypass-network exceptions
	// from the Apple-NE-style ExcludedRoutes/IncludedRoutes blocks in
	// the .mobileconfig are lost. The companion .cmd endpoint feeds
	// those routes back in as explicit Windows route entries.
	WindowsRoutesScript string `json:"windows_routes_script,omitempty"`
}

// SavedConnection represents a VPN server/endpoint with one or more protocol configs
type SavedConnection struct {
	ID             string `json:"id"`
	Name           string `json:"name"`
	ActiveProtocol string `json:"active_protocol"` // legacy field — derived from ActiveConfigID
	// ActiveConfigID — the ID of the currently-active ProtocolConfig.
	// Replaces the old "ActiveProtocol enum" semantics which assumed
	// at most one config per protocol type. Empty on legacy data;
	// load() reconciles against ActiveProtocol.
	ActiveConfigID string            `json:"active_config_id,omitempty"`
	Protocols      []*ProtocolConfig `json:"protocols"` // all available configs
	CreatedAt      time.Time         `json:"created_at"`
	LastConnected  time.Time         `json:"last_connected,omitempty"`
	IsFavorite     bool              `json:"is_favorite"`
	// Per-connection DNS override. Comma- or whitespace-separated
	// IPv4/IPv6. When non-empty, takes priority over the global
	// Settings.DNSOverride. Empty falls back to global. Use case:
	// "Home connection uses 192.168.1.1 (Pi-hole), Work uses
	// corporate DNS, Public uses Cloudflare" without flipping
	// global Settings on every switch. Mirrors Android's
	// VpnConnection.dnsOverride.
	DnsOverride string `json:"dns_override,omitempty"`
	// Per-connection MTU override, keyed by protocol
	// ("wireguard" / "amneziawg" / "openvpn" / "ipsec"). A value
	// applies to EVERY config of that protocol on this connection —
	// two WireGuard endpoints (UDP + TCP) to the same gateway share
	// an encapsulation overhead and therefore an MTU, while a
	// WireGuard and an OpenVPN config on that same gateway do not.
	//
	// Absent key or 0 means "inherit", NOT "use the default 1420":
	// the connect path leaves the config untouched in that case so
	// the gateway's own MTU= line (or the OS default) still wins.
	// Values are range-checked to MTUMin..MTUMax on the way in.
	//
	// Lives on the connection rather than inside ConfigContent on
	// purpose — a gateway refresh or a re-import replaces the config
	// text but cannot clobber the user's override. Mirrors Android's
	// VpnConnection.mtuOverride and iOS's SavedConnection.mtuOverride.
	MtuOverride map[string]int `json:"mtu_override,omitempty"`
}

// GetProtocol returns the FIRST config for a specific protocol, or
// nil. Multi-config-aware callers should use GetConfigByID or
// OrderedConfigs instead — this method is kept for back-compat
// with code that doesn't yet think in config-id terms.
func (c *SavedConnection) GetProtocol(protocol string) *ProtocolConfig {
	for _, p := range c.Protocols {
		if p.Protocol == protocol {
			return p
		}
	}
	return nil
}

// GetConfigByID returns the ProtocolConfig with the given id, or nil.
func (c *SavedConnection) GetConfigByID(id string) *ProtocolConfig {
	for _, p := range c.Protocols {
		if p.ID == id {
			return p
		}
	}
	return nil
}

// GetActiveConfig returns the currently selected protocol config.
// Prefers ActiveConfigID; falls back to the first config matching
// the legacy ActiveProtocol; finally to the first config period.
func (c *SavedConnection) GetActiveConfig() *ProtocolConfig {
	if c.ActiveConfigID != "" {
		if p := c.GetConfigByID(c.ActiveConfigID); p != nil {
			return p
		}
	}
	if p := c.GetProtocol(c.ActiveProtocol); p != nil {
		return p
	}
	if len(c.Protocols) > 0 {
		return c.Protocols[0]
	}
	return nil
}

// OrderedConfigs returns the connection's protocol configs sorted
// in failover-preference order: protocol ordinal first (amneziawg
// → wireguard → openvpn → ipsec), then insertion order (AddedAt).
// Used by failover logic and the per-config pill row in the UI.
func (c *SavedConnection) OrderedConfigs() []*ProtocolConfig {
	out := make([]*ProtocolConfig, len(c.Protocols))
	copy(out, c.Protocols)
	sort.SliceStable(out, func(i, j int) bool {
		oi := protocolOrdinal(out[i].Protocol)
		oj := protocolOrdinal(out[j].Protocol)
		if oi != oj {
			return oi < oj
		}
		return out[i].AddedAt < out[j].AddedAt
	})
	return out
}

// protocolOrdinal returns the failover-preference rank for a
// protocol id. AmneziaWG first (DPI-evasion wins on restrictive
// networks), then vanilla WireGuard, then OpenVPN, then IPSec.
// Mirrors the Android enum order. Used as the DEFAULT order when
// the user has no explicit ProtocolFailoverOrder configured.
func protocolOrdinal(p string) int {
	switch p {
	case "amneziawg":
		return 0
	case "wireguard":
		return 1
	case "openvpn":
		return 2
	case "ipsec":
		return 3
	}
	return 99
}

// OrderedConfigsFor returns the connection's protocol configs in
// failover-preference order driven by the supplied protocol list
// (typically AppSettings.ProtocolFailoverOrder). An empty/nil list
// falls back to the default enum order via OrderedConfigs(). Any
// protocol absent from the list is sorted after the listed ones in
// enum order. v0.9.15.70 — used by tryFailoverProtocol so a user's
// configured preference takes effect at failover time.
func (c *SavedConnection) OrderedConfigsFor(failoverOrder []string) []*ProtocolConfig {
	if len(failoverOrder) == 0 {
		return c.OrderedConfigs()
	}
	rank := map[string]int{}
	for i, p := range failoverOrder {
		if _, exists := rank[p]; !exists {
			rank[p] = i
		}
	}
	rankOf := func(p string) int {
		if r, ok := rank[p]; ok {
			return r
		}
		// Any protocol not listed by the user: sort it AFTER the
		// listed ones, but in deterministic enum order.
		return len(failoverOrder) + protocolOrdinal(p)
	}
	out := make([]*ProtocolConfig, len(c.Protocols))
	copy(out, c.Protocols)
	sort.SliceStable(out, func(i, j int) bool {
		ri, rj := rankOf(out[i].Protocol), rankOf(out[j].Protocol)
		if ri != rj {
			return ri < rj
		}
		return out[i].AddedAt < out[j].AddedAt
	})
	return out
}

// AvailableProtocols returns the distinct list of protocol names
// configured. Sorted by failover preference. Used for protocol-
// type-summary UIs (e.g. "this connection supports AWG, WG, OVPN").
func (c *SavedConnection) AvailableProtocols() []string {
	seen := map[string]bool{}
	var names []string
	for _, p := range c.OrderedConfigs() {
		if !seen[p.Protocol] {
			seen[p.Protocol] = true
			names = append(names, p.Protocol)
		}
	}
	return names
}

// HasProtocol checks if at least one config of the given protocol exists
func (c *SavedConnection) HasProtocol(protocol string) bool {
	return c.GetProtocol(protocol) != nil
}

// ConnectionRegistry manages multiple saved VPN connections.
//
// Locking: `mu` guards ALL access to Connections + ActiveID. Every
// exported method takes mu (RLock for reads, Lock for mutations) and
// delegates the actual work to unexported `*Locked` helpers that
// assume mu is already held — this keeps the lock non-reentrant-safe
// even though methods call each other internally (AddOrUpdate→getLocked
// →saveLocked, RemoveConfig→deleteLocked, …).
//
// This lock is INDEPENDENT of App.mu. App.mu still serialises the
// higher-level connect/disconnect state machine; the registry lock
// closes the gap where untracked background goroutines (Windows-IPSec
// routes / gateway-import) touch the registry concurrently with the
// UI thread. Accessors that hand out *SavedConnection pointers do NOT
// deep-copy (too many callers mutate in place under App.mu); instead
// all field writes that happen OUTSIDE App.mu are routed through a
// registry mutation method (e.g. UpdateConfigLocalAddress,
// SetConfigWindowsRoutesScript) that locks + saves atomically.
type ConnectionRegistry struct {
	mu          sync.RWMutex       `json:"-"`
	Connections []*SavedConnection `json:"connections"`
	ActiveID    string             `json:"active_id"`
	filePath    string
	// loadedCleanly — the on-disk file was absent (genuinely empty) or
	// decoded fine. False when it existed but could not be read/decrypted
	// or parsed: the in-memory registry is then empty WITHOUT meaning "no
	// connections", so destructive reconcile sweeps must not trust it.
	loadedCleanly bool
	changes       atomic.Int64 // counts saves, see certRenewer.tick
}

// LoadedCleanly reports whether the registry reflects the on-disk state.
func (r *ConnectionRegistry) LoadedCleanly() bool {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.loadedCleanly
}

// NewConnectionRegistry creates a new registry, loading from disk if available
func NewConnectionRegistry() *ConnectionRegistry {
	r := &ConnectionRegistry{
		filePath: filepath.Join(appDataDir(), "connections.json"),
	}
	r.load()
	return r
}

// List returns a snapshot slice of all saved connections. The slice
// header is a copy (safe to range without holding the lock), but the
// *SavedConnection elements are shared — callers that mutate them must
// do so under App.mu, matching the existing convention.
func (r *ConnectionRegistry) List() []*SavedConnection {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]*SavedConnection, len(r.Connections))
	copy(out, r.Connections)
	return out
}

// getLocked returns a connection by ID. Caller MUST hold r.mu.
func (r *ConnectionRegistry) getLocked(id string) *SavedConnection {
	for _, c := range r.Connections {
		if c.ID == id {
			return c
		}
	}
	return nil
}

// Get returns a connection by ID.
func (r *ConnectionRegistry) Get(id string) *SavedConnection {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.getLocked(id)
}

// Active returns the currently active connection.
func (r *ConnectionRegistry) Active() *SavedConnection {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.getLocked(r.ActiveID)
}

// AddOrUpdate adds a protocol config to a connection (creates connection if connID is empty).
// Multi-config-per-protocol: the same connection may hold multiple
// configs of the same protocol type. Update-in-place only when the
// caller's pc has a non-empty ID matching an existing entry;
// otherwise append a new entry (different ID → different config).
func (r *ConnectionRegistry) AddOrUpdate(connID string, name string, pc *ProtocolConfig) (*SavedConnection, error) {
	r.mu.Lock()
	defer r.mu.Unlock()

	var conn *SavedConnection

	if connID != "" {
		conn = r.getLocked(connID)
		if conn == nil {
			return nil, fmt.Errorf("connection not found: %s", connID)
		}
	}

	// Ensure every persisted ProtocolConfig has a stable ID.
	if pc.ID == "" {
		pc.ID = uuid.New().String()
	}

	if conn == nil {
		// Create new connection
		conn = &SavedConnection{
			ID:             uuid.New().String(),
			Name:           name,
			ActiveProtocol: pc.Protocol,
			ActiveConfigID: pc.ID,
			CreatedAt:      time.Now(),
		}
		r.Connections = append(r.Connections, conn)
	}

	// Update-in-place match strategy:
	//
	//   1. Explicit ID match — caller passed a non-empty ID
	//      corresponding to an existing config. Re-import of
	//      the same logical endpoint, update in place.
	//   2. Filename + protocol + CONTENT fallback — fresh import
	//      whose (Protocol, Filename) tuple AND ConfigContent both
	//      already exist: a true re-import of the exact same .conf.
	//      Update in place; preserve the existing ID + Nickname so
	//      refs stay valid. (Content equality is what stops two
	//      different same-named .conf files clobbering each other.)
	//   3. Otherwise — genuinely new config. Append (with a
	//      disambiguating nickname if it shares a name).
	//
	// The v0.9.15.4–v0.9.15.6 version did (1) only and silently
	// appended on every fresh import — even re-downloading the
	// same gateway peer made a new config slot. The connection
	// accumulated duplicates and the protocol-pill row's
	// disambiguation logic (which keys on "same protocol type
	// appears more than once") then showed the per-config
	// filename instead of the clean protocol label.
	// Match strategy — a slot is identified by (Protocol, Filename,
	// ConfigContent). A byte-identical re-import replaces in place;
	// any other combination (different protocol, different filename,
	// or same name but different content) appends a new slot.
	//
	// User-stated intent (v0.9.15.10): "ich möchte in eine
	// connection auch 10 versch. gleiche protokoll configs laden
	// können" — multi-config-per-protocol-per-connection is
	// unlimited; the connection acts as a failover bag (mini-Pool)
	// of same-protocol endpoints. Cross-protocol entries (WG + AWG
	// of the same peer-name) ALSO coexist — the user wants both
	// for failover preference.
	//
	// Earlier (v0.9.15.9) cross-protocol filename-fallback was
	// wrong: it overwrote the existing WG slot when the user
	// downloaded the AWG variant of the same peer. Reverted.
	replacedAt := -1
	if pc.ID != "" {
		for i, existing := range conn.Protocols {
			if existing.ID == pc.ID {
				replacedAt = i
				break
			}
		}
	}
	if replacedAt < 0 && pc.Filename != "" {
		// Filename-fallback ONLY collapses a true re-import: same
		// (Protocol, Filename) AND byte-identical ConfigContent.
		// Pre-fix this matched on (Protocol, Filename) alone, so two
		// genuinely different WireGuard .conf files sharing a generic
		// name (wg0.conf, privycs.conf, the same gateway peer_name,
		// …) were treated as one slot and the 2nd silently OVERWROTE
		// the 1st instead of being added as a 2nd config. The content
		// check lets same-name/different-content fall through to
		// append while exact re-imports still update in place and
		// never accumulate duplicates.
		for i, existing := range conn.Protocols {
			if existing.Protocol == pc.Protocol &&
				existing.Filename == pc.Filename &&
				(existing.ConfigContent == pc.ConfigContent ||
					pc.Protocol == "openvpn" && sameOvpnProfile(existing.ConfigContent, pc.ConfigContent)) {
				replacedAt = i
				break
			}
		}
	}
	if replacedAt >= 0 {
		keep := conn.Protocols[replacedAt]
		// Preserve stable id+nickname across re-import.
		pc.ID = keep.ID
		pc.Nickname = keep.Nickname
		if pc.Protocol == "openvpn" {
			pc.ConfigContent = keepOvpnAuth(keep.ConfigContent, pc.ConfigContent)
		}
		conn.Protocols[replacedAt] = pc
	} else {
		// Genuinely new config. If it shares a (Protocol, Filename)
		// with an already-attached config, give it a disambiguating
		// nickname — the protocol-pill switcher falls back to the
		// nickname when a protocol type appears more than once, so
		// two same-named endpoints would otherwise be visually
		// indistinguishable. Only when the caller didn't supply one.
		sameName := 0
		for _, existing := range conn.Protocols {
			if existing.Protocol == pc.Protocol && existing.Filename == pc.Filename {
				sameName++
			}
		}
		if sameName > 0 && pc.Nickname == "" {
			base := pc.Filename[:len(pc.Filename)-len(filepath.Ext(pc.Filename))]
			if base == "" {
				base = pc.Protocol
			}
			pc.Nickname = fmt.Sprintf("%s (%d)", base, sameName+1)
		}
		conn.Protocols = append(conn.Protocols, pc)
	}

	if conn.Name == "" && name != "" {
		conn.Name = name
	}

	// If the connection has no active config yet (legacy data or
	// brand-new connection), pin it to the one we just added.
	if conn.ActiveConfigID == "" {
		conn.ActiveConfigID = pc.ID
		conn.ActiveProtocol = pc.Protocol
	}

	r.saveLocked()
	return conn, nil
}

// SetActiveConfig pins a specific ProtocolConfig (by id) as active
// on the given connection. Returns an error if the config isn't on
// the connection. Also updates the legacy ActiveProtocol field for
// back-compat with code paths that still read it.
func (r *ConnectionRegistry) SetActiveConfig(connID string, configID string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.setActiveConfigLocked(connID, configID)
}

// setActiveConfigLocked is the lock-held body of SetActiveConfig.
func (r *ConnectionRegistry) setActiveConfigLocked(connID string, configID string) error {
	conn := r.getLocked(connID)
	if conn == nil {
		return fmt.Errorf("connection not found: %s", connID)
	}
	cfg := conn.GetConfigByID(configID)
	if cfg == nil {
		return fmt.Errorf("config %s not on connection %s", configID, connID)
	}
	conn.ActiveConfigID = configID
	conn.ActiveProtocol = cfg.Protocol
	r.saveLocked()
	return nil
}

// SetActiveProtocol — back-compat alias. Switches to the first
// config of the requested protocol type. With multi-config support,
// callers that care about WHICH config (when there are several of
// the same protocol type) should use SetActiveConfig instead.
func (r *ConnectionRegistry) SetActiveProtocol(connID string, protocol string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	conn := r.getLocked(connID)
	if conn == nil {
		return fmt.Errorf("connection not found: %s", connID)
	}
	for _, p := range conn.OrderedConfigs() {
		if p.Protocol == protocol {
			return r.setActiveConfigLocked(connID, p.ID)
		}
	}
	return fmt.Errorf("protocol %s not configured for this connection", protocol)
}

// SetActive marks a connection as active
func (r *ConnectionRegistry) SetActive(id string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.ActiveID = id
	r.saveLocked()
}

// Delete removes a connection by ID
func (r *ConnectionRegistry) Delete(id string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.deleteLocked(id)
}

// deleteLocked is the lock-held body of Delete.
func (r *ConnectionRegistry) deleteLocked(id string) error {
	for i, c := range r.Connections {
		if c.ID == id {
			r.Connections = append(r.Connections[:i], r.Connections[i+1:]...)
			if r.ActiveID == id {
				r.ActiveID = ""
			}
			r.saveLocked()
			return nil
		}
	}
	return nil
}

// RemoveProtocol removes the FIRST config of the given protocol
// type from a connection. Back-compat for callers that don't know
// about per-config ids. New code should use RemoveConfig.
func (r *ConnectionRegistry) RemoveProtocol(connID string, protocol string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	conn := r.getLocked(connID)
	if conn == nil {
		return fmt.Errorf("connection not found: %s", connID)
	}
	for _, p := range conn.Protocols {
		if p.Protocol == protocol {
			return r.removeConfigLocked(connID, p.ID)
		}
	}
	return nil
}

// RemoveConfig removes a specific ProtocolConfig (by id). When the
// removed config was the active one and others remain, repick;
// when no configs remain, delete the whole connection.
func (r *ConnectionRegistry) RemoveConfig(connID string, configID string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.removeConfigLocked(connID, configID)
}

// removeConfigLocked is the lock-held body of RemoveConfig.
func (r *ConnectionRegistry) removeConfigLocked(connID string, configID string) error {
	conn := r.getLocked(connID)
	if conn == nil {
		return fmt.Errorf("connection not found: %s", connID)
	}
	for i, p := range conn.Protocols {
		if p.ID == configID {
			conn.Protocols = append(conn.Protocols[:i], conn.Protocols[i+1:]...)
			if conn.ActiveConfigID == configID && len(conn.Protocols) > 0 {
				replacement := conn.OrderedConfigs()[0]
				conn.ActiveConfigID = replacement.ID
				conn.ActiveProtocol = replacement.Protocol
			}
			break
		}
	}
	if len(conn.Protocols) == 0 {
		return r.deleteLocked(connID)
	}
	r.saveLocked()
	return nil
}

// RenameConfig sets the user-editable nickname on a specific config.
func (r *ConnectionRegistry) RenameConfig(connID string, configID string, nickname string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	conn := r.getLocked(connID)
	if conn == nil {
		return fmt.Errorf("connection not found: %s", connID)
	}
	cfg := conn.GetConfigByID(configID)
	if cfg == nil {
		return fmt.Errorf("config %s not on connection %s", configID, connID)
	}
	cfg.Nickname = nickname
	r.saveLocked()
	return nil
}

// UpdateConfigLocalAddress sets the runtime-learned VPN inner IP on the
// first config of the given protocol on the named connection, then
// persists. Routes the field write through the registry lock so the
// connect path (and any background goroutine) can update the learned
// address without holding App.mu and without racing other registry
// mutations. No-op (returns false) if the connection / matching config
// isn't found or the value is unchanged.
func (r *ConnectionRegistry) UpdateConfigLocalAddress(connID, protocol, localAddr string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	conn := r.getLocked(connID)
	if conn == nil {
		return false
	}
	for _, pc := range conn.Protocols {
		if pc.Protocol == protocol && pc.LocalAddress != localAddr {
			pc.LocalAddress = localAddr
			r.saveLocked()
			return true
		}
	}
	return false
}

// SetConfigWindowsRoutesScript attaches the gateway-supplied Windows
// PowerShell .cmd companion (Add-VpnConnectionRoute directives) to the
// config whose ID matches configID, across all connections, then
// persists. Used by the IPSec gateway-import path which runs partly in
// a background goroutine. Returns true when a matching config was
// found and updated.
func (r *ConnectionRegistry) SetConfigWindowsRoutesScript(configID, script string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, conn := range r.Connections {
		for _, pc := range conn.Protocols {
			if pc.ID == configID {
				pc.WindowsRoutesScript = script
				r.saveLocked()
				return true
			}
		}
	}
	return false
}

// Save persists the registry to disk. Locks r.mu — callers that
// already hold the lock must use saveLocked instead.
func (r *ConnectionRegistry) Save() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.saveLocked()
}

// saveLocked persists the registry to disk. Caller MUST hold r.mu.
// json.Marshal skips the mutex field (json:"-") so this is safe even
// though it runs while r.mu is held.
func (r *ConnectionRegistry) saveLocked() {
	if err := r.trySaveLocked(); err != nil {
		log.Printf("Failed to save connections: %v", err)
	}
}

// trySaveLocked is saveLocked for callers that must know whether the write
// worked. The file is replaced atomically, so a failure leaves the old one.
func (r *ConnectionRegistry) trySaveLocked() error {
	r.changes.Add(1)
	os.MkdirAll(filepath.Dir(r.filePath), 0700)
	data, err := json.MarshalIndent(r, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal: %w", err)
	}
	return EncryptedWriteFile(r.filePath, data, 0600)
}

// ReplaceConfigContent swaps the profile text of one config and nothing else.
// It does nothing when the text is no longer the expected one (edited or
// re-imported meanwhile), and puts it back when saving fails. Caller MUST hold
// App.mu, like everyone who reads ConfigContent.
func (r *ConnectionRegistry) ReplaceConfigContent(connID, configID, expected, content string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	conn := r.getLocked(connID)
	if conn == nil {
		return fmt.Errorf("connection was deleted")
	}
	cfg := conn.GetConfigByID(configID)
	if cfg == nil || cfg.ConfigContent != expected {
		return fmt.Errorf("profile was changed meanwhile")
	}
	cfg.ConfigContent = content
	if err := r.trySaveLocked(); err != nil {
		cfg.ConfigContent = expected
		return fmt.Errorf("not saved: %w", err)
	}
	return nil
}

// load reads the registry from disk. EncryptedReadFile transparently
// handles pre-migration plaintext and v1.0.0+ encrypted blobs.
func (r *ConnectionRegistry) load() {
	r.mu.Lock()
	defer r.mu.Unlock()
	data, err := EncryptedReadFile(r.filePath)
	if err != nil {
		if _, statErr := os.Stat(r.filePath); os.IsNotExist(statErr) {
			r.loadedCleanly = true
		}
		return
	}
	if err := json.Unmarshal(data, r); err != nil {
		log.Printf("Warning: connections.json corrupted, starting with empty registry: %v", err)
		return
	}
	r.loadedCleanly = true

	// Defensive heal: a panic in any phase (nil map deref, nil
	// ProtocolConfig pointer in the slice, etc.) MUST NOT crash
	// the whole app at startup. Recover and continue with the
	// post-deserialize state. Bug 1 mirror of Android's load() —
	// users reported the desktop app failing to launch after a
	// fresh AWG download in v0.9.15.9.
	defer func() {
		if rec := recover(); rec != nil {
			log.Printf("Warning: load-heal panicked (%v) — skipping heal, registry left as deserialised", rec)
		}
	}()

	healed := false
	for _, conn := range r.Connections {
		// Phase 0: range-check the per-protocol MTU override. This
		// file is also what a cross-platform backup restore writes,
		// so the values here did not necessarily pass through our own
		// input validation — a map written by an older build, a
		// different platform, or a hand edit lands in the same place.
		// normalizeMTUOverride drops unknown protocol keys and
		// out-of-range values and returns nil for an empty result, so
		// a stale `{}` disappears from the file on the next save.
		if cleaned := normalizeMTUOverride(conn.MtuOverride); len(cleaned) != len(conn.MtuOverride) {
			conn.MtuOverride = cleaned
			healed = true
		}

		// Phase 1: assign a stable UUID to every ProtocolConfig
		// that doesn't have one. The ID field arrived with the
		// multi-config-per-protocol refactor; legacy persisted
		// data has ID="" because the field didn't exist.
		for _, pc := range conn.Protocols {
			if pc.ID == "" {
				pc.ID = uuid.New().String()
				healed = true
			}
		}

		// Phase 2: AmneziaWG-as-4th-protocol heal. v0.9.15.x split
		// AWG out of WIREGUARD into its own protocol slot.
		// Pre-existing data has AWG .conf content stored under
		// protocol=wireguard; reclassify so the dispatch picks
		// the right handler.
		awgReclassified := false
		for _, pc := range conn.Protocols {
			if pc.Protocol == "wireguard" && DetectVariant(pc.ConfigContent) == VariantAmnezia {
				pc.Protocol = "amneziawg"
				healed = true
				awgReclassified = true
			}
		}
		if awgReclassified && conn.ActiveProtocol == "wireguard" {
			hasVanillaWG := false
			for _, pc := range conn.Protocols {
				if pc.Protocol == "wireguard" {
					hasVanillaWG = true
					break
				}
			}
			if !hasVanillaWG {
				conn.ActiveProtocol = "amneziawg"
			}
		}

		// Phase 3: dedupe by (Protocol, Filename) tuple. Drops
		// accidental duplicates left behind by older
		// ID-only AddOrUpdate which appended on every import.
		// Cross-protocol same-filename entries (WG-obelix
		// alongside AWG-obelix) are NOT duplicates — they
		// are legitimately different slots and stay. v0.9.15.9's
		// filename-only dedupe was wrong here: it dropped the
		// user's newly-imported AWG slot when a WG slot with
		// the same filename existed.
		seen := map[string]bool{}
		deduped := make([]*ProtocolConfig, 0, len(conn.Protocols))
		dropped := false
		for _, pc := range conn.Protocols {
			key := pc.Protocol + "\x00" + pc.Filename
			if pc.Filename == "" || !seen[key] {
				seen[key] = true
				deduped = append(deduped, pc)
			} else {
				dropped = true
			}
		}
		if dropped {
			conn.Protocols = deduped
			healed = true
		}

		// Phase 4: reconcile ActiveConfigID against the legacy
		// ActiveProtocol enum. With multi-config support an
		// "active slot" is identified by config-id, not protocol
		// type. If the field is empty (legacy data), points at
		// a config that no longer exists, or points at a config
		// we just deduped away, repoint at the first config
		// matching ActiveProtocol, falling back to the first
		// config in the connection.
		validActive := false
		if conn.ActiveConfigID != "" {
			for _, pc := range conn.Protocols {
				if pc.ID == conn.ActiveConfigID {
					validActive = true
					break
				}
			}
		}
		if !validActive && len(conn.Protocols) > 0 {
			var pick *ProtocolConfig
			for _, pc := range conn.Protocols {
				if pc.Protocol == conn.ActiveProtocol {
					pick = pc
					break
				}
			}
			if pick == nil {
				pick = conn.Protocols[0]
			}
			conn.ActiveConfigID = pick.ID
			healed = true
		}
	}
	if healed {
		if d, err := json.MarshalIndent(r, "", "  "); err == nil {
			_ = EncryptedWriteFile(r.filePath, d, 0600)
		}
	}
}
