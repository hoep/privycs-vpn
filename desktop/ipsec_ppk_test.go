package main

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
)

// RFC 8784 PPK parsing + the macOS reconfigure decision.
//
// Nothing here touches a keychain, a VPN configuration or the host's
// NEVPNManager: those live behind the darwin-only cgo bridge. What IS
// testable is everything that decides WHAT gets handed to that bridge,
// which is where the two shipped bugs were — the wrong JSON path, and
// a reuse check that could not see a rotated key.

// 256-bit secret, the size the gateway emits for a pq_safe interface.
const testPPKHex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

func parseTestProfile(t *testing.T, raw string) *sswanProfile {
	t.Helper()
	var p sswanProfile
	if err := json.Unmarshal([]byte(raw), &p); err != nil {
		t.Fatalf("fixture does not parse: %v", err)
	}
	return &p
}

// --- where the PPK lives in the JSON ------------------------------

// The regression guard for the bug this change fixes: the gateway
// writes ppk_id/ppk_psk INSIDE `local`, and until v1.1.5.127 this
// client only declared them at the top level, so a real pq_safe
// profile's PPK was never seen at all.
func TestPPKIsReadFromLocalBlockWhereGatewayWritesIt(t *testing.T) {
	p := parseTestProfile(t, `{
	  "uuid": "u", "name": "n", "type": "ikev2-cert",
	  "remote": {"addr": "vpn.example.com"},
	  "local": {"id": "c", "ppk_id": "ppk-local", "ppk_psk": "`+testPPKHex+`"}
	}`)
	ppk, err := resolvePPK(p)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if ppk == nil {
		t.Fatal("PPK in local block was not seen — this is the shipped bug")
	}
	if ppk.Identifier != "ppk-local" {
		t.Errorf("identifier = %q, want ppk-local", ppk.Identifier)
	}
	if len(ppk.Secret) != 32 {
		t.Errorf("secret length = %d, want 32", len(ppk.Secret))
	}
}

func TestTopLevelPPKStillWorksAsFallback(t *testing.T) {
	p := parseTestProfile(t, `{
	  "uuid": "u", "name": "n", "type": "ikev2-cert",
	  "remote": {"addr": "vpn.example.com"},
	  "local": {"id": "c"},
	  "ppk_id": "ppk-toplevel", "ppk_psk": "`+testPPKHex+`"
	}`)
	ppk, err := resolvePPK(p)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if ppk == nil || ppk.Identifier != "ppk-toplevel" {
		t.Fatalf("top-level fallback not honoured: %+v", ppk)
	}
}

func TestLocalBlockWinsOverTopLevel(t *testing.T) {
	p := parseTestProfile(t, `{
	  "uuid": "u", "name": "n", "type": "ikev2-cert",
	  "remote": {"addr": "vpn.example.com"},
	  "local": {"id": "c", "ppk_id": "ppk-local", "ppk_psk": "aabb"},
	  "ppk_id": "ppk-toplevel", "ppk_psk": "ccdd"
	}`)
	ppk, err := resolvePPK(p)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if ppk.Identifier != "ppk-local" {
		t.Errorf("identifier = %q, want ppk-local", ppk.Identifier)
	}
	if !bytes.Equal(ppk.Secret, []byte{0xaa, 0xbb}) {
		t.Errorf("secret = %x, want aabb", ppk.Secret)
	}
}

// --- absent PPK ---------------------------------------------------

func TestProfileWithoutPPKYieldsNothing(t *testing.T) {
	p := parseTestProfile(t, `{
	  "uuid": "u", "name": "n", "type": "ikev2-cert",
	  "remote": {"addr": "vpn.example.com"},
	  "local": {"id": "c", "p12": "BASE64", "p12-password": "x"}
	}`)
	ppk, err := resolvePPK(p)
	if err != nil {
		t.Fatalf("a profile without PPK must not error: %v", err)
	}
	if ppk != nil {
		t.Fatalf("expected no PPK, got %+v", ppk)
	}
}

func TestEmptyPPKStringsCountAsAbsent(t *testing.T) {
	p := parseTestProfile(t, `{
	  "uuid": "u", "name": "n", "type": "ikev2-cert",
	  "remote": {"addr": "vpn.example.com"},
	  "local": {"id": "c", "ppk_id": "  ", "ppk_psk": ""}
	}`)
	ppk, err := resolvePPK(p)
	if err != nil || ppk != nil {
		t.Fatalf("blank PPK fields must read as absent, got (%+v, %v)", ppk, err)
	}
}

// --- the 0x prefix ------------------------------------------------

// The agent adds "0x" when the stored value lacks it, so both
// spellings reach clients and both must decode to the same key.
func TestHexWithAndWithoutPrefixDecodeIdentically(t *testing.T) {
	plain, err := parsePPKSecret(testPPKHex)
	if err != nil {
		t.Fatalf("unprefixed hex rejected: %v", err)
	}
	for _, prefixed := range []string{"0x" + testPPKHex, "0X" + testPPKHex} {
		got, err := parsePPKSecret(prefixed)
		if err != nil {
			t.Fatalf("%q rejected: %v", prefixed[:4], err)
		}
		if !bytes.Equal(got, plain) {
			t.Errorf("%q decoded differently from the unprefixed form", prefixed[:4])
		}
	}
}

