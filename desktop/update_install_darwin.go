//go:build darwin

package main

import (
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"

	"github.com/hoep/privycs/desktop/internal/update"
)

// runningBundle returns the .app this process was started from, or "".
func runningBundle() string {
	exe, err := getHelperBinaryPath()
	if err != nil {
		return ""
	}
	app := filepath.Dir(filepath.Dir(filepath.Dir(exe))) // X.app/Contents/MacOS/bin
	// A quarantined app runs from a read-only random path; there is nothing
	// to replace there.
	if !strings.HasSuffix(app, ".app") || strings.Contains(app, "/AppTranslocation/") {
		return ""
	}
	return app
}

// signingRequirement is what macOS itself uses to recognise the app again: our
// bundle ID signed by our developer account. Empty for an unsigned build,
// whose requirement only names its own checksum.
func signingRequirement(app string) string {
	out, err := exec.Command("/usr/bin/codesign", "-d", "-r-", app).Output()
	if err != nil {
		return ""
	}
	return parseSigningRequirement(string(out))
}

func canInstallUpdate() bool {
	app := runningBundle()
	return app != "" && signingRequirement(app) != ""
}

func runTool(name string, args ...string) error {
	if out, err := exec.Command(name, args...).CombinedOutput(); err != nil {
		return fmt.Errorf("%s: %w: %s", filepath.Base(name), err, strings.TrimSpace(string(out)))
	}
	return nil
}

// installUpdatePackage replaces the app on disk. The new one starts as soon as
// this process has ended and then renews the helper (refreshHelper).
func installUpdatePackage(path string, _ update.Release, installing func()) error {
	app := runningBundle()
	if app == "" {
		return fmt.Errorf("this copy of the app cannot be replaced")
	}
	staging, err := replaceApp(app, path, installing)
	if err != nil {
		return err
	}
	if err := relaunchAfterExit(app, staging); err != nil {
		// The new app is in place, the user only has to start it.
		log.Printf("Update: restart by itself is not possible: %v", err)
	}
	return nil
}

// replaceApp puts the app from the zip at path in the place of app. It returns
// the folder that still holds the old copy, which a running app needs until it
// has ended.
func replaceApp(app, path string, installing func()) (string, error) {
	req := signingRequirement(app)
	if req == "" {
		return "", fmt.Errorf("the app is not signed by a developer account")
	}
	// Next to the app, so that the swap is a rename on the same volume and a
	// missing permission shows before anything was touched.
	staging, err := os.MkdirTemp(filepath.Dir(app), ".privycs-update-")
	if err != nil {
		return "", fmt.Errorf("no permission to replace the app: %w", err)
	}
	keep := false
	defer func() {
		if !keep {
			os.RemoveAll(staging)
		}
	}()
	if err := runTool("/usr/bin/ditto", "-x", "-k", path, staging); err != nil {
		return "", err
	}
	fresh := filepath.Join(staging, "privycs-vpn.app")
	// Besides the checksum from the signed manifest: signed by the same
	// developer account as the running app, and notarized by Apple.
	if err := runTool("/usr/bin/codesign", "--verify", "--deep", "--strict", "-R="+req, fresh); err != nil {
		return "", fmt.Errorf("%w: %v", errUpdateUntrusted, err)
	}
	if err := runTool("/usr/sbin/spctl", "--assess", "--type", "execute", fresh); err != nil {
		return "", fmt.Errorf("%w: %v", errUpdateUntrusted, err)
	}
	installing()

	old := filepath.Join(staging, "old.app")
	if err := os.Rename(app, old); err != nil {
		return "", fmt.Errorf("move the old app: %w", err)
	}
	if err := os.Rename(fresh, app); err != nil {
		if back := os.Rename(old, app); back != nil {
			keep = true // never delete the only copy
			return "", fmt.Errorf("move the new app: %v; the old one is in %s: %w", err, old, back)
		}
		return "", fmt.Errorf("move the new app: %w", err)
	}
	keep = true // this process still runs from the old copy
	return staging, nil
}

// relaunchAfterExit starts app once this process is gone. Starting it earlier
// would only bring the old window to the front (single instance).
func relaunchAfterExit(app, staging string) error {
	const script = `i=0
while kill -0 "$1" 2>/dev/null && [ $i -lt 300 ]; do sleep 0.2; i=$((i+1)); done
/usr/bin/open "$2"
sleep 10
rm -rf "$3"`
	cmd := exec.Command("/bin/sh", "-c", script, "sh", strconv.Itoa(os.Getpid()), app, staging)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	return cmd.Start()
}
