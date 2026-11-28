//go:build linux

package syncledger

import (
	"bytes"
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"

	"golang.org/x/sys/unix"
)

func TestMountIDRejectsUntrustedPrivateProcConfiguration(t *testing.T) {
	f, err := os.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	for _, value := range []string{"/proc", "/.bindrive-system/../proc", "/.bindrive-system/fixture/proc"} {
		t.Setenv("BINDRIVE_PRIVATE_PROC_ROOT", value)
		if _, err := MountID(f); !errors.Is(err, ErrUncertain) {
			t.Fatalf("untrusted proc path accepted: %s %v", value, err)
		}
	}
}

func TestNestedBindMountHoldsBeforeJournal(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("isolated mount namespace requires root")
	}
	if os.Getenv("BINDRIVE_OBJECT_MOUNT_CHILD") == "1" {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		if err := unix.Mount("", "/", "", unix.MS_REC|unix.MS_PRIVATE, ""); err != nil {
			t.Fatal(err)
		}
		c, root, stage := objectFixture(t)
		parent := importObject(t, c, "", "root", "")
		nested := filepath.Join(root, "nested")
		if err := os.Mkdir(nested, 0700); err != nil {
			t.Fatal(err)
		}
		if err := unix.Mount(nested, nested, "", unix.MS_BIND, ""); err != nil {
			t.Fatal(err)
		}
		defer unix.Unmount(nested, 0)
		child := importObject(t, c, "nested", "nested", parent.ID)
		body := "protected data"
		r := ObjectMutation{Scope: "scope", Client: "mac", Operation: "nested-mount", Action: "create-file", NativeID: "new",
			ObjectID: objectID("scope", "mac", "new"), Parent: child.ID, Name: "new.txt", SHA256: hashBody(body), Size: int64(len(body))}
		if _, err := c.Apply(context.Background(), r, bytes.NewBufferString(body)); !errors.Is(err, ErrUncertain) {
			t.Fatalf("unsafe mount not held: %v", err)
		}
		if _, err := c.MutationStatus(context.Background(), r); !errors.Is(err, ErrUnknownOperation) {
			t.Fatalf("operation journaled: %v", err)
		}
		if _, err := os.Lstat(filepath.Join(nested, "new.txt")); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("target changed: %v", err)
		}
		entries, err := os.ReadDir(stage)
		if err != nil {
			t.Fatal(err)
		}
		for _, entry := range entries {
			if strings.HasPrefix(entry.Name(), "v2-") {
				t.Fatal("staged body retained before journal")
			}
		}
		return
	}
	cmd := exec.Command(os.Args[0], "-test.run=^TestNestedBindMountHoldsBeforeJournal$", "-test.v")
	cmd.Env = append(os.Environ(), "BINDRIVE_OBJECT_MOUNT_CHILD=1")
	cmd.SysProcAttr = &syscall.SysProcAttr{Cloneflags: unix.CLONE_NEWNS}
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("isolated nested mount check: %v: %s", err, output)
	}
}
