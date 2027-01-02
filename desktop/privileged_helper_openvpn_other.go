//go:build !darwin

package main

// Windows and Linux use the OpenVPN program of the system.
type ovpnTunnels struct{}

func (*ovpnTunnels) prepare() {}
func (*ovpnTunnels) handle(HelperCommand) HelperResponse {
	return HelperResponse{Error: "not on this system"}
}

// tunnelServers is only needed on macOS.
func (h *PrivilegedHelper) tunnelServers() []string { return nil }
