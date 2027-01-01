package update

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"strings"
	"testing"
)

func testManifest() Manifest {
	return Manifest{Schema: Schema, IssuedAt: "2027-01-01T00:00:00Z", Platforms: map[string]Release{
		"linux-amd64": {Version: "1.1.7.0", URL: "https://example.com/a.deb", SHA256: strings.Repeat("ab", 32), Size: 10},
	}}
}

func TestSignAndVerify(t *testing.T) {
	pub, key, _ := ed25519.GenerateKey(nil)
	raw, err := Sign(testManifest(), key)
	if err != nil {
		t.Fatal(err)
	}
	m, err := Verify(raw, pub)
	if err != nil {
		t.Fatal(err)
	}
	if r, ok := m.Newer("linux-amd64", "v1.1.6.12"); !ok || r.Version != "1.1.7.0" {
		t.Fatalf("newer release not offered: %+v %v", r, ok)
	}

	other, _, _ := ed25519.GenerateKey(nil)
	if _, err := Verify(raw, other); err == nil {
		t.Error("accepted a manifest signed with another key")
	}
	if _, err := Verify(raw, nil); err == nil {
		t.Error("accepted a manifest without a key")
	}

	// Content of one manifest, signature of another.
	m2 := testManifest()
	m2.Platforms["linux-amd64"] = Release{Version: "9.9.9.9"}
	raw2, _ := Sign(m2, key)
	var a, b envelope
	_ = json.Unmarshal(raw, &a)
	_ = json.Unmarshal(raw2, &b)
	mixed, _ := json.Marshal(envelope{Payload: b.Payload, Signature: a.Signature})
	if _, err := Verify(mixed, pub); err == nil {
		t.Error("accepted a changed payload")
	}

	// The website answers unknown paths with its start page.
	if _, err := Verify([]byte("<!doctype html><html></html>"), pub); err == nil {
		t.Error("accepted a web page")
	}

	m3 := testManifest()
	m3.Schema = 2
	raw3, _ := Sign(m3, key)
	if _, err := Verify(raw3, pub); err == nil {
		t.Error("accepted an unknown schema")
	}
}

func TestNewerNeverGoesBack(t *testing.T) {
	m := testManifest()
	for _, current := range []string{"v1.1.7.0", "1.1.7.1", "v2.0", "dev", ""} {
		if _, ok := m.Newer("linux-amd64", current); ok {
			t.Errorf("offered 1.1.7.0 to %q", current)
		}
	}
	if _, ok := m.Newer("windows-amd64", "1.0.0"); ok {
		t.Error("offered a release for a platform that has none")
	}
}

func TestCompare(t *testing.T) {
	for _, c := range []struct {
		a, b string
		want int
	}{{"1.1.6.9", "1.1.6.12", -1}, {"v1.2", "1.1.9.9", 1}, {"1.1.7", "1.1.7.0", 0}} {
		if got, err := Compare(c.a, c.b); err != nil || got != c.want {
			t.Errorf("Compare(%s,%s)=%d,%v want %d", c.a, c.b, got, err, c.want)
		}
	}
	for _, bad := range []string{"", "1", "1.-2", "1.x", "1.1.1+2"} {
		if _, err := Compare(bad, "1.0"); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}

func TestCopyVerified(t *testing.T) {
	data := bytes.Repeat([]byte("privycs"), 100000)
	sum := sha256.Sum256(data)
	r := Release{URL: "https://example.com/x", SHA256: hex.EncodeToString(sum[:]), Size: int64(len(data))}
	if err := r.CheckPackage(); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	if err := r.CopyVerified(&out, bytes.NewReader(data), nil); err != nil || !bytes.Equal(out.Bytes(), data) {
		t.Fatalf("good download refused: %v", err)
	}
	changed := bytes.Clone(data)
	changed[5] ^= 1
	for name, d := range map[string][]byte{"changed": changed, "short": data[:100], "long": append(bytes.Clone(data), 1)} {
		if r.CopyVerified(&bytes.Buffer{}, bytes.NewReader(d), nil) == nil {
			t.Errorf("accepted a %s download", name)
		}
	}
	for _, u := range []string{"http://example.com/x", "file:///etc/passwd", "https://", ""} {
		r.URL = u
		if r.CheckPackage() == nil {
			t.Errorf("accepted address %q", u)
		}
	}
}
