package main

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"runtime"
	"testing"
	"time"

	"github.com/hoep/privycs/desktop/internal/update"
)

// updateServer offers version with the given package and returns an updater
// that talks to it.
func updateServer(t *testing.T, version string, pkg, served []byte) (*updater, *int) {
	t.Helper()
	old := AppVersion
	AppVersion = "v1.1.7.0"
	t.Cleanup(func() { AppVersion = old })
	pub, key, _ := ed25519.GenerateKey(nil)
	checks := 0
	mux := http.NewServeMux()
	srv := httptest.NewTLSServer(mux)
	t.Cleanup(srv.Close)
	mux.HandleFunc("/manifest.json", func(w http.ResponseWriter, r *http.Request) {
		checks++
		sum := sha256.Sum256(pkg)
		raw, _ := update.Sign(update.Manifest{Schema: update.Schema, Platforms: map[string]update.Release{
			runtime.GOOS + "-" + runtime.GOARCH: {Version: version, URL: srv.URL + "/app.zip",
				SHA256: hex.EncodeToString(sum[:]), Size: int64(len(pkg))},
		}}, key)
		_, _ = w.Write(raw)
	})
	mux.HandleFunc("/app.zip", func(w http.ResponseWriter, r *http.Request) { _, _ = w.Write(served) })
	u := newUpdater(t.TempDir(), nil)
	u.url, u.key, u.client = srv.URL+"/manifest.json", pub, srv.Client()
	return u, &checks
}

func TestUpdateIsOfferedAndRemembered(t *testing.T) {
	u, checks := updateServer(t, "1.1.7.1", []byte("new"), []byte("new"))
	if err := u.check(context.Background(), true); err != nil {
		t.Fatal(err)
	}
	if s := u.snapshot(); s.AvailableVersion != "1.1.7.1" || s.Error != "" || s.Phase != "" {
		t.Fatalf("not offered: %+v", s)
	}
	// Next start the same day: known without asking again.
	again := newUpdater(u.dir, nil)
	again.key = u.key
	if at := again.restore(); time.Since(at) > time.Minute {
		t.Fatalf("check was not remembered: %v", at)
	}
	if again.snapshot().AvailableVersion != "1.1.7.1" || *checks != 1 {
		t.Fatalf("remembered state is wrong: %+v, %d checks", again.snapshot(), *checks)
	}
	// A cache somebody changed does not count.
	other, _, _ := ed25519.GenerateKey(nil)
	foreign := newUpdater(u.dir, nil)
	foreign.key = other
	if !foreign.restore().IsZero() || foreign.snapshot().AvailableVersion != "" {
		t.Error("used a cached manifest with a wrong signature")
	}
}

func TestUpdateNotOffered(t *testing.T) {
	for _, v := range []string{"1.1.7.0", "1.1.6.12"} {
		u, _ := updateServer(t, v, []byte("x"), []byte("x"))
		if err := u.check(context.Background(), true); err != nil || u.snapshot().AvailableVersion != "" {
			t.Errorf("offered %s to 1.1.7.0 (%v)", v, err)
		}
	}
	u, _ := updateServer(t, "1.1.7.1", []byte("x"), []byte("x"))
	u.key, _, _ = ed25519.GenerateKey(nil)
	if err := u.check(context.Background(), false); err == nil || u.snapshot().AvailableVersion != "" {
		t.Error("accepted a manifest with a wrong signature")
	}
	if u.snapshot().Error != "" {
		t.Error("the daily check must not show an error")
	}
	_ = u.check(context.Background(), true)
	if u.snapshot().Error != updateErrCheck {
		t.Error("a check by hand must show the error")
	}
}

func TestUpdateDownload(t *testing.T) {
	u, _ := updateServer(t, "1.1.7.1", []byte("genuine"), []byte("genuine"))
	_ = u.check(context.Background(), true)
	path, err := u.download(context.Background(), u.release)
	if err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(path); string(b) != "genuine" {
		t.Fatalf("wrong file: %q", b)
	}

	u, _ = updateServer(t, "1.1.7.1", []byte("genuine"), []byte("swapped"))
	u.state.CanInstall = true
	_ = u.check(context.Background(), true)
	if u.install(context.Background()) {
		t.Fatal("went on with a changed package")
	}
	if s := u.snapshot(); s.Error != updateErrDownload || s.Phase != "" {
		t.Errorf("state after a changed package: %+v", s)
	}
	if left, _ := os.ReadDir(u.packageDir()); len(left) != 0 {
		t.Error("the changed package was kept")
	}
}

func TestUpdateThatDidNotArrive(t *testing.T) {
	old := AppVersion
	AppVersion = "v1.1.7.0"
	defer func() { AppVersion = old }()
	for want, key := range map[string]string{"1.1.7.1": updateErrInstall, "1.1.7.0": ""} {
		u := newUpdater(t.TempDir(), nil)
		_ = os.WriteFile(u.pendingPath(), []byte(want), 0600)
		u.restore()
		if got := u.snapshot().Error; got != key {
			t.Errorf("pending %s: error %q, want %q", want, got, key)
		}
		if _, err := os.Stat(u.pendingPath()); err == nil {
			t.Error("marker was not removed")
		}
	}
}

func TestEmbeddedUpdateKey(t *testing.T) {
	if updatePublicKey() == nil {
		t.Fatal("the update key in update_key.go is not valid")
	}
}

func TestParseSigningRequirement(t *testing.T) {
	good := `identifier "com.privycs.vpn" and anchor apple generic and certificate leaf[subject.OU] = ABCDE12345`
	if got := parseSigningRequirement("designated => " + good + "\n"); got != good {
		t.Errorf("got %q", got)
	}
	for _, bad := range []string{"", `# designated => cdhash H"00"`, `designated => identifier "x" and anchor apple generic`} {
		if got := parseSigningRequirement(bad); got != "" {
			t.Errorf("accepted %q as %q", bad, got)
		}
	}
}
