package main

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"log"
	"time"

	"golang.org/x/crypto/pbkdf2"
)

// The Android, iOS and Mac App Store apps share a backup format of their own:
// other field names in the envelope, 100k PBKDF2 rounds and a payload that
// differs from backupPlaintext in a few places. This file turns such a backup
// into the desktop's shape, so ImportBackup can restore either.

const mobileKDFIterations = 100_000

type mobileEnvelope struct {
	Version int    `json:"version"`
	Salt    string `json:"salt"`
	IV      string `json:"iv"`
	Data    string `json:"data"` // ciphertext || tag
}

// parseMobileEnvelope returns nil when the file is not a mobile backup.
func parseMobileEnvelope(raw []byte) *mobileEnvelope {
	var env mobileEnvelope
	if json.Unmarshal(raw, &env) != nil || env.Salt == "" || env.IV == "" || env.Data == "" {
		return nil
	}
	return &env
}

func decryptMobileBackup(env *mobileEnvelope, passphrase string) ([]byte, error) {
	salt, err := base64.StdEncoding.DecodeString(env.Salt)
	if err != nil {
		return nil, err
	}
	key := pbkdf2.Key([]byte(passphrase), salt, mobileKDFIterations, backupKeyLen, sha256.New)
	return openBackup(key, env.IV, env.Data)
}

// parseMobilePayload converts the decrypted mobile payload. The settings are
// laid over `current`, so options only the desktop has keep their value.
func parseMobilePayload(plain []byte, current *AppSettings) (*backupPlaintext, error) {
	var root struct {
		Connections  json.RawMessage `json:"connections"`
		Settings     json.RawMessage `json:"settings"`
		Pools        json.RawMessage `json:"pools"`
		NetworkRules []*NetworkRule  `json:"networkRules"`
	}
	if err := json.Unmarshal(plain, &root); err != nil {
		return nil, err
	}
	registry := []byte(root.Connections)
	if len(registry) > 0 && registry[0] == '[' {
		registry = plain // oldest format: the bare connection registry
	}

	out := &backupPlaintext{Connections: &ConnectionRegistry{}}
	if err := unmarshalWithTimes(registry, "connections", out.Connections); err != nil {
		return nil, fmt.Errorf("connections: %w", err)
	}
	if isJSONObject(root.Pools) {
		pools := &PoolRegistry{}
		if err := unmarshalWithTimes(root.Pools, "pools", pools); err != nil {
			return nil, fmt.Errorf("pools: %w", err)
		}
		for _, p := range pools.Pools {
			if p != nil && p.Rotation.IntervalMin <= 0 {
				p.Rotation = DefaultRotation() // iOS omits it when rotation is off
			}
		}
		if pools.ActiveID != "" {
			out.Connections.ActiveID = "" // never both active at once
		}
		out.Pools = pools
	}
	if isJSONObject(root.Settings) {
		s := AppSettings{}
		if current != nil {
			s = *current
		}
		s.MtuOverride = nil // Unmarshal would merge into the shared map
		s.ConnectOnDemand.SSIDList = nil
		if err := json.Unmarshal(root.Settings, &s); err != nil {
			return nil, fmt.Errorf("settings: %w", err)
		}
		// The switch has the same name but not the same meaning: on iOS it only
		// covers IPv6 and is on by default, here it blocks all traffic.
		s.KillSwitchEnabled = current != nil && current.KillSwitchEnabled
		out.Settings = &s
	}
	for _, r := range root.NetworkRules {
		if r == nil {
			continue
		}
		if r.Action == "connect_active" {
			log.Printf("Backup: rule %s uses an action the desktop app does not have - skipped", r.ID)
			continue
		}
		out.NetworkRules = append(out.NetworkRules, r)
	}
	return out, nil
}

func isJSONObject(raw json.RawMessage) bool { return len(raw) > 0 && raw[0] == '{' }

// unmarshalWithTimes decodes raw into dst after dropping the timestamps in
// raw[list][*] that time.Time cannot read. The mobile apps write "" for "never".
func unmarshalWithTimes(raw []byte, list string, dst any) error {
	if len(raw) == 0 {
		return nil
	}
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(raw, &obj); err != nil {
		return err
	}
	var items []map[string]json.RawMessage
	if len(obj[list]) > 0 {
		if err := json.Unmarshal(obj[list], &items); err != nil {
			return err
		}
	}
	for _, item := range items {
		for _, key := range []string{"created_at", "last_connected"} {
			var t time.Time
			if v, ok := item[key]; ok && json.Unmarshal(v, &t) != nil {
				delete(item, key)
			}
		}
	}
	fixed, err := json.Marshal(items)
	if err != nil {
		return err
	}
	obj[list] = fixed
	if fixed, err = json.Marshal(obj); err != nil {
		return err
	}
	return json.Unmarshal(fixed, dst)
}
