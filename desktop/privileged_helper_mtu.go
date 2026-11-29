// privileged_helper_mtu.go — pins the MTU on a Windows RAS (IKEv2)
// dial-up interface.
//
// Why a helper command at all: Windows RAS has no MTU property. There
// is no Set-VpnConnection -Mtu, and the .mobileconfig / .sswan MTU
// field the other platforms honour has no equivalent on the Windows
// IKEv2 stack. The only handle is the interface itself, and changing
// an interface MTU needs administrator rights — which the app process
// does not have and deliberately never asks for (the privileged
// helper runs as LocalSystem precisely so the user never sees a UAC
// prompt mid-connect).

package main

import (
	"fmt"
	"log"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
)

// cmdSetInterfaceMTUWindows applies `netsh interface ipv{4,6} set
// subinterface "<alias>" mtu=<n> store=active` to a VPN interface.
//
// Args:
//   - interface_alias : the RAS interface name. Windows names the
//     dial-up adapter after the VPN connection, so this is the same
//     string cmdIPSecInstallWindowsRoutes receives as
//     connection_name. Validated against safeWindowsVPNName.
//   - mtu             : the value to pin, as a decimal string.
//     Range-checked against MTUMin..MTUMax here as well as app-side;
//     the helper never trusts its caller.
//
// store=active and not store=persistent, on purpose. The setting then
// lives only until the interface goes away or the machine reboots,
// which is exactly the lifetime we want: a tunnel-specific MTU must
// not survive on a physical adapter if the alias ever collides, and
// there is nothing to clean up on disconnect because the RAS
// interface itself disappears. That also means this command needs no
// counterpart — "unset" is simply not calling it on the next connect.
//
// IPv6 is attempted separately and its failure is not fatal: a v4-only
// tunnel has no IPv6 subinterface, and `netsh` returning "The filename,
// directory name, or volume label syntax is incorrect" for a missing
// address family is the normal case there, not an error worth failing
// the connect over.
func (h *PrivilegedHelper) cmdSetInterfaceMTUWindows(cmd HelperCommand) HelperResponse {
	if runtime.GOOS != "windows" {
		return HelperResponse{
			Success: true,
			Output:  "set_interface_mtu_windows: no-op on " + runtime.GOOS,
		}
	}

	alias := strings.TrimSpace(cmd.Args["interface_alias"])
	if alias == "" {
		return HelperResponse{Success: false, Error: "interface_alias required"}
	}
	if !safeWindowsVPNName.MatchString(alias) {
		return HelperResponse{Success: false, Error: "interface_alias has illegal characters"}
	}

	rawMTU := strings.TrimSpace(cmd.Args["mtu"])
	mtu, err := strconv.Atoi(rawMTU)
	if err != nil {
		return HelperResponse{Success: false, Error: fmt.Sprintf("mtu %q is not a number", rawMTU)}
	}
	if mtu < MTUMin || mtu > MTUMax {
		return HelperResponse{
			Success: false,
			Error:   fmt.Sprintf("mtu %d out of range (%d-%d)", mtu, MTUMin, MTUMax),
		}
	}

	// netsh takes the alias as a plain argument, not through a shell,
	// so exec.Command's argv handling is sufficient quoting. The
	// regex above is the actual injection guard.
	runFamily := func(family string) (string, error) {
		out, err := exec.Command(
			"netsh.exe", "interface", family, "set", "subinterface",
			alias, fmt.Sprintf("mtu=%d", mtu), "store=active",
		).CombinedOutput()
		return strings.TrimSpace(string(out)), err
	}

	v4out, v4err := runFamily("ipv4")
	if v4err != nil {
		return HelperResponse{
			Success: false,
			Error: fmt.Sprintf("netsh ipv4 set subinterface %q mtu=%d failed: %s: %v",
				alias, mtu, v4out, v4err),
		}
	}

	v6out, v6err := runFamily("ipv6")
	v6state := "ok"
	if v6err != nil {
		// Expected on a v4-only tunnel — log, don't fail.
		v6state = "skipped"
		log.Printf("set_interface_mtu_windows: ipv6 subinterface not set on %q (%s: %v) — v4-only tunnel is the normal case here",
			alias, v6out, v6err)
	}

	log.Printf("set_interface_mtu_windows: %q mtu=%d (ipv4=ok ipv6=%s)", alias, mtu, v6state)
	return HelperResponse{
		Success: true,
		Output:  fmt.Sprintf("mtu %d pinned on %q (ipv4=ok ipv6=%s)", mtu, alias, v6state),
	}
}
