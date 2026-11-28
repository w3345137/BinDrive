//go:build linux

package main

import (
	ledger "bindrive-nas-sync-core"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"

	"golang.org/x/sys/unix"
)

func TestWriteLayoutRequiresPrivateSiblingOnSameMount(t *testing.T) {
	base := t.TempDir()
	stage := filepath.Join(base, "stage")
	share := filepath.Join(base, "share")
	for _, path := range []string{stage, share, filepath.Join(stage, "nested"), filepath.Join(share, "nested")} {
		if err := os.Mkdir(path, 0700); err != nil {
			t.Fatal(err)
		}
	}
	open := func(path string) *os.File {
		f, err := openDirectory(path)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { f.Close() })
		return f
	}
	s, r := open(stage), open(share)
	if err := validateWriteLayout(s, r); err != nil {
		t.Fatalf("same-mount siblings rejected: %v", err)
	}
	for _, pair := range [][2]*os.File{{r, r}, {open(filepath.Join(share, "nested")), r}, {s, open(filepath.Join(stage, "nested"))}} {
		if err := validateWriteLayout(pair[0], pair[1]); err == nil {
			t.Fatal("overlapping stage accepted")
		}
	}
	proc := open("/proc")
	if err := validateWriteLayout(s, proc); err == nil {
		t.Fatal("different mounts accepted")
	}
}

func TestWriteEnabledStartupRejectsStageWithinShare(t *testing.T) {
	base := t.TempDir()
	share := filepath.Join(base, "share")
	stage := filepath.Join(share, "stage")
	if err := os.Mkdir(share, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(stage, 0700); err != nil {
		t.Fatal(err)
	}
	db := filepath.Join(base, "ledger.sqlite")
	l, err := ledger.Create(db, "scope")
	if err != nil {
		t.Fatal(err)
	}
	if err := l.Close(); err != nil {
		t.Fatal(err)
	}
	var identity unix.Stat_t
	if err := unix.Stat(share, &identity); err != nil {
		t.Fatal(err)
	}
	c := config{Scope: "scope", Ledger: db, Stage: stage, WriteEnabled: true,
		ParentRegistry: filepath.Join(base, "not-opened.sqlite"),
		ShareRoot:      parentConfig{Path: share, Device: uint64(identity.Dev), Inode: identity.Ino}}
	if err := run(c); err == nil || !strings.Contains(err.Error(), "stage must be outside") {
		t.Fatalf("unsafe writable daemon was not stopped before registry/network: %v", err)
	}
}

// A separate mount namespace shows why st_dev equality is insufficient on
// the actual Linux kernel, without changing host mounts or real NAS data.
func TestWriteLayoutRejectsSeparateBindMountsOfSameDevice(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("root is required for isolated bind mounts")
	}
	if base := os.Getenv("BINDRIVE_LAYOUT_MOUNT_CHILD"); base != "" {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		if err := unix.Mount("", "/", "", unix.MS_REC|unix.MS_PRIVATE, ""); err != nil {
			t.Fatal(err)
		}
		for _, pair := range [][2]string{{"data/stage", "stage-mount"}, {"data/share", "share-mount"}, {"data", "common-mount"}} {
			if err := unix.Mount(filepath.Join(base, pair[0]), filepath.Join(base, pair[1]), "", unix.MS_BIND, ""); err != nil {
				t.Fatal(err)
			}
		}
		open := func(path string) *os.File {
			f, err := openDirectory(filepath.Join(base, path))
			if err != nil {
				t.Fatal(err)
			}
			deferClose := f
			t.Cleanup(func() { deferClose.Close() })
			return f
		}
		a, b := open("stage-mount"), open("share-mount")
		var sa, sb unix.Stat_t
		if unix.Fstat(int(a.Fd()), &sa) != nil || unix.Fstat(int(b.Fd()), &sb) != nil || sa.Dev != sb.Dev {
			t.Fatal("fixture is not on one device")
		}
		if err := validateWriteLayout(a, b); err == nil {
			t.Fatal("separate bind mounts accepted")
		}
		if err := validateWriteLayout(open("common-mount/stage"), open("common-mount/share")); err != nil {
			t.Fatalf("shared bind mount rejected: %v", err)
		}
		return
	}
	base := t.TempDir()
	for _, name := range []string{"data", "data/stage", "data/share", "stage-mount", "share-mount", "common-mount"} {
		if err := os.Mkdir(filepath.Join(base, name), 0700); err != nil {
			t.Fatal(err)
		}
	}
	cmd := exec.Command(os.Args[0], "-test.run=^TestWriteLayoutRejectsSeparateBindMountsOfSameDevice$", "-test.v")
	cmd.Env = append(os.Environ(), "BINDRIVE_LAYOUT_MOUNT_CHILD="+base)
	cmd.SysProcAttr = &syscall.SysProcAttr{Cloneflags: unix.CLONE_NEWNS}
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("isolated mount check: %v: %s", err, output)
	}
}
