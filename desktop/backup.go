package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"

	"golang.org/x/crypto/pbkdf2"
)

// backupEnvelope is the on-disk format for an encrypted Privycs backup.
// A backup file contains both the user's connections registry and their
// app settings, serialized as JSON and then encrypted with AES-256-GCM
// using a key derived from the user's passphrase via PBKDF2-HMAC-SHA256.
//
// Format-version is embedded so future changes to the KDF or cipher can
// be detected cleanly instead of failing on deserialize. All byte fields
// are base64-encoded so the backup file is safe to paste into email or
// any text-based channel.
//
// Security notes:
//   - KDF: PBKDF2-SHA256 with 600k iterations (OWASP 2023 guidance for
//     PBKDF2-HMAC-SHA256). Not argon2id because we'd rather not pull a
//     C dep into the desktop client; 600k PBKDF2 is sufficient for
//     client-side use where the attacker needs local access to the file.
//   - Salt: 16 random bytes, stored plaintext alongside ciphertext.
//   - Nonce: 12 random bytes, GCM standard, stored plaintext.
//   - AEAD: full envelope is authenticated — tampering with any byte
//     produces a decryption failure, protecting against silent corruption.
type backupEnvelope struct {
	Version    int    `json:"version"`    // 1
	KDF        string `json:"kdf"`        // "pbkdf2-sha256/600000"
	Cipher     string `json:"cipher"`     // "aes-256-gcm"
	Salt       string `json:"salt"`       // base64 PBKDF2 salt
	Nonce      string `json:"nonce"`      // base64 GCM nonce
	Ciphertext string `json:"ciphertext"` // base64 AES-GCM output (ciphertext || tag)
}

// backupPlaintext is what gets encrypted into the envelope.
// Android does a similar export combining connections + settings.
//
// Schema versions:
//
//	v1 - connections + settings only
//	v2 - adds pools (Connection Pool feature, v0.9.11+). v1 backups
//	     still load on v2-aware clients; the Pools field is just nil.
//	v3 - adds pool_state (runtime state separated from definitions in
//	     v0.9.11.39). v1/v2 backups still load; PoolState is just nil
//	     and runtime state on the destination starts fresh.
//	v4 - adds network_rules (per-network auto-tunnel SSID/BSSID/type
//	     rules from v0.9.13.0). v1..v3 backups still load; NetworkRules
//	     field is just nil and the user's existing rules on the
//	     destination are left untouched.
type backupPlaintext struct {
	Version      int                 `json:"version"`
	AppVersion   string              `json:"app_version"`
	Connections  *ConnectionRegistry `json:"connections"`
	Settings     *AppSettings        `json:"settings"`
	Pools        *PoolRegistry       `json:"pools,omitempty"`
	PoolState    json.RawMessage     `json:"pool_state,omitempty"`
	NetworkRules []*NetworkRule      `json:"network_rules,omitempty"`
}

const (
	backupVersion       = 4
	backupKDFIterations = 600_000
	backupKeyLen        = 32 // 256-bit AES key
	backupSaltLen       = 16
)

// ExportBackup builds an encrypted backup of connections + settings and
// writes it to the given path. Passphrase must not be empty — caller
// should enforce minimum length in the UI.
func (a *App) ExportBackup(path string, passphrase string) error {
	if passphrase == "" {
		return fmt.Errorf("passphrase is required")
	}
	if path == "" {
		return fmt.Errorf("path is required")
	}

	// The install UUID identifies this device and stays out of the backup.
	var settings *AppSettings
	if a.settings != nil {
		s := *a.settings
		s.InstallUUID = ""
		settings = &s
	}
	plain := backupPlaintext{
		Version:     backupVersion,
		AppVersion:  AppVersion,
		Connections: a.connections,
		Settings:    settings,
		Pools:       a.pools,
	}
	// Snapshot pool runtime state so an export-and-reimport restores
	// the active member, slot, unreachable flags etc. Best-effort:
	// snapshot failure is logged but not fatal because the rest of
	// the backup is still useful and runtime state self-heals on
	// next rotation.
	if a.poolStates != nil {
		if data, err := a.poolStates.SnapshotForPersist(); err == nil {
			plain.PoolState = data
		} else {
			log.Printf("Backup: pool-state snapshot failed: %v - excluded from backup", err)
		}
	}
	// Snapshot network rules (v4+). List() returns a defensive copy
	// so concurrent edits during the backup don't corrupt the JSON.
	if a.networkRules != nil {
		plain.NetworkRules = a.networkRules.List()
	}
	plainBytes, err := json.Marshal(&plain)
	if err != nil {
		return fmt.Errorf("marshal backup: %w", err)
	}

	env, err := encryptBackup(plainBytes, passphrase)
	if err != nil {
		return fmt.Errorf("encrypt backup: %w", err)
	}

	envJSON, err := json.MarshalIndent(env, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal envelope: %w", err)
	}

	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return fmt.Errorf("create backup dir: %w", err)
	}
	// 0600 — backup contains sensitive material even while encrypted,
	// because the KDF cost is finite and a stolen file + shoulder-surfed
	// passphrase is a realistic risk.
	if err := os.WriteFile(path, envJSON, 0o600); err != nil {
		return fmt.Errorf("write backup: %w", err)
	}
	return nil
}

