package ovpn3

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"time"

	"golang.org/x/sys/unix"
)

// What has been changed on this Mac, kept on disk so that the helper can undo
// it when the worker could not. Routes into the tunnel go with its interface.
type changes struct {
	Routes    []string            `json:"routes"` // around the tunnel, or blocked
	DNS       []string            `json:"dns"`    // what we have set
	Search    []string            `json:"search"`
	OldDNS    map[string][]string `json:"old_dns"` // per network service
	OldSearch map[string][]string `json:"old_search"`
	Resolvers []string            `json:"resolvers"`
	Scoped    map[string]exit     `json:"scoped"` // by address family, see scope
}

var changesFile = "/var/run/privycs-openvpn.json" // only root can write there

type mac struct {
	mu      sync.Mutex
	changes changes
	outside []netip.Prefix
}

func newMac() *mac { return &mac{} }

func run(name string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	b, err := exec.CommandContext(ctx, name, args...).CombinedOutput()
	out := strings.TrimSpace(string(b))
	if err != nil {
		return out, fmt.Errorf("%s %s: %v: %s", filepath.Base(name), strings.Join(args, " "), err, out)
	}
	return out, nil
}

// route reports failures itself but may still exit with 0.
func route(args ...string) error {
	out, err := run("/sbin/route", append([]string{"-n"}, args...)...)
	if err == nil && strings.Contains(out, "writing to routing socket") {
		err = fmt.Errorf("route %s: %s", strings.Join(args, " "), out)
	}
	return err
}

func family(p netip.Prefix) string {
	if p.Addr().Is6() {
		return "-inet6"
	}
	return "-inet"
}

// open creates the tunnel interface and sets everything up, or nothing.
func (m *mac) open(p *Plan) (int, string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.reset() // the settings of an earlier connection
	fd, name, err := newInterface()
	if err != nil {
		return -1, "", fmt.Errorf("tunnel interface: %w", err)
	}
	if err := m.configure(name, p); err != nil {
		unix.Close(fd)
		m.reset()
		return -1, "", err
	}
	return fd, name, nil
}

func newInterface() (int, string, error) {
	fd, err := unix.Socket(unix.AF_SYSTEM, unix.SOCK_DGRAM, 2 /* SYSPROTO_CONTROL */)
	if err != nil {
		return -1, "", err
	}
	unix.CloseOnExec(fd)
	info := &unix.CtlInfo{}
	copy(info.Name[:], "com.apple.net.utun_control")
	if err = unix.IoctlCtlInfo(fd, info); err == nil {
		err = unix.Connect(fd, &unix.SockaddrCtl{ID: info.Id, Unit: 0}) // 0: the next free one
	}
	var name string
	if err == nil {
		name, err = unix.GetsockoptString(fd, 2 /* SYSPROTO_CONTROL */, 2 /* UTUN_OPT_IFNAME */)
	}
	if err == nil {
		err = unix.SetNonblock(fd, true)
	}
	if err != nil {
		unix.Close(fd)
		return -1, "", err
	}
	return fd, name, nil
}

func (m *mac) configure(name string, p *Plan) error {
	for _, a := range p.Addresses {
		args := []string{name, "inet", a.String(), a.Addr().String(), "alias"}
		if a.Addr().Is6() {
			args = []string{name, "inet6", a.String(), "alias"}
		}
		if _, err := run("/sbin/ifconfig", args...); err != nil {
			return err
		}
	}
	if _, err := run("/sbin/ifconfig", name, "mtu", fmt.Sprint(p.MTU), "up"); err != nil {
		return err
	}

	// First what stays outside, then what goes in.
	m.outside = p.Outside
	if err := m.around(); err != nil {
		return err
	}
	for _, r := range p.Blocked {
		if err := m.remember(r, "::1", "-reject"); err != nil {
			return err
		}
	}
	for _, r := range p.Inside {
		if err := route("add", family(r), r.String(), "-interface", name); err != nil {
			// With half of the addresses outside the connection must not count
			// as established; one network may be in use already.
			if r.Bits() == 1 {
				return err
			}
			log.Printf("OpenVPN: %v", err)
		}
	}
	return m.setDNS(p)
}

// remember adds a route that does not go away with the interface.
func (m *mac) remember(r netip.Prefix, to ...string) error {
	m.changes.Routes = append(m.changes.Routes, r.String())
	if err := m.save(); err != nil {
		return err
	}
	return route(append([]string{"add", family(r), r.String()}, to...)...)
}

// around sends the excluded networks past the tunnel.
func (m *mac) around() error {
	for _, r := range m.outside {
		via := defaultRoute(r.Addr().Is6())
		to := []string{via.Gateway}
		if via.Gateway == "" {
			if via.Name == "" {
				continue // this network has no such addresses
			}
			to = []string{"-interface", via.Name}
		}
		// It may be the local network, which has a route already.
		if err := m.remember(r, to...); err != nil {
			log.Printf("OpenVPN: %v", err)
		}
	}
	return nil
}

