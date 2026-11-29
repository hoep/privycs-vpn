// mtu_override.go — per-protocol MTU override for a connection, a
// pool, or globally.
//
// Why this exists: the MTU that actually works depends on the path
// AND on the tunnel's encapsulation overhead (WireGuard ~60-80 B,
// OpenVPN ~69 B and up, IPSec 73 B to well over 100 depending on the
// negotiated cipher). A single number per connection would therefore
// be wrong for three of the four protocols, and a number per config
// would mean maintaining the same value four times for four
// endpoints of the same gateway. So the unit of override is
// (scope, protocol) — see MtuOverride on SavedConnection / Pool /
// AppSettings.
//
// The whole file deliberately mirrors dns_override.go: same
// resolution chain (pool > connection > global), same "patch the
// config text on its way to Configure" strategy, same per-protocol
// switch. If you are changing one, look at the other.
package main

import (
	"fmt"
	"log"
	"strings"
)

// MTU bounds we accept from the user.
//
// The lower bound is not a matter of taste: 1280 is the minimum link
// MTU IPv6 mandates (RFC 8200 §5). Below it IPv6 does not degrade,
// it stops working. The upper bound is the Ethernet payload — a
// larger tunnel MTU than the underlying link can only ever produce
// fragmentation or a blackhole, and every value above 1500 we have
// ever seen in a support log was a typo.
const (
	MTUMin = 1280
	MTUMax = 1500
)

// mtuProtocols enumerates the protocol keys an MtuOverride map may
// carry. Anything else is dropped at normalise time so a hand-edited
// settings.json cannot smuggle keys into the UI.
var mtuProtocols = []string{"wireguard", "amneziawg", "openvpn", "ipsec"}

// validMTU reports whether v is a value we are willing to pin.
// Zero is not valid — it is the sentinel for "inherit / don't touch"
// and must never reach a patch function.
func validMTU(v int) bool { return v >= MTUMin && v <= MTUMax }

// isKnownMTUProtocol guards the map keys.
func isKnownMTUProtocol(p string) bool {
	for _, k := range mtuProtocols {
		if k == p {
			return true
		}
	}
	return false
}

