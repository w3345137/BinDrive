//go:build linux

package syncledger

import (
	"context"
	"errors"
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"testing"
)

func TestParentRegistryPersistsIdentityAndRejectsReplacement(t *testing.T) {
	base := t.TempDir()
	rootPath := filepath.Join(base, "root")
	if err := os.Mkdir(rootPath, 0700); err != nil {
		t.Fatal(err)
	}
	root, err := os.Open(rootPath)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	path := filepath.Join(rootPath, "parent")
	if err = os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	var st unix.Stat_t
	if err = unix.Stat(path, &st); err != nil {
		t.Fatal(err)
	}
	db := filepath.Join(base, "parents.sqlite")
	r, err := CreateParentRegistry(db, "scope", root)
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	if err = r.Bind(ctx, "id", "parent", uint64(st.Dev), uint64(st.Ino)); err != nil {
		t.Fatal(err)
	}
	if err = r.BindForWrite(ctx, "id", "parent", uint64(st.Dev), uint64(st.Ino)); !errors.Is(err, ErrConflict) {
		t.Fatalf("read-only binding promoted %v", err)
	}
	readFile, _, canWrite, err := r.ResolveWithAccess(ctx, "id")
	if err != nil {
		t.Fatal(err)
	}
	readFile.Close()
	if canWrite {
		t.Fatal("historical observation gained write authority")
	}
	if err = r.Bind(ctx, "id", "parent", uint64(st.Dev), uint64(st.Ino)); err != nil {
		t.Fatal(err)
	}
	if err = r.Bind(ctx, "other", "parent", uint64(st.Dev), uint64(st.Ino)); !errors.Is(err, ErrConflict) {
		t.Fatalf("alias %v", err)
	}
	if err = r.Close(); err != nil {
		t.Fatal(err)
	}
	r, err = OpenParentRegistry(db, "scope", root)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	f, check, err := r.Resolve(ctx, "id")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err = check(); err != nil {
		t.Fatal(err)
	}
	if err = os.Rename(path, filepath.Join(rootPath, "moved")); err != nil {
		t.Fatal(err)
	}
	if err = os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	if err = check(); !errors.Is(err, ErrUncertain) {
		t.Fatalf("guard %v", err)
	}
	if got, _, err := r.Resolve(ctx, "id"); !errors.Is(err, ErrUncertain) {
		if got != nil {
			got.Close()
		}
		t.Fatalf("replacement %v", err)
	}
	if _, err = OpenParentRegistry(db, "other", root); !errors.Is(err, ErrScope) {
		t.Fatalf("scope %v", err)
	}
}
func TestParentRegistryRejectsTraversalSymlinkAndUnverifiedIdentity(t *testing.T) {
	base := t.TempDir()
	rootPath := filepath.Join(base, "root")
	os.Mkdir(rootPath, 0700)
	root, err := os.Open(rootPath)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	os.Mkdir(filepath.Join(rootPath, "good"), 0700)
	os.Symlink(filepath.Join(rootPath, "good"), filepath.Join(rootPath, "link"))
	var st unix.Stat_t
	unix.Stat(filepath.Join(rootPath, "good"), &st)
	r, err := CreateParentRegistry(filepath.Join(base, "parents.sqlite"), "scope", root)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	for _, path := range []string{"../good", "link", ".bindrive-system", ".BINDRIVE-SYSTEM", "good/.BinDrive-System/child", "/good"} {
		if err = r.Bind(context.Background(), "id", path, uint64(st.Dev), uint64(st.Ino)); err == nil {
			t.Fatalf("accepted %q", path)
		}
	}
	if err = r.Bind(context.Background(), "id", "good", uint64(st.Dev), uint64(st.Ino)+1); !errors.Is(err, ErrUncertain) {
		t.Fatalf("wrong identity %v", err)
	}
	if got, _, err := r.Resolve(context.Background(), "id"); !errors.Is(err, ErrUnknownOperation) {
		if got != nil {
			got.Close()
		}
		t.Fatalf("unexpected bind %v", err)
	}
}
