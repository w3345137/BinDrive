//go:build linux

package main

import (
	"bindrive-nas-sync-core/internal/pairidentity"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

func TestPrivateStateIdentityPreservesRecordLock(t *testing.T) {
	path := filepath.Join(t.TempDir(), "ledger.sqlite")
	db, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	lock := unix.Flock_t{Type: unix.F_WRLCK, Whence: 0, Len: 1}
	if err := unix.FcntlFlock(db.Fd(), unix.F_SETLK, &lock); err != nil {
		t.Fatal(err)
	}
	var st unix.Stat_t
	if err := unix.Fstat(int(db.Fd()), &st); err != nil {
		t.Fatal(err)
	}
	key := fmt.Sprintf("%02x:%02x:%d", unix.Major(uint64(st.Dev)), unix.Minor(uint64(st.Dev)), st.Ino)
	pid := strconv.Itoa(os.Getpid())
	hasLock := func() bool {
		list, err := os.ReadFile("/proc/locks")
		if err != nil {
			t.Skipf("kernel lock inventory unavailable: %v", err)
		}
		for _, line := range strings.Split(string(list), "\n") {
			fields := strings.Fields(line)
			if len(fields) == 8 && fields[1] == "POSIX" && fields[4] == pid && fields[5] == key {
				return true
			}
		}
		return false
	}
	if !hasLock() {
		t.Skip("kernel lock inventory does not expose this process")
	}
	if _, err := snapshotStateFile(path, uint32(os.Geteuid())); err != nil {
		t.Fatal(err)
	}
	if !hasLock() {
		t.Fatal("identity check released a live database lock")
	}
}

func TestPrivatePairingExportBindsEpochCertificateAndAddress(t *testing.T) {
	c, root, stage := sealFixture(t)
	c.Listen = "127.0.0.2:9443"
	c.Clients = map[string]string{"mac": strings.Repeat("b", 64)}
	certificate, _, der, err := pairidentity.New(net.ParseIP("127.0.0.2"))
	if err != nil {
		t.Fatal(err)
	}
	instance := privateStateDirectory(c)
	if err = os.WriteFile(filepath.Join(instance, "server.pem"), certificate, 0600); err != nil {
		t.Fatal(err)
	}
	pairing := map[string]any{"schema": 1, "scope": c.Scope, "serviceID": c.ServiceID, "clientID": "mac", "host": "127.0.0.2", "serverName": "127.0.0.2", "port": 9443, "serverCertificate": base64.StdEncoding.EncodeToString(der), "clientCertificateSHA256": c.Clients["mac"], "expiresAt": "2099-01-01T00:00:00Z"}
	write := func() {
		data, e := json.Marshal(pairing)
		if e != nil {
			t.Fatal(e)
		}
		if e = os.WriteFile(filepath.Join(instance, "pairing.json"), data, 0600); e != nil {
			t.Fatal(e)
		}
	}
	write()
	if _, err = exportPrivatePairing(c, root, stage); err == nil {
		t.Fatal("export without seal accepted")
	}
	if err = sealPrivateState(c, root, stage); err != nil {
		t.Fatal(err)
	}
	data, err := exportPrivatePairing(c, root, stage)
	if err != nil {
		t.Fatal(err)
	}
	var result map[string]any
	if err = json.Unmarshal(data, &result); err != nil {
		t.Fatal(err)
	}
	seal, err := readPrivateStateSeal(c)
	if err != nil || result["stateEpoch"] != seal.Epoch {
		t.Fatal("wrong epoch")
	}
	if _, ok := result["serverKey"]; ok {
		t.Fatal("private key exported")
	}
	pairing["host"] = "10.0.0.2"
	write()
	if _, err = exportPrivatePairing(c, root, stage); err == nil {
		t.Fatal("changed host accepted")
	}
	pairing["host"] = "127.0.0.2"
	pairing["serverCertificate"] = base64.StdEncoding.EncodeToString([]byte("wrong"))
	write()
	if _, err = exportPrivatePairing(c, root, stage); err == nil {
		t.Fatal("changed certificate accepted")
	}
}

func TestEpochGuardChecksEveryRequestBeforeHandling(t *testing.T) {
	epoch := strings.Repeat("a", 64)
	called := 0
	badState := false
	h := guardEpochHandler(epoch, func() error {
		if badState {
			return errors.New("bad")
		}
		return nil
	}, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { called++; w.WriteHeader(http.StatusOK) }))
	for _, header := range []string{"", strings.Repeat("b", 64)} {
		r := httptest.NewRequest(http.MethodPost, "/v2/apply", nil)
		r.Header.Set("X-Bindrive-Epoch", header)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != http.StatusConflict || called != 0 || w.Header().Get("X-Bindrive-Epoch") != "" {
			t.Fatal("unpaired epoch admitted")
		}
	}
	r := httptest.NewRequest(http.MethodPost, "/v2/apply", nil)
	r.Header.Set("X-Bindrive-Epoch", epoch)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 200 || called != 1 || w.Header().Get("X-Bindrive-Epoch") != epoch {
		t.Fatal("paired response missing identity")
	}
	badState = true
	w = httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 503 || called != 1 || w.Header().Get("X-Bindrive-Epoch") != epoch {
		t.Fatal("state error did not preserve paired identity")
	}
	legacy := guardEpochHandler("", func() error { return nil }, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(200) }))
	w = httptest.NewRecorder()
	legacy.ServeHTTP(w, httptest.NewRequest(http.MethodPost, "/v2/apply", nil))
	if w.Code != 200 || w.Header().Get("X-Bindrive-Epoch") != "" {
		t.Fatal("legacy behavior changed")
	}
}

