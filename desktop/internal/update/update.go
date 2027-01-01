// Package update reads the signed release manifest that tells the apps which
// version is current. Standard library only: the desktop app verifies with it
// and scripts/updatemanifest signs with it, so both use the same bytes.
//
// On the wire the manifest is one JSON file, the envelope:
//
//	{"payload": base64(JSON Manifest), "signature": base64(ed25519)}
//
// One file instead of two, so a payload can never be paired with the signature
// of another release while the files are being replaced on the server.
package update

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"strconv"
	"strings"
)

// Schema is the manifest version this code understands.
const Schema = 1

// signingContext keeps a signature from being valid for anything else that
// might ever be signed with the same key.
const signingContext = "privycs-vpn-update-v1\n"

// MaxEnvelopeBytes bounds what a client reads from the network.
const MaxEnvelopeBytes = 64 << 10

// maxPackageBytes bounds the size a manifest may announce.
const maxPackageBytes = 500 << 20

// Release describes the current version for one platform.
type Release struct {
	Version string `json:"version"`
	// URL is the package for the desktop, the store page for the mobile apps.
	URL    string `json:"url"`
	SHA256 string `json:"sha256,omitempty"`
	Size   int64  `json:"size,omitempty"`
}

// Manifest lists the current release per platform ("windows-amd64",
// "darwin-arm64", "linux-amd64", "ios", "macos-store", "android", …). A
// platform that is missing has nothing to offer.
type Manifest struct {
	Schema    int                `json:"schema"`
	IssuedAt  string             `json:"issued_at"`
	Platforms map[string]Release `json:"platforms"`
}

type envelope struct {
	Payload   string `json:"payload"`
	Signature string `json:"signature"`
}

// Sign returns the envelope for m.
func Sign(m Manifest, key ed25519.PrivateKey) ([]byte, error) {
	if len(key) != ed25519.PrivateKeySize {
		return nil, errors.New("invalid signing key")
	}
	payload, err := json.Marshal(m)
	if err != nil {
		return nil, err
	}
	sig := ed25519.Sign(key, append([]byte(signingContext), payload...))
	return json.MarshalIndent(envelope{
		Payload:   base64.StdEncoding.EncodeToString(payload),
		Signature: base64.StdEncoding.EncodeToString(sig),
	}, "", "  ")
}

// Verify checks the signature and only then looks at the content.
func Verify(raw []byte, pub ed25519.PublicKey) (*Manifest, error) {
	if len(pub) != ed25519.PublicKeySize {
		return nil, errors.New("no valid update key in this build")
	}
	if len(raw) > MaxEnvelopeBytes {
		return nil, errors.New("manifest too large")
	}
	var e envelope
	if err := json.Unmarshal(raw, &e); err != nil {
		return nil, errors.New("not an update manifest")
	}
	payload, err1 := base64.StdEncoding.DecodeString(e.Payload)
	sig, err2 := base64.StdEncoding.DecodeString(e.Signature)
	if err1 != nil || err2 != nil {
		return nil, errors.New("not an update manifest")
	}
	if !ed25519.Verify(pub, append([]byte(signingContext), payload...), sig) {
		return nil, errors.New("manifest signature is not valid")
	}
	var m Manifest
	if err := json.Unmarshal(payload, &m); err != nil {
		return nil, fmt.Errorf("manifest content: %w", err)
	}
	if m.Schema != Schema {
		return nil, fmt.Errorf("manifest schema %d is not supported", m.Schema)
	}
	return &m, nil
}

// Newer returns the release for platform if it is newer than current. An
// older or equal version is never offered, so a replayed manifest cannot take
// an installation back to an old version.
func (m *Manifest) Newer(platform, current string) (Release, bool) {
	r, ok := m.Platforms[platform]
	if !ok {
		return Release{}, false
	}
	c, err := Compare(r.Version, current)
	if err != nil || c <= 0 {
		return Release{}, false
	}
	return r, true
}

// CheckPackage reports whether the release can be downloaded and verified.
func (r Release) CheckPackage() error {
	if err := r.CheckURL(); err != nil {
		return err
	}
	if b, err := hex.DecodeString(r.SHA256); err != nil || len(b) != sha256.Size {
		return errors.New("release has no valid checksum")
	}
	if r.Size <= 0 || r.Size > maxPackageBytes {
		return errors.New("release has no valid size")
	}
	return nil
}

// CheckURL accepts https addresses only.
func (r Release) CheckURL() error {
	u, err := url.Parse(r.URL)
	if err != nil || u.Scheme != "https" || u.Host == "" || u.User != nil {
		return errors.New("release has no valid address")
	}
	return nil
}

// CopyVerified copies src to dst and fails unless size and checksum match.
// progress may be nil.
func (r Release) CopyVerified(dst io.Writer, src io.Reader, progress func(done int64)) error {
	h := sha256.New()
	buf := make([]byte, 256<<10)
	var done int64
	for {
		n, err := src.Read(buf)
		if n > 0 {
			done += int64(n)
			if done > r.Size {
				return errors.New("download is larger than announced")
			}
			h.Write(buf[:n])
			if _, werr := dst.Write(buf[:n]); werr != nil {
				return werr
			}
			if progress != nil {
				progress(done)
			}
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
	}
	if done != r.Size {
		return errors.New("download is incomplete")
	}
	if !strings.EqualFold(hex.EncodeToString(h.Sum(nil)), r.SHA256) {
		return errors.New("checksum does not match")
	}
	return nil
}

// Compare compares two dotted versions, with or without a leading "v".
func Compare(a, b string) (int, error) {
	x, err := parse(a)
	if err != nil {
		return 0, err
	}
	y, err := parse(b)
	if err != nil {
		return 0, err
	}
	for i := 0; i < max(len(x), len(y)); i++ {
		var p, q int
		if i < len(x) {
			p = x[i]
		}
		if i < len(y) {
			q = y[i]
		}
		if p != q {
			if p < q {
				return -1, nil
			}
			return 1, nil
		}
	}
	return 0, nil
}

func parse(v string) ([]int, error) {
	parts := strings.Split(strings.TrimPrefix(strings.TrimSpace(v), "v"), ".")
	if len(parts) < 2 || len(parts) > 6 {
		return nil, fmt.Errorf("not a version: %q", v)
	}
	out := make([]int, len(parts))
	for i, p := range parts {
		n, err := strconv.ParseUint(p, 10, 31)
		if err != nil {
			return nil, fmt.Errorf("not a version: %q", v)
		}
		out[i] = int(n)
	}
	return out, nil
}
