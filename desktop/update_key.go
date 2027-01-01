package main

import (
	"crypto/ed25519"
	"encoding/hex"
)

// updatePublicKeyHex is the ed25519 key that release manifests are signed
// with. It is not secret and not the license key: whoever holds the matching
// private key decides what the apps install. The private key is kept outside
// the repository and outside CI (see scripts/updatemanifest).
const updatePublicKeyHex = "0418b8706b7117bad087bc90ee6d3e33bf8f3c6cb110cd13b70f9ab2086a2a7e"

func updatePublicKey() ed25519.PublicKey {
	b, err := hex.DecodeString(updatePublicKeyHex)
	if err != nil || len(b) != ed25519.PublicKeySize {
		return nil
	}
	return b
}