// ImportBackup decrypts a backup file, validates it, and replaces the
// app's current connections + settings with its contents. The operation
// is atomic at the JSON-serialize level — if decryption or parsing fails,
// nothing is overwritten. Restart is NOT performed by this call; caller
// (usually frontend) decides whether to reload UI.
func (a *App) ImportBackup(path string, passphrase string) error {
	if passphrase == "" {
		return fmt.Errorf("passphrase is required")
	}

	envBytes, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("read backup: %w", err)
	}

	plain, err := a.readBackup(envBytes, passphrase)
	if err != nil {
		return err
	}

	// Replace in-memory state and persist to disk. Order matters:
	// write connections first (larger, more likely to fail on I/O),
	// then settings — so if connections write fails the user still
	// has original settings.
	if plain.Connections != nil {
		// Preserve the current registry's file path — it's not part of
		// the backup (env-dependent).
		plain.Connections.filePath = a.connections.filePath
		// Range-check the per-protocol MTU overrides. A restore
		// bypasses ConnectionRegistry.load() and therefore its
		// Phase-0 heal, and this is the one path where the values
		// genuinely come from somewhere else — an Android or iOS
		// backup, or an older desktop build.
		for _, conn := range plain.Connections.Connections {
			if conn != nil {
				conn.MtuOverride = normalizeMTUOverride(conn.MtuOverride)
			}
		}
		a.connections = plain.Connections
		a.connections.Save()
	}
	if plain.Settings != nil {
		plain.Settings.MtuOverride = normalizeMTUOverride(plain.Settings.MtuOverride)
		// Older backups carry the UUID of the device they were made on.
		keepInstallUUID(plain.Settings, a.settings)
		// Consent to crash reports is given on each device, never restored.
		plain.Settings.CrashReportsEnabled = a.settings != nil && a.settings.CrashReportsEnabled
		a.settings = plain.Settings
		SaveSettings(a.settings)
	}

	// Pools are only present in v2+ backups. Same filePath-preservation
	// pattern as connections - the path is env-dependent and must come
	// from the current process, not the backup origin. saveLocked
	// requires the mutex, but the registry we just deserialized does
	// not have its mutex initialised in any meaningful way; calling
	// Update would re-lock. We persist via a direct save under a
	// fresh registry initialisation pattern.
	if plain.Pools != nil && a.pools != nil {
		plain.Pools.filePath = a.pools.filePath
		// Preserve the state-registry reference - it's a process-
		// scoped object, not part of the backup content. The
		// imported PoolRegistry needs to delegate state queries to
		// the same state registry so existing helpers keep working.
		plain.Pools.state = a.poolStates
		// Re-build the byID index since the unmarshaled registry's
		// map is empty (poolByID is unexported / json:"-").
		plain.Pools.rebuildPoolIndex()
		for _, p := range plain.Pools.Pools {
			if p != nil {
				p.rebuildMemberIndex()
				p.MtuOverride = normalizeMTUOverride(p.MtuOverride)
			}
		}
		a.pools = plain.Pools
		a.pools.mu.Lock()
		err := a.pools.saveLocked()
		a.pools.mu.Unlock()
		if err != nil {
			return fmt.Errorf("persist restored pools: %w", err)
		}
	}

	// Pool runtime state (v3+ backups). We REPLACE rather than merge
	// because runtime state is per-installation and the imported
	// snapshot represents the user's last-known state from the source
	// machine; merging would surface stale entries from before the
	// import.
	if len(plain.PoolState) > 0 && a.poolStates != nil {
		var snapshot poolStateFile
		if err := json.Unmarshal(plain.PoolState, &snapshot); err != nil {
			log.Printf("Backup: pool-state restore parse failed: %v - skipping", err)
		} else {
			a.poolStates.replaceFromSnapshot(snapshot)
		}
	}

	// Network rules (v4+ backups). REPLACE semantics rather than
	// merge: rules are a small priority-ordered list, and merging
	// two ordered lists by ID destroys the user's intentional
	// priority ordering on the source machine. The user's pre-
	// import rules are overwritten — symmetric with how Settings
	// import works (replace, not merge).
	if plain.NetworkRules != nil && a.networkRules != nil {
		if err := a.networkRules.ReplaceAll(plain.NetworkRules); err != nil {
			log.Printf("Backup: network rules restore failed: %v - skipping", err)
		} else {
			log.Printf("Backup: restored %d network rules", len(plain.NetworkRules))
		}
	}
	return nil
}

