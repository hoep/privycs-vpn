package main

import (
	"encoding/json"
	"os"
	"strconv"

	"github.com/hoep/privycs/desktop/ovpn3"
)

// ovpnTunnels is the helper's side of OpenVPN on the built-in core.
type ovpnTunnels struct{ m *ovpn3.Manager }

func (t *ovpnTunnels) prepare() {
	// A tunnel ends with the helper that started it, but after a crash or a
	// power cut nobody has put the DNS servers back.
	ovpn3.CleanUp()
	program, err := os.Executable()
	if err != nil {
		program = os.Args[0]
	}
	t.m = ovpn3.NewManager(program)
}

func (t *ovpnTunnels) handle(cmd HelperCommand) HelperResponse {
	if t.m == nil || !ovpn3.Available {
		return HelperResponse{Error: "this program was built without OpenVPN"}
	}
	switch cmd.Action {
	case "ovpn_up":
		mtu, _ := strconv.Atoi(cmd.Args["mtu"])
		err := t.m.Up(cmd.Args["name"], ovpn3.Job{
			Profile:  cmd.Args["profile"],
			Login:    cmd.Args["login"] == "yes",
			Username: cmd.Args["username"],
			Password: cmd.Args["password"],
			MTU:      mtu,
			Version:  "PrivycsVPN " + AppVersion,
		})
		if err != nil {
			return HelperResponse{Error: err.Error()}
		}
	case "ovpn_down":
		t.m.Down()
	case "ovpn_status":
		b, _ := json.Marshal(t.m.Status())
		// Not as Output: the helper logs that, and the app asks all the time.
		return HelperResponse{Success: true, Status: b}
	}
	return HelperResponse{Success: true}
}

// tunnelServers are the servers of the tunnels this helper runs. Only those
// with an IPv6 address matter, see pfIPv6Rules.
func (h *PrivilegedHelper) tunnelServers() []string {
	var all []string
	wgDarwinTunnelsMu.Lock()
	for _, t := range wgDarwinTunnels {
		all = append(all, t.endpointBypassV6)
	}
	wgDarwinTunnelsMu.Unlock()
	awgDarwinTunnelsMu.Lock()
	for _, t := range awgDarwinTunnels {
		all = append(all, t.server)
	}
	awgDarwinTunnelsMu.Unlock()
	if h.ovpn.m != nil {
		all = append(all, h.ovpn.m.Servers()...)
	}
	return all
}
