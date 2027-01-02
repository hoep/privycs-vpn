package main

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// Files an OpenVPN profile may refer to. The helper gets the profile as text
// and never opens a file named in it: it is root, the user may not be.
var ovpnFileDirective = regexp.MustCompile(`^\s*(ca|cert|key|extra-certs|tls-auth|tls-crypt|tls-crypt-v2)\s+(?:"([^"]+)"|'([^']+)'|(\S+))(?:\s+([01]))?\s*$`)

// inlineOvpnFiles puts the contents of such files into the profile.
func inlineOvpnFiles(profile string, read func(string) ([]byte, error)) string {
	lines := strings.Split(profile, "\n")
	for i, line := range lines {
		m := ovpnFileDirective.FindStringSubmatch(strings.TrimRight(line, "\r"))
		if m == nil {
			continue
		}
		path := m[2] + m[3] + m[4]
		if !filepath.IsAbs(path) {
			continue
		}
		b, err := read(path)
		if err != nil {
			continue // the core then names the directive
		}
		lines[i] = "<" + m[1] + ">\n" + strings.TrimSpace(string(b)) + "\n</" + m[1] + ">"
		if m[1] == "tls-auth" && m[5] != "" {
			lines[i] += "\nkey-direction " + m[5]
		}
	}
	return strings.Join(lines, "\n")
}

// readOvpnLogin reads a credentials file: user name and password, a line each.
func readOvpnLogin(path string) (user, pass string, ok bool) {
	b, err := os.ReadFile(path)
	if err != nil {
		return "", "", false
	}
	l := strings.Split(strings.ReplaceAll(string(b), "\r\n", "\n"), "\n")
	if len(l) < 2 || l[0] == "" {
		return "", "", false
	}
	return l[0], l[1], true
}
