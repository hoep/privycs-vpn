package main

import (
	"bytes"
	"path/filepath"
	"testing"
)

func TestKeepInstallUUID(t *testing.T) {
	cur := &AppSettings{InstallUUID: "own"}
	for _, sent := range []string{"", "other", "own"} {
		next := &AppSettings{InstallUUID: sent}
		keepInstallUUID(next, cur)
		if next.InstallUUID != "own" {
			t.Errorf("sent %q: got %q, want own", sent, next.InstallUUID)
		}
	}
	first := &AppSettings{}
	keepInstallUUID(first, nil)
	if len(first.InstallUUID) != 32 {
		t.Errorf("no current UUID: got %q, want a fresh one", first.InstallUUID)
	}
	keepInstallUUID(nil, cur) // must not panic
}

func TestBackupDoesNotCarryInstallUUID(t *testing.T) {
	// SaveSettings writes to the config directory; keep it away from the real one.
	home := isolateAppData(t)

	src := minimalAppForBackup(t, filepath.Join(home, "src"))
	src.settings.InstallUUID = "device-a"
	src.settings.CrashReportsEnabled = true
	src.settings.Theme = "light"
	dst := minimalAppForBackup(t, filepath.Join(home, "dst"))
	dst.settings.InstallUUID = "device-b"

	file := filepath.Join(home, "backup.privycs")
	if err := src.ExportBackup(file, "a long passphrase"); err != nil {
		t.Fatal(err)
	}
	if src.settings.InstallUUID != "device-a" {
		t.Errorf("export changed the live settings: %q", src.settings.InstallUUID)
	}
	if err := dst.ImportBackup(file, "a long passphrase"); err != nil {
		t.Fatal(err)
	}
	if dst.settings.InstallUUID != "device-b" {
		t.Errorf("got %q after restore, want device-b", dst.settings.InstallUUID)
	}
	if dst.settings.CrashReportsEnabled {
		t.Error("a backup switched crash reports on")
	}
	if dst.settings.Theme != "light" {
		t.Error("the other settings were not restored")
	}

	// The other way round: a backup must not switch them off either.
	if err := dst.ExportBackup(file, "a long passphrase"); err != nil {
		t.Fatal(err)
	}
	if err := src.ImportBackup(file, "a long passphrase"); err != nil {
		t.Fatal(err)
	}
	if !src.settings.CrashReportsEnabled {
		t.Error("a backup switched crash reports off")
	}
}

func TestUnreadableSettingsSurvive(t *testing.T) {
	isolateAppData(t)
	old := encryptionKeyProvider
	t.Cleanup(func() { encryptionKeyProvider = old; settingsLoadFailed = false })
	key := func(b byte) func() ([]byte, error) {
		k := bytes.Repeat([]byte{b}, masterKeyLen)
		return func() ([]byte, error) { return k, nil }
	}
	// While the real key is away there is either none or a different one.
	for name, during := range map[string]func() ([]byte, error){"no key": nil, "other key": key(2)} {
		t.Run(name, func(t *testing.T) {
			encryptionKeyProvider = key(1)
			SaveSettings(&AppSettings{InstallUUID: "own", GatewayURL: "https://gw.example"})

			for i := 0; i < 2; i++ { // two starts without the key
				encryptionKeyProvider = during
				s := LoadSettings()
				if i == 0 && (!settingsLoadFailed || s.InstallUUID != "") {
					t.Fatalf("failed=%v id=%q, want a reported failure and no ID", settingsLoadFailed, s.InstallUUID)
				}
				SaveSettings(s)
			}

			encryptionKeyProvider = key(1)
			s := LoadSettings()
			if settingsLoadFailed || s.InstallUUID != "own" || s.GatewayURL != "https://gw.example" {
				t.Errorf("settings lost: failed=%v id=%q gateway=%q", settingsLoadFailed, s.InstallUUID, s.GatewayURL)
			}
		})
	}
}
