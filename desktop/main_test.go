package main

import (
	"os"
	"runtime"
	"testing"
)

// TestMain keeps every test away from the real settings and connections of the
// person running them: appDataDir() resolves to a throwaway directory.
func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "privycs-test-")
	if err != nil {
		panic(err)
	}
	setAppDataEnv(dir, func(k, v string) { os.Setenv(k, v) })
	code := m.Run()
	os.RemoveAll(dir)
	os.Exit(code)
}

// setAppDataEnv sets the variables appDataDir() reads on each system.
func setAppDataEnv(dir string, set func(key, value string)) {
	set("XDG_DATA_HOME", dir)
	set("LOCALAPPDATA", dir)
	if runtime.GOOS == "darwin" {
		set("HOME", dir)
	}
}

// isolateAppData gives one test an app data directory of its own.
func isolateAppData(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	setAppDataEnv(dir, t.Setenv)
	return dir
}
