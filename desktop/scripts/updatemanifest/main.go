// updatemanifest creates the signed manifest the apps read to find out about
// a new version. Called by publish-updates.sh.
//
//	go run scripts/updatemanifest/main.go -genkey -key FILE
//	go run scripts/updatemanifest/main.go -key FILE -dir DIR -base URL \
//	    -stores updates/stores.json -out manifest.json
//
// The private key file is created once with mode 0600. It is never printed.
package main

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/hoep/privycs/desktop/internal/update"
)

// packages maps release files to platforms. Anything else is ignored.
var packages = []struct {
	pattern  *regexp.Regexp
	platform string // $1 is the architecture
}{
	{regexp.MustCompile(`^privycs-vpn-windows-(amd64)-setup-([0-9.]+)\.exe$`), "windows-"},
	{regexp.MustCompile(`^privycs-vpn-darwin-(amd64|arm64)-([0-9.]+)\.zip$`), "darwin-"},
	{regexp.MustCompile(`^privycs-vpn-linux-(amd64|arm64)-([0-9.]+)\.deb$`), "linux-"},
}

// required is what a complete release offers.
var required = []string{"windows-amd64", "darwin-amd64", "darwin-arm64", "linux-amd64", "linux-arm64"}

func main() {
	keyPath := flag.String("key", "", "private key file")
	genkey := flag.Bool("genkey", false, "create the key file and print the public key")
	dir := flag.String("dir", "", "folder with the release files")
	base := flag.String("base", "", "address the files are downloaded from")
	stores := flag.String("stores", "", "JSON file with the store versions of the mobile apps")
	out := flag.String("out", "", "file to write")
	flag.Parse()
	if err := run(*keyPath, *genkey, *dir, *base, *stores, *out); err != nil {
		fmt.Fprintln(os.Stderr, "updatemanifest:", err)
		os.Exit(1)
	}
}

func run(keyPath string, genkey bool, dir, base, stores, out string) error {
	if keyPath == "" {
		return errors.New("-key is missing")
	}
	if genkey {
		return createKey(keyPath)
	}
	key, err := readKey(keyPath)
	if err != nil {
		return err
	}
	m := update.Manifest{
		Schema:    update.Schema,
		IssuedAt:  time.Now().UTC().Format(time.RFC3339),
		Platforms: map[string]update.Release{},
	}
	if stores != "" {
		raw, err := os.ReadFile(stores)
		if err != nil {
			return err
		}
		if err := json.Unmarshal(raw, &m.Platforms); err != nil {
			return fmt.Errorf("%s: %w", stores, err)
		}
		for name, r := range m.Platforms {
			if _, err := update.Compare(r.Version, r.Version); err != nil {
				return fmt.Errorf("%s: %w", name, err)
			}
			if err := r.CheckURL(); err != nil {
				return fmt.Errorf("%s: %w", name, err)
			}
		}
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, e := range entries {
		for _, p := range packages {
			g := p.pattern.FindStringSubmatch(e.Name())
			if g == nil {
				continue
			}
			platform := p.platform + g[1]
			if _, twice := m.Platforms[platform]; twice {
				return fmt.Errorf("more than one package for %s", platform)
			}
			r, err := describe(filepath.Join(dir, e.Name()))
			if err != nil {
				return err
			}
			r.Version = g[2]
			r.URL = strings.TrimSuffix(base, "/") + "/" + e.Name()
			if err := r.CheckPackage(); err != nil {
				return fmt.Errorf("%s: %w", e.Name(), err)
			}
			m.Platforms[platform] = r
		}
	}
	for _, p := range required {
		if _, ok := m.Platforms[p]; !ok {
			return fmt.Errorf("no package for %s in %s", p, dir)
		}
	}
	raw, err := update.Sign(m, key)
	if err != nil {
		return err
	}
	if _, err := update.Verify(raw, key.Public().(ed25519.PublicKey)); err != nil {
		return err
	}
	for p, r := range m.Platforms {
		fmt.Printf("%-14s %s\n", p, r.Version)
	}
	return os.WriteFile(out, append(raw, '\n'), 0o644)
}

func describe(path string) (update.Release, error) {
	f, err := os.Open(path)
	if err != nil {
		return update.Release{}, err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, f)
	return update.Release{SHA256: hex.EncodeToString(h.Sum(nil)), Size: n}, err
}

func createKey(path string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	pub, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		return err
	}
	// O_EXCL: an existing key is never replaced, the apps in use trust it.
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	if _, err := fmt.Fprintln(f, hex.EncodeToString(key.Seed())); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	fmt.Println(hex.EncodeToString(pub))
	return nil
}

func readKey(path string) (ed25519.PrivateKey, error) {
	info, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if info.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("%s is readable by others, use chmod 600", path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	seed, err := hex.DecodeString(strings.TrimSpace(string(raw)))
	if err != nil || len(seed) != ed25519.SeedSize {
		return nil, fmt.Errorf("%s holds no signing key", path)
	}
	return ed25519.NewKeyFromSeed(seed), nil
}
