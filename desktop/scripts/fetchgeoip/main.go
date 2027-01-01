// fetchgeoip puts the country database of the iOS and Android apps, "IP to
// Country Lite" by db-ip.com (CC BY 4.0), into desktop/geoip/Country.mmdb, where
// it is built into the binary. CI runs it before `wails build`; locally:
//
//	go run scripts/fetchgeoip/main.go
//
// The repository has the 8 MB file once and only a placeholder here.
package main

import (
	"log"
	"os"
	"path/filepath"
	"runtime"
)

func main() {
	_, self, _, _ := runtime.Caller(0)
	desktop := filepath.Dir(filepath.Dir(filepath.Dir(self)))
	src := filepath.Join(desktop, "..", "ios", "Core", "Sources", "PrivycsCore", "Resources", "country.mmdb")
	dst := filepath.Join(desktop, "geoip", "Country.mmdb")

	data, err := os.ReadFile(src)
	if err != nil {
		log.Fatalf("fetchgeoip: %v", err)
	}
	if len(data) < 1<<20 {
		log.Fatalf("fetchgeoip: %s is only %d bytes", src, len(data))
	}
	if err := os.WriteFile(dst, data, 0o644); err != nil {
		log.Fatalf("fetchgeoip: %v", err)
	}
	log.Printf("fetchgeoip: saved %s (%d bytes)", dst, len(data))
}
