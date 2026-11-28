//go:build linux

// Read-only bounded observations for migration. Physical identity is evidence,
// not a stable provider ID or a grant to merge an existing directory.
package main

import (
	ledger "bindrive-nas-sync-core"
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"golang.org/x/sys/unix"
	"io"
	"os"
	"strings"
)

type request struct {
	Path string `json:"path"`
}
type observation struct {
	Path     string `json:"path"`
	Status   string `json:"status"`
	Kind     string `json:"kind,omitempty"`
	Identity string `json:"physicalIdentity,omitempty"`
	Revision string `json:"revision,omitempty"`
	Size     int64  `json:"size"`
}

func identity(st unix.Stat_t) string { return fmt.Sprintf("dev=%d;ino=%d", st.Dev, st.Ino) }
func revision(st unix.Stat_t) string {
	raw := fmt.Sprintf("%d:%d:%d:%d:%d:%d:%d:%d", st.Dev, st.Ino, st.Mode, st.Size, st.Mtim.Sec, st.Mtim.Nsec, st.Ctim.Sec, st.Ctim.Nsec)
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}
func validPath(path string) bool {
	if path == "" || len(path) > 4096 || strings.ContainsRune(path, 0) {
		return false
	}
	for _, part := range strings.Split(path, "/") {
		if part == "" || part == "." || part == ".." || part == ".bindrive-system" {
			return false
		}
	}
	return true
}
func observe(root int, path string) observation {
	out := observation{Path: path, Status: "invalidPath"}
	if !validPath(path) {
		return out
	}
	fd, err := unix.Dup(root)
	if err != nil {
		out.Status = "unavailable"
		return out
	}
	defer func() {
		if fd >= 0 {
			unix.Close(fd)
		}
	}()
	parts := strings.Split(path, "/")
	for index, part := range parts {
		var st unix.Stat_t
		if err = unix.Fstatat(fd, part, &st, unix.AT_SYMLINK_NOFOLLOW); err != nil {
			out.Status = "unavailable"
			if errors.Is(err, unix.ENOENT) {
				out.Status = "absent"
			}
			return out
		}
		switch st.Mode & unix.S_IFMT {
		case unix.S_IFREG:
			out.Kind = "file"
		case unix.S_IFDIR:
			out.Kind = "directory"
		default:
			out.Status = "unsupported"
			return out
		}
		if index == len(parts)-1 {
			out.Status = "present"
			out.Identity = identity(st)
			out.Revision = revision(st)
			out.Size = st.Size
			return out
		}
		if out.Kind != "directory" {
			out.Status = "ancestorNotDirectory"
			return out
		}
		next, e := unix.Openat(fd, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		if e != nil {
			out.Status = "ancestorUnavailable"
			return out
		}
		var opened unix.Stat_t
		if unix.Fstat(next, &opened) != nil || identity(opened) != identity(st) {
			unix.Close(next)
			out.Status = "ancestorChanged"
			return out
		}
		unix.Close(fd)
		fd = next
	}
	return out
}
func run(input io.Reader, output io.Writer, root int) error {
	scanner := bufio.NewScanner(input)
	scanner.Buffer(make([]byte, 64*1024), 1024*1024)
	encoder := json.NewEncoder(output)
	count := 0
	for scanner.Scan() {
		count++
		if count > 20000 {
			return errors.New("batch too large")
		}
		var r request
		decoder := json.NewDecoder(strings.NewReader(scanner.Text()))
		decoder.DisallowUnknownFields()
		if decoder.Decode(&r) != nil || decoder.Decode(&struct{}{}) != io.EOF {
			return errors.New("invalid observation request")
		}
		if err := encoder.Encode(observe(root, r.Path)); err != nil {
			return err
		}
	}
	return scanner.Err()
}
func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: bindrive-observe ROOT (private JSONL in/out)")
		os.Exit(2)
	}
	root, err := ledger.OpenRegistryRoot(os.Args[1])
	if err != nil {
		fmt.Fprintln(os.Stderr, "root unavailable")
		os.Exit(1)
	}
	defer root.Close()
	if err = run(os.Stdin, os.Stdout, int(root.Fd())); err != nil {
		fmt.Fprintln(os.Stderr, "observation incomplete; no mutations performed")
		os.Exit(1)
	}
}
