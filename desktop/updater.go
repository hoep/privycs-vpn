package main

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	wailsRuntime "github.com/wailsapp/wails/v2/pkg/runtime"

	"github.com/hoep/privycs/desktop/internal/update"
)

const (
	// updateManifestURL is fetched without any identifier: no version, no
	// installation ID, no account.
	updateManifestURL   = "https://www.privycs.com/updates/manifest.json"
	updateCheckInterval = 24 * time.Hour
	updateRetryInterval = time.Hour
	updateStartDelay    = 20 * time.Second
)

// Phases and error keys of UpdateState. The frontend translates them.
const (
	updatePhaseChecking    = "checking"
	updatePhaseDownloading = "downloading"
	updatePhaseVerifying   = "verifying"
	updatePhaseInstalling  = "installing"

	updateErrCheck     = "check_failed"
	updateErrDownload  = "download_failed"
	updateErrVerify    = "verify_failed"
	updateErrInstall   = "install_failed"
	updateErrCancelled = "cancelled"
)

// errUpdateCancelled: the user declined the administrator prompt.
var errUpdateCancelled = errors.New("cancelled by the user")

// errUpdateUntrusted: the package is not the one we published.
var errUpdateUntrusted = errors.New("package is not trusted")

// UpdateState is what the frontend shows.
type UpdateState struct {
	CurrentVersion   string `json:"current_version"`
	AvailableVersion string `json:"available_version,omitempty"`
	// CanInstall: this installation can be updated from inside the app.
	CanInstall bool   `json:"can_install"`
	Platform   string `json:"platform"`
	Phase      string `json:"phase,omitempty"`
	Progress   int    `json:"progress"`
	Error      string `json:"error,omitempty"`
	CheckedAt  string `json:"checked_at,omitempty"`
}

// updateCache keeps the last manifest, so that restarting the app several
// times a day still means one request a day. The manifest is verified again
// whenever it is read.
type updateCache struct {
	CheckedAt time.Time       `json:"checked_at"`
	Manifest  json.RawMessage `json:"manifest"`
}

type updater struct {
	mu      sync.Mutex
	state   UpdateState
	release update.Release
	dir     string
	url     string
	key     ed25519.PublicKey
	client  *http.Client
	notify  func(UpdateState)
}

func newUpdater(dir string, notify func(UpdateState)) *updater {
	return &updater{
		dir:    dir,
		url:    updateManifestURL,
		key:    updatePublicKey(),
		notify: notify,
		client: &http.Client{CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if req.URL.Scheme != "https" || len(via) > 5 {
				return errors.New("redirect refused")
			}
			return nil
		}},
		state: UpdateState{
			CurrentVersion: AppVersion,
			CanInstall:     canInstallUpdate(),
			Platform:       runtime.GOOS,
		},
	}
}

func (u *updater) cachePath() string   { return filepath.Join(u.dir, "update-check.json") }
func (u *updater) pendingPath() string { return filepath.Join(u.dir, "update-pending") }
func (u *updater) packageDir() string  { return filepath.Join(u.dir, "updates") }

func (u *updater) snapshot() UpdateState {
	u.mu.Lock()
	defer u.mu.Unlock()
	return u.state
}

func (u *updater) change(f func(*UpdateState)) UpdateState {
	u.mu.Lock()
	f(&u.state)
	s := u.state
	u.mu.Unlock()
	if u.notify != nil {
		u.notify(s)
	}
	return s
}

// begin claims the updater for one operation at a time.
func (u *updater) begin(phase string) bool {
	u.mu.Lock()
	if u.state.Phase != "" {
		u.mu.Unlock()
		return false
	}
	u.state.Phase, u.state.Progress, u.state.Error = phase, 0, ""
	s := u.state
	u.mu.Unlock()
	if u.notify != nil {
		u.notify(s)
	}
	return true
}

func (u *updater) fail(key string, err error) {
	log.Printf("Update: %s: %v", key, err)
	u.change(func(s *UpdateState) { s.Phase, s.Progress, s.Error = "", 0, key })
}

// apply takes over a verified manifest.
func (u *updater) apply(raw []byte, at time.Time) error {
	m, err := update.Verify(raw, u.key)
	if err != nil {
		return err
	}
	r, newer := m.Newer(runtime.GOOS+"-"+runtime.GOARCH, AppVersion)
	u.mu.Lock()
	u.release = r
	u.state.AvailableVersion = ""
	if newer {
		u.state.AvailableVersion = r.Version
	}
	u.state.CheckedAt = at.UTC().Format(time.RFC3339)
	u.mu.Unlock()
	return nil
}

// restore cleans up after the last update and reads the last manifest.
func (u *updater) restore() time.Time {
	os.RemoveAll(u.packageDir())
	if b, err := os.ReadFile(u.pendingPath()); err == nil {
		os.Remove(u.pendingPath())
		want := strings.TrimSpace(string(b))
		if c, err := update.Compare(AppVersion, want); err == nil && c < 0 {
			log.Printf("Update: version %s was not installed, still running %s", want, AppVersion)
			u.change(func(s *UpdateState) { s.Error = updateErrInstall })
		} else {
			log.Printf("Update: now running %s", AppVersion)
		}
	}
	b, err := os.ReadFile(u.cachePath())
	if err != nil {
		return time.Time{}
	}
	var c updateCache
	if json.Unmarshal(b, &c) != nil || c.CheckedAt.After(time.Now()) || u.apply(c.Manifest, c.CheckedAt) != nil {
		return time.Time{}
	}
	u.change(func(*UpdateState) {})
	return c.CheckedAt
}

