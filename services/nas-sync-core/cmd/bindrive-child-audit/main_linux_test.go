//go:build linux

package main

import (
	"golang.org/x/sys/unix"
	"os"
	"path/filepath"
	"testing"
)

func TestInspectDoesNotFollowLinksOrGuessMissingParents(t *testing.T) {
	root := t.TempDir()
	os.Mkdir(filepath.Join(root, "dir"), 0700)
	os.WriteFile(filepath.Join(root, "dir", "file"), []byte("kept"), 0600)
	os.Symlink("file", filepath.Join(root, "dir", "link"))
	fd, e := unix.Open(root, unix.O_RDONLY|unix.O_DIRECTORY, 0)
	if e != nil {
		t.Fatal(e)
	}
	defer unix.Close(fd)
	for _, x := range []struct{ p, w string }{{"dir/file", "content_matches"}, {"dir/none", "absent"}, {"dir/link", "symlink"}, {"missing/file", "parent_missing"}, {"../file", "invalid"}} {
		if got := inspect(fd, x.p, 4, "4d8b6084f3d167b76cac66a22a91be02", "79f076abdd19a752db7267bfff2f9022161d120dea919fdaca2ffdfc24ca8c96"); got != x.w {
			t.Fatalf("%q: %q", x.p, got)
		}
	}
}
