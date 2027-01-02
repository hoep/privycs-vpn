package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/hoep/privycs/desktop/ovpn3"
)

// OpenVPN on the Mac runs on the OpenVPN 3 core inside this program, in a
// process of its own started by the helper (package ovpn3). Nothing else has to
// be installed.
const ovpnBuiltIn = ovpn3.Available

// The name the helper knows a connection by, so that one profile does not take
// another's tunnel for its own.
func (o *OpenVPNProtocol) tunnelName() string {
	return strings.TrimSuffix(filepath.Base(o.configPath), ".ovpn")
}

func (o *OpenVPNProtocol) upBuiltIn(ctx context.Context) error {
	text, err := os.ReadFile(o.configPath)
	if err == nil && IsEncryptedFile(o.configPath) {
		text, err = EncryptedReadFile(o.configPath)
	}
	if os.IsNotExist(err) {
		return fmt.Errorf("no OpenVPN config file found — import a .ovpn file first")
	} else if err != nil {
		return fmt.Errorf("read the OpenVPN profile: %w", err)
	}
	o.authRejected.Store(false)
	o.tunIface, o.localAddr = "", ""

	args := map[string]string{"name": o.tunnelName(), "profile": inlineOvpnFiles(string(text), os.ReadFile)}
	_, auth := splitOvpnAuth(string(text))
	if o.auth.needed {
		auth = o.auth
	}
	if auth.needed {
		user, pass := auth.user, auth.pass
		if user == "" && auth.fromFile() {
			user, pass, _ = readOvpnLogin(auth.file)
		}
		if user == "" {
			return errCredentialsMissing
		}
		args["login"], args["username"], args["password"] = "yes", user, pass
	}

	client := NewHelperClient()
	if !client.IsHelperReachable() {
		return errors.New("openvpn_helper_missing")
	}
	resp, err := client.sendOnce("ovpn_up", args)
	if err != nil {
		return fmt.Errorf("OpenVPN: %w", err)
	}
	if !resp.Success {
		if strings.Contains(resp.Error, "unknown action") {
			return errors.New("openvpn_helper_outdated")
		}
		return fmt.Errorf("OpenVPN: %s", resp.Error)
	}

	// Wait here instead of in Connect, which knows nothing of the reasons.
	for deadline := time.Now().Add(30 * time.Second); time.Now().Before(deadline); {
		s, ok := o.helperStatus()
		switch {
		case ok && s.State == "connected":
			o.connectedAt = time.Now()
			log.Printf("OpenVPN: connected on %s", s.Interface)
			return nil
		case ok && s.State == "ended" && s.Error == ovpn3.FaultLogin:
			o.authRejected.Store(true)
			return nil // Connect asks for the login again
		case ok && s.State == "ended":
			o.downBuiltIn()
			return errors.New(s.Error)
		}
		select {
		case <-ctx.Done():
			o.downBuiltIn()
			return ctx.Err()
		case <-time.After(200 * time.Millisecond):
		}
	}
	o.downBuiltIn()
	return errors.New("OpenVPN: the server did not answer in time (timed out)")
}

// helperStatus is the state of this connection's tunnel, if it is the one the
// helper runs.
func (o *OpenVPNProtocol) helperStatus() (ovpn3.Status, bool) {
	var s ovpn3.Status
	resp, err := NewHelperClient().sendOnce("ovpn_status", nil)
	if err != nil || !resp.Success || json.Unmarshal(resp.Status, &s) != nil {
		return s, false
	}
	return s, s.Name == o.tunnelName()
}

func (o *OpenVPNProtocol) downBuiltIn() error {
	o.connectedAt = time.Time{}
	// Waits until the tunnel is gone.
	resp, err := NewHelperClient().SendCommand("ovpn_down", nil)
	if err != nil {
		return err
	}
	if !resp.Success && !strings.Contains(resp.Error, "unknown action") {
		return errors.New(resp.Error)
	}
	log.Println("OpenVPN stopped")
	return nil
}

func (o *OpenVPNProtocol) statusBuiltIn() ProtocolStatus {
	status := ProtocolStatus{Protocol: "openvpn", ServerAddress: o.serverAddr, LocalAddress: o.localAddr}
	s, ok := o.helperStatus()
	// While it connects again the interface stays, and nothing goes around it.
	if !ok || s.Interface == "" || s.State == "ended" {
		return status
	}
	if o.connectedAt.IsZero() {
		o.connectedAt = time.Now() // started before the app was
	}
	status.Connected = true
	status.ConnectedAt = o.connectedAt.Format(time.RFC3339)
	if s.Endpoint != "" {
		status.ServerAddress = s.Endpoint
	}
	status.BytesRx, status.BytesTx = getDarwinInterfaceStats(s.Interface)
	if addrs := getInterfaceIPAddresses(s.Interface); addrs != "" {
		o.localAddr, status.LocalAddress = addrs, addrs
	}
	return status
}
