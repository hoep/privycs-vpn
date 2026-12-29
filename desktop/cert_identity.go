package main

import (
	"bytes"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"time"

	"software.sslmate.com/src/go-pkcs12"
)

// Reading and replacing the client certificate inside a stored profile.
//
// Everything here is a pure function over the profile text: no disk, no
// network, no logging. Errors never carry profile content.

// errNoClientCert: the profile signs in without an inline client certificate
// (WireGuard, a password profile, or a cert referenced as an external file).
var errNoClientCert = errors.New("profile has no inline client certificate")

// profileClientCert returns the client certificate of an OpenVPN or IPSec
// profile, after checking that its private key belongs to it.
func profileClientCert(protocol, content string) (*x509.Certificate, error) {
	switch protocol {
	case "openvpn":
		return ovpnClientCert(content)
	case "ipsec":
		return sswanClientCert(content)
	}
	return nil, errNoClientCert
}

func ovpnClientCert(content string) (*x509.Certificate, error) {
	cert, ok := inlineBlock(content, "cert")
	if !ok {
		return nil, errNoClientCert
	}
	key, ok := inlineBlock(content, "key")
	if !ok {
		return nil, errNoClientCert
	}
	return matchedCert([]byte(cert), []byte(key))
}

func sswanClientCert(content string) (*x509.Certificate, error) {
	var profile sswanProfile
	if err := json.Unmarshal([]byte(content), &profile); err != nil {
		return nil, errors.New("profile is not valid .sswan JSON")
	}
	if profile.Local.P12 == "" {
		return nil, errNoClientCert
	}
	if profile.Remote.Addr == "" {
		return nil, errors.New("profile has no server address")
	}
	p12, err := base64Decode(profile.Local.P12)
	if err != nil {
		return nil, errors.New("PKCS#12 is not valid base64")
	}
	password := profile.Local.P12Password
	if password == "" {
		password = "privycs" // server default, same as the connect paths
	}
	key, leaf, _, err := pkcs12.DecodeChain(p12, password)
	if err != nil {
		return nil, fmt.Errorf("PKCS#12 not readable: %w", err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		return nil, errors.New("PKCS#12 holds an unsupported private key")
	}
	return matchedCert(
		pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leaf.Raw}),
		pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER}),
	)
}

// matchedCert parses the first certificate and fails unless the key is its own.
func matchedCert(certPEM, keyPEM []byte) (*x509.Certificate, error) {
	pair, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		return nil, fmt.Errorf("certificate and key do not form a pair: %w", err)
	}
	return x509.ParseCertificate(pair.Certificate[0])
}

func inlineBlockRange(content, tag string) (start, end int, ok bool) {
	re := regexp.MustCompile(`(?ms)^[ \t]*<` + tag + `>[ \t]*\r?\n(.*?)^[ \t]*</` + tag + `>`)
	m := re.FindAllStringSubmatchIndex(content, -1)
	if len(m) != 1 {
		return 0, 0, false
	}
	return m[0][2], m[0][3], true
}

func inlineBlock(content, tag string) (string, bool) {
	start, end, ok := inlineBlockRange(content, tag)
	if !ok {
		return "", false
	}
	return content[start:end], true
}

var (
	errCertNotNewer = errors.New("the gateway still has the current certificate")
	errCertOtherCA  = errors.New("the certificate comes from another certificate authority")
)

// renewedProfile puts the client certificate and key of fetched into current
// and leaves every other line as it is, so edits by the user survive. It fails,
// and the caller keeps current, unless the new certificate is complete, ends
// later and has the same issuer as the old one. The issuer check matters
// because a profile only stores "gw-<protocol>-<id>": after switching to
// another gateway the same id can belong to a different device.
func renewedProfile(protocol, current, fetched string) (string, *x509.Certificate, error) {
	oldCert, err := profileClientCert(protocol, current)
	if err != nil {
		return "", nil, fmt.Errorf("stored profile: %w", err)
	}
	newCert, err := profileClientCert(protocol, fetched)
	if err != nil {
		return "", nil, fmt.Errorf("fetched profile: %w", err)
	}
	if !bytes.Equal(oldCert.RawIssuer, newCert.RawIssuer) || !bytes.Equal(oldCert.AuthorityKeyId, newCert.AuthorityKeyId) {
		return "", nil, errCertOtherCA
	}
	if !newCert.NotAfter.After(oldCert.NotAfter) {
		return "", nil, errCertNotNewer
	}

	var merged string
	if protocol == "openvpn" {
		merged = current
		for _, tag := range []string{"cert", "key"} {
			block, _ := inlineBlock(fetched, tag)
			start, end, _ := inlineBlockRange(merged, tag)
			merged = merged[:start] + block + merged[end:]
		}
	} else if merged, err = mergeSswanIdentity(current, fetched); err != nil {
		return "", nil, err
	}

	// Read the result back: only a profile that works on its own is stored.
	check, err := profileClientCert(protocol, merged)
	if err != nil || !check.Equal(newCert) {
		return "", nil, errors.New("merged profile is not usable")
	}
	return merged, newCert, nil
}

func mergeSswanIdentity(current, fetched string) (string, error) {
	// RawMessage keeps fields this client does not know, and their numbers.
	parse := func(s string) (top, local map[string]json.RawMessage, err error) {
		if err = json.Unmarshal([]byte(s), &top); err == nil {
			err = json.Unmarshal(top["local"], &local)
		}
		return
	}
	top, local, err := parse(current)
	if err != nil {
		return "", errors.New("stored profile: not valid .sswan JSON")
	}
	newTop, newLocal, err := parse(fetched)
	if err != nil {
		return "", errors.New("fetched profile: not valid .sswan JSON")
	}
	local["p12"] = newLocal["p12"]
	if pw, ok := newLocal["p12-password"]; ok {
		local["p12-password"] = pw
	} else {
		delete(local, "p12-password")
	}
	// Embeds the same client certificate a second time.
	const signed = "macos_signed_profile"
	if _, had := top[signed]; had {
		if v, ok := newTop[signed]; ok {
			top[signed] = v
		} else {
			delete(top, signed)
		}
	}
	if top["local"], err = json.Marshal(local); err != nil {
		return "", err
	}
	out, err := json.MarshalIndent(top, "", "  ")
	return string(out), err
}

// profileCertExpired reports whether the profile's client certificate has
// ended. A profile without a readable certificate is not "expired": connecting
// then fails with its own error.
func profileCertExpired(protocol, content string, now time.Time) (time.Time, bool) {
	cert, err := profileClientCert(protocol, content)
	if err != nil {
		return time.Time{}, false
	}
	return cert.NotAfter, now.After(cert.NotAfter)
}

// certFingerprint identifies a certificate in a file or log. It is not secret.
func certFingerprint(cert *x509.Certificate) string {
	sum := sha256.Sum256(cert.Raw)
	return hex.EncodeToString(sum[:])
}

// certExpiredError is a stable key plus the date; the frontend translates it.
func certExpiredError(expiresAt time.Time) error {
	return fmt.Errorf("certificate_expired:%s", expiresAt.Local().Format("2006-01-02"))
}

// gatewayConfigID splits "gw-<protocol>-<id>", the id given to every profile
// pulled from a gateway. The number alone is NOT unique across protocols.
func gatewayConfigID(id, protocol string) (int, bool) {
	var n int
	rest, ok := strings.CutPrefix(id, "gw-"+protocol+"-")
	if !ok {
		return 0, false
	}
	if _, err := fmt.Sscanf(rest, "%d", &n); err != nil || fmt.Sprint(n) != rest || n <= 0 {
		return 0, false
	}
	return n, true
}
