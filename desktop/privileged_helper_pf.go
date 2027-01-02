package main

import (
	"fmt"
	"log"
	"net/netip"
	"os/exec"
	"regexp"
	"strings"
	"sync"
	"time"
)

// The firewall of macOS (pf). Rules in an anchor count only if the main rules
// refer to it. Those of macOS refer to "com.apple/*" and nothing else, so ours
// live below that name; anywhere else they are stored and never looked at.
const (
	pfSinkhole = "com.apple/privycs.sinkhole"
	pfIPv6     = "com.apple/privycs.ipv6"
)

// Where older versions put them, without any effect.
var pfOldAnchors = []string{"com.privycs/sinkhole", "privycs-v6-killswitch", "privycs_ks"}

// An address from the local network has to be renewed, or there is no network
// to connect with afterwards.
const pfAlways = `pass quick on lo0 all
pass out quick inet proto udp from any port 68 to any port 67
pass in quick inet proto udp from any port 67 to any port 68
pass out quick inet6 proto udp from any port 546 to any port 547
pass in quick inet6 proto udp from any port 547 to any port 546
`

const pfSinkholeRules = pfAlways + "block drop quick all\n"

// pfIPv6Rules block IPv6 outside of the tunnel. The local network stays, and so
// do the servers of a tunnel that itself runs over IPv6.
func pfIPv6Rules(servers []string) string {
	rules := pfAlways + `pass out quick inet6 to fe80::/10
pass out quick inet6 to ff02::/16
pass out quick inet6 proto icmp6 all icmp6-type { neighbrsol, neighbradv, routersol }
pass out quick inet6 proto esp all
pass out quick inet6 proto udp from any to any port { 500, 4500 }
`
	for _, s := range servers {
		if ip, err := netip.ParseAddr(s); err == nil && ip.Is6() && ip.Zone() == "" {
			rules += "pass out quick inet6 to " + ip.String() + "\n"
		}
	}
	return rules + "block drop out quick inet6 all\n"
}

// pfBlocks keeps rules in place until they are released.
type pfBlocks struct {
	mu     sync.Mutex
	rules  map[string]string // anchor -> rules
	token  string            // pf stays on as long as somebody holds one
	stop   chan struct{}
	runner func(stdin string, args ...string) (string, error) // pfctl
}

var pf = pfBlocks{runner: runPfctl}

func runPfctl(stdin string, args ...string) (string, error) {
	c := exec.Command("/sbin/pfctl", args...)
	c.Stdin = strings.NewReader(stdin)
	out, err := c.CombinedOutput()
	if err != nil {
		return string(out), fmt.Errorf("pfctl %s: %v: %s", strings.Join(args, " "), err, strings.TrimSpace(string(out)))
	}
	return string(out), nil
}

var pfToken = regexp.MustCompile(`Token : (\d+)`)

func (b *pfBlocks) engage(anchor, rules string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if err := b.load(anchor, rules); err != nil {
		b.runner("", "-a", anchor, "-F", "rules")
		b.letGo()
		return err
	}
	if b.rules == nil {
		b.rules = map[string]string{}
	}
	b.rules[anchor] = rules
	if b.stop == nil {
		b.stop = make(chan struct{})
		go b.guard(b.stop)
	}
	return nil
}

// load puts the rules in place and makes sure that they count.
func (b *pfBlocks) load(anchor, rules string) error {
	if b.token == "" {
		out, err := b.runner("", "-E")
		if err != nil {
			return err
		}
		if m := pfToken.FindStringSubmatch(out); m != nil {
			b.token = m[1]
		}
	}
	if _, err := b.runner(rules, "-a", anchor, "-f", "-"); err != nil {
		return err
	}
	if !b.active(anchor) {
		return fmt.Errorf("the firewall of this Mac does not use the rules; /etc/pf.conf has been changed")
	}
	// What was allowed before would go on otherwise.
	b.runner("", "-F", "states")
	return nil
}

func (b *pfBlocks) active(anchor string) bool {
	info, err := b.runner("", "-s", "info")
	if err != nil || !strings.Contains(info, "Status: Enabled") {
		return false
	}
	main, err := b.runner("", "-s", "rules")
	if err != nil || !strings.Contains(main, `anchor "com.apple/*"`) {
		return false
	}
	ours, err := b.runner("", "-a", anchor, "-s", "rules")
	return err == nil && strings.Contains(ours, "block drop")
}

// guard notices when another program or macOS itself has dropped the rules.
func (b *pfBlocks) guard(stop chan struct{}) {
	tick := time.NewTicker(5 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-stop:
			return
		case <-tick.C:
		}
		b.mu.Lock()
		if b.stop == stop {
			for anchor, rules := range b.rules {
				if b.active(anchor) {
					continue
				}
				b.token = "" // it has been switched off, so ours is void
				err := b.load(anchor, rules)
				log.Printf("Firewall: rules %s were gone, loaded again: %v", anchor, err)
			}
		}
		b.mu.Unlock()
	}
}

func (b *pfBlocks) release(anchor string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	// Also after a restart of the helper, which then knows of no rules.
	_, err := b.runner("", "-a", anchor, "-F", "rules")
	for _, old := range pfOldAnchors {
		b.runner("", "-a", old, "-F", "rules")
	}
	delete(b.rules, anchor)
	b.letGo()
	return err
}

func (b *pfBlocks) letGo() {
	if len(b.rules) > 0 {
		return
	}
	if b.stop != nil {
		close(b.stop)
		b.stop = nil
	}
	if b.token != "" {
		b.runner("", "-X", b.token)
		b.token = ""
	}
}
