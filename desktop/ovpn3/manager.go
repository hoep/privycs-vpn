package ovpn3

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"log"
	"os/exec"
	"slices"
	"sync"
	"time"
)

// Status of the tunnel, for the app.
type Status struct {
	Name      string `json:"name"` // the connection it belongs to
	State     string `json:"state"`
	Interface string `json:"interface,omitempty"`
	Endpoint  string `json:"endpoint,omitempty"`
	Error     string `json:"error,omitempty"`
}

// Manager runs the worker inside the helper. There is one tunnel at most.
type Manager struct {
	command func() *exec.Cmd
	cleanup func() // after a worker that could not clean up itself

	change sync.Mutex // one Up or Down at a time
	mu     sync.Mutex
	status Status
	stdin  io.Closer
	// The addresses of the server used so far, for the firewall.
	servers []string
	cmd     *exec.Cmd
	done    chan struct{}
}

func (m *Manager) Status() Status {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.status
}

func (m *Manager) Servers() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return slices.Clone(m.servers)
}

func (m *Manager) Up(name string, job Job) error {
	m.change.Lock()
	defer m.change.Unlock()
	m.down()

	clean, dropped, err := Filter(job.Profile, Options{Core: true})
	if err != nil {
		return err
	}
	if len(dropped) > 0 {
		log.Printf("OpenVPN: left out of the profile: %v", dropped)
	}
	job.Profile = clean
	line, err := json.Marshal(job)
	if err != nil {
		return err
	}
	cmd := m.command()
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	done := make(chan struct{})
	m.mu.Lock()
	m.status = Status{Name: name, State: "connecting"}
	m.stdin, m.cmd, m.done = stdin, cmd, done
	m.mu.Unlock()
	go m.follow(cmd, stdout, done)
	if _, err := stdin.Write(append(line, '\n')); err != nil {
		m.down()
		return errors.New("the OpenVPN process ended at once")
	}
	return nil
}

func (m *Manager) follow(cmd *exec.Cmd, out io.Reader, done chan struct{}) {
	defer close(done)
	lines := bufio.NewScanner(out)
	lines.Buffer(nil, 1<<20)
	for lines.Scan() {
		var r Report
		if json.Unmarshal(lines.Bytes(), &r) != nil {
			continue
		}
		if r.Log != "" {
			log.Printf("OpenVPN: %s", r.Log)
		}
		if r.Server != "" {
			m.mu.Lock()
			if !slices.Contains(m.servers, r.Server) {
				m.servers = append(m.servers, r.Server)
			}
			m.mu.Unlock()
		}
		if r.State == "" {
			continue
		}
		log.Printf("OpenVPN: %s %s %s", r.State, r.Interface, r.Error)
		m.mu.Lock()
		m.status.State, m.status.Error = r.State, r.Error
		if r.Interface != "" {
			m.status.Interface, m.status.Endpoint = r.Interface, r.Endpoint
		}
		m.mu.Unlock()
	}
	// Too long a line would leave the worker waiting for a reader.
	io.Copy(io.Discard, out)
	err := cmd.Wait()
	m.mu.Lock()
	if m.status.State != "ended" {
		m.status.State = "ended"
		if err != nil {
			m.status.Error = "the OpenVPN process crashed: " + err.Error()
		}
	}
	m.mu.Unlock()
	if err != nil {
		log.Printf("OpenVPN: process ended: %v", err)
	}
	m.cleanup()
}

// Down ends the tunnel and returns when it is gone.
func (m *Manager) Down() {
	m.change.Lock()
	defer m.change.Unlock()
	m.down()
}

func (m *Manager) down() {
	m.mu.Lock()
	stdin, cmd, done := m.stdin, m.cmd, m.done
	m.stdin, m.cmd, m.done = nil, nil, nil
	m.mu.Unlock()
	if done != nil {
		stdin.Close()
		select {
		case <-done:
		case <-time.After(stopTime):
			log.Printf("OpenVPN: process does not end, killing it")
			cmd.Process.Kill()
			<-done
		}
	}
	m.mu.Lock()
	m.status, m.servers = Status{}, nil
	m.mu.Unlock()
}
