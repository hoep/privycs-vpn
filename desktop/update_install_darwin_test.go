//go:build darwin

package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

// TestReplaceApp plays an update with the app that is about to be released.
// Only the release workflow has one that is signed and notarized; it passes
// the zip in UPDATE_TEST_ZIP.
func TestReplaceApp(t *testing.T) {
	zip := os.Getenv("UPDATE_TEST_ZIP")
	if zip == "" {
		t.Skip("UPDATE_TEST_ZIP is not set")
	}
	run := func(name string, args ...string) {
		t.Helper()
		if out, err := exec.Command(name, args...).CombinedOutput(); err != nil {
			t.Fatalf("%s %v: %v\n%s", name, args, err, out)
		}
	}
	dir := t.TempDir()
	run("/usr/bin/ditto", "-x", "-k", zip, dir)
	// Another file name, as if the user had renamed the app.
	app := filepath.Join(dir, "My VPN.app")
	if err := os.Rename(filepath.Join(dir, "privycs-vpn.app"), app); err != nil {
		t.Fatal(err)
	}
	before, err := os.Stat(app)
	if err != nil {
		t.Fatal(err)
	}

	// The same app with a signature that is not ours must be refused and the
	// installed one left alone.
	fake := t.TempDir()
	run("/usr/bin/ditto", "-x", "-k", zip, fake)
	run("/usr/bin/codesign", "--force", "--deep", "--sign", "-", filepath.Join(fake, "privycs-vpn.app"))
	fakeZip := filepath.Join(fake, "fake.zip")
	run("/usr/bin/ditto", "-c", "-k", "--keepParent", filepath.Join(fake, "privycs-vpn.app"), fakeZip)
	if _, err := replaceApp(app, fakeZip, func() { t.Error("went on with a foreign app") }); !errors.Is(err, errUpdateUntrusted) {
		t.Fatalf("foreign app: got %v", err)
	}
	if now, err := os.Stat(app); err != nil || !os.SameFile(before, now) {
		t.Fatalf("the installed app was touched: %v", err)
	}
	if left, _ := filepath.Glob(filepath.Join(dir, ".privycs-update-*")); len(left) != 0 {
		t.Errorf("left behind: %v", left)
	}

	staging, err := replaceApp(app, zip, func() {})
	if err != nil {
		t.Fatal(err)
	}
	now, err := os.Stat(app)
	if err != nil || os.SameFile(before, now) {
		t.Fatalf("the app was not replaced: %v", err)
	}
	if old, err := os.Stat(filepath.Join(staging, "old.app")); err != nil || !os.SameFile(before, old) {
		t.Errorf("the old copy is not in the staging folder: %v", err)
	}
	run("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
}
