//go:build ovpn3

package ovpn3

import (
	"context"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// Two certificates and the profile of a client. The server sends everything for
// 10.91.0.0/16 back to the client, so that packets travel in both directions.
const serverFiles = `set -e
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 2 -subj /CN=ca 2>/dev/null
for n in server client; do
  openssl req -newkey rsa:2048 -nodes -keyout $n.key -out $n.csr -subj /CN=$n 2>/dev/null
  printf 'keyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=%sAuth\n' $n > $n.ext
  openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 -extfile $n.ext -out $n.crt 2>/dev/null
done
mkdir ccd; echo 'iroute 10.91.0.0 255.255.0.0' > ccd/client
{
  printf 'client\ndev tun\nproto udp\nremote 127.0.0.1 21194\nremote-cert-tls server\nroute 192.0.2.0 255.255.255.0 net_gateway\nup /tmp/never\n'
  for b in ca:ca.crt cert:client.crt key:client.key; do echo "<${b%%:*}>"; cat "${b#*:}"; echo "</${b%%:*}>"; done
} > client.ovpn`

// TestMacTunnel takes over the network of this Mac for some seconds, so it runs
// only when asked to, and as root.
func TestMacTunnel(t *testing.T) {
	if os.Getenv("PVCS_MAC_TEST") == "" {
		t.Skip("PVCS_MAC_TEST is not set")
	}
	dir := t.TempDir()
	sh := exec.Command("bash", "-c", serverFiles)
	sh.Dir = dir
	if out, err := sh.CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	log := filepath.Join(dir, "log")
	server := exec.Command(os.Getenv("OPENVPN"), "--cd", dir, "--log", log, "--dev", "tun", "--proto", "udp",
		"--local", "127.0.0.1", "--port", "21194", "--server", "10.90.1.0", "255.255.255.0", "--topology", "subnet",
		"--ca", "ca.crt", "--cert", "server.crt", "--key", "server.key", "--dh", "none", "--keepalive", "2", "10",
		"--client-to-client", "--client-config-dir", "ccd", "--push", "redirect-gateway def1", "--push", "dhcp-option DNS 10.90.1.1")
	if err := server.Start(); err != nil {
		t.Fatal(err)
	}
	m := NewManager(os.Args[0])
	command := m.command
	m.command = func() *exec.Cmd {
		c := command()
		c.Env = append(os.Environ(), "OVPN3_WORKER=real")
		return c
	}
	t.Cleanup(func() {
		m.Down()
		server.Process.Kill()
		server.Wait()
		if b, _ := os.ReadFile(log); t.Failed() {
			t.Logf("server:\n%s", b)
		}
	})
	time.Sleep(2 * time.Second)

	services := networkServices()
	if len(services) == 0 {
		t.Fatal("no network services")
	}
	dns := func() map[string][]string {
		all := map[string][]string{}
		for _, s := range services {
			all[s] = networksetupGet("-getdnsservers", s)
		}
		return all
	}
	before, out := dns(), defaultRoute(false)
	t.Logf("default route %+v, DNS %v", out, before)
	via := func(address string) string {
		text, _ := run("/sbin/route", "-n", "get", address)
		_, name, _ := strings.Cut(text, "interface: ")
		name, _, _ = strings.Cut(name, "\n")
		return name
	}
	packets := func(name string) (in, out int) {
		text, _ := run("/usr/sbin/netstat", "-n", "-I", name)
		for _, l := range strings.Split(text, "\n") {
			if f := strings.Fields(l); len(f) >= 8 && f[0] == name && strings.HasPrefix(f[2], "<Link") {
				in, _ = strconv.Atoi(f[3])
				out, _ = strconv.Atoi(f[5])
				return
			}
		}
		t.Errorf("no counters: %s", text)
		return
	}
	restored := func(when string) {
		t.Helper()
		if now := dns(); !reflect.DeepEqual(now, before) {
			t.Errorf("DNS %s: %v, was %v", when, now, before)
		}
		for _, a := range []string{"1.1.1.1", "192.0.2.1"} {
			if got := via(a); got != out.Name {
				t.Errorf("%s: %s leaves by %q", when, a, got)
			}
		}
		if _, err := os.Stat(changesFile); err == nil {
			t.Errorf("%s: %s is left", when, changesFile)
		}
	}
	text, err := os.ReadFile(filepath.Join(dir, "client.ovpn"))
	if err != nil {
		t.Fatal(err)
	}
	up := func() string {
		t.Helper()
		if err := m.Up("test", Job{Profile: string(text), Version: "test", MTU: 1380}); err != nil {
			t.Fatal(err)
		}
		return wait(t, m, "connected").Interface
	}

	name := up()
	for a, want := range map[string]string{"1.1.1.1": name, "200.1.1.1": name, "10.91.0.5": name, "192.0.2.1": out.Name} {
		if got := via(a); got != want {
			t.Errorf("%s leaves by %q, not %q", a, got, want)
		}
	}
	if got := dns()[services[0]]; !reflect.DeepEqual(got, []string{"10.90.1.1"}) {
		t.Errorf("DNS %v", got)
	}
	if i, err := net.InterfaceByName(name); err != nil || i.MTU != 1380 {
		t.Errorf("%+v %v", i, err)
	}
	in0, out0 := packets(name)
	run("/sbin/ping", "-c", "20", "-i", "0.1", "-t", "4", "10.91.0.5")
	in1, out1 := packets(name)
	if in1-in0 < 15 || out1-out0 < 15 {
		t.Errorf("packets: %d in, %d out", in1-in0, out1-out0)
	}

	// The connection to the server has to get out, others must not.
	workersFile := changesFile
	changesFile = filepath.Join(dir, "changes.json")
	own := newMac()
	dial := func(protect bool) error {
		d := net.Dialer{Control: func(_, _ string, c syscall.RawConn) (err error) {
			if protect {
				c.Control(func(fd uintptr) { err = own.protect(int(fd), "1.1.1.1") })
			}
			return err
		}}
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		c, err := d.DialContext(ctx, "tcp4", "1.1.1.1:443")
		if err == nil {
			c.Close()
		}
		return err
	}
	if err := dial(true); err != nil {
		t.Errorf("outside of the tunnel: %v", err)
	}
	if dial(false) == nil {
		t.Error("a connection went past the tunnel")
	}
	// New settings keep the way to the server, the end does not.
	own.mu.Lock()
	own.reset()
	own.mu.Unlock()
	if err := dial(true); err != nil {
		t.Errorf("outside of the tunnel, after new settings: %v", err)
	}
	own.close()
	if _, err := os.Stat(changesFile); err == nil {
		t.Error("the way to the server is left")
	}
	changesFile = workersFile

	m.Down()
	restored("after the end")

	up()
	m.mu.Lock()
	worker := m.cmd
	m.mu.Unlock()
	worker.Process.Kill()
	wait(t, m, "ended")
	m.Down() // waits for the cleanup
	restored("after a crash")
}
