//go:build !windows

package main

import (
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/hoep/privycs/desktop/ovpn3"
)

// safeOvpnProfile copies a profile to where only root can change it, without
// the directives that would run programs. On Windows the OpenVPN service starts
// it with the rights of the user instead.
func safeOvpnProfile(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", fmt.Errorf("config file: %w", err)
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, 4<<20))
	if err != nil {
		return "", fmt.Errorf("config file: %w", err)
	}
	text, dropped, err := ovpn3.Filter(string(raw), ovpn3.Options{KeepScript: systemScript})
	if err != nil {
		return "", err
	}
	if len(dropped) > 0 {
		log.Printf("OpenVPN: left out of the profile because they could run programs as root: %v", dropped)
	}
	dir := filepath.Join(filepath.Dir(helperSocketPath()), "privycs-openvpn-profile")
	if err := os.RemoveAll(dir); err != nil {
		return "", err
	}
	if err := os.Mkdir(dir, 0o700); err != nil {
		return "", err
	}
	safe := filepath.Join(dir, "profile.ovpn")
	return safe, os.WriteFile(safe, []byte(text), 0o600)
}

// systemScript: distributions ship scripts in /etc/openvpn that set the DNS
// servers. They stay allowed as long as only root can change them.
func systemScript(path string) bool {
	if path != filepath.Clean(path) || !strings.HasPrefix(path, "/etc/openvpn/") {
		return false
	}
	real, err := filepath.EvalSymlinks(path)
	if err != nil {
		return false
	}
	for p := real; ; p = filepath.Dir(p) {
		info, err := os.Lstat(p)
		if err != nil || info.Mode().Perm()&0o022 != 0 {
			return false
		}
		if st, ok := info.Sys().(*syscall.Stat_t); !ok || st.Uid != 0 {
			return false
		}
		if p == "/" {
			return true
		}
	}
}
