package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/crypto/pbkdf2"
)

// writeMobileBackup encrypts plain the way the Android and Apple apps do.
func writeMobileBackup(t *testing.T, path, plain, pass string) {
	t.Helper()
	salt, iv := []byte("0123456789abcdef"), []byte("abcdefghijkl")
	block, err := aes.NewCipher(pbkdf2.Key([]byte(pass), salt, 100_000, 32, sha256.New))
	if err != nil {
		t.Fatal(err)
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatal(err)
	}
	b64 := base64.StdEncoding.EncodeToString
	raw, _ := json.Marshal(map[string]any{"version": 4, "salt": b64(salt), "iv": b64(iv),
		"data": b64(aead.Seal(nil, iv, []byte(plain), nil))})
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		t.Fatal(err)
	}
}

const mobilePayload = `{
 "connections":{"active_id":"c1","connections":[
  {"id":"c1","name":"Büro","active_protocol":"wireguard","active_config_id":"p1","created_at":"","last_connected":"",
   "protocols":[{"id":"p1","protocol":"wireguard","filename":"wg.conf","config_content":"[Interface]","server_address":"vpn.example.com:51820"}]},
  {"id":"c2","name":"Zwei","active_protocol":"openvpn","created_at":"2026-01-02T03:04:05Z","last_connected":"2026-02-03T04:05:06Z","protocols":[]}]},
 "settings":{"dns_override":"9.9.9.9","kill_switch_enabled":true,"crash_reports_enabled":true,"network_rules_enabled":true,"mtu_override":{"wireguard":1380}},
 "pools":{"active_id":"pool1","pools":[{"id":"pool1","name":"Pool","created_at":"","policy":"geo-nearest",
   "members":[{"id":"m1","name":"de","country":"DE","region":"","active":true,"config":{"id":"m1","protocol":"wireguard","filename":"de.conf","config_content":"[Interface]"}}]}]},
 "networkRules":[{"id":"r1","priority":0,"match_type":"any","match_value":"","action":"pool","target_id":"pool1","enabled":true},
  {"id":"r2","priority":1,"match_type":"any","match_value":"","action":"connect_active","enabled":true}]}`

func TestImportMobileBackup(t *testing.T) {
	isolateAppData(t)
	dir := t.TempDir()
	path := filepath.Join(dir, "mobile.pvcbackup")
	writeMobileBackup(t, path, mobilePayload, "geheim-ü")

	a := minimalAppForBackup(t, filepath.Join(dir, "dst"))
	a.settings.MinimizeToTray = true
	a.settings.MtuOverride = map[string]int{"openvpn": 1400}
	if err := a.ImportBackup(path, "geheim-ü"); err != nil {
		t.Fatal(err)
	}
	conns := a.connections.Connections
	if len(conns) != 2 || conns[0].Protocols[0].ServerAddress != "vpn.example.com:51820" {
		t.Fatalf("connections = %+v", conns)
	}
	if !conns[0].LastConnected.IsZero() || conns[1].LastConnected.Year() != 2026 {
		t.Errorf("last connected: %v / %v", conns[0].LastConnected, conns[1].LastConnected)
	}
	if a.connections.ActiveID != "" || a.pools.ActiveID != "pool1" {
		t.Errorf("active: connection %q, pool %q", a.connections.ActiveID, a.pools.ActiveID)
	}
	if p := a.pools.Get("pool1"); p == nil || len(p.Members) != 1 || p.Rotation.IntervalMin != 30 {
		t.Errorf("pool = %+v", p)
	}
	s := a.settings
	if s.DNSOverride != "9.9.9.9" || !s.MinimizeToTray || !s.NetworkRulesEnabled {
		t.Errorf("settings = %+v", s)
	}
	if len(s.MtuOverride) != 1 || s.MtuOverride["wireguard"] != 1380 {
		t.Errorf("mtu = %v", s.MtuOverride)
	}
	if s.KillSwitchEnabled || s.CrashReportsEnabled {
		t.Error("kill switch and crash report consent must stay as they were on this device")
	}
}

func TestMobileRulesWithoutDesktopActionAreSkipped(t *testing.T) {
	p, err := parseMobilePayload([]byte(mobilePayload), nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(p.NetworkRules) != 1 || p.NetworkRules[0].ID != "r1" {
		t.Errorf("rules = %+v", p.NetworkRules)
	}
}

func TestMobileBackupOldestFormat(t *testing.T) {
	p, err := parseMobilePayload([]byte(`{"connections":[{"id":"c","name":"n","protocols":[]}],"active_id":"c"}`), nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(p.Connections.Connections) != 1 || p.Settings != nil || p.Pools != nil || p.NetworkRules != nil {
		t.Errorf("payload = %+v", p)
	}
}

func TestMobileBackupWrongPassphrase(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "m")
	writeMobileBackup(t, path, mobilePayload, "a")
	a := minimalAppForBackup(t, filepath.Join(dir, "dst"))
	if err := a.ImportBackup(path, "b"); err == nil || !strings.Contains(err.Error(), "wrong passphrase") {
		t.Errorf("err = %v", err)
	}
	if len(a.connections.Connections) != 0 {
		t.Error("connections changed")
	}
}
