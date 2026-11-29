// app_mtu.go — frontend-facing surface for the per-protocol MTU
// override. Lives in its own file rather than growing app.go; the
// logic it exposes is in mtu_override.go and mtu_probe.go.

package main

import (
	"fmt"
	"log"
	"runtime"
	"strings"
)

// MtuBounds tells the frontend the accepted range instead of having
// it hard-code two numbers that would silently drift from the Go
// constants. See MTUMin / MTUMax for why those values.
type MtuBounds struct {
	Min int `json:"min"`
	Max int `json:"max"`
}

// GetMtuBounds returns the accepted MTU range.
func (a *App) GetMtuBounds() MtuBounds {
	return MtuBounds{Min: MTUMin, Max: MTUMax}
}

// MtuProtocolSupport describes, per protocol, whether an MTU override
// can actually take effect on THIS platform. The UI must disable the
// input where it cannot — a field that silently does nothing is worse
// than no field at all.
//
// Reason is a stable English key for the frontend to translate,
// matching the backend-emits-keys convention.
type MtuProtocolSupport struct {
	Protocol  string `json:"protocol"`
	Supported bool   `json:"supported"`
	Reason    string `json:"reason,omitempty"`
}

// GetMtuOverrideSupport reports which protocols honour an MTU
// override on the current OS.
//
// WireGuard, AmneziaWG and OpenVPN work everywhere: the value is
// patched into the config text and every backend we ship reads it.
// IPSec is the awkward one and the answer differs per platform —
// Windows can do it through the interface, macOS cannot do it at all
// because NEVPNManager exposes no MTU, and the Linux swanctl path is
// policy-based with no tunnel interface to configure. See
// applyIPSecMTUOverride for the long version.
func (a *App) GetMtuOverrideSupport() []MtuProtocolSupport {
	out := make([]MtuProtocolSupport, 0, len(mtuProtocols))
	for _, p := range mtuProtocols {
		s := MtuProtocolSupport{Protocol: p, Supported: true}
		if p == "ipsec" {
			switch runtime.GOOS {
			case "windows":
				// Applied by the privileged helper on the RAS
				// interface after rasdial returns.
				s.Supported = true
			case "darwin":
				s.Supported = false
				s.Reason = "mtu_unsupported_ipsec_macos"
			default:
				s.Supported = false
				s.Reason = "mtu_unsupported_ipsec_linux"
			}
		}
		out = append(out, s)
	}
	return out
}

// GetGlobalMtuOverride returns the global per-protocol MTU map.
// Always a non-nil map so the frontend can index it without a guard.
func (a *App) GetGlobalMtuOverride() map[string]int {
	a.mu.RLock()
	defer a.mu.RUnlock()
	out := make(map[string]int, len(a.settings.MtuOverride))
	for k, v := range a.settings.MtuOverride {
		out[k] = v
	}
	return out
}

// SetGlobalMtuOverride replaces the global map. Values outside
// MTUMin..MTUMax and unknown protocol keys are dropped rather than
// clamped — clamping hides typos, and a silently altered number is
// exactly what you do not want in a field people use to debug.
func (a *App) SetGlobalMtuOverride(m map[string]int) error {
	clean := normalizeMTUOverride(m)
	a.mu.Lock()
	if a.settings == nil {
		a.mu.Unlock()
		return fmt.Errorf("settings not initialised")
	}
	a.settings.MtuOverride = clean
	snapshot := a.settings
	a.mu.Unlock()
	// Package-level SaveSettings, not UpdateSettings: this touches one
	// field and must not re-run UpdateSettings' side-effect cascade
	// (kill-switch apply, autostart registry write, network-monitor
	// re-evaluation) just because an MTU number changed.
	SaveSettings(snapshot)
	log.Printf("Global MTU override set: %s", formatMTUOverride(clean))
	return nil
}

// GetConnectionMtuOverride returns one connection's map.
func (a *App) GetConnectionMtuOverride(id string) (map[string]int, error) {
	a.mu.RLock()
	defer a.mu.RUnlock()
	conn := a.connections.Get(id)
	if conn == nil {
		return nil, fmt.Errorf("connection not found: %s", id)
	}
	out := make(map[string]int, len(conn.MtuOverride))
	for k, v := range conn.MtuOverride {
		out[k] = v
	}
	return out, nil
}

// SetConnectionMtuOverride sets the per-connection MTU override. An
// empty or all-zero map clears it, which means "inherit" — the
// connect path then falls back to the global value, or leaves the
// config untouched when there is none. The connect pipeline reads
// this via resolveMTUOverride, which walks pool > connection >
// global.
func (a *App) SetConnectionMtuOverride(id string, m map[string]int) error {
	clean := normalizeMTUOverride(m)
	a.mu.Lock()
	defer a.mu.Unlock()
	conn := a.connections.Get(id)
	if conn == nil {
		return fmt.Errorf("connection not found: %s", id)
	}
	conn.MtuOverride = clean
	a.connections.Save()
	if clean == nil {
		log.Printf("Connection %s MTU override cleared (inherits global)", id)
	} else {
		log.Printf("Connection %s MTU override set: %s", id, formatMTUOverride(clean))
	}
	return nil
}

// formatMTUOverride renders a map for the log in a stable key order,
// so two log lines for the same state compare equal.
func formatMTUOverride(m map[string]int) string {
	if len(m) == 0 {
		return "(none)"
	}
	parts := make([]string, 0, len(m))
	for _, k := range mtuProtocols {
		if v, ok := m[k]; ok {
			parts = append(parts, fmt.Sprintf("%s=%d", k, v))
		}
	}
	return strings.Join(parts, " ")
}
