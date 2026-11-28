//go:build linux

package syncledger

import (
	"bytes"
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

func TestFileStatusRecoversCrashedPublicationWithoutRecreating(t *testing.T) {
	for _, change := range []string{"none", "content", "marker", "equal-replacement", "parent"} {
		t.Run(change, func(t *testing.T) {
			s, d, sf, df, l, r := fixture(t)
			ctx := context.Background()
			guard := func() error { return nil }
			if _, err := l.FileStatus(ctx, r, "root", sf, df, guard); !errors.Is(err, ErrUnknownOperation) {
				t.Fatalf("unknown: %v", err)
			}
			entries, err := os.ReadDir(s)
			if err != nil || len(entries) != 0 {
				t.Fatal("unknown status changed stage")
			}
			if _, err = l.StageCreate(ctx, r, "root", sf, df, bytes.NewBufferString("body"), 1024); err != nil {
				t.Fatal(err)
			}
			if _, err = l.FileStatus(ctx, r, "root", sf, df, guard); !errors.Is(err, ErrInFlight) {
				t.Fatalf("staged: %v", err)
			}
			cmd := exec.Command(os.Args[0], "-test.run=^TestInterruptedRenameReturnsReviewWithoutFalseReceipt$")
			cmd.Env = append(os.Environ(), "BINDRIVE_PUBLICATION_CHILD="+filepath.Dir(s))
			var exit *exec.ExitError
			if err = cmd.Run(); !errors.As(err, &exit) || exit.ExitCode() != 17 {
				t.Fatalf("child: %v", err)
			}
			path := filepath.Join(d, "target")
			var before unix.Stat_t
			if err = unix.Stat(path, &before); err != nil {
				t.Fatal(err)
			}
			switch change {
			case "content":
				err = os.WriteFile(path, []byte("external"), 0600)
			case "marker":
				err = unix.Removexattr(path, ownershipAttribute)
			case "equal-replacement":
				if err = os.Rename(path, path+"-original"); err == nil {
					err = os.WriteFile(path, []byte("body"), 0600)
				}
			case "parent":
				guard = func() error { return ErrConflict }
			}
			if err != nil {
				t.Fatal(err)
			}
			ev, err := l.FileStatus(ctx, r, "root", sf, df, guard)
			rec, lookupErr := l.Lookup(ctx, r.Scope, r.Client, r.Operation)
			if lookupErr != nil {
				t.Fatal(lookupErr)
			}
			if change != "none" {
				if err == nil || rec.State != "prepared" {
					t.Fatalf("unsafe recovery: %+v %v", rec, err)
				}
				return
			}
			if err != nil || rec.State != "committed" || ev.Inode != before.Ino || ev.Device != uint64(before.Dev) {
				t.Fatalf("recovery: %+v %v", rec, err)
			}
			again, err := l.FileStatus(ctx, r, "root", sf, df, guard)
			if err != nil || ev != again {
				t.Fatalf("replayed status: %v", err)
			}
			proof, err := l.CommittedFileEvidence(ctx, r, ev)
			if err != nil || proof.ObjectID != ObjectID(r) {
				t.Fatalf("proof: %v", err)
			}
		})
	}
}
