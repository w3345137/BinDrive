//go:build linux

package main

import (
	ledger "bindrive-nas-sync-core"
	"context"
	"os"
	"path/filepath"
	"testing"
)

func TestObservationRegistryRemainsReadOnly(t *testing.T) {
	base := t.TempDir()
	rootPath := filepath.Join(base, "root")
	os.Mkdir(rootPath, 0700)
	os.Mkdir(filepath.Join(rootPath, "dir"), 0700)
	os.Symlink(filepath.Join(rootPath, "dir"), filepath.Join(rootPath, "link"))
	root, e := ledger.OpenRegistryRoot(rootPath)
	if e != nil {
		t.Fatal(e)
	}
	defer root.Close()
	r, e := ledger.CreateParentRegistry(filepath.Join(base, "registry"), "scope", root)
	if e != nil {
		t.Fatal(e)
	}
	defer r.Close()
	counts := observe(r, rootPath, []entry{{ID: "one", Path: "dir"}, {ID: "two", Path: "dir"}, {ID: "link", Path: "link"}, {ID: "bad", Path: "../dir"}})
	if counts["read_only_registered"] != 1 || counts["conflict"] != 1 || counts["unavailable"] != 1 || counts["invalid"] != 1 {
		t.Fatalf("bad aggregate %v", counts)
	}
	f, _, canWrite, e := r.ResolveWithAccess(context.Background(), "one")
	if e != nil {
		t.Fatal(e)
	}
	f.Close()
	if canWrite {
		t.Fatal("observation gained write authority")
	}
}
