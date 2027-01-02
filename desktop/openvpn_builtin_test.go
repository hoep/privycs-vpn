package main

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestInlineOvpnFiles(t *testing.T) {
	read := func(p string) ([]byte, error) {
		if p == "/k/my ca.crt" || p == "/k/ta.key" {
			return []byte("DATA\n"), nil
		}
		return nil, errors.New("no")
	}
	in := "client\nca \"/k/my ca.crt\"\r\ntls-auth /k/ta.key 1\ncert rel.crt\nkey /k/none\n<cert>\nx\n</cert>"
	want := "client\n<ca>\nDATA\n</ca>\n<tls-auth>\nDATA\n</tls-auth>\nkey-direction 1\ncert rel.crt\nkey /k/none\n<cert>\nx\n</cert>"
	if got := inlineOvpnFiles(in, read); got != want {
		t.Errorf("%q", got)
	}
}

func TestReadOvpnLogin(t *testing.T) {
	f := filepath.Join(t.TempDir(), "login")
	os.WriteFile(f, []byte("me\r\ns3cret \r\n"), 0o600)
	if u, p, ok := readOvpnLogin(f); !ok || u != "me" || p != "s3cret " {
		t.Errorf("%q %q %v", u, p, ok)
	}
	os.WriteFile(f, []byte("me"), 0o600)
	if _, _, ok := readOvpnLogin(f); ok {
		t.Error("no password accepted")
	}
}
