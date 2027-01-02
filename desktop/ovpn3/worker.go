package ovpn3

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"sync"
	"time"
)

// WorkerFlag starts the program as the process that holds one tunnel. The
// helper starts it; a crash of the core then takes neither the helper nor a
// WireGuard tunnel with it.
const WorkerFlag = "--openvpn-tunnel"

// Job is the first line the worker reads. The tunnel ends when its input does,
// so none outlives the helper.
type Job struct {
	Profile  string `json:"profile"`
	Username string `json:"username,omitempty"`
	Password string `json:"password,omitempty"`
	Login    bool   `json:"login"`
	MTU      int    `json:"mtu,omitempty"`
	Version  string `json:"version"`
}

// Report is a line the worker writes.
type Report struct {
	State     string `json:"state,omitempty"` // connecting, connected, ended
	Interface string `json:"interface,omitempty"`
	Endpoint  string `json:"endpoint,omitempty"`
	Server    string `json:"server,omitempty"` // an address it connects to
	Error     string `json:"error,omitempty"`
	Log       string `json:"log,omitempty"`
}

// Event of the core.
type Event struct {
	Name, Info   string
	Error, Fatal bool
}

// core is OpenVPN 3, see core_cgo.go.
type core interface {
	start(Job) error
	reconnect()
	pause()
	resume()
	free() // disconnects and waits
}

type handlers struct {
	event    func(Event)
	log      func(string)
	open     func(settings string) int // a tunnel interface for these settings, or -1
	protect  func(socket int, remote string) bool
	finished func(string)
}

// system is the computer: interface, routes, DNS.
type system interface {
	open(*Plan) (fd int, name string, err error)
	close()                                  // undo everything
	protect(socket int, remote string) error // keep the connection to the server out of the tunnel
	watch(changed func(online bool)) (stop func())
}

func work(in io.Reader, out io.Writer, newCore func(handlers) core, sys system) error {
	var mu sync.Mutex
	enc := json.NewEncoder(out)
	report := func(r Report) {
		mu.Lock()
		defer mu.Unlock()
		enc.Encode(r)
	}
	logf := func(s string) { report(Report{Log: strings.TrimSpace(s)}) }

	input := bufio.NewReaderSize(in, 64<<10)
	line, err := input.ReadBytes('\n')
	if err != nil {
		return errors.New("no job")
	}
	var job Job
	if err := json.Unmarshal(line, &job); err != nil {
		return errors.New("damaged job")
	}

	mtu := job.MTU
	var name string // of the interface, guarded by mu
	ended := make(chan string, 1)
	end := func(reason string) {
		select {
		case ended <- reason:
		default: // the first reason counts
		}
	}
	c := newCore(handlers{
		log: logf,
		event: func(e Event) {
			if e.Name == "CONNECTED" {
				mu.Lock()
				iface := name
				mu.Unlock()
				report(Report{State: "connected", Interface: iface, Endpoint: endpoint(e.Info)})
				return
			}
			if e.Error {
				logf("event " + e.Name + " " + e.Info)
			}
			switch {
			case e.Fatal:
				end(fault(e))
			case e.Name == "RECONNECTING":
				report(Report{State: "connecting"})
			}
		},
		open: func(settings string) int {
			plan, err := ParsePlan(settings, mtu)
			if err != nil {
				logf("network settings refused: " + err.Error())
				return -1
			}
			fd, iface, err := sys.open(plan)
			if err != nil {
				logf("network settings: " + err.Error())
				return -1
			}
			mu.Lock()
			name = iface
			mu.Unlock()
			return fd
		},
		protect: func(socket int, remote string) bool {
			if err := sys.protect(socket, remote); err != nil {
				logf("connection outside of the tunnel: " + err.Error())
				return false
			}
			report(Report{Server: remote})
			return true
		},
		finished: func(reason string) {
			if reason == "" {
				reason = "ended"
			}
			end(reason)
		},
	})
	defer sys.close()
	defer c.free()
	report(Report{State: "connecting"})
	if err := c.start(job); err != nil {
		report(Report{State: "ended", Error: "profile: " + err.Error()})
		return nil
	}

	// The sockets of the old network are dead after a change. Without this the
	// core would notice only when the server has not answered for long.
	online := true
	stop := sys.watch(func(now bool) {
		switch {
		case !now && online:
			logf("no network, waiting")
			c.pause()
		case now && !online:
			logf("network is back")
			c.resume()
		case now:
			logf("network changed, connecting again")
			c.reconnect()
		}
		online = now
	})
	defer stop()

	closed := make(chan struct{})
	go func() {
		io.Copy(io.Discard, input)
		close(closed)
	}()
	select {
	case reason := <-ended:
		report(Report{State: "ended", Error: reason})
	case <-closed:
		logf("disconnecting")
	}
	return nil
}

// Errors the app can translate.
const (
	FaultLogin       = "AUTH_FAILED"
	FaultCipher      = "openvpn_fault_cipher"
	FaultCertificate = "openvpn_fault_certificate"
	FaultUntrusted   = "openvpn_fault_untrusted"
)

func fault(e Event) string {
	info := strings.ToLower(e.Info)
	switch e.Name {
	case "AUTH_FAILED":
		if strings.Contains(info, "cipher") {
			return FaultCipher
		}
		return FaultLogin
	case "SSL_CA_MD_TOO_WEAK", "SSL_CA_KEY_TOO_SMALL", "TLS_SIGALG_DISALLOWED_OR_UNSUPPORTED":
		return FaultCertificate
	case "CERT_VERIFY_FAIL":
		if strings.Contains(info, "too weak") || strings.Contains(info, "too small") {
			return FaultCertificate
		}
		return FaultUntrusted
	}
	return strings.TrimSpace("OpenVPN " + e.Name + " " + e.Info)
}

// endpoint takes host and port out of "user@host:port (address) via …".
func endpoint(info string) string {
	f := strings.Fields(info)
	if len(f) == 0 {
		return ""
	}
	return f[0][strings.LastIndex(f[0], "@")+1:]
}

// How long a tunnel may take to end by itself.
const stopTime = 10 * time.Second
