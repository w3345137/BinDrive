//go:build linux

package main

import (
	"bindrive-nas-sync-core/internal/pairidentity"
	"database/sql"
	"encoding/json"
	"errors"
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"testing"
)

func TestInitializationRetainsIdentityAndStartsWriteDisabled(t *testing.T) {
	root := t.TempDir()
	share := filepath.Join(root, "share")
	if err := os.Mkdir(share, 0700); err != nil {
		t.Fatal(err)
	}
	cert, _, _, err := pairidentity.New(nil)
	if err != nil {
		t.Fatal(err)
	}
	b := bootstrap{Directory: filepath.Join(root, "state"), ShareRoot: share, Listen: "127.0.0.1:9443", Scope: "scope", ClientID: "mac", ClientCertificate: cert}
	if err = initialize(b); err != nil {
		t.Fatal(err)
	}
	c, err := configFile(filepath.Join(b.Directory, "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	if c.WriteEnabled || c.ServiceID == "" || c.ParentRegistry == "" {
		t.Fatal("unsafe bootstrap")
	}
	before, err := os.ReadFile(c.Key)
	if err != nil {
		t.Fatal(err)
	}
	if err = initialize(b); err == nil {
		t.Fatal("reinitialized existing service")
	}
	after, _ := os.ReadFile(c.Key)
	if string(before) != string(after) {
		t.Fatal("key replaced")
	}
	data, err := os.ReadFile(filepath.Join(b.Directory, "pairing.json"))
	if err != nil {
		t.Fatal(err)
	}
	var p map[string]any
	if err = json.Unmarshal(data, &p); err != nil {
		t.Fatal(err)
	}
	if p["serviceID"] != c.ServiceID || p["scope"] != "scope" || p["serverCertificate"] == nil {
		t.Fatal("pairing identity mismatch")
	}
	if _, ok := p["transport"]; ok {
		t.Fatal("legacy pairing unexpectedly changed route")
	}
}

func TestLANPairingRequiresExactPrivateIPv4AndRecordsRoute(t *testing.T) {
	for _, tc := range []struct {
		host  string
		valid bool
	}{
		{"10.0.0.1", true}, {"172.16.1.9", true}, {"172.31.200.2", true}, {"192.168.1.10", true},
		{"127.0.0.1", false}, {"169.254.1.1", false}, {"100.64.1.1", false}, {"172.15.1.2", false},
		{"172.32.1.2", false}, {"8.8.8.8", false}, {"192.168.1.0", false}, {"192.168.1.255", false},
		{"192.168.01.2", false}, {"nas.local", false}, {"::1", false},
	} {
		if got := validLANIPv4(tc.host); got != tc.valid {
			t.Fatalf("host %q got %v", tc.host, got)
		}
	}
	root := t.TempDir()
	share := filepath.Join(root, "share")
	if err := os.Mkdir(share, 0700); err != nil {
		t.Fatal(err)
	}
	cert, _, _, err := pairidentity.New(nil)
	if err != nil {
		t.Fatal(err)
	}
	b := bootstrap{Directory: filepath.Join(root, "state"), ShareRoot: share, Listen: "192.168.1.10:9443", Scope: "scope", ClientID: "mac", ClientCertificate: cert, Transport: "lan"}
	if err = initialize(b); err != nil {
		t.Fatal(err)
	}
	var p map[string]any
	data, err := os.ReadFile(filepath.Join(b.Directory, "pairing.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err = json.Unmarshal(data, &p); err != nil {
		t.Fatal(err)
	}
	if p["transport"] != "lan" || p["host"] != "192.168.1.10" || p["serverName"] != "192.168.1.10" {
		t.Fatal("LAN pairing not bound")
	}
	c, err := configFile(filepath.Join(b.Directory, "config.json"))
	if err != nil || c.WriteEnabled {
		t.Fatal("LAN startup must remain read-only")
	}
	b.Directory = filepath.Join(root, "bad")
	b.Listen = "127.0.0.1:9443"
	if err = initialize(b); err == nil {
		t.Fatal("loopback LAN profile accepted")
	}
	if _, err = os.Stat(b.Directory); !os.IsNotExist(err) {
		t.Fatal("rejected profile created state")
	}
}

func TestSupervisorLockNeverStealsOrFollowsLink(t *testing.T) {
	path := filepath.Join(t.TempDir(), "lock")
	first, err := processLock(path)
	if err != nil {
		t.Fatal(err)
	}
	defer first.Close()
	if second, err := processLock(path); !errors.Is(err, unix.EWOULDBLOCK) {
		if second != nil {
			second.Close()
		}
		t.Fatal("stole live ownership")
	}
	link := path + "-link"
	if err = os.Symlink(path, link); err != nil {
		t.Fatal(err)
	}
	if f, err := processLock(link); err == nil {
		f.Close()
		t.Fatal("followed link")
	}
	if _, err = processStart(os.Getpid()); err != nil {
		t.Fatal(err)
	}
}

func TestObjectCatalogUpgradeRequiresStoppedReadOnlyDaemon(t *testing.T) {
	base := t.TempDir()
	share := filepath.Join(base, "share")
	if e := os.Mkdir(share, 0700); e != nil {
		t.Fatal(e)
	}
	cert, _, _, e := pairidentity.New(nil)
	if e != nil {
		t.Fatal(e)
	}
	b := bootstrap{Directory: filepath.Join(base, "state"), ShareRoot: share, Listen: "127.0.0.1:9443", Scope: "scope", ClientID: "mac", ClientCertificate: cert}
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
		data, e := json.Marshal(c)
		if e != nil {
			t.Fatal(e)
		}
		if e = os.WriteFile(path, data, 0600); e != nil {
			t.Fatal(e)
		}
	}
	save()
	lock, e := processLock(path + ".server-lock")
	if e != nil {
		t.Fatal(e)
	}
	if e = initializeObjectCatalog(path); e == nil {
		t.Fatal("initialized while daemon live")
	}
	lock.Close()
	if e = initializeObjectCatalog(path); e != nil {
		t.Fatal(e)
	}
	db, e := sql.Open("sqlite", c.ObjectCatalog)
	if e != nil {
		t.Fatal(e)
	}
	if _, e = db.Exec("DROP TABLE refreshes;DROP TABLE refresh_retention;PRAGMA user_version=1;"); e != nil {
		t.Fatal(e)
	}
	db.Close()
	c.WriteEnabled = true
	save()
	if e = prepareObjectCatalog(path, true); e == nil {
		t.Fatal("migrated with business writes enabled")
	}
	c.WriteEnabled = false
	save()
	if e = prepareObjectCatalog(path, true); e != nil {
		t.Fatal(e)
	}
	db, e = sql.Open("sqlite", c.ObjectCatalog)
	if e != nil {
		t.Fatal(e)
	}
	defer db.Close()
	var version int
	if e = db.QueryRow("PRAGMA user_version").Scan(&version); e != nil || version != 3 {
		t.Fatal("migration version", version, e)
	}
}
