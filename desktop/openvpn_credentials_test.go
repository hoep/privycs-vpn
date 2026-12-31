package main

import (
	"bufio"
	"context"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const loginProfile = "client\r\nremote vpn.example.com 1194\r\n# auth-user-pass in a comment\r\nauth-user-pass\r\n<ca>\r\nauth-user-pass\r\n</ca>\r\n"

func TestOvpnAuthRoundTrip(t *testing.T) {
	for _, pass := range []string{"secret", "", ` sp ace "q" \ #;ü `} {
		saved := withOvpnAuth(loginProfile, "user@example.com", pass)
		bare, auth := splitOvpnAuth(saved)
		if !auth.needed || auth.missing() || auth.user != "user@example.com" || auth.pass != pass {
			t.Fatalf("%q: got %+v", pass, auth)
		}
		if want, _ := splitOvpnAuth(loginProfile); bare != want {
			t.Errorf("profile changed:\n%q\n%q", bare, want)
		}
		if again := withOvpnAuth(saved, "other", "x"); strings.Contains(again, "user@example.com") || strings.Count(again, "<auth-user-pass>") != 1 {
			t.Errorf("not replaced: %q", again)
		}
	}
	if _, auth := splitOvpnAuth(loginProfile); !auth.missing() {
		t.Error("must ask")
	}
}

func TestOvpnAuthLeavesOthersAlone(t *testing.T) {
	cert := "client\n<ca>\nauth-user-pass\n</ca>\n#auth-user-pass\n"
	if bare, auth := splitOvpnAuth(cert); auth.needed || bare != cert || withOvpnAuth(cert, "u", "p") != cert {
		t.Error("a certificate-only profile was touched")
	}
	file := filepath.Join(t.TempDir(), "login.txt")
	profile := "client\nauth-user-pass " + file + "\n"
	if _, auth := splitOvpnAuth(profile); !auth.missing() {
		t.Error("the file does not exist, so ask")
	}
	os.WriteFile(file, []byte("u\np\n"), 0600)
	if _, auth := splitOvpnAuth(profile); auth.missing() {
		t.Error("OpenVPN reads the file itself")
	}
}

func TestReimportKeepsCredentials(t *testing.T) {
	saved := withOvpnAuth(loginProfile, "u", "p")
	if !sameOvpnProfile(saved, loginProfile) || sameOvpnProfile(saved, loginProfile+"verb 3\n") {
		t.Error("wrong comparison")
	}
	if _, auth := splitOvpnAuth(keepOvpnAuth(saved, loginProfile+"verb 3\n")); auth.pass != "p" {
		t.Error("credentials lost")
	}
	if got := keepOvpnAuth(saved, "client\n"); got != "client\n" {
		t.Errorf("got %q", got)
	}
}

func TestConfigureKeepsPasswordOutOfTheFile(t *testing.T) {
	o := &OpenVPNProtocol{configPath: filepath.Join(t.TempDir(), "x.ovpn")}
	if err := o.Configure([]byte(withOvpnAuth(loginProfile, "someuser", "s3cret-pw"))); err != nil {
		t.Fatal(err)
	}
	written, err := EncryptedReadFile(o.configPath)
	if err != nil {
		t.Fatal(err)
	}
	if s := string(written); strings.Contains(s, "s3cret-pw") || strings.Contains(s, "someuser") || !strings.HasPrefix(s, "management-query-passwords\n") {
		t.Errorf("file: %q", s)
	}
	if o.auth.pass != "s3cret-pw" {
		t.Error("login not staged")
	}
	o.Configure([]byte("client\n"))
	if o.auth.needed {
		t.Error("login of the profile before is still staged")
	}
}

func TestLoginAnswersOnceAfterRejection(t *testing.T) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	_, port, _ := net.SplitHostPort(l.Addr().String())
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	rejected := make(chan bool, 1)
	go answerOvpnLogin(ctx, port, `us"er`, `pa\ss`, func() { rejected <- true })
	if early, err := l.Accept(); err == nil {
		early.Close() // must try again
	}
	c, err := l.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	r := bufio.NewReader(c)
	c.Write([]byte(">INFO:hello\r\n>PASSWORD:Need 'Auth' username/password\r\n"))
	user, _ := r.ReadString('\n')
	pass, _ := r.ReadString('\n')
	if user != `username "Auth" "us\"er"`+"\n" || pass != `password "Auth" "pa\\ss"`+"\n" {
		t.Fatalf("got %q %q", user, pass)
	}
	c.Write([]byte(">PASSWORD:Verification Failed: 'Auth'\r\n>PASSWORD:Need 'Auth' username/password\r\n"))
	<-rejected
	c.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	if line, err := r.ReadString('\n'); err == nil {
		t.Errorf("sent a rejected login again: %q", line)
	}
}

func TestAutomaticConnectDoesNotRepeatOrNag(t *testing.T) {
	a := &App{}
	saved := withOvpnAuth(loginProfile, "u", "wrong")
	ask := func(content string) error {
		return a.credentialError("connection", "c", "p", "Home", "openvpn", content)
	}
	if err := ask(saved); err != nil {
		t.Fatal(err)
	}
	a.askForCredentials("connection", "c", "p", "Home", saved, true)
	a.CancelCredentials()

	a.credentials.setAuto(true)
	if err := ask(saved); !errors.Is(err, errCredentialsRejected) || a.credentials.current() != nil {
		t.Errorf("automatic: err=%v dialog=%v", err, a.credentials.current())
	}
	if err := ask(withOvpnAuth(loginProfile, "u", "right")); err != nil {
		t.Errorf("a changed password must be tried: %v", err)
	}
	a.credentials.setAuto(false)
	if err := ask(saved); err != nil {
		t.Errorf("the user may try again: %v", err)
	}
	if err := ask(loginProfile); !errors.Is(err, errCredentialsMissing) || a.credentials.current() == nil {
		t.Error("the user must be asked")
	}
	a.credentials.remember("p", "u", "session")
	if err := ask(a.credentials.fill("p", "openvpn", loginProfile)); err != nil {
		t.Errorf("session login not used: %v", err)
	}
}
