//go:build linux

package syncledger

import (
	"context"
	"io"
	"os"
	"sort"
	"strings"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

// Inventory is metadata evidence, not a logical identity, content revision, or
// permission to delete. In particular an inode match must never assign an ID.
// Unsupported entries remain visible so a scan cannot silently claim absence.
type InventoryEntry struct {
	Name   string `json:"name"`
	Kind   string `json:"kind"`
	Device uint64 `json:"device"`
	Inode  uint64 `json:"inode"`
	Size   int64  `json:"size"`
	MTime  int64  `json:"mtime_ns"`
	CTime  int64  `json:"ctime_ns"`
	Links  uint64 `json:"links"`
}
type DirectoryInventory struct {
	Path      string            `json:"path"`
	Directory ObjectObservation `json:"directory"`
	Snapshot  string            `json:"snapshot"`
	Offset    int               `json:"offset"`
	Total     int               `json:"total"`
	Entries   []InventoryEntry  `json:"entries"`
	Next      int               `json:"next"` // -1 is the last page, including an empty directory.
}

// Every page is bound to the complete, sorted metadata manifest. A changed
// entry invalidates continuation even if its directory timestamps did not
// change. No traversal follows links or crosses the configured root device.
func (c *ObjectCatalog) Inventory(ctx context.Context, path, snapshot string, offset, limit int) (DirectoryInventory, error) {
	var empty DirectoryInventory
	if offset < 0 || limit < 1 || limit > 512 || (offset > 0 && !objectHash(snapshot)) || (snapshot != "" && !objectHash(snapshot)) {
		return empty, ErrConflict
	}
	parts, err := parentParts(path)
	if err != nil {
		return empty, err
	}
	for _, part := range parts {
		if pathKey(part) == ".bindrive-system" {
			return empty, ErrConflict
		}
	}
	// Do not hold the global catalog fence while enumerating a large physical
	// directory. Both complete manifests, inode identity, timestamps and the
	// current path are compared below; concurrent change invalidates the page.
	if err := ctx.Err(); err != nil {
		return empty, err
	}
	directory, err := c.walker.openPath(path)
	if err != nil {
		return empty, err
	}
	defer directory.Close()
	var before, after unix.Stat_t
	if err = unix.Fstat(int(directory.Fd()), &before); err != nil {
		return empty, err
	}
	if uint64(before.Dev) != c.walker.rootDev {
		return empty, ErrConflict
	}
	entries, err := inventoryEntries(ctx, directory, uint64(before.Dev))
	if err != nil {
		return empty, err
	}
	// Reopen to obtain an independent directory offset and verify the entire
	// listing again. dup would share the offset and could yield an empty list.
	check, err := c.walker.openPath(path)
	if err != nil {
		return empty, ErrUncertain
	}
	defer check.Close()
	verified, err := inventoryEntries(ctx, check, uint64(before.Dev))
	if err != nil {
		return empty, err
	}
	if unix.Fstat(int(check.Fd()), &after) != nil || before.Dev != after.Dev || before.Ino != after.Ino || before.Mtim != after.Mtim || before.Ctim != after.Ctim || c.validateRoot() != nil {
		return empty, ErrUncertain
	}
	if len(entries) != len(verified) {
		return empty, ErrUncertain
	}
	for i := range entries {
		if entries[i] != verified[i] {
			return empty, ErrUncertain
		}
	}
	current, err := c.walker.openPath(path)
	if err != nil {
		return empty, ErrUncertain
	}
	defer current.Close()
	var final unix.Stat_t
	if unix.Fstat(int(current.Fd()), &final) != nil || final.Dev != after.Dev || final.Ino != after.Ino || final.Mtim != after.Mtim || final.Ctim != after.Ctim {
		return empty, ErrUncertain
	}
	observed := objectStat(path, after, "directory")
	manifest := struct {
		Path      string            `json:"path"`
		Directory ObjectObservation `json:"directory"`
		Entries   []InventoryEntry  `json:"entries"`
	}{path, observed, entries}
	digest, err := objectDigest(manifest)
	if err != nil {
		return empty, err
	}
	if snapshot != "" && snapshot != digest {
		return empty, ErrConflict
	}
	if offset > len(entries) || (offset == len(entries) && offset != 0) {
		return empty, ErrConflict
	}
	end := offset + limit
	if end > len(entries) {
		end = len(entries)
	}
	next := end
	if end == len(entries) {
		next = -1
	}
	return DirectoryInventory{path, observed, digest, offset, len(entries), entries[offset:end], next}, nil
}

// Multiple metadata inventories can run together. Import/mutation/refresh and
// migration still acquire the exclusive lock on this exact same retained file.
func (c *ObjectCatalog) inventoryLock() (*os.File, error) {
	if c.validateRoot() != nil {
		return nil, ErrUncertain
	}
	return operationLockMode(c.stage, Request{Scope: c.scope, Client: "catalog-v2", Operation: "all-objects"}, unix.LOCK_SH)
}

func inventoryEntries(ctx context.Context, directory *os.File, device uint64) ([]InventoryEntry, error) {
	entries := make([]InventoryEntry, 0)
	for {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		names, err := directory.Readdirnames(256)
		for _, name := range names {
			if !utf8.ValidString(name) || name == "" || strings.ContainsAny(name, "/\x00") {
				return nil, ErrConflict
			}
			var stat unix.Stat_t
			if unix.Fstatat(int(directory.Fd()), name, &stat, unix.AT_SYMLINK_NOFOLLOW) != nil {
				return nil, ErrUncertain
			}
			kind := "unsupported"
			switch stat.Mode & unix.S_IFMT {
			case unix.S_IFREG:
				if stat.Nlink == 1 {
					kind = "file"
				} else {
					kind = "hardlink"
				}
			case unix.S_IFDIR:
				kind = "directory"
			case unix.S_IFLNK:
				kind = "symlink"
			}
			if uint64(stat.Dev) != device {
				kind = "mount"
			}
			if pathKey(name) == ".bindrive-system" {
				kind = "excluded"
			}
			entries = append(entries, InventoryEntry{name, kind, uint64(stat.Dev), stat.Ino, stat.Size, stat.Mtim.Nano(), stat.Ctim.Nano(), uint64(stat.Nlink)})
			// Bound work and memory; an oversized directory is incomplete, never
			// a truncated successful listing. This does not bound the whole tree.
			if len(entries) > 100000 {
				return nil, ErrConflict
			}
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, err
		}
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name < entries[j].Name })
	return entries, nil
}
