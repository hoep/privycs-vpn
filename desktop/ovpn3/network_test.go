package ovpn3

import (
	"fmt"
	"strings"
	"testing"
)

func plan(t *testing.T, text string) string {
	t.Helper()
	p, err := ParsePlan(text, 0)
	if err != nil {
		t.Fatal(err)
	}
	return fmt.Sprint(p.Inside, p.Outside, p.Blocked, p.DNS, p.Search, p.Split, p.MTU)
}

func TestPlan(t *testing.T) {
	v4 := `"addresses":[{"address":"10.8.0.2","prefix":24,"ipv6":false}]`
	for _, c := range []struct{ name, in, want string }{
		{"split", `{` + v4 + `,"routes":[{"address":"10.20.3.4","prefix":16,"ipv6":false}],"dns":["10.8.0.1"],"searchDomains":["corp.example"]}`,
			"[10.8.0.0/24 10.20.0.0/16] [] [] [10.8.0.1] [corp.example] [] 1500"},
		{"all", `{` + v4 + `,"defaultRoute4":true,"excludedRoutes":[{"address":"192.0.2.9","prefix":24,"ipv6":false}],"mtu":1400}`,
			"[10.8.0.0/24 0.0.0.0/1 128.0.0.0/1] [192.0.2.0/24] [] [] [] [] 1400"},
		{"both", `{"addresses":[{"address":"10.8.0.2","prefix":32,"ipv6":false},{"address":"fd00::2","prefix":64,"ipv6":true}],"defaultRoute4":true,"defaultRoute6":true}`,
			"[fd00::/64 0.0.0.0/1 128.0.0.0/1 ::/1 8000::/1] [] [] [] [] [] 1500"},
		{"no IPv6 address", `{` + v4 + `,"defaultRoute4":true,"defaultRoute6":true,"block6":true,"routes":[{"address":"::","prefix":0,"ipv6":true}]}`,
			"[10.8.0.0/24 0.0.0.0/1 128.0.0.0/1] [] [::/1 8000::/1] [] [] [] 1500"},
	} {
		if got := plan(t, c.in); got != c.want {
			t.Errorf("%s: %s, want %s", c.name, got, c.want)
		}
	}
	if p, err := ParsePlan(`{`+v4+`,"mtu":1500}`, 1280); err != nil || p.MTU != 1280 {
		t.Errorf("own MTU: %v %v", p, err)
	}
}

// These values come from the server and end up in commands run as root.
func TestPlanRefuses(t *testing.T) {
	ok := `{"addresses":[{"address":"10.8.0.2","prefix":24,"ipv6":false}],"routes":[{"address":"10.0.0.0","prefix":8,"ipv6":false}],"dns":["10.8.0.1"],"searchDomains":["a.example"],"splitDomains":["b.example"],"mtu":1400}`
	if _, err := ParsePlan(ok, 0); err != nil {
		t.Fatal(err)
	}
	for _, r := range [][2]string{
		{`"10.8.0.1"`, `"-x"`}, {`"10.8.0.1"`, `"Empty"`}, {`"10.8.0.1"`, `"fe80::1%en0"`},
		{`"a.example"`, `"-x"`}, {`"a.example"`, `"a b"`}, {`"b.example"`, `"../../etc/x"`}, {`"b.example"`, `"a..b"`}, {`"b.example"`, `""`},
		{`"10.0.0.0"`, `"10.0.0.0;id"`}, {`"prefix":8`, `"prefix":33`}, {`"prefix":8`, `"prefix":-1`},
		{`1400`, `70000`}, {`1400`, `-5`}, {`"10.8.0.2"`, `"fd00::1"`},
	} {
		if _, err := ParsePlan(strings.Replace(ok, r[0], r[1], 1), 0); err == nil {
			t.Errorf("%s accepted", r[1])
		}
	}
	if _, err := ParsePlan(`{}`, 0); err == nil {
		t.Error("no address accepted")
	}
}
