package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"software.sslmate.com/src/go-pkcs12"
)

type testCA struct {
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
}

func newTestCA(t *testing.T) testCA {
	t.Helper()
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Test CA"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().AddDate(20, 0, 0),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, _ := x509.ParseCertificate(der)
	return testCA{cert, key}
}

func (ca testCA) issue(t *testing.T, notAfter time.Time) (*x509.Certificate, *ecdsa.PrivateKey) {
	t.Helper()
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tpl := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()), Subject: pkix.Name{CommonName: "device"},
		NotBefore: time.Now().AddDate(-1, 0, 0), NotAfter: notAfter,
	}
	der, err := x509.CreateCertificate(rand.Reader, tpl, ca.cert, &key.PublicKey, ca.key)
	if err != nil {
		t.Fatal(err)
	}
	cert, _ := x509.ParseCertificate(der)
	return cert, key
}

func ovpnWith(t *testing.T, cert *x509.Certificate, key *ecdsa.PrivateKey, extra string) string {
	t.Helper()
	der, _ := x509.MarshalPKCS8PrivateKey(key)
	return "client\nremote vpn.example.com 1194\n" + extra + "<ca>\nCA-BLOCK\n</ca>\n<cert>\n" +
		string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: cert.Raw})) + "</cert>\n<key>\n" +
		string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})) + "</key>\n<tls-crypt>\nTC\n</tls-crypt>\n"
}

func (ca testCA) ovpn(t *testing.T, notAfter time.Time, extra string) string {
	cert, key := ca.issue(t, notAfter)
	return ovpnWith(t, cert, key, extra)
}

func (ca testCA) sswan(t *testing.T, notAfter time.Time, password, extraLocal string) string {
	t.Helper()
	cert, key := ca.issue(t, notAfter)
	p12, err := pkcs12.LegacyDES.Encode(key, cert, []*x509.Certificate{ca.cert}, password)
	if err != nil {
		t.Fatal(err)
	}
	return fmt.Sprintf(`{"uuid":"u","name":"n","remote":{"addr":"vpn.example.com","id":"vpn.example.com"},"local":{"id":"device","p12":%q,"p12-password":%q%s},"mtu":1320,"unknown":1.50}`,
		base64.StdEncoding.EncodeToString(p12), password, extraLocal)
}

func inDays(n int) time.Time { return time.Now().Add(time.Duration(n)*24*time.Hour + time.Hour) }

func TestRenewedProfileOpenVPN(t *testing.T) {
	ca := newTestCA(t)
	current := ca.ovpn(t, inDays(10), "tun-mtu 1300\n# my note\n")
	fetched := ca.ovpn(t, inDays(1000), "verb 3\n")

	merged, cert, err := renewedProfile("openvpn", current, fetched)
	if err != nil {
		t.Fatal(err)
	}
	if time.Until(cert.NotAfter) < 900*24*time.Hour {
		t.Fatalf("old certificate kept: %s", cert.NotAfter)
	}
	if !strings.Contains(merged, "tun-mtu 1300\n# my note\n") || strings.Contains(merged, "verb 3") {
		t.Fatal("lines outside <cert>/<key> changed")
	}
	if !strings.HasSuffix(merged, "</key>\n<tls-crypt>\nTC\n</tls-crypt>\n") {
		t.Fatal("text after <key> changed")
	}
}

func TestRenewedProfileIPSec(t *testing.T) {
	ca := newTestCA(t)
	current := ca.sswan(t, inDays(-3), "old-pw", `,"ppk_id":"id1","ppk_psk":"0xabcd"`)
	fetched := ca.sswan(t, inDays(1000), "new-pw", "")

	merged, _, err := renewedProfile("ipsec", current, fetched)
	if err != nil {
		t.Fatal(err)
	}
	var p sswanProfile
	if err := json.Unmarshal([]byte(merged), &p); err != nil {
		t.Fatal(err)
	}
	if p.Local.P12Password != "new-pw" || p.Local.PPKID != "id1" || p.Local.PPKPSK != "0xabcd" || p.MTU != 1320 {
		t.Fatal("password not replaced or PPK/MTU lost")
	}
	if !strings.Contains(merged, `"unknown": 1.50`) {
		t.Fatal("field unknown to this client changed")
	}
}