// normalizeMTUOverride returns a clean copy of m: unknown protocol
// keys dropped, out-of-range and zero values dropped. An empty result
// is returned as nil so the `omitempty` JSON tag elides the field
// entirely instead of persisting `{}` on every connection.
func normalizeMTUOverride(m map[string]int) map[string]int {
	if len(m) == 0 {
		return nil
	}
	out := make(map[string]int, len(m))
	for k, v := range m {
		key := strings.ToLower(strings.TrimSpace(k))
		if !isKnownMTUProtocol(key) {
			log.Printf("MTU override: dropping unknown protocol key %q", k)
			continue
		}
		if !validMTU(v) {
			// 0 is the normal "cleared" case and not worth a log line;
			// anything else was a bad input that we refuse silently
			// rather than clamping (clamping hides typos).
			if v != 0 {
				log.Printf("MTU override: dropping out-of-range value %d for %s (allowed %d-%d)",
					v, key, MTUMin, MTUMax)
			}
			continue
		}
		out[key] = v
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// resolveMTUOverride walks the precedence chain for one protocol and
// returns the MTU to pin, or 0 for "leave the config alone".
//
//  1. the active pool's per-pool map
//  2. the active single connection's per-connection map
//  3. the global AppSettings map
//  4. 0 — server / OS decides, exactly as before this feature
//
// Pool-active and connection-active are mutually exclusive on disk
// (pool activation clears the single active id), so steps 1 and 2
// never both fire on one connect; the chain merely enumerates every
// possible source in priority order.
//
// Lock discipline: this performs a deliberate unsynchronised read of
// a.activePoolID for exactly the reason documented at length in
// resolveDnsOverride — callers already hold a.mu for writing and
// Go's RWMutex is not reentrant, so asking for RLock here
// self-deadlocks. A one-call-stale view of which pool is active is
// harmless; the next Configure sees the new value.
func (a *App) resolveMTUOverride(protocol string) int {
	if a == nil {
		return 0
	}
	protocol = strings.ToLower(strings.TrimSpace(protocol))
	if poolID := a.activePoolID; poolID != "" {
		if pool := a.pools.Get(poolID); pool != nil {
			if v, ok := pool.MtuOverride[protocol]; ok && validMTU(v) {
				return v
			}
		}
	}
	if conn := a.connections.Active(); conn != nil {
		if v, ok := conn.MtuOverride[protocol]; ok && validMTU(v) {
			return v
		}
	}
	if v, ok := a.settings.MtuOverride[protocol]; ok && validMTU(v) {
		return v
	}
	return 0
}

// applyMTUOverride patches a config blob so the resolved MTU reaches
// the tunnel. Returns the input unchanged when no override applies.
//
// Per-protocol semantics:
//
//	wireguard /  replace (or insert) the MTU line in [Interface].
//	amneziawg    Honoured by every backend we ship: wg-quick on
//	             Linux, the in-process wireguard-go on macOS
//	             (cfg.MTU -> CreateTUN), the Windows tunnel
//	             service, and amneziawg-go on both.
//
//	openvpn:     drop any tun-mtu/link-mtu the config carries, add
//	             pull-filter so a server-pushed tun-mtu cannot win,
//	             then pin our own tun-mtu. No mssfix — see
//	             patchOpenVpnMTU for why that would be a trap.
//
//	ipsec:       the config text is JSON/binary (.sswan /
//	             .mobileconfig) and the three desktop OSes need three
//	             different mechanisms, so the value is forwarded to
//	             the IPSecProtocol handler instead of patched in.
//	             Only Windows can actually act on it; see
//	             applyIPSecMTUOverride.
func (a *App) applyMTUOverride(cfg []byte, protocol string) []byte {
	if a == nil {
		return cfg
	}
	protocol = strings.ToLower(strings.TrimSpace(protocol))
	mtu := a.resolveMTUOverride(protocol)
	if mtu == 0 {
		// Clear any stale handler-side value so removing the override
		// in the UI actually takes effect on the next connect instead
		// of lingering for the lifetime of the process.
		if protocol == "ipsec" {
			a.applyIPSecMTUOverride(0)
		}
		return cfg
	}

	switch protocol {
	case "wireguard", "amneziawg":
		patched := patchWireGuardMTU(string(cfg), mtu)
		log.Printf("MTU override (%s): applied %d", protocol, mtu)
		return []byte(patched)
	case "openvpn":
		patched := patchOpenVpnMTU(string(cfg), mtu)
		log.Printf("MTU override (OVPN): applied tun-mtu %d", mtu)
		return []byte(patched)
	case "ipsec":
		a.applyIPSecMTUOverride(mtu)
		return cfg
	default:
		return cfg
	}
}

// applyOverrides is the single funnel every Configure call-site goes
// through. It exists so that adding a third override later means
// touching one function instead of the ~10 places that call
// Configure. Order is irrelevant — DNS patches the DNS line, MTU
// patches the MTU line, neither reads the other's output.
func (a *App) applyOverrides(cfg []byte, protocol string) []byte {
	if a == nil {
		return cfg
	}
	return a.applyMTUOverride(a.applyDnsOverride(cfg, protocol), protocol)
}

// applyIPSecMTUOverride stores the resolved MTU on the IPSecProtocol
// handler. What happens next is platform-dependent and deliberately
// honest about where it cannot work:
//
//	Windows: the connect path asks the privileged helper to run
//	         `netsh interface ipv{4,6} set subinterface ... mtu=N`
//	         on the RAS interface once rasdial has returned. RAS
//	         itself exposes no MTU property, so the interface is
//	         the only handle there is.
//
//	macOS:   IPSec runs through NEVPNManager (NEVPNProtocolIKEv2),
//	         a system-managed tunnel with no packet-tunnel provider
//	         and therefore no MTU surface at all. Not a gap in our
//	         code — Apple exposes nothing to set.
//
//	Linux:   swanctl here is policy-based IPSec; there is no tunnel
//	         interface whose MTU could be changed. The equivalent
//	         lever would be TCP MSS clamping in the iptables mangle
//	         table, which is a different mechanism with its own
//	         failure modes and is deliberately out of scope.
//
// The UI must grey the field out on the platforms that cannot honour
// it (see GetMtuOverrideSupport) — an input that silently does
// nothing is worse than no input.
func (a *App) applyIPSecMTUOverride(mtu int) {
	if a == nil || a.protocols == nil {
		return
	}
	proto, ok := a.protocols["ipsec"]
	if !ok {
		return
	}
	ipsec, ok := proto.(*IPSecProtocol)
	if !ok {
		return
	}
	ipsec.SetMTUOverride(mtu)
	if mtu > 0 {
		log.Printf("MTU override (IPSec): forwarded %d to handler", mtu)
	}
}

// patchWireGuardMTU replaces or inserts the MTU line in the
// [Interface] section. Deliberately the same shape as
// patchWireGuardDns so the two stay comparable, and the same shape as
// Android's patchWireGuardMtuOverride / iOS's applyMTUOverride for
// cross-platform parity.
func patchWireGuardMTU(content string, mtu int) string {
	newLine := fmt.Sprintf("MTU = %d", mtu)
	lines := strings.Split(content, "\n")
	interfaceStart := -1
	interfaceEnd := len(lines)
	for i, line := range lines {
		trimmed := strings.TrimSpace(line)
		if strings.EqualFold(trimmed, "[Interface]") {
			interfaceStart = i
		} else if interfaceStart >= 0 && strings.HasPrefix(trimmed, "[") {
			interfaceEnd = i
			break
		}
	}
	if interfaceStart < 0 {
		log.Println("MTU override (WG): [Interface] section not found, override skipped")
		return content
	}
	for i := interfaceStart + 1; i < interfaceEnd; i++ {
		t := strings.TrimSpace(lines[i])
		if !strings.Contains(t, "=") {
			continue
		}
		key := strings.TrimSpace(strings.SplitN(t, "=", 2)[0])
		if strings.EqualFold(key, "MTU") {
			lines[i] = newLine
			return strings.Join(lines, "\n")
		}
	}
	// No MTU line present — insert at the end of [Interface].
	out := make([]string, 0, len(lines)+1)
	out = append(out, lines[:interfaceEnd]...)
	out = append(out, newLine)
	out = append(out, lines[interfaceEnd:]...)
	return strings.Join(out, "\n")
}

// patchOpenVpnMTU pins the tunnel MTU for an OpenVPN profile.
//
// Three things have to happen, and leaving any one out makes the
// override look like it "sometimes works":
//
//  1. Strip tun-mtu / link-mtu the profile already carries. OpenVPN
//     takes the LAST occurrence of most options, so merely prepending
//     ours would lose to a tun-mtu further down the file.
//  2. pull-filter ignore "tun-mtu" — otherwise a server that pushes
//     tun-mtu overrides the local value at connect time. Same
//     mechanism the DNS override already relies on.
//  3. Emit our tun-mtu.
//
// Deliberately NO mssfix. Two reasons. Its argument changed meaning
// across OpenVPN versions (plain `mssfix N` is link-MTU based, the
// `mssfix N mtu` form that means tun-MTU only exists in 2.6+), so
// emitting it would either be wrong on old clients or a hard parse
// error on them. And it is unnecessary here: mssfix clamps MSS for
// FORWARDED traffic, while a VPN client originates its own
// connections, and for those the local TCP stack already derives MSS
// from the tun interface MTU we just set.
func patchOpenVpnMTU(content string, mtu int) string {
	lines := strings.Split(content, "\n")
	kept := make([]string, 0, len(lines))
	stripped := 0
	for _, line := range lines {
		fields := strings.Fields(strings.TrimSpace(line))
		if len(fields) > 0 {
			switch strings.ToLower(strings.TrimPrefix(fields[0], "--")) {
			case "tun-mtu", "link-mtu":
				stripped++
				continue
			}
		}
		kept = append(kept, line)
	}
	if stripped > 0 {
		log.Printf("MTU override (OVPN): stripped %d existing tun-mtu/link-mtu line(s)", stripped)
	}
	var sb strings.Builder
	sb.WriteString("pull-filter ignore \"tun-mtu\"\n")
	fmt.Fprintf(&sb, "tun-mtu %d\n", mtu)
	sb.WriteString(strings.Join(kept, "\n"))
	return sb.String()
}
