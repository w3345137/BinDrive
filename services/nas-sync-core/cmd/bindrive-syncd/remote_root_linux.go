//go:build linux

package main

import (
	ledger "bindrive-nas-sync-core"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"golang.org/x/sys/unix"
)

// Explicit fresh-scope bootstrap. Only registers the already existing pinned
// NAS root. It never changes business bytes, acknowledges a Mac item, replaces
// an existing object, or rewrites an old receipt. The service must be stopped.
func initializeRemoteRoot(path, client string) ([]byte, error) {
	lock, e := processLock(path + ".server-lock")
	if e != nil {
		return nil, e
	}
	defer lock.Close()
	c, e := configFile(path)
	if e != nil {
		return nil, e
	}
	if c.WriteEnabled || c.ObjectCatalog == "" || c.Clients[client] == "" {
		return nil, errors.New("read-only configured client required")
	}
	root, e := openDirectory(c.ShareRoot.Path)
	if e != nil {
		return nil, e
	}
	defer root.Close()
	var st unix.Stat_t
	if e = unix.Fstat(int(root.Fd()), &st); e != nil {
		return nil, e
	}
	if uint64(st.Dev) != c.ShareRoot.Device || st.Ino != c.ShareRoot.Inode {
		return nil, ledger.ErrScope
	}
	stage, e := openDirectory(c.Stage)
	if e != nil {
		return nil, e
	}
	defer stage.Close()
	objects, e := ledger.OpenObjectCatalog(c.ObjectCatalog, c.Scope, root, stage, c.MaxBytes, func() error { return validateDirectory(c.ShareRoot.Path, root) }, false)
	if e != nil {
		return nil, e
	}
	defer objects.Close()
	obs, e := objects.Observe(context.Background(), "")
	if e != nil {
		return nil, e
	}
	evidence, e := json.Marshal(obs)
	if e != nil {
		return nil, e
	}
	hash := sha256.Sum256(append([]byte("fresh-remote-root\x00"+c.Scope+"\x00"), evidence...))
	digest := hex.EncodeToString(hash[:])
	r, e := objects.Import(context.Background(), ledger.BaselineImport{Scope: c.Scope, Client: client, Decision: "fresh-remote-root-" + digest, NativeID: "nas-root", LocalGeneration: "remote-root-" + digest, LocalPresence: "placeholder", EvidenceDigest: digest, Expected: obs})
	if e != nil {
		return nil, e
	}
	return json.Marshal(r)
}