func TestRenewedProfileRefuses(t *testing.T) {
	ca, other := newTestCA(t), newTestCA(t)
	current := ca.ovpn(t, inDays(10), "")
	good := ca.ovpn(t, inDays(1000), "")
	certA, _ := ca.issue(t, inDays(1000))
	_, keyB := ca.issue(t, inDays(1000))

	for name, fetched := range map[string]string{
		"same profile":  current,
		"ends earlier":  ca.ovpn(t, inDays(5), ""),
		"foreign key":   ovpnWith(t, certA, keyB, ""),
		"cut off":       good[:len(good)/2],
		"empty":         "",
		"error page":    "<html>502</html>",
		"other gateway": other.ovpn(t, inDays(1000), ""),
	} {
		if merged, _, err := renewedProfile("openvpn", current, fetched); err == nil || merged != "" {
			t.Errorf("%s was accepted", name)
		}
	}
	sswan := ca.sswan(t, inDays(10), "pw", "")
	for name, fetched := range map[string]string{
		"same": sswan, "broken p12": strings.Replace(sswan, `"p12":"M`, `"p12":"X`, 1), "no local": `{"remote":{"addr":"x"}}`,
		"wrong password": strings.Replace(ca.sswan(t, inDays(1000), "pw", ""), `"p12-password":"pw"`, `"p12-password":"no"`, 1),
	} {
		if _, _, err := renewedProfile("ipsec", sswan, fetched); err == nil {
			t.Errorf("ipsec %s was accepted", name)
		}
	}
}

func TestGatewayConfigID(t *testing.T) {
	for _, tc := range []struct {
		id, protocol string
		want         int
	}{
		{"gw-openvpn-2", "openvpn", 2}, {"gw-ipsec-2", "ipsec", 2},
		{"gw-ipsec-2", "openvpn", 0}, {"gw-openvpn-2x", "openvpn", 0}, {"gw-openvpn-", "openvpn", 0},
		{"gw-openvpn-02", "openvpn", 0}, {"2f1c", "openvpn", 0},
	} {
		if got, _ := gatewayConfigID(tc.id, tc.protocol); got != tc.want {
			t.Errorf("%s/%s = %d, want %d", tc.id, tc.protocol, got, tc.want)
		}
	}
}

// testRenewer works on its own directory; no real profile is touched.
func testRenewer(t *testing.T, conns ...*SavedConnection) (*certRenewer, *[]string) {
	t.Helper()
	dir := t.TempDir()
	reg := &ConnectionRegistry{Connections: conns, filePath: filepath.Join(dir, "connections.json"), loadedCleanly: true}
	reg.Save()
	var calls []string
	r := &certRenewer{
		registry: reg, pools: func() []*Pool { return nil }, appLock: &sync.RWMutex{},
		access: func() string { return "gw key" }, now: time.Now, statePath: filepath.Join(dir, "state.json"),
	}
	r.loadState()
	r.fetch = func(string, int, time.Duration) (string, error) { return "", errors.New("offline") }
	return r, &calls
}

func serve(r *certRenewer, calls *[]string, answers map[string]any) {
	r.fetch = func(protocol string, id int, _ time.Duration) (string, error) {
		key := fmt.Sprintf("%s-%d", protocol, id)
		*calls = append(*calls, key)
		switch a := answers[key].(type) {
		case string:
			return a, nil
		case int:
			return "", &apiStatusError{a, "status"}
		}
		return "", errors.New("offline")
	}
}

func savedConn(id string, cfgs ...*ProtocolConfig) *SavedConnection {
	return &SavedConnection{ID: id, Name: "My " + id, ActiveConfigID: cfgs[0].ID, ActiveProtocol: cfgs[0].Protocol,
		Protocols: cfgs, DnsOverride: "9.9.9.9", MtuOverride: map[string]int{"openvpn": 1300}}
}

