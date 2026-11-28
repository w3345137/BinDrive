//go:build linux && bindrive_trash_experimental

package syncledger

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"testing"
)

func TestRestoreTrashedFileIsConditionalAndReplayable(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	if err := os.WriteFile(filepath.Join(root, "file"), []byte("my data"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "file", "file", parent.ID)
	trashed, err := c.Apply(ctx, mutation(file, "trash-file", "trash", "", "", ""), nil)
	if err != nil {
		t.Fatal(err)
	}
	snapshot, _, err := c.SnapshotTrashFile(ctx, "mac", file.ID, trashed.Object.Revision, file.ID)
	if err != nil {
		t.Fatal(err)
	}
	defer snapshot.Close()
	restore := mutation(trashed.Object, "restore-file", "restore-trash", parent.ID, "restored", "")
	if err = os.WriteFile(filepath.Join(root, "restored"), []byte("unrelated"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = c.Apply(ctx, restore, nil); !errors.Is(err, ErrOccupied) {
		t.Fatalf("occupied destination accepted: %v", err)
	}
	body, err := os.ReadFile(filepath.Join(root, "restored"))
	if err != nil || string(body) != "unrelated" {
		t.Fatalf("occupied destination changed: %q, %v", body, err)
	}
	if err = os.Remove(filepath.Join(root, "restored")); err != nil {
		t.Fatal(err)
	}
	stale := restore
	stale.ExpectedRevision = file.Revision
	if _, err = c.Apply(ctx, stale, nil); !errors.Is(err, ErrConflict) {
		t.Fatalf("stale version accepted: %v", err)
	}
	receipt, err := c.Apply(ctx, restore, nil)
	if err != nil || receipt.Object.Deleted || receipt.Object.ID != file.ID || receipt.Object.Observation.Path != "restored" {
		t.Fatalf("restore: %+v, %v", receipt, err)
	}
	body, err = os.ReadFile(filepath.Join(root, "restored"))
	if err != nil || string(body) != "my data" {
		t.Fatalf("restored content: %q, %v", body, err)
	}
	captured, err := io.ReadAll(snapshot)
	if err != nil || string(captured) != "my data" {
		t.Fatalf("snapshot changed after restore: %q, %v", captured, err)
	}
	replayed, err := c.Apply(ctx, restore, nil)
	if err != nil || replayed != receipt {
		t.Fatalf("restore replay: %+v, %v", replayed, err)
	}
	if _, err = c.TrashObject(ctx, "mac", file.ID, trashed.Object.Revision); !errors.Is(err, ErrConflict) {
		t.Fatalf("restored item still in trash: %v", err)
	}
}

func TestSHAReceiptDownloadTrashAndRestore(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	if err := os.WriteFile(filepath.Join(root, "sample"), []byte("verified"), 0600); err != nil {
		t.Fatal(err)
	}
	frozen, err := c.observePath(ctx, "sample", false)
	if err != nil {
		t.Fatal(err)
	}
	frozen.PhysicalID = ""
	n := RemoteNamespaceNativeID(c.scope, frozen)
	head, err := c.IssueAuditedNamespaceRevision(ctx, "mac", n, objectID(c.scope, "mac", n), parent.ID, hashBody("verified"), frozen, true)
	if err != nil || !head.Observation.shaOnly() {
		t.Fatal(head, err)
	}
	checkBody := func(f *os.File, got ObjectRecord, e error) {
		t.Helper()
		if e != nil {
			t.Fatal(e)
		}
		defer f.Close()
		data, e := io.ReadAll(f)
		if e != nil || string(data) != "verified" || got.ID != head.ID || !got.Observation.shaOnly() {
			t.Fatal(got, e)
		}
	}
	checkBody(c.SnapshotObject(ctx, "mac", head.ID, head.Revision))
	deleted, err := c.Apply(ctx, mutation(head, "new-trash", "trash", "", "", ""), nil)
	if err != nil || !deleted.Object.Deleted || !deleted.Object.Observation.shaOnly() {
		t.Fatal(deleted, err)
	}
	if _, err = os.Stat(filepath.Join(root, "sample")); !errors.Is(err, os.ErrNotExist) {
		t.Fatal(err)
	}
	checkBody(c.SnapshotTrashFile(ctx, "mac", head.ID, deleted.Object.Revision, head.ID))
	restored, err := c.Apply(ctx, mutation(deleted.Object, "new-restore", "restore-trash", parent.ID, "restored", ""), nil)
	if err != nil || restored.Object.Deleted || restored.Object.Revision == deleted.Object.Revision {
		t.Fatal(restored, err)
	}
	checkBody(c.SnapshotObject(ctx, "mac", head.ID, restored.Object.Revision))
	if os.Getenv("BINDRIVE_EXPORT_FIXTURE") == "1" {
		fixture, err := json.Marshal(map[string]interface{}{"initial": head, "trashRequest": mutation(head, "new-trash", "trash", "", "", ""), "trash": deleted, "restoreRequest": mutation(deleted.Object, "new-restore", "restore-trash", parent.ID, "restored", ""), "restore": restored})
		if err != nil {
			t.Fatal(err)
		}
		t.Logf("SHA_WIRE %s", fixture)
	}
	removed, err := c.Apply(ctx, mutation(restored.Object, "new-delete", "delete", "", "", ""), nil)
	if err != nil || !removed.Object.Deleted || !removed.Object.Observation.shaOnly() {
		t.Fatal(removed, err)
	}
}

func TestRestoreDirectoryRetainsChildrenAndChecksEntireTree(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	if err := os.Mkdir(filepath.Join(root, "folder"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "folder", "child"), []byte("nested"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	folder := importObject(t, c, "folder", "folder", parent.ID)
	child := importObject(t, c, "folder/child", "child", folder.ID)
	trash := mutation(folder, "trash-folder", "trash", "", "", "")
	tree, err := c.importedTree(ctx, folder)
	if err != nil {
		t.Fatal(err)
	}
	trash.ExpectedTreeDigest, err = objectTreeDigest(tree)
	if err != nil {
		t.Fatal(err)
	}
	trashed, err := c.Apply(ctx, trash, nil)
	if err != nil {
		t.Fatal(err)
	}
	restore := mutation(trashed.Object, "restore-folder", "restore-trash", parent.ID, "new-folder", "")
	receipt, err := c.Apply(ctx, restore, nil)
	if err != nil {
		t.Fatal(err)
	}
	current, err := c.record(ctx, child.ID)
	if err != nil || current.Deleted || current.Parent != folder.ID || current.Observation.Path != "new-folder/child" || current.Revision != receipt.Object.Revision {
		t.Fatalf("child not restored: %+v, %v", current, err)
	}
	body, err := os.ReadFile(filepath.Join(root, "new-folder", "child"))
	if err != nil || string(body) != "nested" {
		t.Fatalf("child body: %q, %v", body, err)
	}
}

func TestRestoreResumesAfterRenameBeforeReceipt(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	if err := os.WriteFile(filepath.Join(root, "source"), []byte("protected"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "source", "source", parent.ID)
	trashed, err := c.Apply(ctx, mutation(file, "trash-source", "trash", "", "", ""), nil)
	if err != nil {
		t.Fatal(err)
	}
	request := mutation(trashed.Object, "restore-crash", "restore-trash", parent.ID, "target", "")
	work, err := c.prepareWork(ctx, request, nil)
	if err != nil {
		t.Fatal(err)
	}
	digest, err := objectDigest(request)
	if err != nil {
		t.Fatal(err)
	}
	payload, err := json.Marshal(work)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = c.db.ExecContext(ctx, "INSERT INTO mutations VALUES(?,?,?,?,'prepared',?,NULL)", request.Client, request.Operation, request.ObjectID, digest, string(payload)); err != nil {
		t.Fatal(err)
	}
	if err = os.Rename(filepath.Join(stage, work.OldName), filepath.Join(root, "target")); err != nil {
		t.Fatal(err)
	}
	if err = c.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := OpenObjectCatalog(filepath.Join(filepath.Dir(root), "objects.sqlite"), "scope", c.root, c.stage, 1024, func() error { return nil }, false)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	receipt, err := reopened.Apply(ctx, request, nil)
	if err != nil || receipt.Object.ID != file.ID || receipt.Object.Deleted {
		t.Fatalf("recovery: %+v, %v", receipt, err)
	}
	body, err := os.ReadFile(filepath.Join(root, "target"))
	if err != nil || string(body) != "protected" {
		t.Fatalf("recovered body: %q, %v", body, err)
	}
}

func TestRestoreRecoveryRejectsReplacedDestination(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	if err := os.WriteFile(filepath.Join(root, "source"), []byte("protected"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "source", "source", parent.ID)
	trashRequest := mutation(file, "trash-replaced", "trash", "", "", "")
	trashed, err := c.Apply(ctx, trashRequest, nil)
	if err != nil {
		t.Fatal(err)
	}
	trashWork, _, err := c.loadWork(ctx, trashRequest)
	if err != nil {
		t.Fatal(err)
	}
	request := mutation(trashed.Object, "restore-replaced", "restore-trash", parent.ID, "target", "")
	work, err := c.prepareWork(ctx, request, nil)
	if err != nil {
		t.Fatal(err)
	}
	digest, err := objectDigest(request)
	if err != nil {
		t.Fatal(err)
	}
	payload, err := json.Marshal(work)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = c.db.ExecContext(ctx, "INSERT INTO mutations VALUES(?,?,?,?,'prepared',?,NULL)", request.Client, request.Operation, request.ObjectID, digest, string(payload)); err != nil {
		t.Fatal(err)
	}
	if err = os.Rename(filepath.Join(stage, work.OldName), filepath.Join(root, "target")); err != nil {
		t.Fatal(err)
	}
	if err = os.Remove(filepath.Join(root, "target")); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(root, "target"), []byte("other"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = c.Apply(ctx, request, nil); !errors.Is(err, ErrRecoveryNeedsReview) {
		t.Fatalf("replacement accepted: %v", err)
	}
	body, err := os.ReadFile(filepath.Join(root, "target"))
	if err != nil || string(body) != "other" {
		t.Fatalf("replacement changed: %q, %v", body, err)
	}
	protected, err := os.ReadFile(filepath.Join(stage, trashWork.Protected[0].Name))
	if err != nil || string(protected) != "protected" {
		t.Fatalf("protected body lost: %q, %v", protected, err)
	}
	current, err := c.record(ctx, file.ID)
	if err != nil || !current.Deleted {
		t.Fatalf("restore falsely committed: %+v, %v", current, err)
	}
}

func TestRestorePreparedCollisionIsHeldForReview(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	if err := os.WriteFile(filepath.Join(root, "source"), []byte("saved"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "source", "source", parent.ID)
	trashed, err := c.Apply(ctx, mutation(file, "trash-collision", "trash", "", "", ""), nil)
	if err != nil {
		t.Fatal(err)
	}
	request := mutation(trashed.Object, "restore-collision", "restore-trash", parent.ID, "target", "")
	work, err := c.prepareWork(ctx, request, nil)
	if err != nil {
		t.Fatal(err)
	}
	digest, err := objectDigest(request)
	if err != nil {
		t.Fatal(err)
	}
	payload, err := json.Marshal(work)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = c.db.ExecContext(ctx, "INSERT INTO mutations VALUES(?,?,?,?,'prepared',?,NULL)", request.Client, request.Operation, request.ObjectID, digest, string(payload)); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(root, "target"), []byte("new"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = c.Apply(ctx, request, nil); !errors.Is(err, ErrRecoveryNeedsReview) {
		t.Fatalf("collision was not held: %v", err)
	}
	_, status, err := c.loadWork(ctx, request)
	if err != nil || status.State != "review" {
		t.Fatalf("status: %+v, %v", status, err)
	}
	for path, want := range map[string]string{filepath.Join(root, "target"): "new", filepath.Join(stage, work.OldName): "saved"} {
		body, err := os.ReadFile(path)
		if err != nil || string(body) != want {
			t.Fatalf("content changed: %q, %v", body, err)
		}
	}
}