func (m *mac) setDNS(p *Plan) error {
	if len(p.DNS) == 0 {
		return nil
	}
	if len(p.Split) > 0 {
		if err := os.MkdirAll("/etc/resolver", 0o755); err != nil {
			return err
		}
		text := "# Privycs VPN\n"
		for _, d := range p.DNS {
			text += "nameserver " + d + "\n"
		}
		for _, d := range p.Split {
			file := "/etc/resolver/" + d
			if _, err := os.Lstat(file); err == nil {
				log.Printf("OpenVPN: %s exists, left alone", file)
				continue
			}
			m.changes.Resolvers = append(m.changes.Resolvers, file)
			if err := m.save(); err != nil {
				return err
			}
			if err := os.WriteFile(file, []byte(text), 0o644); err != nil {
				return err
			}
		}
		return nil
	}
	m.changes.DNS, m.changes.Search = p.DNS, p.Search
	m.changes.OldDNS, m.changes.OldSearch = map[string][]string{}, map[string][]string{}
	services := networkServices()
	for _, s := range services {
		m.changes.OldDNS[s] = networksetupGet("-getdnsservers", s)
		m.changes.OldSearch[s] = networksetupGet("-getsearchdomains", s)
	}
	if err := m.save(); err != nil {
		return err
	}
	done := 0
	for _, s := range services {
		if err := networksetupSet("-setdnsservers", s, p.DNS); err != nil {
			log.Printf("OpenVPN: %v", err) // some services take none
			continue
		}
		done++
		if len(p.Search) > 0 {
			networksetupSet("-setsearchdomains", s, p.Search)
		}
	}
	if done == 0 {
		return errors.New("the DNS server could not be set")
	}
	return nil
}

func (m *mac) save() error {
	b, err := json.Marshal(m.changes)
	if err != nil {
		return err
	}
	tmp := changesFile + ".new"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, changesFile)
}

// reset undoes the settings of the tunnel, not the way to the server.
func (m *mac) reset() {
	scoped := m.changes.Scoped
	m.changes.Scoped = nil
	undo(m.changes)
	m.changes, m.outside = changes{Scoped: scoped}, nil
	if len(scoped) > 0 {
		if err := m.save(); err != nil {
			log.Printf("OpenVPN: %v", err)
		}
	}
}

// scope gives the real network a default route of its own. Ours are more
// specific than the one of the system, and a socket bound to an interface does
// not fall back to a wider route: it would find the network unreachable.
func (m *mac) scope(family string, e exit) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	old, had := m.changes.Scoped[family]
	if had && old == e {
		return nil
	}
	if had {
		unscope(family, old)
		delete(m.changes.Scoped, family)
	}
	to := []string{e.Gateway}
	if e.Gateway == "" {
		to = []string{"-interface", e.Name}
	}
	err := route(append([]string{"add", "-ifscope", e.Name, family, "default"}, to...)...)
	if err != nil {
		if strings.Contains(err.Error(), "File exists") {
			return nil // macOS has made one, which is not ours to remove
		}
		return err
	}
	if m.changes.Scoped == nil {
		m.changes.Scoped = map[string]exit{}
	}
	m.changes.Scoped[family] = e
	return m.save()
}

func unscope(family string, e exit) {
	route("delete", "-ifscope", e.Name, family, "default")
}

func (m *mac) close() {
	m.mu.Lock()
	defer m.mu.Unlock()
	undo(m.changes)
	m.changes, m.outside = changes{}, nil
}

// CleanUp undoes what a worker has left behind.
func CleanUp() {
	b, err := os.ReadFile(changesFile)
	if err != nil {
		return
	}
	var c changes
	if json.Unmarshal(b, &c) == nil {
		log.Printf("OpenVPN: cleaning up after a tunnel that ended unexpectedly")
		undo(c)
	}
	os.Remove(changesFile)
}

func undo(c changes) {
	for family, e := range c.Scoped {
		unscope(family, e)
	}
	for _, r := range c.Routes {
		if p, err := netip.ParsePrefix(r); err == nil {
			route("delete", family(p), r)
		}
	}
	for _, f := range c.Resolvers {
		if filepath.Dir(f) == "/etc/resolver" {
			os.Remove(f)
		}
	}
	// Somebody else may have changed them since.
	for s, old := range c.OldDNS {
		if reflect.DeepEqual(networksetupGet("-getdnsservers", s), c.DNS) {
			networksetupSet("-setdnsservers", s, old)
		}
	}
	for s, old := range c.OldSearch {
		if len(c.Search) > 0 && reflect.DeepEqual(networksetupGet("-getsearchdomains", s), c.Search) {
			networksetupSet("-setsearchdomains", s, old)
		}
	}
	os.Remove(changesFile)
}

func networkServices() []string {
	out, err := run("/usr/sbin/networksetup", "-listallnetworkservices")
	if err != nil {
		return nil
	}
	var found []string
	for _, line := range strings.Split(out, "\n")[1:] { // the first is an explanation
		if line = strings.TrimSpace(line); line != "" && !strings.HasPrefix(line, "*") {
			found = append(found, line)
		}
	}
	return found
}