func TestRenewReplacesInPlace(t *testing.T) {
	ca := newTestCA(t)
	oldO, oldI := ca.ovpn(t, inDays(20), ""), ca.sswan(t, inDays(20), "pw", "")
	newO, newI := ca.ovpn(t, inDays(900), ""), ca.sswan(t, inDays(900), "pw", "")
	fresh := ca.ovpn(t, inDays(200), "")
	r, calls := testRenewer(t,
		// Number 2 exists once per protocol.
		savedConn("a", &ProtocolConfig{ID: "gw-openvpn-2", Protocol: "openvpn", ConfigContent: oldO, Nickname: "nick", AddedAt: "x", LocalAddress: "10.0.0.2"},
			&ProtocolConfig{ID: "gw-ipsec-2", Protocol: "ipsec", ConfigContent: oldI, WindowsRoutesScript: "routes"}),
		savedConn("b", &ProtocolConfig{ID: "gw-openvpn-2", Protocol: "openvpn", ConfigContent: oldO}),
		savedConn("c", &ProtocolConfig{ID: "gw-openvpn-3", Protocol: "openvpn", ConfigContent: fresh},
			&ProtocolConfig{ID: "hand", Protocol: "openvpn", ConfigContent: oldO},
			&ProtocolConfig{ID: "gw-wireguard-2", Protocol: "wireguard", ConfigContent: "[Interface]"}),
	)
	serve(r, calls, map[string]any{"openvpn-2": newO, "ipsec-2": newI})
	r.renew("", false, time.Second)

	if fmt.Sprint(*calls) != "[openvpn-2 ipsec-2]" {
		t.Fatalf("fetched %v", *calls)
	}
	// Read from disk: that is what the next start sees.
	disk := &ConnectionRegistry{filePath: r.registry.filePath}
	disk.load()
	a := disk.Get("a")
	left := func(c *ProtocolConfig) int {
		cert, err := profileClientCert(c.Protocol, c.ConfigContent)
		if err != nil {
			t.Fatal(err)
		}
		return int(time.Until(cert.NotAfter).Hours() / 24)
	}
	if left(a.Protocols[0]) < 800 || left(a.Protocols[1]) < 800 || left(disk.Get("b").Protocols[0]) < 800 {
		t.Fatal("a certificate was not renewed")
	}
	if left(disk.Get("c").Protocols[1]) > 30 {
		t.Fatal("hand-imported profile changed")
	}
	o := a.Protocols[0]
	if len(disk.Connections) != 3 || len(a.Protocols) != 2 || o.ID != "gw-openvpn-2" || o.Nickname != "nick" || o.AddedAt != "x" ||
		o.LocalAddress != "10.0.0.2" || a.Protocols[1].WindowsRoutesScript != "routes" || a.Name != "My a" ||
		a.DnsOverride != "9.9.9.9" || a.MtuOverride["openvpn"] != 1300 || a.ActiveConfigID != "gw-openvpn-2" {
		t.Fatal("user settings or identity changed")
	}
}

func TestRenewKeepsProfileOnGatewayAnswers(t *testing.T) {
	ca := newTestCA(t)
	old := ca.ovpn(t, inDays(20), "")
	for _, tc := range []struct {
		answer any
		notice string
	}{{401, "auth_failed"}, {403, "access_denied"}, {404, "not_found"}, {500, ""}, {nil, ""}, {old, ""}, {"garbage", ""}} {
		r, calls := testRenewer(t, savedConn("a", &ProtocolConfig{ID: "gw-openvpn-1", Protocol: "openvpn", ConfigContent: old}))
		serve(r, calls, map[string]any{"openvpn-1": tc.answer})
		r.renew("", false, time.Second)
		r.renew("", false, time.Second)
		if len(*calls) != 1 {
			t.Errorf("%v: asked %d times", tc.answer, len(*calls))
		}
		if r.registry.Get("a").Protocols[0].ConfigContent != old {
			t.Errorf("%v: profile changed", tc.answer)
		}
		got := ""
		if n := r.Notices(); len(n) > 0 {
			got = n[0].Kind
		}
		if got != tc.notice {
			t.Errorf("%v: notice %q, want %q", tc.answer, got, tc.notice)
		}
		// A failed connect may ask again at once, and the next day is due too.
		r.renew("a", true, time.Second)
		r.renew("a", true, time.Second)
		r.now = func() time.Time { return time.Now().Add(25 * time.Hour) }
		r.renew("", false, time.Second)
		if len(*calls) != 3 {
			t.Errorf("%v: %d requests, want 3", tc.answer, len(*calls))
		}
	}
}

