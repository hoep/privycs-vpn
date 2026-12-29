//go:build darwin

package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"time"
)

// macOS IPSec via NEVPNManager (Apple built-in IKEv2). These bridge the
// cross-platform IPSecProtocol dispatch (protocol_ipsec.go) to the cgo
// NEVPNManager wrappers in nevpn_macos.go. The non-darwin build gets the
// stubs in protocol_ipsec_nevpn_other.go.

// macosConfigureNEVPN parses the .sswan's cert + identifiers and writes
// a Personal-VPN IKEv2 configuration owned by this app.
func macosConfigureNEVPN(i *IPSecProtocol, profile *sswanProfile) error {
	if profile.Local.P12 == "" {
		return fmt.Errorf("IPSec .sswan profile has no client certificate (p12) — required for NEVPNManager cert auth")
	}
	p12, err := base64Decode(profile.Local.P12)
	if err != nil {
		return fmt.Errorf("decode .sswan PKCS#12: %w", err)
	}
	remoteID := profile.Remote.ID
	if remoteID == "" {
		remoteID = profile.Remote.Addr
	}

	// RFC 8784 PPK, when the source interface is pq_safe. A fault in
	// the material is fatal here rather than dropped: the gateway sets
	// `ppk_required = yes`, so continuing without the key only trades
	// a precise message for a refused IKE_AUTH.
	ppk, err := resolvePPK(profile)
	if err != nil {
		log.Printf("IPSec: %s carries unusable PPK material: %v", i.connName, err)
		return errPPKProfileInvalid
	}
	ppkID, ppkSecret := "", []byte(nil)
	if ppk != nil {
		ppkID, ppkSecret = ppk.Identifier, ppk.Secret
	}

	// The bridge skips saveToPreferences when the saved config looks
	// like the one it would write, to avoid a keychain re-import and
	// the authorization prompt that comes with it. That check compares
	// server address and name only, so it cannot see a PPK that was
	// added, removed or rotated — force the save in that case.
	forceSave := ppkNeedsReconfigure(lastConfiguredPPKID(i.connName), ppkID)

	// The same check cannot see a renewed client certificate either. Never
	// force it while the tunnel is up (connecting, connected, reasserting):
	// saving could interrupt it. The next connect then does it.
	certID := profileCertID(profile)
	status := nevpnStatusRaw()
	tunnelLive := status >= 2 && status <= 4
	certChanged := certNeedsReconfigure(installedCertID(i.connName), certID)
	if certChanged && !tunnelLive {
		forceSave = true
	}

	if err := nevpnConfigure(i.connName, profile.Remote.Addr, remoteID, profile.Local.ID,
		p12, profile.Local.P12Password, ppkID, ppkSecret, forceSave); err != nil {
		if errors.Is(err, errPPKUnsupportedOS) {
			log.Printf("IPSec: %s requires an RFC 8784 PPK (id=%s) but this macOS has no "+
				"NEVPNProtocolIKEv2.ppkConfiguration (needs macOS 15)", i.connName, ppkID)
			// Stable key, translated in the frontend. Not wrapped: the
			// wrapper text would leak into the UI ahead of the message.
			return err
		}
		return fmt.Errorf("NEVPNManager configure: %w", err)
	}
	recordConfiguredPPKID(i.connName, ppkID)
	if !certChanged || forceSave {
		recordInstalledCertID(i.connName, certID)
	}

	if ppkID != "" {
		// The identifier travels in the clear in the PPK_IDENTITY
		// notify, so logging it is fine. The key itself never is.
		log.Printf("IPSec: RFC 8784 PPK applied for %s (id=%s, reconfigured=%v)",
			i.connName, ppkID, forceSave)
	}
	log.Printf("IPSec NEVPNManager config installed for %s -> %s", i.connName, profile.Remote.Addr)
	return nil
}

// macosUpNEVPN starts the tunnel and waits for NEVPNStatusConnected (3).
func macosUpNEVPN(i *IPSecProtocol, _ context.Context) error {
	if err := nevpnStart(); err != nil {
		return fmt.Errorf("NEVPNManager start: %w", err)
	}
	// Poll up to 30s for the IKE_SA to come up (public-cert validation can be
	// slower; parity with the iOS waitForConnected timeout). NEVPNStatus 3 = connected.
	deadline := time.Now().Add(30 * time.Second)
	for time.Now().Before(deadline) {
		if nevpnStatusRaw() == 3 {
			i.connectedAt = time.Now()
			return nil
		}
		time.Sleep(500 * time.Millisecond)
	}
	if nevpnStatusRaw() == 3 {
		i.connectedAt = time.Now()
		return nil
	}
	return fmt.Errorf("IPSec did not establish within 20s (NEVPNManager status=%d)", nevpnStatusRaw())
}

// macosDownNEVPN stops the tunnel.
func macosDownNEVPN(i *IPSecProtocol, _ context.Context) error {
	err := nevpnStop()
	i.connectedAt = time.Time{}
	return err
}

// macosStatusNEVPN reports connected-state. NEVPNConnection exposes no
// public byte counters and no easy inner-IP accessor, so rx/tx stay 0
// and localAddr is empty (same limitation as the iOS IKEv2 path).
func macosStatusNEVPN(_ *IPSecProtocol) (connected bool, localAddr string) {
	return nevpnStatusRaw() == 3, ""
}
