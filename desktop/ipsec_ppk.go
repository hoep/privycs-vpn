package main

import (
	"encoding/hex"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
)

// RFC 8784 Postquantum Preshared Key handling for the IPSec paths.
//
// Deliberately in a file with NO build tag: the parsing and the
// reuse-decision logic are the parts worth testing, and this box (and
// the CI Linux job) can run `go test` on them. The platform-specific
// consumer lives in nevpn_macos.go behind `//go:build darwin`.
//
// Unit of the override: a PPK belongs to a gateway *interface* marked
// `pq_safe`. The agent writes `ppk_id` + a `ppk` secret block into the
// server's swanctl config AND `ppk_required = yes` into both the local
// and the remote auth block. That last part is why none of this may
// fail soft: a client that cannot present the matching key is refused
// during IKE_AUTH, so "connect without the PPK" is not an outcome that
// exists — only a worse error message.

// ppkMaterial is a validated PPK ready to hand to the platform.
type ppkMaterial struct {
	// Identifier goes on the wire in the PPK_IDENTITY notify. Not a
	// secret; safe to log.
	Identifier string
	// Secret is the DECODED key. RFC 8784 defines the PPK as an octet
	// string and strongSwan's `secret = 0x<hex>` is binary, so this
	// holds bytes, not hex text. NEVER log this, not even truncated.
	Secret []byte
}

// resolvePPK extracts the PPK from a parsed .sswan profile.
//
// Returns (nil, nil) when the profile carries no PPK — the ordinary
// case for an interface that is not pq_safe. Returns an error when it
// carries PPK material that cannot be used: a half-filled pair, or a
// secret that is not valid hex. Both are refused rather than dropped,
// because dropping one turns a readable message into an opaque
// IKE_AUTH rejection.
//
// Reads `local.ppk_id` / `local.ppk_psk` first — that is where the
// gateway writes them (server repo: SswanLocal in
// cmd/gateway/sswan_parser.go) and where the Android client has always
// read them. The top-level keys are a fallback for hand-written
// profiles; they were the ONLY ones this client declared until
// v1.1.5.127, which is why a real pq_safe profile's PPK never arrived.
func resolvePPK(profile *sswanProfile) (*ppkMaterial, error) {
	id := firstNonEmpty(profile.Local.PPKID, profile.PPKID)
	raw := firstNonEmpty(profile.Local.PPKPSK, profile.PPKPSK)

	if id == "" && raw == "" {
		return nil, nil
	}
	if id == "" {
		return nil, fmt.Errorf("IPSec profile carries a post-quantum key (ppk_psk) but no ppk_id")
	}
	if raw == "" {
		return nil, fmt.Errorf("IPSec profile carries a post-quantum key identifier (ppk_id) but no ppk_psk")
	}

	secret, err := parsePPKSecret(raw)
	if err != nil {
		return nil, err
	}
	return &ppkMaterial{Identifier: id, Secret: secret}, nil
}

// parsePPKSecret decodes the hex secret. Accepts an optional `0x` /
// `0X` prefix — the agent adds the prefix when the stored value lacks
// it, so both spellings reach clients — and nothing else: no inner
// whitespace, no odd length, no empty result.
//
// hex.DecodeString already rejects non-hex bytes and odd lengths, so
// this is mostly about the prefix and about turning the failure into a
// message that names the field.
func parsePPKSecret(raw string) ([]byte, error) {
	s := strings.TrimSpace(raw)
	if len(s) >= 2 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X') {
		s = s[2:]
	}
	if s == "" {
		return nil, fmt.Errorf("IPSec profile's post-quantum key (ppk_psk) is empty")
	}
	secret, err := hex.DecodeString(s)
	if err != nil {
		// Deliberately does NOT echo the value — it is key material.
		return nil, fmt.Errorf("IPSec profile's post-quantum key (ppk_psk) is not valid hex")
	}
	return secret, nil
}

func firstNonEmpty(candidates ...string) string {
	for _, c := range candidates {
		if t := strings.TrimSpace(c); t != "" {
			return t
		}
	}
	return ""
}

// --- macOS configuration-reuse bookkeeping -------------------------
//
// nevpn_macos.go skips saveToPreferences when the already-saved config
// matches the one it would write, because every save re-imports the
// PKCS#12 into the keychain and makes macOS prompt the user. That
// comparison looks at the server address and the manager's
// localizedDescription only, and the code there warns from experience
// that `authenticationMethod` does NOT reliably survive
// loadFromPreferences — v1.1.5.87 required it, the check never
// matched, and the app re-saved (and prompted) on every single
// connect.
//
// So the PPK identifier is NOT read back off the saved configuration
// to decide this. Whether `ppkConfiguration` round-trips is unknown,
// and guessing wrong in the optimistic direction silently drops a
// rotated key while guessing wrong in the other direction brings back
// the per-connect password prompt. Instead the identifier we last
// successfully configured is recorded here, next to the connection's
// other state, and compared against the one we are about to write.

// ppkStatePath is where the last-configured PPK identifier for a
// connection is remembered. The identifier is not secret (it travels
// in the clear in PPK_IDENTITY), so this is a plain file — unlike the
// .sswan and .p12 next to it, which hold key material and go through
// EncryptedWriteFile.
func ppkStatePath(connName string) string {
	return filepath.Join(appDataDir(), connName+".ppkid")
}

// lastConfiguredPPKID returns the PPK identifier that was in effect
// the last time this connection's VPN configuration was written, or ""
// when there was none (or nothing is recorded yet).
func lastConfiguredPPKID(connName string) string {
	b, err := os.ReadFile(ppkStatePath(connName))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}

// recordConfiguredPPKID stores the identifier just configured. An
// empty id removes the record, so moving a connection from a pq_safe
// interface back to a plain one also counts as a change next time.
func recordConfiguredPPKID(connName, id string) {
	path := ppkStatePath(connName)
	if id == "" {
		os.Remove(path)
		return
	}
	// Best-effort: failing to record it costs one extra save (and one
	// authorization prompt) on the next connect, which is strictly
	// better than skipping a save that was needed.
	if err := os.WriteFile(path, []byte(id+"\n"), 0600); err != nil {
		log.Printf("IPSec: could not record PPK id for %s: %v", connName, err)
	}
}

// ppkNeedsReconfigure reports whether the saved VPN configuration must
// be rewritten because the PPK changed — added, removed or rotated.
//
// Split out as a plain function so the decision is unit-testable
// without a Mac, a keychain or a VPN configuration.
func ppkNeedsReconfigure(lastID, wantID string) bool {
	return lastID != wantID
}
