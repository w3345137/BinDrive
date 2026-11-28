//go:build linux

package service

import (
	ledger "bindrive-nas-sync-core"
	"context"
	"os"
	"path/filepath"
	"testing"
)

func TestCapabilityListHonorsRetainedDeleteBuild(t *testing.T) {
	base := t.TempDir()
	for _, name := range []string{"root", "stage"} {
		if err := os.Mkdir(filepath.Join(base, name), 0700); err != nil {
			t.Fatal(err)
		}
	}
	root, err := os.Open(filepath.Join(base, "root"))
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	stage, err := os.Open(filepath.Join(base, "stage"))
	if err != nil {
		t.Fatal(err)
	}
	defer stage.Close()
	objects, err := ledger.OpenObjectCatalog(filepath.Join(base, "objects.sqlite"), "scope", root, stage, 1024, func() error { return nil }, true)
	if err != nil {
		t.Fatal(err)
	}
	defer objects.Close()
	h := &Handler{Objects: objects}
	has := false
	for _, c := range h.capabilityList(context.Background()) {
		if c == "retained-delete" {
			has = true
		}
	}
	if has != ledger.RetainedDeleteEnabled() {
		t.Fatalf("retained-delete advertised=%v enabled=%v", has, ledger.RetainedDeleteEnabled())
	}
}
