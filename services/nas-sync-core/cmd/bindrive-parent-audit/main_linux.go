//go:build linux

// Read-only aggregate comparison of isolated path pairs against one root.
// Never prints paths, contents or item identifiers.
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"golang.org/x/sys/unix"
	"io"
	"os"
	"strings"
)

type pair struct {
	Old     string `json:"old"`
	Current string `json:"current"`
}
type state struct {
	kind     string
	dev, ino uint64
}

func inspect(root int, path string) state {
	if path == "" || len(path) > 4096 {
		return state{kind: "invalid"}
	}
	parts := strings.Split(path, "/")
	fd, e := unix.Dup(root)
	if e != nil {
		return state{kind: "error"}
	}
	defer func() { unix.Close(fd) }()
	for _, v := range parts {
		if v == "" || v == "." || v == ".." || v == ".bindrive-system" || strings.ContainsRune(v, 0) {
			return state{kind: "invalid"}
		}
		next, err := unix.Openat(fd, v, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		unix.Close(fd)
		fd = -1
		if err != nil {
			if errors.Is(err, unix.ENOENT) {
				return state{kind: "absent"}
			}
			if errors.Is(err, unix.ELOOP) || errors.Is(err, unix.ENOTDIR) {
				return state{kind: "not_directory_or_link"}
			}
			return state{kind: "inaccessible"}
		}
		fd = next
	}
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil {
		return state{kind: "error"}
	}
	return state{kind: "directory", dev: uint64(st.Dev), ino: uint64(st.Ino)}
}
func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: bindrive-parent-audit ROOT")
		os.Exit(2)
	}
	root, e := unix.Open(os.Args[1], unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if e != nil {
		fmt.Fprintln(os.Stderr, "root unavailable")
		os.Exit(1)
	}
	defer unix.Close(root)
	var items []pair
	d := json.NewDecoder(io.LimitReader(os.Stdin, 4*1024*1024))
	d.DisallowUnknownFields()
	if e = d.Decode(&items); e != nil || len(items) > 2000 {
		fmt.Fprintln(os.Stderr, "invalid batch")
		os.Exit(1)
	}
	counts := map[string]int{"pairs": len(items)}
	for _, p := range items {
		a, b := inspect(root, p.Old), inspect(root, p.Current)
		counts["old_"+a.kind]++
		counts["current_"+b.kind]++
		counts[a.kind+"_to_"+b.kind]++
		if a.kind == "directory" && b.kind == "directory" {
			if a.dev == b.dev && a.ino == b.ino {
				counts["same_physical_directory"]++
			} else {
				counts["different_physical_directories"]++
			}
		}
	}
	json.NewEncoder(os.Stdout).Encode(counts)
}
