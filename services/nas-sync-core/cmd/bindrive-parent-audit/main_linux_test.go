//go:build linux

package main

import (
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"testing"
)

func TestInspectIsConservativeOnPaths(t *testing.T) {
	root := t.TempDir()
	os.Mkdir(filepath.Join(root, "directory"), 0700)
	os.Symlink(filepath.Join(root, "directory"), filepath.Join(root, "link"))
	fd, err := unix.Open(root, unix.O_RDONLY|unix.O_DIRECTORY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(fd)
	for _, v := range []struct{ path, want string }{{"directory", "directory"}, {"missing", "absent"}, {"../directory", "invalid"}, {".bindrive-system", "invalid"}, {"link", "not_directory_or_link"}} {
		if got := inspect(fd, v.path); got.kind != v.want {
			t.Fatalf("%s: %s", v.path, got.kind)
		}
	}
}