// check asks for the current version. A check in the background reports no
// error: being offline is normal for a VPN client.
func (u *updater) check(ctx context.Context, manual bool) error {
	if !u.begin(updatePhaseChecking) {
		return nil
	}
	raw, err := u.fetchManifest(ctx)
	now := time.Now()
	if err == nil {
		err = u.apply(raw, now)
	}
	if err != nil {
		log.Printf("Update: check failed: %v", err)
		u.change(func(s *UpdateState) {
			s.Phase = ""
			if manual {
				s.Error = updateErrCheck
			}
		})
		return err
	}
	if b, err := json.Marshal(updateCache{CheckedAt: now, Manifest: raw}); err == nil {
		if err := atomicWriteFile(u.cachePath(), b, 0600); err != nil {
			log.Printf("Update: cannot remember the check: %v", err)
		}
	}
	u.change(func(s *UpdateState) { s.Phase = "" })
	return nil
}

func (u *updater) get(ctx context.Context, url string) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "PrivycsVPN")
	resp, err := u.client.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		return nil, fmt.Errorf("server answered %s", resp.Status)
	}
	return resp, nil
}

func (u *updater) fetchManifest(ctx context.Context) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	resp, err := u.get(ctx, u.url)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	return io.ReadAll(io.LimitReader(resp.Body, update.MaxEnvelopeBytes+1))
}

// download fetches the package into a fresh private folder and verifies size
// and checksum from the signed manifest.
func (u *updater) download(ctx context.Context, r update.Release) (string, error) {
	if err := r.CheckPackage(); err != nil {
		return "", err
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Minute)
	defer cancel()
	os.RemoveAll(u.packageDir())
	if err := os.MkdirAll(u.packageDir(), 0700); err != nil {
		return "", err
	}
	resp, err := u.get(ctx, r.URL)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	path := filepath.Join(u.packageDir(), "privycs-vpn-"+r.Version+filepath.Ext(r.URL))
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return "", err
	}
	last := 0
	err = r.CopyVerified(f, resp.Body, func(done int64) {
		if p := int(done * 100 / r.Size); p != last {
			last = p
			u.change(func(s *UpdateState) { s.Progress = p })
		}
	})
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		os.Remove(path)
		return "", err
	}
	return path, nil
}

// install downloads the package and hands it to the platform. It returns true
// when the app has to quit so the update can finish.
func (u *updater) install(ctx context.Context) bool {
	u.mu.Lock()
	r, ready := u.release, u.state.AvailableVersion != "" && u.state.CanInstall
	u.mu.Unlock()
	if !ready || !u.begin(updatePhaseDownloading) {
		return false
	}
	log.Printf("Update: installing %s over %s", r.Version, AppVersion)
	path, err := u.download(ctx, r)
	if err != nil {
		u.fail(updateErrDownload, err)
		return false
	}
	// Written first: whatever happens to this process from here on, the next
	// start can tell whether the update arrived.
	if err := os.WriteFile(u.pendingPath(), []byte(r.Version), 0600); err != nil {
		u.fail(updateErrInstall, err)
		return false
	}
	u.change(func(s *UpdateState) { s.Phase = updatePhaseVerifying })
	err = installUpdatePackage(path, r, func() {
		u.change(func(s *UpdateState) { s.Phase = updatePhaseInstalling })
	})
	if err != nil {
		os.Remove(u.pendingPath())
		switch {
		case errors.Is(err, errUpdateCancelled):
			u.fail(updateErrCancelled, err)
		case errors.Is(err, errUpdateUntrusted):
			u.fail(updateErrVerify, err)
		default:
			u.fail(updateErrInstall, err)
		}
		return false
	}
	return true
}

// loop checks once a day while enabled says so.
func (u *updater) loop(ctx context.Context, enabled func() bool) {
	last := u.restore()
	wait := updateStartDelay
	for {
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
		wait = updateRetryInterval
		if t, err := time.Parse(time.RFC3339, u.snapshot().CheckedAt); err == nil {
			last = t // the user may have checked by hand
		}
		if !enabled() || time.Since(last) < updateCheckInterval {
			continue
		}
		_ = u.check(ctx, false)
	}
}

// startUpdater runs at startup. A build without a version number (wails dev)
// never asks.
func (a *App) startUpdater() {
	a.updates = newUpdater(appDataDir(), func(s UpdateState) {
		if a.ctx != nil {
			wailsRuntime.EventsEmit(a.ctx, "update:state", s)
		}
	})
	if _, err := update.Compare(AppVersion, AppVersion); err != nil {
		return
	}
	go a.updates.loop(a.ctx, func() bool {
		a.mu.RLock()
		defer a.mu.RUnlock()
		return a.settings != nil && !a.settings.UpdateCheckDisabled
	})
}

// GetUpdateState returns what is known about a new version.
func (a *App) GetUpdateState() UpdateState {
	if a.updates == nil {
		return UpdateState{CurrentVersion: AppVersion, Platform: runtime.GOOS}
	}
	return a.updates.snapshot()
}

// CheckForUpdate asks now, also when the daily check is switched off.
func (a *App) CheckForUpdate() UpdateState {
	if a.updates != nil {
		_ = a.updates.check(a.ctx, true)
	}
	return a.GetUpdateState()
}

// InstallUpdate downloads, verifies and installs the new version, then
// restarts the app. Only ever called after the user confirmed that the VPN
// will be disconnected.
func (a *App) InstallUpdate() {
	if a.updates == nil {
		return
	}
	go func() {
		if !a.updates.install(a.ctx) {
			return
		}
		a.mu.Lock()
		a.forceQuit = true
		a.mu.Unlock()
		// shutdown() disconnects the tunnel and releases the kill switch.
		wailsRuntime.Quit(a.ctx)
	}()
}
