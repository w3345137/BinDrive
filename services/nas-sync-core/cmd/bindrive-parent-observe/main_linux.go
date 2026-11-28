//go:build linux

// Creates an isolated read-only candidate registry; this never grants write
// authority or establishes legacy ownership, and does not edit user files.
package main

import (
	ledger "bindrive-nas-sync-core"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"golang.org/x/sys/unix"
	"io"
	"os"
	"path/filepath"
	"strings"
)

type entry struct {
	ID   string `json:"id"`
	Path string `json:"path"`
}
type batch struct {
	Scope   string  `json:"scope"`
	Entries []entry `json:"entries"`
}

func observe(registry *ledger.ParentRegistry, root string, items []entry) map[string]int {
	counts := map[string]int{"candidates": len(items)}
	for _, item := range items {
		if item.Path == "" || filepath.IsAbs(item.Path) || filepath.Clean(item.Path) != item.Path || strings.Contains(item.Path, "\x00") {
			counts["invalid"]++
			continue
		}
		private := false
		for _, part := range strings.Split(item.Path, "/") {
			if part == "." || part == ".." || part == ".bindrive-system" {
				private = true
			}
		}
		if private {
			counts["invalid"]++
			continue
		}
		f, e := ledger.OpenRegistryRoot(filepath.Join(root, item.Path))
		if e != nil {
			counts["unavailable"]++
			continue
		}
		var st unix.Stat_t
		e = unix.Fstat(int(f.Fd()), &st)
		f.Close()
		if e != nil {
			counts["unavailable"]++
			continue
		}
		e = registry.Bind(context.Background(), item.ID, item.Path, uint64(st.Dev), uint64(st.Ino))
		if e != nil {
			if errors.Is(e, ledger.ErrConflict) {
				counts["conflict"]++
			} else {
				counts["unavailable"]++
			}
			continue
		}
		counts["read_only_registered"]++
	}
	return counts
}
func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: bindrive-parent-observe REGISTRY SHARE_ROOT")
		os.Exit(2)
	}
	var input batch
	d := json.NewDecoder(io.LimitReader(os.Stdin, 4*1024*1024))
	d.DisallowUnknownFields()
	if e := d.Decode(&input); e != nil || len(input.Entries) > 2000 {
		fmt.Fprintln(os.Stderr, "invalid batch")
		os.Exit(1)
	}
	root, e := ledger.OpenRegistryRoot(os.Args[2])
	if e != nil {
		fmt.Fprintln(os.Stderr, "root unavailable")
		os.Exit(1)
	}
	defer root.Close()
	registry, e := ledger.CreateParentRegistry(os.Args[1], input.Scope, root)
	if e != nil {
		fmt.Fprintln(os.Stderr, "cannot create isolated registry")
		os.Exit(1)
	}
	defer registry.Close()
	json.NewEncoder(os.Stdout).Encode(observe(registry, os.Args[2], input.Entries))
}
