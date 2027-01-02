package main

import (
	"net"
	"os"
	"testing"
	"time"
)

// TestMacFirewall changes the firewall of this Mac for some seconds, so it runs
// only when asked to, and as root.
func TestMacFirewall(t *testing.T) {
	if os.Getenv("PVCS_MAC_TEST") == "" {
		t.Skip("PVCS_MAC_TEST is not set")
	}
	online := func() bool {
		c, err := net.DialTimeout("tcp4", "1.1.1.1:443", 3*time.Second)
		if err == nil {
			c.Close()
		}
		return err == nil
	}
	if !online() {
		t.Fatal("no internet to begin with")
	}
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()

	h := NewPrivilegedHelper()
	t.Cleanup(func() { h.sinkholeMacOSRelease(); ipv6UnblockMacOS() })
	if r := ipv6BlockMacOS(nil); !r.Success {
		t.Fatal(r.Error)
	}
	if !online() {
		t.Error("the IPv6 protection blocks IPv4")
	}
	if r := h.sinkholeMacOSEngage(); !r.Success {
		t.Fatal(r.Error)
	}
	if online() {
		t.Error("the kill switch blocks nothing")
	}
	if c, err := net.DialTimeout("tcp", l.Addr().String(), time.Second); err != nil {
		t.Error("the kill switch blocks this Mac itself")
	} else {
		c.Close()
	}
	// Another program clears the firewall.
	runPfctl("", "-a", pfSinkhole, "-F", "rules")
	for i := 0; i < 12 && !pf.active(pfSinkhole); i++ {
		time.Sleep(time.Second)
	}
	if online() {
		t.Error("the kill switch does not come back")
	}
	if r := h.sinkholeMacOSRelease(); !r.Success {
		t.Error(r.Error)
	}
	if r := ipv6UnblockMacOS(); !r.Success {
		t.Error(r.Error)
	}
	if !online() {
		t.Error("still blocked afterwards")
	}
}