func networksetupGet(what, service string) []string {
	out, err := run("/usr/sbin/networksetup", what, service)
	if err != nil || strings.Contains(out, "aren't any") {
		return nil
	}
	return strings.Fields(out)
}

func networksetupSet(what, service string, values []string) error {
	if len(values) == 0 {
		values = []string{"Empty"}
	}
	_, err := run("/usr/sbin/networksetup", append([]string{what, service}, values...)...)
	return err
}

type exit struct {
	Name    string `json:"name"`
	Gateway string `json:"gateway"`
}

// defaultRoute is the way out of this Mac. Ours are two halves, so the default
// route stays what it was.
func defaultRoute(ipv6 bool) exit {
	args := []string{"-n", "get", "default"}
	if ipv6 {
		args = []string{"-n", "get", "-inet6", "default"}
	}
	out, err := run("/sbin/route", args...)
	if err != nil {
		return exit{}
	}
	var e exit
	for _, line := range strings.Split(out, "\n") {
		key, value, _ := strings.Cut(strings.TrimSpace(line), ": ")
		switch key {
		case "interface":
			e.Name = value
		case "gateway":
			if ip, err := netip.ParseAddr(value); err == nil {
				e.Gateway = ip.String()
			}
		}
	}
	return e
}

// protect binds the connection to the server to the real network, so that it
// can never run through the tunnel itself.
func (m *mac) protect(socket int, remote string) error {
	ip, err := netip.ParseAddr(remote)
	if err != nil {
		return err
	}
	if ip.IsLoopback() {
		return nil
	}
	ip = ip.Unmap()
	name := neighbour(ip)
	if name == "" {
		way := defaultRoute(ip.Is6())
		if way.Name == "" {
			return errors.New("no network")
		}
		if err := m.scope(family(netip.PrefixFrom(ip, ip.BitLen())), way); err != nil {
			return err
		}
		name = way.Name
	}
	i, err := net.InterfaceByName(name)
	if err != nil {
		return err
	}
	if ip.Is6() {
		return unix.SetsockoptInt(socket, unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF, i.Index)
	}
	return unix.SetsockoptInt(socket, unix.IPPROTO_IP, unix.IP_BOUND_IF, i.Index)
}

// neighbour is the interface whose own network the address is in.
func neighbour(ip netip.Addr) string {
	all, _ := net.Interfaces()
	for _, i := range all {
		if i.Flags&net.FlagUp == 0 || i.Flags&net.FlagPointToPoint != 0 {
			continue // such as our own tunnel
		}
		addrs, _ := i.Addrs()
		for _, a := range addrs {
			if p, err := netip.ParsePrefix(a.String()); err == nil && p.Contains(ip) && !p.Addr().IsLinkLocalUnicast() {
				return i.Name
			}
		}
	}
	return ""
}

// watch reports changes of the network below the tunnel.
func (m *mac) watch(changed func(online bool)) func() {
	stop, woken := make(chan struct{}), make(chan struct{}, 1)
	fd, err := unix.Socket(unix.AF_ROUTE, unix.SOCK_RAW, 0)
	if err != nil {
		log.Printf("OpenVPN: network changes are noticed late: %v", err)
	} else {
		unix.CloseOnExec(fd)
		// So that the reader notices the end.
		unix.SetsockoptTimeval(fd, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &unix.Timeval{Sec: 1})
		go func() {
			defer unix.Close(fd)
			buf := make([]byte, 4096)
			for {
				select {
				case <-stop:
					return
				default:
				}
				if n, _ := unix.Read(fd, buf); n > 0 {
					select {
					case woken <- struct{}{}:
					default:
					}
				}
			}
		}()
	}
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		way := func() exit {
			if e := defaultRoute(false); e.Name != "" {
				return e
			}
			return defaultRoute(true)
		}
		before := way()
		tick := time.NewTicker(10 * time.Second)
		defer tick.Stop()
		for {
			select {
			case <-stop:
				return
			case <-tick.C:
			case <-woken:
				// Several messages make up one change.
				select {
				case <-stop:
					return
				case <-time.After(time.Second):
				}
			}
			now := way()
			if now == before {
				continue
			}
			before = now
			if now.Name != "" {
				m.renew()
			}
			changed(now.Name != "")
		}
	}()
	return func() {
		close(stop)
		<-finished
	}
}

// renew moves the routes past the tunnel to the new network.
func (m *mac) renew() {
	m.mu.Lock()
	defer m.mu.Unlock()
	if len(m.outside) == 0 {
		return
	}
	drop := map[string]bool{}
	for _, r := range m.outside {
		route("delete", family(r), r.String())
		drop[r.String()] = true
	}
	var keep []string
	for _, r := range m.changes.Routes {
		if !drop[r] {
			keep = append(keep, r)
		}
	}
	m.changes.Routes = keep
	m.around()
}
