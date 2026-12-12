//go:build linux

package syncledger

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestObjectDownloadsBindImportedAndReplacedVersionsToIndependentSnapshots(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	os.WriteFile(filepath.Join(root, "file"), []byte("before"), 0600)
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "file", "file", parent.ID)
	snapshot, record, err := c.SnapshotObject(ctx, "mac", file.ID, file.Revision)
	if err != nil {
		t.Fatal(err)
	}
	defer snapshot.Close()
	if record != file {
		t.Fatal("wrong baseline")
	}
	updated, err := c.Apply(ctx, mutation(file, "update", "replace", parent.ID, "file", "after"), bytes.NewBufferString("after"))
	if err != nil {
		t.Fatal(err)
	}
	data, err := io.ReadAll(snapshot)
	if err != nil || string(data) != "before" {
		t.Fatal("snapshot changed", err)
	}
	for _, tc := range []struct{ client, revision string }{{"other", updated.Object.Revision}, {"mac", file.Revision}, {"mac", strings.Repeat("0", 64)}} {
		if f, _, err := c.SnapshotObject(ctx, tc.client, file.ID, tc.revision); err == nil {
			f.Close()
			t.Fatal("unbound download accepted")
		}
	}
	f, _, err := c.SnapshotObject(ctx, "mac", file.ID, updated.Object.Revision)
	if err != nil {
		t.Fatal(err)
	}
	data, err = io.ReadAll(f)
	f.Close()
	if err != nil || string(data) != "after" {
		t.Fatal("new snapshot", err)
	}
	os.WriteFile(filepath.Join(root, "file"), []byte("external"), 0600)
	if f, _, err := c.SnapshotObject(ctx, "mac", file.ID, updated.Object.Revision); err == nil {
		f.Close()
		t.Fatal("external bytes labelled with old revision")
	}
}

func TestSnapshotCopyDoesNotBlockUnrelatedMutationAndRejectsChangedObject(t *testing.T) {
	for _, changeSource := range []bool{false, true} {
		t.Run(fmt.Sprint(changeSource), func(t *testing.T) {
			c, root, _ := objectFixture(t)
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			if err := os.WriteFile(filepath.Join(root, "file"), []byte("before"), 0600); err != nil {
				t.Fatal(err)
			}
			parent := importObject(t, c, "", "root", "")
			file := importObject(t, c, "file", "file", parent.ID)
			started, resume := make(chan struct{}), make(chan struct{})
			done := make(chan error, 1)
			go func() {
				f, _, err := c.snapshotObject(ctx, "mac", file.ID, file.Revision,
					func(ctx context.Context, source, target *os.File, expected ObjectObservation) (int64, string, error) {
						close(started)
						select {
						case <-resume:
						case <-ctx.Done():
							return 0, "", ctx.Err()
						}
						return copyObjectSnapshot(ctx, source, target, expected)
					})
				if f != nil {
					f.Close()
				}
				done <- err
			}()
			select {
			case <-started:
			case <-ctx.Done():
				t.Fatal("snapshot never started")
			}
			// This would time out while the previous global lock covered I/O.
			writeCtx, stop := context.WithTimeout(ctx, time.Second)
			var err error
			if changeSource {
				_, err = c.Apply(writeCtx, mutation(file, "replace-during-read", "replace", parent.ID, "file", "after"), bytes.NewBufferString("after"))
			} else {
				r := mutation(file, "unrelated-create", "create-directory", parent.ID, "other", "")
				r.NativeID = "other"
				r.ObjectID = objectID(c.scope, "mac", "other")
				r.ExpectedRevision = ""
				_, err = c.Apply(writeCtx, r, nil)
			}
			stop()
			close(resume)
			readErr := <-done
			if err != nil {
				t.Fatalf("unrelated/admitted mutation blocked: %v", err)
			}
			if changeSource && readErr == nil {
				t.Fatal("changed object accepted as original snapshot")
			}
			if !changeSource && readErr != nil {
				t.Fatalf("unrelated mutation invalidated snapshot: %v", readErr)
			}
		})
	}
}

func TestPreviewRangeReadsOnlySelectedSpanAndRejectsStaleVersion(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	path := filepath.Join(root, "clip.avi")
	content := bytes.Repeat([]byte("abcdefghij"), 100)
	if err := os.WriteFile(path, content, 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	r := importObject(t, c, "clip.avi", "clip", parent.ID)
	for _, offset := range []int{0, 456, len(content) - 4} {
		b, err := c.PreviewRange(ctx, r, int64(offset), int64(offset+3))
		if err != nil || !bytes.Equal(b, content[offset:offset+4]) {
			t.Fatal(offset, err)
		}
	}
	if _, err := c.PreviewRange(ctx, r, 0, int64(len(content))); err == nil {
		t.Fatal("accepted invalid range")
	}
	if err := os.Rename(path, path+".old"); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, content, 0600); err != nil {
		t.Fatal(err)
	}
	if b, err := c.PreviewRange(ctx, r, 0, 3); err == nil || len(b) != 0 {
		t.Fatal("returned bytes from replaced inode")
	}
}
