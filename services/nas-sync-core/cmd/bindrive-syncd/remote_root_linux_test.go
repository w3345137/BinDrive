//go:build linux

package main

import (
	ledger "bindrive-nas-sync-core"
	"bindrive-nas-sync-core/internal/pairidentity"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestFreshRemoteRootKeepsFilesAndRejectsActiveOrChangedRoot(t *testing.T) {
	dir := t.TempDir()
	share := filepath.Join(dir, "share")
	if e := os.Mkdir(share, 0700); e != nil {
		t.Fatal(e)
	}
	body := filepath.Join(share, "keep.txt")
	if e := os.WriteFile(body, []byte("retained user content"), 0600); e != nil {
		t.Fatal(e)
	}
	cert, _, _, e := pairidentity.New(nil)
	if e != nil {
		t.Fatal(e)
	}
	b := bootstrap{Directory: filepath.Join(dir, "state"), ShareRoot: share, Listen: "127.0.0.1:9443", Scope: "fresh-scope", ClientID: "mac", ClientCertificate: cert}
	if e = initialize(b); e != nil {
		t.Fatal(e)
	}
	path := filepath.Join(b.Directory, "config.json")
	c, e := configFile(path)
	if e != nil {
		t.Fatal(e)
	}
	c.ObjectCatalog = filepath.Join(b.Directory, "objects.sqlite")
	save := func() {
		raw, err := json.Marshal(c)
		if err != nil {
			t.Fatal(err)
		}
		if err = os.WriteFile(path, raw, 0600); err != nil {
			t.Fatal(err)
		}
	}
	save()
	if e = initializeObjectCatalog(path); e != nil {
		t.Fatal(e)
	}
	lock, e := processLock(path + ".server-lock")
	if e != nil {
		t.Fatal(e)
	}
	if _, e = initializeRemoteRoot(path, "mac"); e == nil {
		t.Fatal("active daemon ignored")
	}
	lock.Close()
	if _, e = initializeRemoteRoot(path, "wrong-client"); e == nil {
		t.Fatal("unknown client accepted")
	}
	first, e := initializeRemoteRoot(path, "mac")
	if e != nil {
		t.Fatal(e)
	}
	var receipt ledger.BaselineReceipt
	if e = json.Unmarshal(first, &receipt); e != nil {
		t.Fatal(e)
	}
	if receipt.Object.NativeID != "nas-root" || receipt.Object.Observation.Inode != c.ShareRoot.Inode {
		t.Fatal("root not bound")
	}
	again, e := initializeRemoteRoot(path, "mac")
	if e != nil || string(again) != string(first) {
		t.Fatal("not idempotent", e)
	}
	c.WriteEnabled = true
	save()
	if _, e = initializeRemoteRoot(path, "mac"); e == nil {
		t.Fatal("writable service accepted")
	}
	c.WriteEnabled = false
	c.ShareRoot.Inode++
	save()
	if _, e = initializeRemoteRoot(path, "mac"); e == nil {
		t.Fatal("changed root accepted")
	}
	content, e := os.ReadFile(body)
	if e != nil || string(content) != "retained user content" {
		t.Fatal("business file changed")
	}
}
