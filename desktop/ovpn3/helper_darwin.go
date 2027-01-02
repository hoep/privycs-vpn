package ovpn3

import (
	"os"
	"os/exec"
)

// NewManager for the helper. program is the file the helper itself runs from.
func NewManager(program string) *Manager {
	return &Manager{
		command: func() *exec.Cmd {
			c := exec.Command(program, WorkerFlag)
			c.Dir, c.Stderr = "/", os.Stderr
			return c
		},
		cleanup: CleanUp,
	}
}
