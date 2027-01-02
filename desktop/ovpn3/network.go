package ovpn3

import (
	"encoding/json"
	"fmt"
	"net/netip"
	"regexp"
)

// Address as reported by ThirdParty/OpenVPNCore.
type Address struct {
	Address string `json:"address"`
	Prefix  int    `json:"prefix"`
	IPv6    bool   `json:"ipv6"`
}

// Network is what the server wants the tunnel interface to look like.
type Network struct {
	Remote        string    `json:"remote"`
	Addresses     []Address `json:"addresses"`
	Routes        []Address `json:"routes"`
	Excluded      []Address `json:"excludedRoutes"`
	Default4      bool      `json:"defaultRoute4"`
	Default6      bool      `json:"defaultRoute6"`
	Block4        bool      `json:"block4"`
	Block6        bool      `json:"block6"`
	DNS           []string  `json:"dns"`
	SearchDomains []string  `json:"searchDomains"`
	SplitDomains  []string  `json:"splitDomains"`
	MTU           int       `json:"mtu"`
}

// Plan is what has to be done on this computer, all of it checked: these
// values come from the server and end up in commands run as root.
type Plan struct {
	Addresses []netip.Prefix
	Inside    []netip.Prefix // into the tunnel
	Outside   []netip.Prefix // around it
	Blocked   []netip.Prefix // neither
	DNS       []string
	Search    []string
	Split     []string // only these domains are asked there
	MTU       int
}

var domainName = regexp.MustCompile(`^[A-Za-z0-9_]([A-Za-z0-9_-]*[A-Za-z0-9_])?(\.[A-Za-z0-9_]([A-Za-z0-9_-]*[A-Za-z0-9_])?)*$`)

func prefixes(in []Address) ([]netip.Prefix, error) {
	var out []netip.Prefix
	for _, a := range in {
		ip, err := netip.ParseAddr(a.Address)
		if err != nil || ip.Zone() != "" || ip.Is6() != a.IPv6 {
			return nil, fmt.Errorf("unusable address %q", a.Address)
		}
		p := netip.PrefixFrom(ip, a.Prefix)
		if !p.IsValid() {
			return nil, fmt.Errorf("unusable address %s/%d", a.Address, a.Prefix)
		}
		out = append(out, p)
	}
	return out, nil
}

// halves of the whole address space: more specific than the default route, so
// that one can stay as it is.
func halves(v6 bool) []netip.Prefix {
	if v6 {
		return []netip.Prefix{netip.MustParsePrefix("::/1"), netip.MustParsePrefix("8000::/1")}
	}
	return []netip.Prefix{netip.MustParsePrefix("0.0.0.0/1"), netip.MustParsePrefix("128.0.0.0/1")}
}

// ParsePlan reads the settings of the core. mtu overrides the server's if set.
func ParsePlan(text string, mtu int) (*Plan, error) {
	var n Network
	if err := json.Unmarshal([]byte(text), &n); err != nil {
		return nil, err
	}
	p := &Plan{MTU: n.MTU}
	if mtu > 0 {
		p.MTU = mtu
	}
	if p.MTU == 0 {
		p.MTU = 1500
	}
	if p.MTU < 576 || p.MTU > 9000 {
		return nil, fmt.Errorf("unusable MTU %d", p.MTU)
	}
	var err error
	if p.Addresses, err = prefixes(n.Addresses); err != nil {
		return nil, err
	}
	if len(p.Addresses) == 0 {
		return nil, fmt.Errorf("the server gave no address")
	}
	routes, err := prefixes(n.Routes)
	if err != nil {
		return nil, err
	}
	if p.Outside, err = prefixes(n.Excluded); err != nil {
		return nil, err
	}
	for i := range p.Outside {
		p.Outside[i] = p.Outside[i].Masked()
	}

	seen := map[netip.Prefix]bool{}
	has := map[bool]bool{} // IPv6 or not -> there is an address
	inside := func(r netip.Prefix) {
		if r = r.Masked(); !seen[r] {
			seen[r] = true
			p.Inside = append(p.Inside, r)
		}
	}
	for _, a := range p.Addresses {
		has[a.Addr().Is6()] = true
		if !a.IsSingleIP() {
			inside(a)
		}
	}
	for _, v6 := range []bool{false, true} {
		all, block := n.Default4, n.Block4
		if v6 {
			all, block = n.Default6, n.Block6
		}
		if !has[v6] {
			if block {
				p.Blocked = append(p.Blocked, halves(v6)...)
			}
			continue
		}
		if all {
			for _, h := range halves(v6) {
				inside(h)
			}
		}
		for _, r := range routes {
			if r.Addr().Is6() != v6 {
				continue
			}
			if r.Bits() == 0 {
				for _, h := range halves(v6) {
					inside(h)
				}
			} else {
				inside(r)
			}
		}
	}

	for _, d := range n.DNS {
		ip, err := netip.ParseAddr(d)
		if err != nil || ip.Zone() != "" {
			return nil, fmt.Errorf("unusable DNS server %q", d)
		}
		p.DNS = append(p.DNS, ip.String())
	}
	for _, list := range []struct {
		from []string
		to   *[]string
	}{{n.SearchDomains, &p.Search}, {n.SplitDomains, &p.Split}} {
		for _, d := range list.from {
			if len(d) > 253 || !domainName.MatchString(d) {
				return nil, fmt.Errorf("unusable domain %q", d)
			}
			*list.to = append(*list.to, d)
		}
	}
	return p, nil
}