// readBackup decrypts a backup of the desktop app or of one of the mobile apps.
func (a *App) readBackup(raw []byte, passphrase string) (*backupPlaintext, error) {
	var env backupEnvelope
	if err := json.Unmarshal(raw, &env); err != nil {
		return nil, fmt.Errorf("parse backup envelope: %w", err)
	}

	// Backups of the Android, iOS and Mac App Store apps.
	if mobile := parseMobileEnvelope(raw); mobile != nil {
		if mobile.Version < 1 || mobile.Version > backupVersion {
			return nil, fmt.Errorf("unsupported backup version %d (this client supports up to %d)", mobile.Version, backupVersion)
		}
		plainBytes, err := decryptMobileBackup(mobile, passphrase)
		if err != nil {
			return nil, fmt.Errorf("decrypt backup: wrong passphrase or corrupted file")
		}
		plain, err := parseMobilePayload(plainBytes, a.settings)
		if err != nil {
			return nil, fmt.Errorf("parse backup contents: %w", err)
		}
		return plain, nil
	}

	// Accept any backup whose schema we know about. We bumped from v1
	// to v2 with the Pool feature; older backups must still restore
	// on newer clients (their Pools field is just absent). Future
	// versions are rejected so a malformed plaintext does not get
	// interpreted with the wrong schema.
	if env.Version < 1 || env.Version > backupVersion {
		return nil, fmt.Errorf("unsupported backup version %d (this client supports up to %d)", env.Version, backupVersion)
	}
	if env.Cipher != "aes-256-gcm" {
		return nil, fmt.Errorf("unsupported cipher %q", env.Cipher)
	}

	plainBytes, err := decryptBackup(&env, passphrase)
	if err != nil {
		// Don't leak whether it was a wrong passphrase vs. a corrupted
		// file — both show as "bad passphrase or corrupted backup".
		// AEAD failure mode prevents the attacker from learning anything
		// more specific from a failed decryption.
		return nil, fmt.Errorf("decrypt backup: wrong passphrase or corrupted file")
	}

	var plain backupPlaintext
	if err := json.Unmarshal(plainBytes, &plain); err != nil {
		return nil, fmt.Errorf("parse backup contents: %w", err)
	}
	return &plain, nil
}

// encryptBackup wraps AEAD init + ciphertext assembly.
func encryptBackup(plaintext []byte, passphrase string) (*backupEnvelope, error) {
	salt := make([]byte, backupSaltLen)
	if _, err := rand.Read(salt); err != nil {
		return nil, err
	}
	key := pbkdf2.Key([]byte(passphrase), salt, backupKDFIterations, backupKeyLen, sha256.New)

	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, aead.NonceSize())
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return nil, err
	}
	ct := aead.Seal(nil, nonce, plaintext, nil)

	return &backupEnvelope{
		Version:    backupVersion,
		KDF:        "pbkdf2-sha256/600000",
		Cipher:     "aes-256-gcm",
		Salt:       base64.StdEncoding.EncodeToString(salt),
		Nonce:      base64.StdEncoding.EncodeToString(nonce),
		Ciphertext: base64.StdEncoding.EncodeToString(ct),
	}, nil
}

func decryptBackup(env *backupEnvelope, passphrase string) ([]byte, error) {
	salt, err := base64.StdEncoding.DecodeString(env.Salt)
	if err != nil {
		return nil, err
	}
	key := pbkdf2.Key([]byte(passphrase), salt, backupKDFIterations, backupKeyLen, sha256.New)
	return openBackup(key, env.Nonce, env.Ciphertext)
}

// openBackup decrypts base64-encoded AES-256-GCM output.
func openBackup(key []byte, nonceB64, ciphertextB64 string) ([]byte, error) {
	nonce, err := base64.StdEncoding.DecodeString(nonceB64)
	if err != nil {
		return nil, err
	}
	ct, err := base64.StdEncoding.DecodeString(ciphertextB64)
	if err != nil {
		return nil, err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	if len(nonce) != aead.NonceSize() {
		return nil, fmt.Errorf("bad nonce length %d", len(nonce)) // Open would panic
	}
	return aead.Open(nil, nonce, ct, nil)
}
