//go:build linux

package main

import (
	ledger "bindrive-nas-sync-core"
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestMetadataObservationNeverFollowsLinksOrWrites(t *testing.T) {
	dir := t.TempDir()
	if err := os.Mkdir(filepath.Join(dir, "folder"), 0700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "folder", "body")
	if err := os.WriteFile(path, []byte("original"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("folder", filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	root, err := ledger.OpenRegistryRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	for name, want := range map[string]string{"folder/body": "present", "folder/missing": "absent", "link/body": "unsupported", "../escape": "invalidPath", ".bindrive-system/x": "invalidPath"} {
		got := observe(int(root.Fd()), name)
		if got.Status != want {
			t.Fatalf("status %s != %s", got.Status, want)
		}
	}
	got := observe(int(root.Fd()), "folder/body")
	if got.Kind != "file" || got.Size != 8 || len(got.Revision) != 64 {
		t.Fatal("bad metadata")
	}
	body, err := os.ReadFile(path)
	if err != nil || string(body) != "original" {
		t.Fatal("content changed")
	}
}

func TestMalformedInputDoesNotBecomeMissing(t *testing.T) {
	root, err := ledger.OpenRegistryRoot(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	var out bytes.Buffer
	for _, input := range []string{"{\"path\":\"x\",\"extra\":true}\n", "{\"path\":\"x\"} {}\n", "broken\n"} {
		if run(strings.NewReader(input), &out, int(root.Fd())) == nil {
			t.Fatal("accepted invalid input")
		}
	}
	if out.Len() != 0 {
		t.Fatal("malformed input generated an absence observation")
	}
}
