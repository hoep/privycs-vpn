package main

import "testing"

// The Connect screen names the server as the profile does, also once wg knows
// the address it was resolved to.
func TestStatusKeepsHostNameOfProfile(t *testing.T) {
	outputs := map[string]string{
		"wg show": "interface: wg0\n\npeer: abc\n  endpoint: 192.0.2.1:51820\n  latest handshake: 5 seconds ago\n  transfer: 1.00 KiB received, 2.00 KiB sent\n",
		"uapi":    "public_key=abc\nendpoint=192.0.2.1:51820\nrx_bytes=1024\ntx_bytes=2048\n",
	}
	for name, output := range outputs {
		for known, want := range map[string]string{"vpn.example.com:51820": "vpn.example.com:51820", "": "192.0.2.1:51820"} {
			status := ProtocolStatus{ServerAddress: known}
			(&WireGuardProtocol{}).parseWgShowOutput(output, &status)
			if status.ServerAddress != want {
				t.Errorf("%s, profile %q: got %q, want %q", name, known, status.ServerAddress, want)
			}
			if status.BytesRx != 1024 || status.BytesTx != 2048 {
				t.Errorf("%s: traffic %d/%d", name, status.BytesRx, status.BytesTx)
			}
		}
	}
}
