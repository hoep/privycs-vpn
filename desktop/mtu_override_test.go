package main

import (
	"strings"
	"testing"
)

func TestNormalizeMTUOverride(t *testing.T) {
	cases := []struct {
		name string
		in   map[string]int
		want map[string]int
	}{
		{"nil stays nil", nil, nil},
		{"empty stays nil", map[string]int{}, nil},
		{
			"valid values survive",
			map[string]int{"wireguard": 1380, "openvpn": 1400},
			map[string]int{"wireguard": 1380, "openvpn": 1400},
		},
		{
			"zero means cleared and is dropped",
			map[string]int{"wireguard": 1380, "ipsec": 0},
			map[string]int{"wireguard": 1380},
		},
		{
			// 1279 would break IPv6 outright (RFC 8200 minimum link
			// MTU is 1280), so we refuse rather than clamp.
			"below the IPv6 floor is dropped, not clamped",
			map[string]int{"wireguard": 1279},
			nil,
		},
		{
			"above the ethernet payload is dropped",
			map[string]int{"wireguard": 1501},
			nil,
		},
		{"exact bounds are inclusive", map[string]int{"wireguard": 1280, "openvpn": 1500},
			map[string]int{"wireguard": 1280, "openvpn": 1500}},
		{
			"unknown protocol keys cannot smuggle in",
			map[string]int{"wireguard": 1380, "sslvpn": 1400, "": 1400},
			map[string]int{"wireguard": 1380},
		},
		{
			"keys are case- and space-insensitive",
			map[string]int{" WireGuard ": 1380},
			map[string]int{"wireguard": 1380},
		},
		{
			"all four protocols are addressable",
			map[string]int{"wireguard": 1380, "amneziawg": 1320, "openvpn": 1400, "ipsec": 1360},
			map[string]int{"wireguard": 1380, "amneziawg": 1320, "openvpn": 1400, "ipsec": 1360},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := normalizeMTUOverride(tc.in)
			if len(got) != len(tc.want) {
				t.Fatalf("len mismatch: got %v want %v", got, tc.want)
			}
			for k, v := range tc.want {
				if got[k] != v {
					t.Errorf("key %q: got %d want %d", k, got[k], v)
				}
			}
		})
	}
}

func TestNormalizeMTUOverrideDoesNotMutateInput(t *testing.T) {
	in := map[string]int{"wireguard": 1380, "sslvpn": 9000}
	normalizeMTUOverride(in)
	if len(in) != 2 || in["sslvpn"] != 9000 {
		t.Fatalf("input map was mutated: %v", in)
	}
}

func TestPatchWireGuardMTUReplacesExisting(t *testing.T) {
	in := `[Interface]
PrivateKey = abc=
Address = 10.0.0.2/32
MTU = 1420
DNS = 1.1.1.1

[Peer]
PublicKey = def=
Endpoint = vpn.example.com:51820
AllowedIPs = 0.0.0.0/0
`
	out := patchWireGuardMTU(in, 1380)
	if strings.Contains(out, "MTU = 1420") {
		t.Error("old MTU line survived")
	}
	if n := strings.Count(out, "MTU = 1380"); n != 1 {
		t.Fatalf("expected exactly one new MTU line, got %d\n%s", n, out)
	}
	// The replacement must stay inside [Interface] and must not
	// disturb the peer section.
	iface := out[strings.Index(out, "[Interface]"):strings.Index(out, "[Peer]")]
	if !strings.Contains(iface, "MTU = 1380") {
		t.Error("new MTU landed outside [Interface]")
	}
	if !strings.Contains(out, "AllowedIPs = 0.0.0.0/0") {
		t.Error("peer section was damaged")
	}
}

func TestPatchWireGuardMTUInsertsWhenAbsent(t *testing.T) {
	in := `[Interface]
PrivateKey = abc=
Address = 10.0.0.2/32

[Peer]
PublicKey = def=
`
	out := patchWireGuardMTU(in, 1400)
	iface := out[strings.Index(out, "[Interface]"):strings.Index(out, "[Peer]")]
	if !strings.Contains(iface, "MTU = 1400") {
		t.Fatalf("MTU not inserted into [Interface]:\n%s", out)
	}
	if !strings.Contains(out, "PublicKey = def=") {
		t.Error("peer section lost")
	}
}

// A key that merely STARTS with the letters of another key must not be
// mistaken for it. "MTUSomething" is not "MTU".
func TestPatchWireGuardMTUMatchesWholeKeyOnly(t *testing.T) {
	in := "[Interface]\nMTUFoo = 9\nAddress = 10.0.0.2/32\n"
	out := patchWireGuardMTU(in, 1380)
	if !strings.Contains(out, "MTUFoo = 9") {
		t.Error("unrelated key starting with MTU was overwritten")
	}
	if !strings.Contains(out, "MTU = 1380") {
		t.Error("MTU line not added")
	}
}

func TestPatchWireGuardMTUNoInterfaceSection(t *testing.T) {
	in := "[Peer]\nPublicKey = def=\n"
	out := patchWireGuardMTU(in, 1380)
	if out != in {
		t.Fatalf("config without [Interface] must be returned unchanged, got:\n%s", out)
	}
}

func TestPatchOpenVpnMTUStripsAndPins(t *testing.T) {
	in := `client
dev tun
remote vpn.example.com 1194
tun-mtu 1500
link-mtu 1570
cipher AES-256-GCM
`
	out := patchOpenVpnMTU(in, 1400)
	if strings.Contains(out, "tun-mtu 1500") {
		t.Error("pre-existing tun-mtu survived — OpenVPN takes the LAST occurrence, so it would win")
	}
	if strings.Contains(out, "link-mtu") {
		t.Error("link-mtu survived")
	}
	if n := strings.Count(out, "tun-mtu 1400"); n != 1 {
		t.Fatalf("expected exactly one pinned tun-mtu, got %d\n%s", n, out)
	}
	if !strings.Contains(out, `pull-filter ignore "tun-mtu"`) {
		t.Error("pull-filter missing — a server-pushed tun-mtu would override ours")
	}
	// mssfix is deliberately NOT emitted: its argument changed meaning
	// between OpenVPN versions, and a client does not forward traffic.
	if strings.Contains(out, "mssfix") {
		t.Error("mssfix must not be emitted")
	}
	for _, keep := range []string{"client", "dev tun", "remote vpn.example.com 1194", "cipher AES-256-GCM"} {
		if !strings.Contains(out, keep) {
			t.Errorf("directive %q was lost", keep)
		}
	}
}

// Double-dash spelling is legal in an OpenVPN config file and must be
// stripped too, otherwise it would survive and win.
func TestPatchOpenVpnMTUStripsDoubleDashForm(t *testing.T) {
	out := patchOpenVpnMTU("client\n--tun-mtu 1500\n", 1380)
	if strings.Contains(out, "1500") {
		t.Errorf("--tun-mtu form not stripped:\n%s", out)
	}
}

func TestValidMTU(t *testing.T) {
	for _, v := range []int{0, -1, 1279, 1501, 9000} {
		if validMTU(v) {
			t.Errorf("%d should be rejected", v)
		}
	}
	for _, v := range []int{1280, 1380, 1500} {
		if !validMTU(v) {
			t.Errorf("%d should be accepted", v)
		}
	}
}
