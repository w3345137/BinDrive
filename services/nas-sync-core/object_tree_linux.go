//go:build linux

package syncledger

import (
	"context"
	"encoding/json"
	"golang.org/x/sys/unix"
	"io"
	"os"
	"sort"
	"strings"
)

// The caller's common-baseline digest must cover the complete imported subtree.
// A fresh remote listing alone cannot grant permission to delete new NAS data.
func objectTreeDigest(tree []ObjectRecord) (string, error) {
	type entry struct {
		ID       string `json:"id"`
		Revision string `json:"revision"`
		Path     string `json:"path"`
	}
	entries := make([]entry, 0, len(tree))
	for _, o := range tree {
		entries = append(entries, entry{o.ID, o.Revision, o.Observation.Path})
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Path < entries[j].Path })
	return objectDigest(entries)
}
func (c *ObjectCatalog) importedTree(ctx context.Context, root ObjectRecord) ([]ObjectRecord, error) {
	rows, e := c.db.QueryContext(ctx, `SELECT payload FROM objects INDEXED BY object_live_paths WHERE deleted=0 AND path_key=?
        UNION ALL SELECT payload FROM objects INDEXED BY object_live_paths WHERE deleted=0 AND path_key>=? AND path_key<?`, pathKey(root.Observation.Path), pathKey(root.Observation.Path)+"/", pathKey(root.Observation.Path)+"0")
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	var result []ObjectRecord
	for rows.Next() {
		var raw string
		if e = rows.Scan(&raw); e != nil {
			return nil, e
		}
		var o ObjectRecord
		if e = json.Unmarshal([]byte(raw), &o); e != nil {
			return nil, e
		}
		if o.ID == root.ID || strings.HasPrefix(o.Observation.Path, root.Observation.Path+"/") {
			if o.Client != root.Client {
				return nil, ErrConflict
			}
			result = append(result, o)
		}
	}
	return result, rows.Err()
}
func (c *ObjectCatalog) verifyTree(ctx context.Context, root *os.File, tree []ObjectRecord, logicalRoot string) error {
	expected := make(map[string]ObjectRecord, len(tree))
	for _, o := range tree {
		expected[o.Observation.Path] = o
	}
	visited := make(map[string]bool, len(tree))
	var walk func(*os.File, string) error
	walk = func(directory *os.File, path string) error {
		if e := ctx.Err(); e != nil {
			return e
		}
		record, ok := expected[path]
		if !ok || record.Observation.Kind != "directory" {
			return ErrConflict
		}
		var stat unix.Stat_t
		if e := unix.Fstat(int(directory.Fd()), &stat); e != nil {
			return e
		}
		if uint64(stat.Dev) != record.Observation.Device || stat.Ino != record.Observation.Inode {
			return ErrConflict
		}
		if record.Observation.PhysicalID != "" {
			identity, err := physicalIdentity(int(directory.Fd()))
			if err != nil || identity != record.Observation.PhysicalID {
				return ErrConflict
			}
		}
		visited[path] = true
		for {
			names, e := directory.Readdirnames(256)
			for _, name := range names {
				childPath := path + "/" + name
				child, ok := expected[childPath]
				if !ok {
					return ErrConflict
				}
				now, err := observeEntry(ctx, directory, name, childPath, c.max)
				if err != nil {
					return err
				}
				if !sameObjectBytes(now, child.Observation) {
					return ErrConflict
				}
				visited[childPath] = true
				if now.Kind == "directory" {
					fd, err := unix.Openat(int(directory.Fd()), name, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
					if err != nil {
						return err
					}
					f := os.NewFile(uintptr(fd), "subtree-check")
					err = walk(f, childPath)
					f.Close()
					if err != nil {
						return err
					}
				}
			}
			if e == io.EOF {
				break
			}
			if e != nil {
				return e
			}
		}
		return nil
	}
	if e := walk(root, logicalRoot); e != nil {
		return e
	}
	if len(visited) != len(expected) {
		return ErrConflict
	}
	return nil
}