func TestUppercaseHexDigitsDecodeIdentically(t *testing.T) {
	lower, err := parsePPKSecret("deadbeef")
	if err != nil {
		t.Fatal(err)
	}
	upper, err := parsePPKSecret("DEADBEEF")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(lower, upper) {
		t.Errorf("case changed the key: %x vs %x", lower, upper)
	}
	if !bytes.Equal(lower, []byte{0xde, 0xad, 0xbe, 0xef}) {
		t.Errorf("secret = %x, want deadbeef", lower)
	}
}

func TestSurroundingWhitespaceIsTolerated(t *testing.T) {
	got, err := parsePPKSecret("  0x" + testPPKHex + "\n")
	if err != nil {
		t.Fatalf("padded hex rejected: %v", err)
	}
	if len(got) != 32 {
		t.Errorf("length = %d, want 32", len(got))
	}
}

// --- invalid hex must ERROR, never be silently dropped ------------

func TestInvalidHexIsAnError(t *testing.T) {
	cases := map[string]string{
		"non-hex character": "00zz",
		"odd length":        "abc",
		"prefix only":       "0x",
		"empty":             "",
		"inner whitespace":  "dead beef",
		"sign character":    "+1+1",
	}
	for name, raw := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := parsePPKSecret(raw); err == nil {
				t.Fatal("accepted invalid hex — a wrong key fails at IKE_AUTH with no hint")
			}
		})
	}
}

// A rejected secret must not end up in the error text: the message
// travels into logs and into the UI.
func TestInvalidHexErrorDoesNotLeakTheSecret(t *testing.T) {
	_, err := parsePPKSecret(testPPKHex + "zz")
	if err == nil {
		t.Fatal("expected an error")
	}
	if strings.Contains(err.Error(), testPPKHex[:8]) {
		t.Errorf("error text leaks key material: %v", err)
	}
}

func TestHalfFilledPairIsAnError(t *testing.T) {
	idOnly := parseTestProfile(t, `{
	  "uuid": "u", "name": "n", "type": "ikev2-cert",
	  "remote": {"addr": "a"}, "local": {"ppk_id": "ppk-a"}
	}`)
	if _, err := resolvePPK(idOnly); err == nil {
		t.Error("ppk_id without ppk_psk must be an error")
	}

	secretOnly := parseTestProfile(t, `{
	  "uuid": "u", "name": "n", "type": "ikev2-cert",
	  "remote": {"addr": "a"}, "local": {"ppk_psk": "deadbeef"}
	}`)
	if _, err := resolvePPK(secretOnly); err == nil {
		t.Error("ppk_psk without ppk_id must be an error")
	}
}

// --- macOS configuration reuse ------------------------------------
//
// nevpn_macos.go skips saveToPreferences when the saved config looks
// like the one it would write, because each save re-imports the PKCS#12
// and prompts the user. That comparison sees only the server address
// and the connection name, so without this check a changed PPK would
// never reach the saved configuration.

func TestChangedPPKIdentifierForcesReconfigure(t *testing.T) {
	if !ppkNeedsReconfigure("ppk-old", "ppk-new") {
		t.Error("a rotated PPK must force a reconfigure — otherwise the saved " +
			"config keeps the old key and the server refuses IKE_AUTH")
	}
}

func TestUnchangedPPKIdentifierAllowsReuse(t *testing.T) {
	if ppkNeedsReconfigure("ppk-same", "ppk-same") {
		t.Error("an unchanged PPK must NOT force a save — every save re-imports " +
			"the PKCS#12 and triggers the macOS authorization prompt")
	}
}

func TestNewlyAddedPPKForcesReconfigure(t *testing.T) {
	// Connection moved onto a pq_safe interface: nothing recorded
	// before, a PPK now.
	if !ppkNeedsReconfigure("", "ppk-new") {
		t.Error("adding a PPK must force a reconfigure")
	}
}

func TestRemovedPPKForcesReconfigure(t *testing.T) {
	// Moved back off a pq_safe interface. The saved config still
	// carries a mandatory PPK, which would now fail against a server
	// that no longer expects one.
	if !ppkNeedsReconfigure("ppk-old", "") {
		t.Error("removing a PPK must force a reconfigure")
	}
}

func TestNoPPKEitherWayAllowsReuse(t *testing.T) {
	if ppkNeedsReconfigure("", "") {
		t.Error("a connection that never had a PPK must keep the no-save fast path")
	}
}

// --- strongSwan rendering (Linux, and the dormant macOS path) ------
//
// These are the parts that decide whether charon ever sends a
// PPK_IDENTITY notify. The point of testing them from Linux is that
// the Linux path is the one that actually runs them.

