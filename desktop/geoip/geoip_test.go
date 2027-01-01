package geoip

import (
	"net"
	"testing"
)

func TestRegion(t *testing.T) {
	cases := map[string]string{
		"AT": "Europe",
		"DE": "Europe",
		"US": "North America",
		"JP": "Asia-Pacific",
		"BR": "South America",
		"ZA": "Africa",
		"AU": "Oceania",
		"AE": "Middle East",
		"":   "Other",
		"XX": "Other",
	}
	for cc, want := range cases {
		if got := Region(cc); got != want {
			t.Errorf("Region(%q) = %q, want %q", cc, got, want)
		}
	}
}

func TestRegionCoversAllListedCountries(t *testing.T) {
	// 150+ covers all VPN-relevant countries (every country a major
	// commercial VPN provider has servers in, plus most of the long
	// tail). Unknown country codes correctly fall back to "Other".
	if len(countryToRegion) < 150 {
		t.Errorf("countryToRegion has %d entries, expected at least 150", len(countryToRegion))
	}
}

// The database that scripts/fetchgeoip builds in.
func TestShippedDatabase(t *testing.T) {
	r, err := Open("../../ios/Core/Sources/PrivycsCore/Resources/country.mmdb")
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	for ip, want := range map[string]string{"8.8.8.8": "US", "193.0.6.139": "NL", "2001:67c:2e8:22::c100:68b": "NL", "10.0.0.1": ""} {
		got, err := r.CountryCode(net.ParseIP(ip))
		if err != nil || (got != want && !(want == "" && got == "ZZ")) {
			t.Errorf("CountryCode(%s) = %q, %v, want %q", ip, got, err, want)
		}
	}
}
