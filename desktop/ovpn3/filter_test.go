package ovpn3

import (
	"strings"
	"testing"
)

const good = `client
dev tun
proto udp
remote vpn.example.com 1194
<connection>
remote b.example.com 443 tcp
</connection>
<ca>
-----BEGIN CERTIFICATE-----
up /not/a/directive
-----END CERTIFICATE-----
</ca>
# PRIVYCS-BYPASS: 192.0.2.0/24
pull-filter ignore "route 10.0.0.0"
route 10.0.0.0 255.0.0.0 net_gateway
`

func TestFilterKeepsOrdinaryProfiles(t *testing.T) {
	for _, core := range []bool{true, false} {
		for _, in := range []string{good, strings.ReplaceAll(good, "\n", "\r\n"), "\ufeff" + good} {
			out, dropped, err := Filter(in, Options{Core: core})
			if err != nil || len(dropped) != 0 || strings.TrimRight(out, "\n") != strings.TrimRight(good, "\n") {
				t.Fatalf("core=%v dropped=%v err=%v\n%s", core, dropped, err, out)
			}
		}
	}
}

func TestFilterDropsPrograms(t *testing.T) {
	for _, line := range []string{
		"up /tmp/x", "  up /tmp/x", "\tup\t/tmp/x", "--up /tmp/x", "up \"/bin/sh -c id\"", "\vup /tmp/x",
		"plugin /tmp/x.so", "route-up /tmp/x", "tls-verify /tmp/x", "script-security 3",
		"setenv LD_PRELOAD /tmp/x.so", "config /tmp/y", "iproute /tmp/x", "engine /tmp/x.so",
		"providers /tmp/x", "log /etc/passwd", "writepid /etc/passwd", "dns-updown /tmp/x",
		"<connection>\nup /tmp/x\n</connection>",
	} {
		for _, core := range []bool{true, false} {
			out, _, err := Filter("client\n"+line+"\nnobind\n", Options{Core: core})
			if err != nil {
				t.Errorf("%q: %v", line, err)
			}
			if strings.Contains(out, "/tmp") || strings.Contains(out, "/etc") || strings.Contains(out, "script-security") || !strings.Contains(out, "nobind") {
				t.Errorf("%q -> %q", line, out)
			}
		}
	}
}

func TestFilterRefusesDisguises(t *testing.T) {
	long := strings.Repeat("A", 300)
	for _, in := range []string{
		`"up" /tmp/x`, `'up' /tmp/x`, `\up /tmp/x`, `\ up /tmp/x`, `u\p /tmp/x`, `u"p" /tmp/x`,
		"<up>\n/tmp/x\n</up>",
		"<ca>\nx\n</ca>junk\nup /tmp/x\n<cert>\n</cert>\n</ca>", // ends at the first one for OpenVPN
		"<ca>\n" + long + "</ca>\nup /tmp/x\n</ca>",
		"<ca>\nno end",
		"ca " + long,
		"client\x00up /tmp/x",
		"<ca> x\nup /tmp/x\n</ca>",
		"</ca>",
	} {
		out, _, err := Filter(in, Options{})
		if err == nil && strings.Contains(out, "/tmp") {
			t.Errorf("%q passed as %q", in, out)
		}
	}
	// A long comment reaches OpenVPN in pieces, the next one could be a directive.
	out, _, err := Filter("#"+strings.Repeat(" ", 255)+"up /tmp/x\nclient\n", Options{})
	if err != nil || strings.Contains(out, "/tmp") {
		t.Errorf("long comment: %q %v", out, err)
	}
}

func TestFilterKeepsTrustedScript(t *testing.T) {
	keep := func(p string) bool { return p == "/etc/openvpn/update-resolv-conf" }
	in := "client\nscript-security 2\nup /etc/openvpn/update-resolv-conf\ndown \"/etc/openvpn/update-resolv-conf\"\nsetenv LD_PRELOAD /tmp/x\nroute-up /tmp/x\n"
	out, dropped, err := Filter(in, Options{KeepScript: keep})
	want := "client\nup /etc/openvpn/update-resolv-conf\ndown /etc/openvpn/update-resolv-conf\n\nscript-security 2\n"
	if err != nil || out != want || len(dropped) != 2 {
		t.Errorf("%q %v %v", out, dropped, err)
	}
	for _, line := range []string{"up \"/etc/openvpn/update-resolv-conf /tmp/x\"", "up /etc/openvpn/update-resolv-conf extra", "up /etc/openvpn/../../tmp/x"} {
		if out, _, _ := Filter(line, Options{KeepScript: keep}); strings.Contains(out, "up ") {
			t.Errorf("%q -> %q", line, out)
		}
	}
	if out, _, _ := Filter(in, Options{Core: true, KeepScript: keep}); strings.Contains(out, "update-resolv-conf") {
		t.Errorf("the core runs no scripts: %q", out)
	}
}

func TestFilterCore(t *testing.T) {
	out, _, err := Filter("topology subnet\nncp-disable\ncomp-lzo no\nuser nobody\nauth-user-pass /tmp/x\nfragment 1300\n", Options{Core: true})
	if err != nil || strings.TrimSpace(out) != "auth-user-pass\nfragment 1300" {
		t.Errorf("%q %v", out, err)
	}
	if out, _, _ := Filter("comp-lzo\n", Options{Core: true}); strings.TrimSpace(out) != "compress lzo" {
		t.Errorf("%q", out)
	}
}
