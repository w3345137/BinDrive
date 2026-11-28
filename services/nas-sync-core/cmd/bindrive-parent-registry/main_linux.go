//go:build linux

// Offline registry administration. Binding requires independently collected
// device/inode evidence and does not query or modify any user file contents.
package main

import (
	ledger "bindrive-nas-sync-core"
	"context"
	"fmt"
	"os"
	"strconv"
)

func main() {
	if len(os.Args) < 5 {
		fmt.Fprintln(os.Stderr, "usage: bindrive-parent-registry create DB SCOPE ROOT | bind|bind-write DB SCOPE ROOT ID RELATIVE_PATH DEV INO")
		os.Exit(2)
	}
	root, e := ledger.OpenRegistryRoot(os.Args[4])
	if e != nil {
		fmt.Fprintln(os.Stderr, "cannot open authorized root:", e)
		os.Exit(1)
	}
	defer root.Close()
	var r *ledger.ParentRegistry
	switch os.Args[1] {
	case "create":
		if len(os.Args) != 5 {
			os.Exit(2)
		}
		r, e = ledger.CreateParentRegistry(os.Args[2], os.Args[3], root)
	case "bind", "bind-write":
		if len(os.Args) != 9 {
			os.Exit(2)
		}
		var dev, ino uint64
		dev, e = strconv.ParseUint(os.Args[7], 10, 64)
		if e == nil {
			ino, e = strconv.ParseUint(os.Args[8], 10, 64)
		}
		if e == nil {
			r, e = ledger.OpenParentRegistry(os.Args[2], os.Args[3], root)
		}
		if e == nil {
			if os.Args[1] == "bind-write" {
				e = r.BindForWrite(context.Background(), os.Args[5], os.Args[6], dev, ino)
			} else {
				e = r.Bind(context.Background(), os.Args[5], os.Args[6], dev, ino)
			}
		}
	default:
		os.Exit(2)
	}
	if r != nil {
		if closeErr := r.Close(); e == nil {
			e = closeErr
		}
	}
	if e != nil {
		fmt.Fprintln(os.Stderr, "registry operation failed:", e)
		os.Exit(1)
	}
}
