//go:build linux

package main

import (
	ledger "bindrive-nas-sync-core"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"

	"golang.org/x/sys/unix"
)

// A seal detects missing or replaced private database files. It deliberately
// does not claim to detect restoring an older copy in place, arbitrary writes
// by root, or concurrent mount changes in the host namespace.
type sealedFile struct {
	Device uint64 `json:"device"`
	Inode  uint64 `json:"inode"`
}

type privateStateSeal struct {
	Version   int                   `json:"version"`
	Epoch     string                `json:"epoch"`
	Scope     string                `json:"scope"`
	ServiceID string                `json:"service_id"`
	Root      sealedFile            `json:"root"`
	Stage     sealedFile            `json:"stage"`
	Databases map[string]sealedFile `json:"databases"`
}

// The paired epoch is required on every request, not merely health checks.
// Old non-confined services retain the original protocol when epoch is empty.
func guardEpochHandler(epoch string, stateCheck func() error, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if epoch != "" {
			provided := r.Header.Get("X-Bindrive-Epoch")
			if len(provided) != len(epoch) || subtle.ConstantTimeCompare([]byte(provided), []byte(epoch)) != 1 {
				http.Error(w, "paired state identity changed", http.StatusConflict)
				return
			}
			w.Header().Set("X-Bindrive-Epoch", epoch)
		}
		if stateCheck() != nil {
			http.Error(w, "private state unavailable", http.StatusServiceUnavailable)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func latchPrivateState(verify func() error) func() error {
	var identityFault atomic.Bool
	return func() error {
		if identityFault.Load() {
			return errors.New("private state identity was lost; restart and reconcile")
		}
		if err := verify(); err != nil {
			identityFault.Store(true)
			return err
		}
		if identityFault.Load() {
			return errors.New("private state identity was lost; restart and reconcile")
		}
		return nil
	}
}

func sealedIdentity(fd int) (sealedFile, error) {
	var s unix.Stat_t
	if err := unix.Fstat(fd, &s); err != nil {
		return sealedFile{}, err
	}
	return sealedFile{Device: uint64(s.Dev), Inode: s.Ino}, nil
}

func privateStateDirectory(c config) string { return c.SandboxInternalRoot + "/instance" }

// Paths are deliberately derived from the confined layout, rather than
// trusting arbitrary paths supplied by the seal file.
func stateDatabasePaths(c config) (map[string]string, error) {
	if c.SandboxInternalRoot == "" || c.Scope == "" || c.ServiceID == "" {
		return nil, errors.New("private identity required")
	}
	instance := privateStateDirectory(c)
	paths := map[string]string{"ledger": c.Ledger, "parents": c.ParentRegistry}
	if c.ObjectCatalog != "" {
		paths["objects"] = c.ObjectCatalog
	}
	if c.DirectoryDiscovery != "" {
		paths["discovery"] = c.DirectoryDiscovery
	}
	for key, path := range paths {
		name := map[string]string{"ledger": "ledger.sqlite", "parents": "parents.sqlite", "objects": "objects.sqlite", "discovery": "discovery.sqlite"}[key]
		if path != instance+"/"+name {
			return nil, errors.New("unexpected private database path")
		}
	}
	return paths, nil
}

func snapshotStateFile(path string, uid uint32) (sealedFile, error) {
	parent, err := openDirectory(filepath.Dir(path))
	if err != nil {
		return sealedFile{}, err
	}
	defer parent.Close()
	// Opening and closing an extra descriptor for a live SQLite database
	// releases the process's POSIX record locks on that inode.
	var s unix.Stat_t
	if err = unix.Fstatat(int(parent.Fd()), filepath.Base(path), &s, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		return sealedFile{}, err
	}
	if s.Mode&unix.S_IFMT != unix.S_IFREG || s.Uid != uid || s.Nlink != 1 || s.Mode&0077 != 0 {
		return sealedFile{}, errors.New("private state file is not private")
	}
	return sealedFile{Device: uint64(s.Dev), Inode: s.Ino}, nil
}

func capturePrivateState(c config, root, stage *os.File, epoch string) (privateStateSeal, error) {
	paths, err := stateDatabasePaths(c)
	if err != nil {
		return privateStateSeal{}, err
	}
	if len(epoch) != 64 {
		return privateStateSeal{}, errors.New("invalid state epoch")
	}
	if _, err = hex.DecodeString(epoch); err != nil || strings.ToLower(epoch) != epoch {
		return privateStateSeal{}, errors.New("invalid state epoch")
	}
	r, err := sealedIdentity(int(root.Fd()))
	if err != nil {
		return privateStateSeal{}, err
	}
	s, err := sealedIdentity(int(stage.Fd()))
	if err != nil {
		return privateStateSeal{}, err
	}
	result := privateStateSeal{Version: 1, Epoch: epoch, Scope: c.Scope, ServiceID: c.ServiceID, Root: r, Stage: s, Databases: map[string]sealedFile{}}
	for name, path := range paths {
		id, err := snapshotStateFile(path, c.SandboxUID)
		if err != nil {
			return privateStateSeal{}, err
		}
		result.Databases[name] = id
	}
	return result, nil
}

func samePrivateState(a, b privateStateSeal) bool {
	if a.Version != 1 || a.Epoch != b.Epoch || a.Scope != b.Scope || a.ServiceID != b.ServiceID || a.Root != b.Root || a.Stage != b.Stage || len(a.Databases) != len(b.Databases) {
		return false
	}
	for k, v := range a.Databases {
		if other, ok := b.Databases[k]; !ok || v != other {
			return false
		}
	}
	return true
}

func readPrivateStateSeal(c config) (privateStateSeal, error) {
	var result privateStateSeal
	parent, err := openDirectory(privateStateDirectory(c))
	if err != nil {
		return result, err
	}
	defer parent.Close()
	fd, err := unix.Openat(int(parent.Fd()), "state-seal.json", unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return result, err
	}
	f := os.NewFile(uintptr(fd), "state-seal")
	defer f.Close()
	var s unix.Stat_t
	if unix.Fstat(fd, &s) != nil || s.Mode&unix.S_IFMT != unix.S_IFREG || s.Uid != c.SandboxUID || s.Nlink != 1 || s.Mode&0077 != 0 || s.Size <= 0 || s.Size > 16*1024 {
		return result, errors.New("unsafe state seal")
	}
	d := json.NewDecoder(io.LimitReader(f, 16*1024))
	d.DisallowUnknownFields()
	if err = d.Decode(&result); err != nil {
		return result, err
	}
	if d.Decode(&struct{}{}) != io.EOF {
		return result, errors.New("extra state seal data")
	}
	return result, nil
}

func verifyPrivateStateSeal(c config, root, stage *os.File) error {
	if err := validateDirectory(c.ShareRoot.Path, root); err != nil {
		return err
	}
	if err := validateDirectory(c.Stage, stage); err != nil {
		return err
	}
	stored, err := readPrivateStateSeal(c)
	if err != nil {
		return err
	}
	current, err := capturePrivateState(c, root, stage, stored.Epoch)
	if err != nil {
		return err
	}
	if !samePrivateState(stored, current) {
		return errors.New("private state identity changed; reconciliation required")
	}
	return nil
}

// Capture the seal once per daemon lifetime. Even a validly formatted rewrite
// with the same files and a different epoch must trip the running daemon.
func boundPrivateStateCheck(c config, root, stage *os.File) (string, func() error, error) {
	initial, err := readPrivateStateSeal(c)
	if err != nil {
		return "", nil, err
	}
	if err = verifyPrivateStateSeal(c, root, stage); err != nil {
		return "", nil, err
	}
	return initial.Epoch, latchPrivateState(func() error {
		current, err := readPrivateStateSeal(c)
		if err != nil {
			return err
		}
		if !samePrivateState(initial, current) {
			return errors.New("private state epoch changed")
		}
		return verifyPrivateStateSeal(c, root, stage)
	}), nil
}

// This must only be called after explicit initialization with writes disabled
// and under the server lock. Existing seals are never replaced automatically.
func sealPrivateState(c config, root, stage *os.File) error {
	if c.WriteEnabled {
		return errors.New("disable business writes before sealing")
	}
	var token [32]byte
	if _, err := rand.Read(token[:]); err != nil {
		return err
	}
	state, err := capturePrivateState(c, root, stage, hex.EncodeToString(token[:]))
	if err != nil {
		return err
	}
	data, err := json.Marshal(state)
	if err != nil {
		return err
	}
	path := filepath.Join(privateStateDirectory(c), "state-seal.json")
	if err = privateWrite(path, data); err != nil {
		return fmt.Errorf("state seal not written: %w", err)
	}
	return verifyPrivateStateSeal(c, root, stage)
}

func sealPrivateStateCommand(configPath string) error {
	supervisorLock, err := processLock(configPath + ".supervisor-lock")
	if err != nil {
		return err
	}
	defer supervisorLock.Close()
	serverLock, err := processLock(configPath + ".server-lock")
	if err != nil {
		return err
	}
	defer serverLock.Close()
	c, err := configFile(configPath)
	if err != nil {
		return err
	}
	if c.SandboxInternalRoot == "" || c.WriteEnabled {
		return errors.New("confined, write-disabled configuration required")
	}
	root, err := openDirectory(c.ShareRoot.Path)
	if err != nil {
		return err
	}
	defer root.Close()
	stage, err := openDirectory(c.Stage)
	if err != nil {
		return err
	}
	defer stage.Close()
	valid, err := validatePrivateSandbox(c, root, stage)
	if err != nil {
		return err
	}
	if !valid {
		return errors.New("private sandbox required")
	}
	r, err := sealedIdentity(int(root.Fd()))
	if err != nil {
		return err
	}
	if r.Device != c.ShareRoot.Device || r.Inode != c.ShareRoot.Inode {
		return errors.New("configured root identity changed")
	}
	if err = validatePrivateSealLayout(stage, root); err != nil {
		return err
	}
	l, err := ledger.Open(c.Ledger, c.Scope)
	if err != nil {
		return err
	}
	defer l.Close()
	registry, err := ledger.OpenParentRegistry(c.ParentRegistry, c.Scope, root)
	if err != nil {
		return err
	}
	defer registry.Close()
	if c.ObjectCatalog != "" {
		objects, err := ledger.OpenObjectCatalog(c.ObjectCatalog, c.Scope, root, stage, c.MaxBytes, func() error { return validateDirectory(c.ShareRoot.Path, root) }, false)
		if err != nil {
			return err
		}
		defer objects.Close()
		if c.DirectoryDiscovery != "" {
			discovery, err := ledger.OpenDirectoryDiscovery(c.DirectoryDiscovery, objects, false)
			if err != nil {
				return err
			}
			defer discovery.Close()
		}
	}
	return sealPrivateState(c, root, stage)
}

// Export is read-only and includes the public pairing certificate, never the
// server key. A changed epoch must be explicitly paired on the Mac.
func exportPrivatePairing(c config, root, stage *os.File) ([]byte, error) {
	if err := verifyPrivateStateSeal(c, root, stage); err != nil {
		return nil, err
	}
	dir, err := openDirectory(privateStateDirectory(c))
	if err != nil {
		return nil, err
	}
	defer dir.Close()
	read := func(name string) ([]byte, error) {
		fd, err := unix.Openat(int(dir.Fd()), name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		if err != nil {
			return nil, err
		}
		f := os.NewFile(uintptr(fd), name)
		defer f.Close()
		var s unix.Stat_t
		if unix.Fstat(fd, &s) != nil || s.Mode&unix.S_IFMT != unix.S_IFREG || s.Uid != c.SandboxUID || s.Nlink != 1 || s.Mode&0077 != 0 || s.Size <= 0 || s.Size > 64*1024 {
			return nil, errors.New("unsafe pairing file")
		}
		return io.ReadAll(io.LimitReader(f, 64*1024))
	}
	data, err := read("pairing.json")
	if err != nil {
		return nil, err
	}
	var pairing map[string]any
	if err = json.Unmarshal(data, &pairing); err != nil {
		return nil, err
	}
	allowed := map[string]bool{"schema": true, "scope": true, "clientID": true, "serviceID": true, "host": true, "port": true, "serverName": true, "serverCertificate": true, "clientCertificateSHA256": true, "expiresAt": true, "transport": true}
	for k := range pairing {
		if !allowed[k] {
			return nil, errors.New("unexpected pairing field")
		}
	}
	client, ok := pairing["clientID"].(string)
	host, port, splitErr := net.SplitHostPort(c.Listen)
	if !ok || splitErr != nil || port != "9443" || pairing["host"] != host || pairing["serverName"] != host || pairing["port"] != float64(9443) || pairing["schema"] != float64(1) || pairing["scope"] != c.Scope || pairing["serviceID"] != c.ServiceID || c.Clients[client] == "" || pairing["clientCertificateSHA256"] != c.Clients[client] {
		return nil, errors.New("pairing identity changed")
	}
	cert, err := read("server.pem")
	if err != nil {
		return nil, err
	}
	block, rest := pem.Decode(cert)
	if block == nil || block.Type != "CERTIFICATE" || len(strings.TrimSpace(string(rest))) != 0 || pairing["serverCertificate"] != base64.StdEncoding.EncodeToString(block.Bytes) {
		return nil, errors.New("pairing certificate changed")
	}
	seal, err := readPrivateStateSeal(c)
	if err != nil {
		return nil, err
	}
	pairing["stateEpoch"] = seal.Epoch
	if err = verifyPrivateStateSeal(c, root, stage); err != nil {
		return nil, err
	}
	return json.Marshal(pairing)
}

func exportPrivatePairingCommand(configPath string) ([]byte, error) {
	supervisorLock, err := processLock(configPath + ".supervisor-lock")
	if err != nil {
		return nil, err
	}
	defer supervisorLock.Close()
	serverLock, err := processLock(configPath + ".server-lock")
	if err != nil {
		return nil, err
	}
	defer serverLock.Close()
	c, err := configFile(configPath)
	if err != nil {
		return nil, err
	}
	if c.SandboxInternalRoot == "" {
		return nil, errors.New("confined configuration required")
	}
	root, err := openDirectory(c.ShareRoot.Path)
	if err != nil {
		return nil, err
	}
	defer root.Close()
	stage, err := openDirectory(c.Stage)
	if err != nil {
		return nil, err
	}
	defer stage.Close()
	valid, err := validatePrivateSandbox(c, root, stage)
	if err != nil {
		return nil, err
	}
	if !valid {
		return nil, errors.New("private sandbox required")
	}
	return exportPrivatePairing(c, root, stage)
}
