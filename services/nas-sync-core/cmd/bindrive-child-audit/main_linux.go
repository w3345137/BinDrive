//go:build linux

// Read-only metadata classification; paths and file contents are never printed.
package main

import (
	"crypto/md5"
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

type item struct {
	Path           string `json:"path"`
	CaptureValid   bool   `json:"capture_valid"`
	ExpectedSize   int64  `json:"expected_size"`
	ExpectedMD5    string `json:"expected_md5"`
	ExpectedSHA256 string `json:"expected_sha256"`
}

func inspect(root int, path string, expectedSize int64, expectedMD5, expectedSHA256 string) string {
	parts := strings.Split(path, "/")
	if path == "" || len(path) > 4096 {
		return "invalid"
	}
	for _, p := range parts {
		if p == "" || p == "." || p == ".." || p == ".bindrive-system" || strings.ContainsRune(p, 0) {
			return "invalid"
		}
	}
	fd, e := unix.Dup(root)
	if e != nil {
		return "unavailable"
	}
	defer func() {
		if fd >= 0 {
			unix.Close(fd)
		}
	}()
	for _, p := range parts[:len(parts)-1] {
		next, err := unix.Openat(fd, p, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		unix.Close(fd)
		fd = -1
		if err != nil {
			if errors.Is(err, unix.ENOENT) {
				return "parent_missing"
			}
			return "parent_unavailable"
		}
		fd = next
	}
	var st unix.Stat_t
	err := unix.Fstatat(fd, parts[len(parts)-1], &st, unix.AT_SYMLINK_NOFOLLOW)
	if errors.Is(err, unix.ENOENT) {
		return "absent"
	}
	if err != nil {
		return "unavailable"
	}
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFREG:
		if st.Size != expectedSize {
			return "regular_other_size"
		}
		if expectedSize < 0 || expectedSize > 10*1024*1024 || len(expectedMD5) != 32 || len(expectedSHA256) != 64 {
			return "hash_not_attempted"
		}
		fno, e := unix.Openat(fd, parts[len(parts)-1], unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
		if e != nil {
			return "unavailable"
		}
		f := os.NewFile(uintptr(fno), "audit")
		defer f.Close()
		var before, after, entry unix.Stat_t
		if unix.Fstat(fno, &before) != nil || before.Mode&unix.S_IFMT != unix.S_IFREG || before.Dev != st.Dev || before.Ino != st.Ino || before.Size != st.Size {
			return "changed"
		}
		h := md5.New()
		sha := sha256.New()
		n, e := io.Copy(io.MultiWriter(h, sha), io.LimitReader(f, expectedSize+1))
		if e != nil || n != expectedSize {
			return "changed"
		}
		if unix.Fstat(fno, &after) != nil || unix.Fstatat(fd, parts[len(parts)-1], &entry, unix.AT_SYMLINK_NOFOLLOW) != nil {
			return "changed"
		}
		if before.Dev != after.Dev || before.Ino != after.Ino || before.Size != after.Size || before.Mtim != after.Mtim || before.Ctim != after.Ctim || after.Dev != entry.Dev || after.Ino != entry.Ino || after.Size != entry.Size || after.Mtim != entry.Mtim || after.Ctim != entry.Ctim {
			return "changed"
		}
		if hex.EncodeToString(h.Sum(nil)) == expectedMD5 && hex.EncodeToString(sha.Sum(nil)) == expectedSHA256 {
			return "content_matches"
		}
		return "content_differs"
	case unix.S_IFDIR:
		return "directory"
	case unix.S_IFLNK:
		return "symlink"
	default:
		return "other"
	}
}
func main() {
	if len(os.Args) != 2 && !(len(os.Args) == 3 && os.Args[2] == "--per-item") {
		os.Exit(2)
	}
	root, e := unix.Open(os.Args[1], unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if e != nil {
		os.Exit(1)
	}
	defer unix.Close(root)
	var v []item
	d := json.NewDecoder(io.LimitReader(os.Stdin, 8*1024*1024))
	d.DisallowUnknownFields()
	if e = d.Decode(&v); e != nil || len(v) > 5000 {
		fmt.Fprintln(os.Stderr, "invalid batch")
		os.Exit(1)
	}
	count := map[string]int{"total": len(v)}
	type observation struct {
		Index  int    `json:"index"`
		Status string `json:"status"`
	}
	observations := make([]observation, 0, len(v))
	for i, x := range v {
		k := inspect(root, x.Path, x.ExpectedSize, x.ExpectedMD5, x.ExpectedSHA256)
		observations = append(observations, observation{Index: i, Status: k})
		count[k]++
		if x.CaptureValid {
			count["capture_valid_"+k]++
		}
	}
	if len(os.Args) == 3 {
		json.NewEncoder(os.Stdout).Encode(struct {
			Counts map[string]int `json:"counts"`
			Items  []observation  `json:"items"`
		}{count, observations})
	} else {
		json.NewEncoder(os.Stdout).Encode(count)
	}
}
