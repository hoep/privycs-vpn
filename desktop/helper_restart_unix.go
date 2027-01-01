//go:build !windows

package main

import (
	"log"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

// cmdHelperRestart replaces this process with the program now on disk. Same
// process ID, so neither systemd nor launchd takes part. The path is the one
// the service was installed with (root's own unit file), never one from the
// caller.
func (h *PrivilegedHelper) cmdHelperRestart() HelperResponse {
	exe := os.Args[0]
	if !filepath.IsAbs(exe) {
		return HelperResponse{Error: "helper was not started by its service"}
	}
	if info, err := os.Stat(exe); err != nil || !info.Mode().IsRegular() {
		return HelperResponse{Error: "helper program is missing"}
	}
	go func() {
		time.Sleep(300 * time.Millisecond) // let the answer go out first
		log.Printf("Helper: restarting as %s", exe)
		if err := syscall.Exec(exe, []string{exe, helperFlag}, os.Environ()); err != nil {
			log.Printf("Helper: restart failed, still running %s: %v", AppVersion, err)
		}
	}()
	return HelperResponse{Success: true}
}