func TestNewAPIKeyLiftsTheDailyLimit(t *testing.T) {
	ca := newTestCA(t)
	old := ca.ovpn(t, inDays(20), "")
	r, calls := testRenewer(t, savedConn("a", &ProtocolConfig{ID: "gw-openvpn-1", Protocol: "openvpn", ConfigContent: old}))
	serve(r, calls, map[string]any{"openvpn-1": 401})
	r.renew("", false, time.Second)
	r.renew("", false, time.Second)
	if len(*calls) != 1 || len(r.Notices()) != 1 {
		t.Fatalf("calls %v, notices %v", *calls, r.Notices())
	}
	r.access = func() string { return "gw other" }
	serve(r, calls, map[string]any{"openvpn-1": ca.ovpn(t, inDays(900), "")})
	r.renew("", false, time.Second)
	if len(*calls) != 2 || len(r.Notices()) != 0 {
		t.Fatalf("calls %v, notices %v", *calls, r.Notices())
	}
}

func TestRenewSurvivesFailedWrite(t *testing.T) {
	ca := newTestCA(t)
	old := ca.ovpn(t, inDays(20), "")
	r, calls := testRenewer(t, savedConn("a", &ProtocolConfig{ID: "gw-openvpn-1", Protocol: "openvpn", ConfigContent: old}))
	serve(r, calls, map[string]any{"openvpn-1": ca.ovpn(t, inDays(900), "")})
	good := r.registry.filePath
	before, _ := os.ReadFile(good)
	// A file where the directory should be makes every write fail, also as root.
	blocker := filepath.Join(t.TempDir(), "file")
	os.WriteFile(blocker, nil, 0600)
	r.registry.filePath = filepath.Join(blocker, "connections.json")
	r.renew("", false, time.Second)

	after, _ := os.ReadFile(good)
	if r.registry.Get("a").Protocols[0].ConfigContent != old || string(before) != string(after) {
		t.Fatal("old profile lost")
	}
}

func TestReplaceConfigContentKeepsNewerEdit(t *testing.T) {
	r, _ := testRenewer(t, savedConn("a", &ProtocolConfig{ID: "x", Protocol: "openvpn", ConfigContent: "edited"}))
	if r.registry.ReplaceConfigContent("a", "x", "before", "renewed") == nil || r.registry.Get("a").Protocols[0].ConfigContent != "edited" {
		t.Fatal("an edit made during the download was overwritten")
	}
}

func TestNoticesWithoutGateway(t *testing.T) {
	ca := newTestCA(t)
	r, calls := testRenewer(t,
		savedConn("soon", &ProtocolConfig{ID: "h1", Protocol: "openvpn", ConfigContent: ca.ovpn(t, inDays(6), "")}),
		savedConn("ended", &ProtocolConfig{ID: "gw-ipsec-1", Protocol: "ipsec", ConfigContent: ca.sswan(t, inDays(-2), "pw", "")}),
		savedConn("later", &ProtocolConfig{ID: "h2", Protocol: "openvpn", ConfigContent: ca.ovpn(t, inDays(9), "")}))
	r.pools = func() []*Pool {
		return []*Pool{{Name: "P", Members: []*PoolMember{
			{Config: &ProtocolConfig{Protocol: "openvpn", ConfigContent: ca.ovpn(t, inDays(3), "")}},
			{Config: &ProtocolConfig{Protocol: "openvpn", ConfigContent: ca.ovpn(t, inDays(5), "")}}}}}
	}
	r.access = func() string { return "" } // no Pro or no gateway
	r.renew("", false, time.Second)
	var got []string
	for _, n := range r.Notices() {
		got = append(got, n.Name+":"+n.Kind)
	}
	if fmt.Sprint(got) != "[My ended:expired P:expiring My soon:expiring]" || len(*calls) != 0 {
		t.Fatalf("notices %v, calls %v", got, *calls)
	}
}

func TestTickAsksAgainThroughTunnel(t *testing.T) {
	r, _ := testRenewer(t)
	r.mu.Lock()
	r.offlineTil = time.Now().Add(time.Hour)
	r.lastCheck = time.Now()
	r.mu.Unlock()
	r.tick(true)
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.offlineTil.IsZero() {
		t.Fatal("a new tunnel must end the offline pause")
	}
}

