package ovpn3

import (
	"errors"
	"os"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// The tests start this program again as the worker, with a core and a system
// that do nothing, controlled by the profile.
func TestMain(m *testing.M) {
	if os.Getenv("OVPN3_WORKER") == "real" {
		RunWorker()
		return
	}
	if os.Getenv("OVPN3_WORKER") != "" {
		if work(os.Stdin, os.Stdout, newFakeCore, fakeSystem{}) != nil {
			os.Exit(1)
		}
		return
	}
	os.Exit(m.Run())
}

type fakeSystem struct{}

func (fakeSystem) open(*Plan) (int, string, error)     { return 7, "utun9", nil }
func (fakeSystem) close()                              {}
func (fakeSystem) protect(int, string) error           { return nil }
func (fakeSystem) watch(changed func(bool)) (s func()) { return func() {} }

type fakeCore struct{ h handlers }

func newFakeCore(h handlers) core { return &fakeCore{h} }
func (c *fakeCore) reconnect()    {}
func (c *fakeCore) pause()        {}
func (c *fakeCore) resume()       {}
func (c *fakeCore) free()         {}
func (c *fakeCore) start(j Job) error {
	if strings.Contains(j.Profile, "bad") {
		return errors.New("no")
	}
	go func() {
		if c.h.open(`{"addresses":[{"address":"10.8.0.2","prefix":24}]}`) != 7 {
			os.Exit(3)
		}
		c.h.event(Event{Name: "CONNECTED", Info: "u@vpn.example.com:1194 (192.0.2.1) via /UDPv4"})
		switch {
		case strings.Contains(j.Profile, "crash"):
			time.Sleep(50 * time.Millisecond)
			os.Exit(2)
		case strings.Contains(j.Profile, "login"):
			c.h.event(Event{Name: "AUTH_FAILED", Error: true, Fatal: true})
			c.h.finished("later")
		case strings.Contains(j.Profile, "verbose"):
			c.h.log(strings.Repeat("x", 2<<20))
			c.h.finished("")
		}
	}()
	return nil
}

func manager() (*Manager, *atomic.Int32) {
	var cleaned atomic.Int32
	return &Manager{
		command: func() *exec.Cmd {
			c := exec.Command(os.Args[0])
			c.Env = append(os.Environ(), "OVPN3_WORKER=1", "GORACE=atexit_sleep_ms=0")
			return c
		},
		cleanup: func() { cleaned.Add(1) },
	}, &cleaned
}

func wait(t *testing.T, m *Manager, state string) Status {
	t.Helper()
	for end := time.Now().Add(10 * time.Second); time.Now().Before(end); time.Sleep(5 * time.Millisecond) {
		if s := m.Status(); s.State == state {
			return s
		}
	}
	t.Fatalf("never %s: %+v", state, m.Status())
	return Status{}
}

func TestTunnel(t *testing.T) {
	m, cleaned := manager()
	if err := m.Up("a", Job{Profile: "client\n"}); err != nil {
		t.Fatal(err)
	}
	want := Status{Name: "a", State: "connected", Interface: "utun9", Endpoint: "vpn.example.com:1194"}
	if s := wait(t, m, "connected"); s != want {
		t.Errorf("%+v", s)
	}
	// Another one takes its place.
	if err := m.Up("b", Job{Profile: "client\n"}); err != nil {
		t.Fatal(err)
	}
	if s := wait(t, m, "connected"); s.Name != "b" || cleaned.Load() != 1 {
		t.Errorf("%+v, cleaned %d times", s, cleaned.Load())
	}
	m.mu.Lock()
	worker := m.cmd
	m.mu.Unlock()
	m.Down()
	if code := worker.ProcessState.ExitCode(); code != 0 { // 66: the race detector
		t.Errorf("worker ended with %d", code)
	}
	if s := m.Status(); s != (Status{}) || cleaned.Load() != 2 {
		t.Errorf("after down: %+v, cleaned %d times", s, cleaned.Load())
	}
	m.Down()
}

func TestTunnelEnds(t *testing.T) {
	for profile, want := range map[string]string{
		"crash": "the OpenVPN process crashed", "login": FaultLogin, "bad": "profile: no", "verbose": "",
	} {
		m, cleaned := manager()
		if err := m.Up("a", Job{Profile: profile + "\n"}); err != nil {
			t.Fatal(err)
		}
		if s := wait(t, m, "ended"); !strings.HasPrefix(s.Error, want) {
			t.Errorf("%s: %+v", profile, s)
		}
		m.Down()
		if cleaned.Load() != 1 {
			t.Errorf("%s: cleaned %d times", profile, cleaned.Load())
		}
	}
	m, _ := manager()
	if err := m.Up("a", Job{Profile: "<ca>\n"}); err == nil {
		t.Error("damaged profile accepted")
	}
}

func TestTunnelConcurrent(t *testing.T) {
	m, _ := manager()
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if i%2 == 0 {
				m.Up("x", Job{Profile: "client\n"})
			} else {
				m.Down()
			}
			m.Status()
		}()
	}
	wg.Wait()
	m.Down()
	if s := m.Status(); s != (Status{}) {
		t.Errorf("%+v", s)
	}
}

func TestFaults(t *testing.T) {
	for e, want := range map[Event]string{
		{Name: "AUTH_FAILED"}: FaultLogin, {Name: "AUTH_FAILED", Info: "Data channel cipher negotiation failed"}: FaultCipher,
		{Name: "SSL_CA_MD_TOO_WEAK"}: FaultCertificate, {Name: "CERT_VERIFY_FAIL", Info: "x"}: FaultUntrusted,
		{Name: "TUN_ERROR", Info: "y"}: "OpenVPN TUN_ERROR y",
	} {
		if got := fault(e); got != want {
			t.Errorf("%v: %s", e, got)
		}
	}
}
