package main

import (
	"errors"
	"strings"
	"testing"
)

// fakePf behaves like pfctl as far as we need it.
type fakePf struct {
	on      bool
	main    string
	anchors map[string]string
	tokens  int
}

func (f *fakePf) run(stdin string, args ...string) (string, error) {
	switch a := strings.Join(args, " "); {
	case a == "-E":
		f.on, f.tokens = true, f.tokens+1
		return "pf enabled\nToken : 4711\n", nil
	case a == "-X 4711":
		if f.tokens--; f.tokens == 0 {
			f.on = false
		}
	case a == "-s info":
		if f.on {
			return "Status: Enabled for 0 days", nil
		}
		return "Status: Disabled", nil
	case a == "-s rules":
		return f.main, nil
	case strings.HasSuffix(a, "-f -"):
		f.anchors[args[1]] = stdin
	case strings.HasSuffix(a, "-F rules"):
		delete(f.anchors, args[1])
	case strings.HasSuffix(a, "-s rules"):
		return f.anchors[args[1]], nil
	case a == "-F states":
	default:
		return "", errors.New(a)
	}
	return "", nil
}

func TestPfBlocks(t *testing.T) {
	f := &fakePf{main: "scrub-anchor \"com.apple/*\" all\nanchor \"com.apple/*\" all\n", anchors: map[string]string{}}
	b := pfBlocks{runner: f.run}
	if err := b.engage(pfSinkhole, pfSinkholeRules); err != nil {
		t.Fatal(err)
	}
	if err := b.engage(pfIPv6, pfIPv6Rules(nil)); err != nil {
		t.Fatal(err)
	}
	if !f.on || f.tokens != 1 || len(f.anchors) != 2 {
		t.Fatalf("%+v", f)
	}
	b.release(pfIPv6)
	if !f.on || len(f.anchors) != 1 {
		t.Fatalf("the other block went too: %+v", f)
	}
	b.release(pfSinkhole)
	b.release(pfSinkhole)
	if f.on || f.tokens != 0 || len(f.anchors) != 0 || b.stop != nil {
		t.Fatalf("left behind: %+v", f)
	}

	// Rules nobody looks at must not count as protection.
	f.main = "anchor \"other\" all\n"
	if err := b.engage(pfSinkhole, pfSinkholeRules); err == nil || f.on || len(f.anchors) != 0 {
		t.Fatalf("err=%v %+v", err, f)
	}
}

func TestPfIPv6Rules(t *testing.T) {
	r := pfIPv6Rules([]string{"2001:db8::1", "192.0.2.1", "fe80::1%en0", "::1\npass all", ""})
	if strings.Count(r, " to 2001:db8::1\n") != 1 || strings.Contains(r, "192.0.2.1") || strings.Contains(r, "pass all") || strings.Contains(r, "en0") {
		t.Error(r)
	}
	if !strings.HasSuffix(r, "block drop out quick inet6 all\n") {
		t.Error("the block has to come last")
	}
}