func TestLinuxConfAnnouncesPPKWhenPresent(t *testing.T) {
	conf := buildLinuxSwanctlConf(&IPSecConfig{
		ConnectionName: "gw-ipsec-7",
		RemoteAddress:  "vpn.example.test",
		LocalID:        "client@example.test",
		RemoteID:       "vpn.example.test",
		PPKID:          "ppk-iface-7",
		PPKSecret:      bytes.Repeat([]byte{0xab}, 32),
	}, "aes256-sha256-modp2048", "aes256-sha256-modp2048")

	if !strings.Contains(conf, "ppk_id = ppk-iface-7") {
		t.Errorf("connection block does not announce the ppk_id:\n%s", conf)
	}
	// Without this charon would offer NO_PPK_AUTH and could establish
	// a tunnel with no post-quantum protection at all.
	if !strings.Contains(conf, "ppk_required = yes") {
		t.Errorf("connection block does not require the PPK:\n%s", conf)
	}
	// The key belongs in the 0600 secrets file, never in this one.
	if strings.Contains(conf, "secret") || strings.Contains(conf, "abab") {
		t.Errorf("connection conf must not carry key material:\n%s", conf)
	}
}

func TestLinuxConfUnchangedWithoutPPK(t *testing.T) {
	base := &IPSecConfig{
		ConnectionName: "gw-ipsec-7",
		RemoteAddress:  "vpn.example.test",
		LocalID:        "client@example.test",
		RemoteID:       "vpn.example.test",
	}
	conf := buildLinuxSwanctlConf(base, "aes256-sha256-modp2048", "aes256-sha256-modp2048")
	if strings.Contains(conf, "ppk") {
		t.Errorf("a profile without PPK must produce no ppk lines:\n%s", conf)
	}
	// Regression guard for the interpolation itself: a stray "%!s" or a
	// blank line from the empty insert would mean a malformed conf that
	// swanctl --load-all rejects wholesale, taking cert auth down with
	// it.
	if strings.Contains(conf, "%!") {
		t.Errorf("template interpolation broke:\n%s", conf)
	}
	if strings.Contains(conf, "\n\n") {
		t.Errorf("empty PPK insert left a blank line:\n%s", conf)
	}
}

func TestPPKSecretsFileCarriesTheDecodedKeyAsHex(t *testing.T) {
	secret := []byte{0x00, 0x11, 0xff, 0xa0}
	out := buildPPKSecretsConf("gw-ipsec-7", "ppk-iface-7", secret)

	if !strings.Contains(out, "secret = 0x0011ffa0") {
		t.Errorf("secret not rendered as 0x-prefixed hex:\n%s", out)
	}
	// Double-prefixing is the bug the dead macOS path shipped with:
	// the profile's value may already start with 0x, so the secret must
	// be re-encoded from the decoded bytes, not pasted through.
	if strings.Contains(out, "0x0x") {
		t.Errorf("secret is double-prefixed:\n%s", out)
	}
	if !strings.Contains(out, "id = ppk-iface-7") {
		t.Errorf("secret block is missing the identifier:\n%s", out)
	}
	// swanctl only recognises the secret type from the section name's
	// prefix; "ppk" must survive any future renaming of the section.
	if !strings.Contains(out, "ppk-gw-ipsec-7 {") {
		t.Errorf("section name must start with ppk:\n%s", out)
	}
}

func TestPPKSecretsFileIsEmptyWithoutPPK(t *testing.T) {
	// The empty string is the helper's instruction to DELETE the file.
	// Returning a valid-but-empty `secrets {}` block instead would
	// leave a previous profile's key loaded.
	for _, tc := range []struct {
		name   string
		id     string
		secret []byte
	}{
		{"no ppk at all", "", nil},
		{"identifier without a key", "ppk-iface-7", nil},
		{"key without an identifier", "", []byte{0x01, 0x02}},
	} {
		if got := buildPPKSecretsConf("gw-ipsec-7", tc.id, tc.secret); got != "" {
			t.Errorf("%s: expected empty output, got:\n%s", tc.name, got)
		}
	}
}

func TestPPKConnectionLinesRespectIndent(t *testing.T) {
	// swanctl.conf is whitespace-insensitive, but a wrong indent in a
	// generated file is the kind of thing that makes a human reading a
	// bug report distrust the whole conf.
	got := ppkConnectionLines("ppk-iface-7", "        ")
	want := "        ppk_id = ppk-iface-7\n        ppk_required = yes\n"
	if got != want {
		t.Errorf("got %q, want %q", got, want)
	}
	if ppkConnectionLines("", "        ") != "" {
		t.Error("no identifier must render nothing")
	}
}

func TestHelperCapabilityMarkerIsDistinctive(t *testing.T) {
	// The app decides "this helper is too old" by looking for this
	// marker in the helper's output, which also carries `swanctl
	// --load-all` output. A marker that could occur naturally in that
	// output would mask a genuinely outdated helper.
	if strings.ToUpper(ppkSecretsWrittenMarker) != ppkSecretsWrittenMarker ||
		!strings.HasPrefix(ppkSecretsWrittenMarker, "PRIVYCS_") {
		t.Errorf("marker %q is not distinctive enough to match against swanctl output",
			ppkSecretsWrittenMarker)
	}
}