func TestPrivateStateEpochChangeLatchesEvenWhenFilesStay(t *testing.T) {
	c, root, stage := sealFixture(t)
	if err := sealPrivateState(c, root, stage); err != nil {
		t.Fatal(err)
	}
	_, guard, err := boundPrivateStateCheck(c, root, stage)
	if err != nil {
		t.Fatal(err)
	}
	seal, err := readPrivateStateSeal(c)
	if err != nil {
		t.Fatal(err)
	}
	original := seal.Epoch
	seal.Epoch = strings.Repeat("a", 64)
	if seal.Epoch == original {
		seal.Epoch = strings.Repeat("b", 64)
	}
	data, err := json.Marshal(seal)
	if err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(privateStateDirectory(c), "state-seal.json"), data, 0600); err != nil {
		t.Fatal(err)
	}
	if err = guard(); err == nil {
		t.Fatal("changed epoch accepted by running service")
	}
	seal.Epoch = original
	data, _ = json.Marshal(seal)
	if err = os.WriteFile(filepath.Join(privateStateDirectory(c), "state-seal.json"), data, 0600); err != nil {
		t.Fatal(err)
	}
	if err = guard(); err == nil {
		t.Fatal("changed epoch silently recovered")
	}
}

func TestPrivateStateFaultLatchesUntilRestart(t *testing.T) {
	invalid := false
	guard := latchPrivateState(func() error {
		if invalid {
			return errors.New("identity changed")
		}
		return nil
	})
	if err := guard(); err != nil {
		t.Fatal(err)
	}
	invalid = true
	if err := guard(); err == nil {
		t.Fatal("identity loss accepted")
	}
	invalid = false
	if err := guard(); err == nil {
		t.Fatal("identity loss silently recovered")
	}
}

