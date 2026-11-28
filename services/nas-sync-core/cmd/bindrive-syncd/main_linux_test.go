//go:build linux

package main

import (
	ledger "bindrive-nas-sync-core"
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"testing"
)

func TestDirectoryTraversalRejectsSymlinksAndDotSegments(t *testing.T) {
	root := t.TempDir()
	real := filepath.Join(root, "real")
	if err := os.Mkdir(real, 0700); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(root, "link")
	if err := os.Symlink(real, link); err != nil {
		t.Fatal(err)
	}
	f, err := openDirectory(real)
	if err != nil {
		t.Fatal(err)
	}
	f.Close()
	if f, err = openDirectory(link); err == nil {
		f.Close()
		t.Fatal("followed symlink")
	}
	if f, err = openDirectory(root + "/real/../real"); err == nil {
		f.Close()
		t.Fatal("accepted noncanonical path")
	}
}

func TestRestartRejectsPreviouslyPinnedParentReplacement(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "parent")
	stage := filepath.Join(root, "stage")
	db := filepath.Join(root, "ledger.sqlite")
	if e := os.Mkdir(path, 0700); e != nil {
		t.Fatal(e)
	}
	if e := os.Mkdir(stage, 0700); e != nil {
		t.Fatal(e)
	}
	l, e := ledger.Create(db, "scope")
	if e != nil {
		t.Fatal(e)
	}
	if e = l.Close(); e != nil {
		t.Fatal(e)
	}
	var st unix.Stat_t
	if e = unix.Stat(path, &st); e != nil {
		t.Fatal(e)
	}
	if e = os.Rename(path, filepath.Join(root, "moved")); e != nil {
		t.Fatal(e)
	}
	if e = os.Mkdir(path, 0700); e != nil {
		t.Fatal(e)
	}
	c := config{Scope: "scope", Ledger: db, Stage: stage, Parents: map[string]parentConfig{"parent": {Path: path, Device: uint64(st.Dev), Inode: uint64(st.Ino)}}}
	if e = run(c); e == nil || e.Error() != "configured parent identity changed" {
		t.Fatalf("unexpected restart result %v", e)
	}
}

func TestPinnedDirectoryRejectsReplacement(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "parent")
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	f, err := openDirectory(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err = validateDirectory(path, f); err != nil {
		t.Fatal(err)
	}
	if err = os.Rename(path, filepath.Join(root, "moved")); err != nil {
		t.Fatal(err)
	}
	if err = os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	if err = validateDirectory(path, f); err == nil {
		t.Fatal("replacement accepted")
	}
}
func TestConfigurationMustBePrivate(t *testing.T) {
	path := filepath.Join(t.TempDir(), "config")
	data := []byte(`{"listen":"127.0.0.1:0","scope":"s","ledger":"db","stage":"stage","parents":{"p":{"path":"/tmp","device":1,"inode":2}},"clients":{"c":"x"},"max_bytes":1024,"concurrency":1}`)
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := configFile(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := configFile(path); err == nil {
		t.Fatal("accepted public config")
	}
}