func TestExpiredCertStopsConnectWithDate(t *testing.T) {
	ca := newTestCA(t)
	c := savedConn("a", &ProtocolConfig{ID: "gw-openvpn-1", Protocol: "openvpn", ConfigContent: ca.ovpn(t, inDays(-2), "")})
	r, calls := testRenewer(t, c)
	a := &App{certs: r, connections: r.registry}
	r.appLock = &a.mu
	connect := func() error { a.mu.Lock(); defer a.mu.Unlock(); return a.ensureCertForConnect(c) }

	want := "certificate_expired:" + inDays(-2).Local().Format("2006-01-02")
	if err := connect(); err == nil || err.Error() != want {
		t.Fatalf("got %v, want %s", err, want)
	}
	r.forced = map[string]time.Time{}
	serve(r, calls, map[string]any{"openvpn-1": ca.ovpn(t, inDays(900), "")})
	if err := connect(); err != nil {
		t.Fatalf("renewable certificate still refused: %v", err)
	}
}

func TestAPIErrorsCarryStatus(t *testing.T) {
	code := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if req.Header.Get("Authorization") != "Bearer k" {
			t.Error("API key missing")
		}
		w.WriteHeader(code)
	}))
	a := &App{settings: &AppSettings{GatewayURL: srv.URL, APIKey: "k"}}
	for _, code = range []int{401, 403, 404, 500} {
		_, err := a.fetchConfig("openvpn", 1, time.Second)
		var status *apiStatusError
		if !errors.As(err, &status) || status.Code != code {
			t.Errorf("%d: %v", code, err)
		}
	}
	srv.Close()
	_, err := a.fetchConfig("openvpn", 1, time.Second)
	var status *apiStatusError
	if err == nil || errors.As(err, &status) {
		t.Errorf("offline: %v", err)
	}
}

func TestMacOSCertRecord(t *testing.T) {
	t.Setenv("XDG_DATA_HOME", t.TempDir())
	os.MkdirAll(appDataDir(), 0700)
	ca := newTestCA(t)
	first, second := ca.sswan(t, inDays(20), "pw", ""), ca.sswan(t, inDays(900), "pw", "")
	id := func(s string) string {
		var p sswanProfile
		json.Unmarshal([]byte(s), &p)
		return profileCertID(&p)
	}
	path := filepath.Join(appDataDir(), "gw-ipsec-1.sswan")
	if certNeedsReconfigure(installedCertID("gw-ipsec-1"), id(first)) {
		t.Fatal("prompt without a known change")
	}
	os.WriteFile(path, []byte(first), 0600)
	rememberInstalledCert("gw-ipsec-1", path)
	if certNeedsReconfigure(installedCertID("gw-ipsec-1"), id(first)) || !certNeedsReconfigure(installedCertID("gw-ipsec-1"), id(second)) {
		t.Fatal("renewed certificate not noticed")
	}
}

func TestNoticeGoesWhenProfileIsReplaced(t *testing.T) {
	ca := newTestCA(t)
	good := &ProtocolConfig{ID: "x", Protocol: "openvpn", Filename: "a.ovpn", ConfigContent: ca.ovpn(t, inDays(900), "")}
	ended := &ProtocolConfig{ID: "y", Protocol: "openvpn", Filename: "b.ovpn", ConfigContent: ca.ovpn(t, inDays(-2), "")}
	r, _ := testRenewer(t, savedConn("a", good, ended))
	r.renew("", false, time.Second)
	if n := r.Notices(); len(n) != 1 || n[0].Name != "My a – b.ovpn" {
		t.Fatalf("notices %v", n)
	}
	r.lastCheck, r.seen = time.Now(), r.registry.changes.Load()
	if err := r.registry.ReplaceConfigContent("a", "y", ended.ConfigContent, good.ConfigContent); err != nil {
		t.Fatal(err)
	}
	r.tick(false)
	for i := 0; i < 100 && len(r.Notices()) != 0; i++ {
		time.Sleep(20 * time.Millisecond)
	}
	if n := r.Notices(); len(n) != 0 {
		t.Fatalf("stale notices %v", n)
	}
}