func sealFixture(t *testing.T) (config, *os.File, *os.File) {
	t.Helper()
	base := t.TempDir()
	internal := filepath.Join(base, ".bindrive-system", "fixture")
	instance := filepath.Join(internal, "instance")
	stagePath := filepath.Join(instance, "stage")
	if err := os.MkdirAll(stagePath, 0700); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"ledger.sqlite", "parents.sqlite", "objects.sqlite", "discovery.sqlite"} {
		if err := os.WriteFile(filepath.Join(instance, name), []byte(name), 0600); err != nil {
			t.Fatal(err)
		}
	}
	root, err := os.Open(base)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { root.Close() })
	stage, err := os.Open(stagePath)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { stage.Close() })
	c := config{SandboxInternalRoot: internal, SandboxUID: uint32(os.Geteuid()), Scope: "scope", ServiceID: "service", ShareRoot: parentConfig{Path: base}, Ledger: filepath.Join(instance, "ledger.sqlite"), ParentRegistry: filepath.Join(instance, "parents.sqlite"), ObjectCatalog: filepath.Join(instance, "objects.sqlite"), DirectoryDiscovery: filepath.Join(instance, "discovery.sqlite"), Stage: stagePath}
	return c, root, stage
}

func TestPrivateStateSealDetectsReplacementAndNeverReseals(t *testing.T) {
	c, root, stage := sealFixture(t)
	if err := verifyPrivateStateSeal(c, root, stage); err == nil {
		t.Fatal("missing seal accepted")
	}
	if err := sealPrivateState(c, root, stage); err != nil {
		t.Fatal(err)
	}
	if err := verifyPrivateStateSeal(c, root, stage); err != nil {
		t.Fatal(err)
	}
	if err := sealPrivateState(c, root, stage); err == nil {
		t.Fatal("existing identity replaced")
	}
	for _, path := range []string{c.Ledger, c.ParentRegistry, c.ObjectCatalog, c.DirectoryDiscovery} {
		old := path + ".retained"
		if err := os.Rename(path, old); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte("same scope, freshly rebuilt"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := verifyPrivateStateSeal(c, root, stage); err == nil {
			t.Fatalf("replacement accepted for %s", filepath.Base(path))
		}
		if err := os.Remove(path); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(old, path); err != nil {
			t.Fatal(err)
		}
		if err := verifyPrivateStateSeal(c, root, stage); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Rename(c.Stage, c.Stage+".retained"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(c.Stage, 0700); err != nil {
		t.Fatal(err)
	}
	if err := verifyPrivateStateSeal(c, root, stage); err == nil {
		t.Fatal("replacement stage accepted")
	}
}

func TestPrivateStateSealRefusesChangedScopeUnsafeFilesAndEnabledWrites(t *testing.T) {
	c, root, stage := sealFixture(t)
	c.WriteEnabled = true
	if err := sealPrivateState(c, root, stage); err == nil {
		t.Fatal("sealed while writes enabled")
	}
	c.WriteEnabled = false
	if err := sealPrivateState(c, root, stage); err != nil {
		t.Fatal(err)
	}
	changed := c
	changed.Scope = "different"
	if err := verifyPrivateStateSeal(changed, root, stage); err == nil {
		t.Fatal("different scope accepted")
	}
	changed = c
	changed.ObjectCatalog = ""
	if err := verifyPrivateStateSeal(changed, root, stage); err == nil {
		t.Fatal("missing catalog binding accepted")
	}
	if err := os.Chmod(c.Ledger, 0644); err != nil {
		t.Fatal(err)
	}
	if err := verifyPrivateStateSeal(c, root, stage); err == nil {
		t.Fatal("world-readable state accepted")
	}
	if err := os.Chmod(c.Ledger, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(c.Ledger, c.Ledger+".link"); err != nil {
		t.Fatal(err)
	}
	if err := verifyPrivateStateSeal(c, root, stage); err == nil {
		t.Fatal("hardlinked state accepted")
	}
	if err := os.Remove(c.Ledger + ".link"); err != nil {
		t.Fatal(err)
	}
	marker := filepath.Join(privateStateDirectory(c), "state-seal.json")
	if err := os.Rename(marker, marker+".retained"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(marker+".retained", marker); err != nil {
		t.Fatal(err)
	}
	if err := verifyPrivateStateSeal(c, root, stage); err == nil {
		t.Fatal("symlink seal accepted")
	}
	var st unix.Stat_t
	if err := unix.Lstat(marker+".retained", &st); err != nil || st.Nlink != 1 {
		t.Fatal("original seal changed")
	}
}
