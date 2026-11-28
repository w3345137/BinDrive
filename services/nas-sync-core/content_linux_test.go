//go:build linux

package syncledger

import (
	"bytes"
	"context"
	"io"
	"os"
	"path/filepath"
	"testing"
)

func TestVersionedContentSnapshot(t *testing.T) {
	for _, change := range []string{"none", "wrong-version", "modified", "replaced", "symlink", "parent", "cancelled", "stream-after-edit"} {
		t.Run(change, func(t *testing.T) {
			stage, dest, sf, df, l, r := fixture(t)
			ctx := context.Background()
			if _, err := l.StageCreate(ctx, r, "root", sf, df, bytes.NewBufferString("body"), 1024); err != nil {
				t.Fatal(err)
			}
			ev, err := l.PublishStaged(ctx, r, "root", sf, df)
			if err != nil {
				t.Fatal(err)
			}
			proof, err := l.CommittedFileEvidence(ctx, r, ev)
			if err != nil {
				t.Fatal(err)
			}
			revision := proof.Revision
			guard := func() error { return nil }
			path := filepath.Join(dest, r.Name)
			before, _ := os.ReadDir(stage)
			switch change {
			case "wrong-version":
				revision = "wrong"
			case "modified":
				err = os.WriteFile(path, []byte("else"), 0600)
			case "replaced":
				err = os.Rename(path, path+"-old")
				if err == nil {
					err = os.WriteFile(path, []byte("body"), 0600)
				}
			case "symlink":
				err = os.Rename(path, path+"-old")
				if err == nil {
					err = os.Symlink(path+"-old", path)
				}
			case "parent":
				guard = func() error { return ErrConflict }
			case "cancelled":
				var cancel context.CancelFunc
				ctx, cancel = context.WithCancel(ctx)
				cancel()
			}
			if err != nil {
				t.Fatal(err)
			}
			snapshot, actual, err := l.SnapshotCommitted(ctx, r, "root", revision, sf, df, 1024, guard)
			if change != "none" && change != "stream-after-edit" {
				if err == nil {
					snapshot.Close()
					t.Fatal("accepted stale/unsafe version")
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			defer snapshot.Close()
			if actual != proof {
				t.Fatal("receipt changed")
			}
			if change == "stream-after-edit" {
				if err = os.WriteFile(path, []byte("else"), 0600); err != nil {
					t.Fatal(err)
				}
			}
			data, err := io.ReadAll(snapshot)
			if err != nil || string(data) != "body" {
				t.Fatal("stream mixed versions", err)
			}
			after, _ := os.ReadDir(stage)
			if len(before) != len(after) {
				t.Fatal("download left named temporary content")
			}
		})
	}
}
