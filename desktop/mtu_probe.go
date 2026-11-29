// mtu_probe.go — "Detect MTU": find the largest packet that survives
// the live tunnel, by binary search with the Don't-Fragment bit set.
//
// This is the part that makes the MTU field usable by someone who
// does not know that WireGuard costs 60 to 80 bytes. The user
// connects, presses one button, and gets a number they can keep.
//
// The method is the classic one: send an ICMP echo of a known size
// with DF set, and let the path tell us whether it fits. Because the
// tunnel carries the default route while connected, the echo travels
// through it, so what we measure is the tunnel's usable MTU and not
// the physical link's.
//
// We shell out to the system `ping` rather than opening a raw socket
// on purpose. A raw ICMP socket needs CAP_NET_RAW / administrator
// rights, and routing this through the privileged helper for a
// diagnostic the user triggered by hand would be a poor trade. The
// stock ping binary is setuid / capability-endowed on every platform
// we ship to, so an unprivileged exec gets the same answer.

package main

import (
	"context"
	"fmt"
	"log"
	"net"
	"os/exec"
	"runtime"
	"strings"
	"time"
)

// ICMP echo overhead: 20 bytes of IPv4 header plus 8 bytes of ICMP
// header sit in front of the payload we control, so the on-the-wire
// packet size — which is what the MTU limits — is payload + 28.
const icmpV4Overhead = 28

// mtuProbePacketTimeout is the per-packet wait. Two packets per probe
// step (see mtuProbePingCount) give a dropped-packet retry without a
// second process spawn; a lost echo would otherwise read as "too
// big" and silently drag the result down.
const (
	mtuProbePacketTimeout = 1 * time.Second
	mtuProbePingCount     = 2
	mtuProbeTotalBudget   = 90 * time.Second
)

// MTUProbeResult is what the UI gets back. Reason carries a stable
// English key, never a sentence — the frontend translates it, in line
// with the backend-emits-keys convention.
type MTUProbeResult struct {
	Success bool `json:"success"`
	// MTU is the largest working value found, ready to be written
	// straight into the override field. 0 when Success is false.
	MTU int `json:"mtu"`
	// Protocol the measurement applies to — the probe runs against
	// whatever tunnel is live, and an MTU is only meaningful together
	// with the encapsulation it was measured through.
	Protocol string `json:"protocol"`
	Target   string `json:"target"`
	// LimitedByInterface is true when the search hit the current
	// tunnel interface's own MTU rather than a limit of the path. The
	// honest reading is then "this value works, and the path may well
	// carry more" — to find the real ceiling the user has to raise the
	// MTU first and probe again. Worth saying out loud in the UI
	// instead of presenting a floor as a maximum.
	LimitedByInterface bool `json:"limited_by_interface"`
	// Probes counts ping invocations, purely for the log/diagnostics.
	Probes int    `json:"probes"`
	Reason string `json:"reason"`
}

