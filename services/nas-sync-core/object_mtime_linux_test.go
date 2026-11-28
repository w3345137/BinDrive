//go:build linux

package syncledger

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

func mtimeFixture(t *testing.T) (*ObjectCatalog, string, string, ObjectRecord, ObjectRecord, ObjectMutation) {
	t.Helper()
	c, root, stage := objectFixture(t)
	if e := os.WriteFile(filepath.Join(root, "file"), []byte("original body"), 0600); e != nil {
		t.Fatal(e)
	}
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "file", "file", parent.ID)
	r := mutation(file, "time", "set-mtime", parent.ID, "file", "")
	value := int64(1_793_527_315_678_730_000)
	r.MTimeNS = &value
	return c, root, stage, parent, file, r
}

func journalMTime(t *testing.T, c *ObjectCatalog, r ObjectMutation) objectWork {
	t.Helper()
	w, e := c.prepareWork(context.Background(), r, nil)
	if e != nil {
		t.Fatal(e)
	}
	digest, _ := objectDigest(r)
	payload, _ := json.Marshal(w)
	if _, e = c.db.Exec("INSERT INTO mutations VALUES(?,?,?,?,'prepared',?,NULL)", r.Client, r.Operation, r.ObjectID, digest, string(payload)); e != nil {
		t.Fatal(e)
	}
	return w
}

func TestMTimeMutationReplayAndConflicts(t *testing.T) {
	c, root, _, parent, file, r := mtimeFixture(t)
	ctx := context.Background()
	receipt, e := c.Apply(ctx, r, nil)
	if e != nil {
		t.Fatal(e)
	}
	if receipt.Object.Observation.MTime != *r.MTimeNS || !sameMTimeBody(receipt.Object.Observation, file.Observation) {
		t.Fatal("wrong object or timestamp")
	}
	replay, e := c.Apply(ctx, r, nil)
	if e != nil || replay != receipt {
		t.Fatal("replay", e)
	}
	if body, e := os.ReadFile(filepath.Join(root, "file")); e != nil || string(body) != "original body" {
		t.Fatal("body changed", e)
	}
	changed := r
	other := *r.MTimeNS + 1
	changed.MTimeNS = &other
	if _, e = c.Apply(ctx, changed, nil); !errors.Is(e, ErrConflict) {
		t.Fatal("reused operation accepted", e)
	}
	stale := mutation(file, "stale-time", "set-mtime", parent.ID, "file", "")
	stale.MTimeNS = &other
	if _, e = c.Apply(ctx, stale, nil); !errors.Is(e, ErrConflict) {
		t.Fatal("stale base accepted", e)
	}
}

func TestMTimeWireDigest(t *testing.T) {
	value := int64(1_793_527_315_678_730_000)
	r := ObjectMutation{Scope: "scope", Client: "mac", Operation: "mtime", Action: "set-mtime", NativeID: "file", ObjectID: objectID("scope", "mac", "file"), ExpectedRevision: hashBody("previous"), Parent: "parent", Name: "file", MTimeNS: &value}
	digest, e := objectDigest(r)
	if e != nil {
		t.Fatal(e)
	}
	if digest != "307a51f1370094fd88a26b637279dfad89c34d6e0d2836a02be59435dec986e1" {
		t.Fatal("wire digest changed", digest)
	}
}

func TestMTimeResumeAndCompetingDestination(t *testing.T) {
	for _, competing := range []bool{false, true} {
		t.Run(map[bool]string{false: "resume", true: "occupied"}[competing], func(t *testing.T) {
			c, root, stage, _, _, r := mtimeFixture(t)
			w := journalMTime(t, c, r)
			if e := os.Rename(filepath.Join(root, "file"), filepath.Join(stage, w.OldName)); e != nil {
				t.Fatal(e)
			}
			if competing {
				if e := os.WriteFile(filepath.Join(root, "file"), []byte("external"), 0600); e != nil {
					t.Fatal(e)
				}
				if _, e := c.Apply(context.Background(), r, nil); !errors.Is(e, ErrOccupied) {
					t.Fatal("competing destination", e)
				}
				if b, _ := os.ReadFile(filepath.Join(root, "file")); string(b) != "external" {
					t.Fatal("external destination overwritten")
				}
				if b, _ := os.ReadFile(filepath.Join(stage, w.OldName)); string(b) != "original body" {
					t.Fatal("staged body lost")
				}
				return
			}
			times := []unix.Timespec{{Nsec: unix.UTIME_OMIT}, unix.NsecToTimespec(*r.MTimeNS)}
			if e := unix.UtimesNanoAt(int(c.stage.Fd()), w.OldName, times, unix.AT_SYMLINK_NOFOLLOW); e != nil {
				t.Fatal(e)
			}
			receipt, e := c.Apply(context.Background(), r, nil)
			if e != nil || receipt.Object.Observation.MTime != *r.MTimeNS {
				t.Fatal("resume after timestamp", e)
			}
		})
	}
}

func TestMTimeResumeAfterPublicationBeforeReceipt(t *testing.T) {
	c, root, stage, _, file, r := mtimeFixture(t)
	w := journalMTime(t, c, r)
	if e := os.Rename(filepath.Join(root, "file"), filepath.Join(stage, w.OldName)); e != nil {
		t.Fatal(e)
	}
	times := []unix.Timespec{{Nsec: unix.UTIME_OMIT}, unix.NsecToTimespec(*r.MTimeNS)}
	if e := unix.UtimesNanoAt(int(c.stage.Fd()), w.OldName, times, unix.AT_SYMLINK_NOFOLLOW); e != nil {
		t.Fatal(e)
	}
	staged, e := observeEntry(context.Background(), c.stage, w.OldName, "file", c.max)
	if e != nil {
		t.Fatal(e)
	}
	w.Staged = &staged
	payload, _ := json.Marshal(w)
	if _, e = c.db.Exec("UPDATE mutations SET payload=? WHERE client=? AND operation=?", string(payload), r.Client, r.Operation); e != nil {
		t.Fatal(e)
	}
	if e = os.Rename(filepath.Join(stage, w.OldName), filepath.Join(root, "file")); e != nil {
		t.Fatal(e)
	}
	receipt, e := c.Apply(context.Background(), r, nil)
	if e != nil || receipt.Object.Observation.MTime != *r.MTimeNS || !sameMTimeBody(receipt.Object.Observation, file.Observation) {
		t.Fatal("publication replay", e)
	}
}
