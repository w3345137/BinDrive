package main

import (
	"crypto/sha256"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	ledger "bindrive-nas-sync-core"
	"golang.org/x/sys/unix"
)

func TestBoundObservation(t *testing.T) {
	dir := t.TempDir()
	root, e := ledger.OpenRegistryRoot(dir)
	if e != nil {
		t.Fatal(e)
	}
	defer root.Close()
	p := filepath.Join(dir, "receipt")
	if e = os.WriteFile(p, []byte("original"), 0600); e != nil {
		t.Fatal(e)
	}
	var st unix.Stat_t
	if e = unix.Lstat(p, &st); e != nil {
		t.Fatal(e)
	}
	c := candidate{Path: "receipt", Obs: ledger.ObjectObservation{Kind: "file", Device: uint64(st.Dev), Inode: st.Ino, Size: st.Size, MTime: st.Mtim.Nano(), CTime: st.Ctim.Nano()}}
	if got, e := probe(root, c, 0); e != nil || got != fmt.Sprintf("%x", sha256.Sum256([]byte("original"))) {
		t.Fatal(got, e)
	}
	if e = os.Link(p, p+"2"); e != nil {
		t.Fatal(e)
	}
	if _, e = probe(root, c, 0); e == nil {
		t.Fatal("hard link accepted")
	}
	if e = os.Symlink(dir, filepath.Join(dir, "alias")); e != nil {
		t.Fatal(e)
	}
	c.Path = "alias/receipt"
	if _, e = probe(root, c, 0); e == nil {
		t.Fatal("symlink traversal accepted")
	}
	c.Path = "../receipt"
	if _, e = probe(root, c, 0); e == nil {
		t.Fatal("path escape accepted")
	}
}

// A content edit followed by a restored mtime and an identical-name
// replacement must both leave the evidence-only adoption path.
func TestReuseRejectsEditAndReplacement(t *testing.T) {
	dir := t.TempDir()
	root, err := ledger.OpenRegistryRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	name := filepath.Join(dir, "sample")
	if err = os.WriteFile(name, []byte("old"), 0600); err != nil {
		t.Fatal(err)
	}
	var st unix.Stat_t
	if err = unix.Stat(name, &st); err != nil {
		t.Fatal(err)
	}
	old := ledger.ObjectObservation{Kind: "file", Device: uint64(st.Dev), Inode: st.Ino, Size: st.Size, MTime: st.Mtim.Nano(), CTime: st.Ctim.Nano()}
	fd, err := physical(root, "sample", old)
	if err != nil {
		t.Fatal(err)
	}
	defer fd.Close()
	// Ensure the test spans a tick on NAS kernels with coarse realtime clocks.
	time.Sleep(50 * time.Millisecond)
	if err = os.WriteFile(name, []byte("new"), 0600); err != nil {
		t.Fatal(err)
	}
	if err = unix.UtimesNanoAt(unix.AT_FDCWD, name, []unix.Timespec{st.Atim, st.Mtim}, 0); err != nil {
		t.Fatal(err)
	}
	if f, err := physical(root, "sample", old); err == nil {
		f.Close()
		t.Fatal("accepted edited file with restored mtime")
	}
	if err = os.Rename(name, name+".kept"); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(name, []byte("old"), 0600); err != nil {
		t.Fatal(err)
	}
	if err = unix.UtimesNanoAt(unix.AT_FDCWD, name, []unix.Timespec{st.Atim, st.Mtim}, 0); err != nil {
		t.Fatal(err)
	}
	if f, err := physical(root, "sample", old); err == nil {
		f.Close()
		t.Fatal("accepted replacement inode")
	}
}