// ProbeMTU measures the live tunnel's usable MTU. Requires a
// connected tunnel: with no tunnel up the echo would travel over the
// physical link and return a number that has nothing to do with the
// VPN.
//
// Bound to the frontend; safe to call concurrently with everything
// else (it only reads App state, under the read lock, and then works
// on local copies).
func (a *App) ProbeMTU() MTUProbeResult {
	a.mu.RLock()
	connected := a.connected
	protocol := a.activeProtocol
	target := strings.TrimSpace(a.settings.TunnelHealthTarget)
	var tunIface string
	if proto, ok := a.protocols[protocol]; ok {
		if ipsecProto, isIPSec := proto.(*IPSecProtocol); isIPSec {
			tunIface = ipsecProto.TunnelInterfaceName()
		}
	}
	a.mu.RUnlock()

	res := MTUProbeResult{Protocol: protocol}

	if !connected {
		res.Reason = "mtu_probe_not_connected"
		return res
	}
	if target == "" {
		// Same default the tunnel-health monitor uses, so the probe
		// measures the path the health check already relies on.
		target = "1.1.1.1"
	}
	res.Target = target
	if net.ParseIP(target) == nil {
		// A hostname would make us measure DNS as well as MTU, and a
		// resolver failure would read as "no response". Refuse.
		res.Reason = "mtu_probe_target_not_ip"
		return res
	}
	if _, err := exec.LookPath(mtuProbePingBinary()); err != nil {
		res.Reason = "mtu_probe_tool_missing"
		log.Printf("MTU probe: %s not found: %v", mtuProbePingBinary(), err)
		return res
	}

	ctx, cancel := context.WithTimeout(context.Background(), mtuProbeTotalBudget)
	defer cancel()

	loPayload := MTUMin - icmpV4Overhead
	hiPayload := MTUMax - icmpV4Overhead

	// Floor check first. If the smallest packet IPv6 even permits does
	// not come back, there is nothing to bisect — the target is
	// unreachable, ICMP is filtered, or the tunnel is not actually
	// passing traffic. Reporting that is far more useful than
	// returning 1280 and letting the user pin a value we never
	// verified.
	ok, localErr := mtuProbePing(ctx, target, loPayload)
	res.Probes++
	if !ok {
		if localErr {
			res.Reason = "mtu_probe_below_interface_mtu"
		} else {
			res.Reason = "mtu_probe_no_response"
		}
		log.Printf("MTU probe: floor %d (payload %d) failed — giving up (local-error=%v)",
			MTUMin, loPayload, localErr)
		return res
	}

	best := loPayload
	lo, hi := loPayload+1, hiPayload
	for lo <= hi {
		if ctx.Err() != nil {
			// Budget exhausted. We still have a verified value, so
			// return it rather than nothing — it is a true lower
			// bound, just possibly not the maximum.
			log.Printf("MTU probe: time budget exhausted after %d probes, reporting verified %d",
				res.Probes, best+icmpV4Overhead)
			break
		}
		mid := lo + (hi-lo)/2
		ok, _ := mtuProbePing(ctx, target, mid)
		res.Probes++
		if ok {
			best = mid
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}

	res.Success = true
	res.MTU = best + icmpV4Overhead
	res.Reason = "mtu_probe_ok"

	// Did we measure the path, or just the interface we are sitting
	// on? If the answer equals the tunnel interface's own MTU, it is
	// the latter.
	if ifMTU := tunnelInterfaceMTU(tunIface); ifMTU > 0 && res.MTU >= ifMTU {
		res.LimitedByInterface = true
		res.Reason = "mtu_probe_limited_by_interface"
	}

	log.Printf("MTU probe: protocol=%s target=%s result=%d probes=%d limited-by-interface=%v",
		protocol, target, res.MTU, res.Probes, res.LimitedByInterface)
	return res
}

// mtuProbePingBinary is the executable name per platform.
func mtuProbePingBinary() string {
	if runtime.GOOS == "windows" {
		return "ping.exe"
	}
	return "ping"
}

// mtuProbePing sends DF-set echoes of the given payload size and
// reports whether any came back. The second return value is true when
// the failure came from the LOCAL stack refusing to emit a packet
// larger than the outgoing interface's MTU, as opposed to the path
// dropping it — the distinction tells the caller whether it measured
// the tunnel or the network beyond it.
func mtuProbePing(ctx context.Context, target string, payload int) (ok bool, localErr bool) {
	var args []string
	switch runtime.GOOS {
	case "windows":
		// -f sets Don't-Fragment, -l the payload, -w the per-reply
		// wait in milliseconds.
		args = []string{
			"-f",
			"-n", fmt.Sprintf("%d", mtuProbePingCount),
			"-w", fmt.Sprintf("%d", mtuProbePacketTimeout.Milliseconds()),
			"-l", fmt.Sprintf("%d", payload),
			target,
		}
	case "darwin":
		// -D sets Don't-Fragment; -t is a total deadline in seconds,
		// so it has to cover every packet, not one.
		args = []string{
			"-D",
			"-c", fmt.Sprintf("%d", mtuProbePingCount),
			"-t", fmt.Sprintf("%d", int(mtuProbePacketTimeout.Seconds())*mtuProbePingCount+1),
			"-s", fmt.Sprintf("%d", payload),
			target,
		}
	default:
		// Linux: -M do is "prohibit fragmentation", -W the per-reply
		// timeout in seconds.
		args = []string{
			"-M", "do",
			"-c", fmt.Sprintf("%d", mtuProbePingCount),
			"-W", fmt.Sprintf("%d", int(mtuProbePacketTimeout.Seconds())),
			"-s", fmt.Sprintf("%d", payload),
			target,
		}
	}

	cmd := exec.CommandContext(ctx, mtuProbePingBinary(), args...)
	hideWindow(cmd)
	out, err := cmd.CombinedOutput()
	text := string(out)
	lower := strings.ToLower(text)

	// "Message too long" / "local error" is the kernel refusing to
	// send, i.e. payload > outgoing interface MTU. Locale-dependent
	// on paper, but both strings come from strerror(EMSGSIZE) and
	// ping's own C literal, which are untranslated in every build we
	// have seen. Treated as a hint only — never as the sole basis for
	// a result.
	localErr = strings.Contains(lower, "message too long") ||
		strings.Contains(lower, "local error")

	// Success needs the exit status AND a reply marker. Exit status
	// alone is not enough: some ping builds exit 0 while reporting
	// zero received. The markers are deliberately the
	// locale-independent ones — Windows prints "TTL=" verbatim in
	// every language, and the BSD/Linux "bytes from" line is not
	// translated either.
	replied := strings.Contains(lower, "ttl=") || strings.Contains(lower, "bytes from")
	ok = err == nil && replied
	return ok, localErr
}

// tunnelInterfaceMTU reads the MTU the OS reports for the tunnel
// interface, or 0 when it cannot be determined. Best-effort: used
// only to decide whether the probe result is the path's limit or the
// interface's, and a 0 simply means we do not claim either way.
//
// hint is the adapter name when the protocol handler knows it (IPSec
// does). Otherwise we look for the conventional tunnel interface
// names, newest-looking first, which covers wg-quick's wg*, the
// in-process wireguard-go utun* on macOS, and tun* for OpenVPN.
func tunnelInterfaceMTU(hint string) int {
	if hint != "" {
		if iface, err := net.InterfaceByName(hint); err == nil && iface.MTU > 0 {
			return iface.MTU
		}
	}
	ifaces, err := net.Interfaces()
	if err != nil {
		return 0
	}
	best := 0
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 {
			continue
		}
		name := strings.ToLower(iface.Name)
		isTun := strings.HasPrefix(name, "wg") ||
			strings.HasPrefix(name, "awg") ||
			strings.HasPrefix(name, "utun") ||
			strings.HasPrefix(name, "tun") ||
			strings.HasPrefix(name, "ipsec")
		if !isTun || iface.MTU <= 0 {
			continue
		}
		// A machine can carry several utun devices (macOS creates them
		// for other services too). The tunnel we care about is the one
		// actually carrying traffic, and we cannot tell from here —
		// so take the smallest, which is the conservative reading:
		// claiming "limited by interface" when we are not sure merely
		// adds a hint in the UI, while missing it would present a
		// floor as a ceiling.
		if best == 0 || iface.MTU < best {
			best = iface.MTU
		}
	}
	return best
}
