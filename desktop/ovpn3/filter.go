// Package ovpn3 runs OpenVPN connections: the profile filter for everything
// that reads a profile as root, and, on the Mac, tunnels on the OpenVPN 3 core.
package ovpn3

import (
	"errors"
	"regexp"
	"strings"
)

// An OpenVPN profile can name programs and libraries, and OpenVPN started by
// our helper would run them as root. These directives do that, set their
// environment, or write files.
var dangerous = set(`
	up down ipchange route-up route-pre-down learn-address tls-verify auth-user-pass-verify
	client-connect client-disconnect client-crresponse tls-crypt-v2-verify dns-updown
	plugin engine providers pkcs11-providers iproute script-security
	setenv setenv-safe config cd chroot tmp-dir setcon
	log log-append status writepid replay-persist tls-export-cert
	management management-client management-external-cert management-external-key
	management-client-user management-client-group management-client-auth
	management-up-down management-log-cache management-signal management-hold
	management-forget-disconnect management-query-proxy management-query-remote
	daemon inetd service askpass mktun rmtun errors-to-stderr syslog echo`)

// Directives OpenVPN 3 refuses although they mean nothing to it. The same list
// as in OVPNCompatPreprocessor.swift. What changes the connection itself
// (fragment, socks-proxy, …) is not here and still fails, with its name.
var meaningless = set(`
	memstats pause-exit status-version up-restart management-query-passwords
	dev-node dhcp-release dhcp-renew lladdr register-dns tap-sleep win-sys
	comp-noadapt compat-names keysize mtu-dynamic ncp-disable no-name-remapping
	http-proxy-retry socks-proxy-retry multihome ping-exit ping-timer-rem single-session
	topology auth-user-pass-optional dh x509-username-field
	client-cert-not-required ns-cert-type user group`)

func set(s string) map[string]bool {
	m := map[string]bool{}
	for _, f := range strings.Fields(s) {
		m[f] = true
	}
	return m
}

var (
	directive  = regexp.MustCompile(`^(</?[A-Za-z0-9_-]+>|[A-Za-z0-9_-]+)([ \t\v\f\r]+|$)`)
	scriptPath = regexp.MustCompile(`^/[A-Za-z0-9_./-]+$`)
)

var errProfile = errors.New("the profile is damaged")

// OpenVPN reads lines of up to 256 characters.
const maxLine = 255

// Options of Filter.
type Options struct {
	// Core drops or rewrites what OpenVPN 3 does not know.
	Core bool
	// KeepScript may allow a program for up, down and the like.
	KeepScript func(path string) bool
}

// Filter returns the profile without the directives that could run programs as
// root, and the names of those it left out. It reads lines exactly as OpenVPN
// does, so that none can hide.
func Filter(profile string, opt Options) (string, []string, error) {
	if strings.ContainsRune(profile, 0) {
		return "", nil, errProfile
	}
	var out, dropped []string
	scripts := false
	drop := func(name string) {
		for _, d := range dropped {
			if d == name {
				return
			}
		}
		dropped = append(dropped, name)
	}
	block := ""
	lines := strings.Split(strings.TrimPrefix(profile, "\ufeff"), "\n")
	for _, line := range lines {
		line = strings.TrimSuffix(line, "\r")
		text := strings.TrimLeft(line, " \t\v\f\r")
		if block != "" {
			// OpenVPN only compares the beginning, and a long line reaches it
			// in pieces.
			if strings.HasPrefix(text, "</"+block+">") {
				out, block = append(out, "</"+block+">"), ""
				continue
			}
			if strings.Contains(line, "</") {
				return "", nil, errProfile
			}
			out = append(out, line)
			continue
		}
		if text == "" || text[0] == '#' || text[0] == ';' {
			if len(line) <= maxLine {
				out = append(out, line)
			}
			continue
		}
		// OpenVPN would also take a directive in quotes or with backslashes.
		// Nobody writes that, except to hide one.
		first := directive.FindString(text)
		if first == "" || len(line) > maxLine {
			return "", nil, errProfile
		}
		name := strings.TrimRight(first, " \t\v\f\r")
		rest := strings.TrimSpace(text[len(first):])
		if name[0] == '<' {
			switch tag := name[1 : len(name)-1]; {
			case rest != "" && rest[0] != '#' && rest[0] != ';':
				return "", nil, errProfile
			case tag == "connection" || tag == "/connection":
				// Its lines are directives like any other.
			case tag[0] == '/' || dangerous[tag]:
				return "", nil, errProfile
			default:
				block = tag
			}
			out = append(out, name)
			continue
		}
		name = strings.TrimPrefix(name, "--")
		if (name == "up" || name == "down") && !opt.Core && opt.KeepScript != nil {
			if path := strings.Trim(rest, `"'`); scriptPath.MatchString(path) && opt.KeepScript(path) {
				scripts = true
				out = append(out, name+" "+path)
				continue
			}
		}
		if dangerous[name] {
			if name != "script-security" {
				drop(name)
			}
			continue
		}
		if opt.Core {
			if meaningless[name] {
				continue
			}
			if name == "auth-user-pass" {
				out = append(out, name) // the login comes separately
				continue
			}
			if name == "comp-lzo" {
				if strings.Trim(rest, `"'`) != "no" {
					out = append(out, "compress lzo")
				}
				continue
			}
		}
		out = append(out, line)
	}
	if block != "" {
		return "", nil, errProfile
	}
	if scripts {
		out = append(out, "script-security 2")
	}
	return strings.Join(out, "\n") + "\n", dropped, nil
}

// hasCertificate: without one in the profile the core would ask us for it.
func hasCertificate(profile string) bool {
	for _, line := range strings.Split(profile, "\n") {
		if f := strings.Fields(line); len(f) > 0 && (f[0] == "<cert>" || f[0] == "cert") {
			return true
		}
	}
	return false
}
