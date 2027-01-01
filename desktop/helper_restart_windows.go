//go:build windows

package main

// cmdHelperRestart: the setup program renews the Windows service.
func (h *PrivilegedHelper) cmdHelperRestart() HelperResponse {
	return HelperResponse{Error: "not supported on Windows"}
}
