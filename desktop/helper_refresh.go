package main

import (
	"log"
	"runtime"
	"time"
)

// refreshHelper renews the privileged helper after the app was updated. The
// helper is the same program, but the running one keeps the old code until it
// starts again, on Linux and macOS until the next reboot.
//
// Only while nothing is connected: an OpenVPN or userspace tunnel belongs to
// the helper and would end with it. On Windows the setup renews the service.
func (a *App) refreshHelper() {
	if runtime.GOOS == "windows" || a.connected || AppVersion == "dev" {
		return
	}
	client := NewHelperClient()
	resp, err := client.sendOnce("helper_version", nil)
	if err != nil {
		return // not installed or not running
	}
	if !resp.Success {
		// Before this action existed. A reboot or a reinstall in Settings
		// brings the current one.
		log.Printf("Helper: running an older version than the app (%s)", AppVersion)
		return
	}
	if resp.Output == AppVersion {
		return
	}
	log.Printf("Helper: version %s, app %s, restarting the helper", resp.Output, AppVersion)
	if resp, err := client.sendOnce("helper_restart", nil); err != nil || !resp.Success {
		log.Printf("Helper: restart refused: %v %s", err, resp.Error)
		return
	}
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); {
		time.Sleep(200 * time.Millisecond)
		if resp, err := client.sendOnce("helper_version", nil); err == nil && resp.Output == AppVersion {
			log.Printf("Helper: now running %s", AppVersion)
			return
		}
	}
	log.Printf("Helper: did not come back with version %s", AppVersion)
}
