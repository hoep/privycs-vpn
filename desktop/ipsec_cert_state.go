package main

import (
	"encoding/json"
	"log"
	"os"
	"path/filepath"
	"strings"
)

// Which client certificate the saved macOS VPN configuration holds.
//
// The bridge skips saving when server and name are unchanged, to spare the user
// an authorization prompt on every connect. It would therefore keep an old
// certificate after a renewal. As with the PPK (ipsec_ppk.go), what was last
// installed is remembered next to the connection and compared. A fingerprint is
// not secret.

func certStatePath(connName string) string {
	return filepath.Join(appDataDir(), connName+".certid")
}

func installedCertID(connName string) string {
	b, err := os.ReadFile(certStatePath(connName))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}

func recordInstalledCertID(connName, id string) {
	if id == "" || id == installedCertID(connName) {
		return
	}
	if err := os.WriteFile(certStatePath(connName), []byte(id+"\n"), 0600); err != nil {
		log.Printf("IPSec: could not record the certificate of %s: %v", connName, err)
	}
}

// rememberInstalledCert fills in the record for a connection configured by a
// version that kept none. The .sswan written at that time names the certificate;
// it must be called before the file is replaced.
func rememberInstalledCert(connName, sswanPath string) {
	if installedCertID(connName) != "" {
		return
	}
	old, err := EncryptedReadFile(sswanPath)
	if err != nil {
		return
	}
	if cert, err := sswanClientCert(string(old)); err == nil {
		recordInstalledCertID(connName, certFingerprint(cert))
	}
}

func profileCertID(profile *sswanProfile) string {
	content, err := json.Marshal(profile)
	if err != nil {
		return ""
	}
	cert, err := sswanClientCert(string(content))
	if err != nil {
		return ""
	}
	return certFingerprint(cert)
}

// certNeedsReconfigure: an empty side means unknown, which is no reason to
// prompt the user.
func certNeedsReconfigure(installed, want string) bool {
	return installed != "" && want != "" && installed != want
}
