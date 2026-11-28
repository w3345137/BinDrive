//go:build linux && bindrive_trash_experimental

package syncledger

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"testing"
)

func TestTrashIntentPreservesFileAndIsDistinctFromPermanentDelete(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	if err := os.WriteFile(filepath.Join(root, "document"), []byte("keep this body"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "document", "document", parent.ID)
	request := mutation(file, "trash-request", "trash", "", "", "")
	receipt, err := c.Apply(ctx, request, nil)
	if err != nil || !receipt.Object.Deleted || receipt.Object.ID != file.ID || receipt.Object.Parent != parent.ID {
		t.Fatalf("trash receipt: %+v, %v", receipt, err)
	}
	if _, err := os.Lstat(filepath.Join(root, "document")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("source remains: %v", err)
	}
	work, status, err := c.loadWork(ctx, request)
	if err != nil || status.State != "committed" || work.Request.Action != "trash" || len(work.Protected) != 1 {
		t.Fatalf("trash journal: %+v, %v", status, err)
	}
	for _, name := range []string{work.OldName, work.Protected[0].Name} {
		body, err := os.ReadFile(filepath.Join(stage, name))
		if err != nil || string(body) != "keep this body" {
			t.Fatalf("retained body: %q, %v", body, err)
		}
	}
	replay, err := c.Apply(ctx, request, nil)
	if err != nil || replay != receipt {
		t.Fatalf("replay: %+v, %v", replay, err)
	}
	wrong := request
	wrong.Action = "delete"
	if _, err := c.Apply(ctx, wrong, nil); !errors.Is(err, ErrConflict) {
		t.Fatalf("different intent reused receipt: %v", err)
	}
	trash, err := c.TrashObject(ctx, "mac", file.ID, receipt.Object.Revision)
	if err != nil || trash.Original != file || trash.Object != receipt.Object || len(trash.Descendants) != 0 {
		t.Fatalf("trash lookup: %+v, %v", trash, err)
	}
	if _, err := c.TrashObject(ctx, "other-client", file.ID, receipt.Object.Revision); !errors.Is(err, ErrConflict) {
		t.Fatalf("wrong owner: %v", err)
	}
	if _, err := c.TrashObject(ctx, "mac", file.ID, file.Revision); !errors.Is(err, ErrConflict) {
		t.Fatalf("stale revision: %v", err)
	}
	snapshot, original, err := c.SnapshotTrashFile(ctx, "mac", file.ID, receipt.Object.Revision, file.ID)
	if err != nil || original != file {
		t.Fatalf("trash snapshot: %+v, %v", original, err)
	}
	contents, err := io.ReadAll(snapshot)
	snapshot.Close()
	if err != nil || string(contents) != "keep this body" {
		t.Fatalf("trash snapshot body: %q, %v", contents, err)
	}
	if _, _, err = c.SnapshotTrashFile(ctx, "mac", file.ID, file.Revision, file.ID); !errors.Is(err, ErrConflict) {
		t.Fatalf("stale trash content accepted: %v", err)
	}
	if err := os.WriteFile(filepath.Join(stage, work.OldName), []byte("changed after trash"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := c.TrashObject(ctx, "mac", file.ID, receipt.Object.Revision); !errors.Is(err, ErrRecoveryNeedsReview) {
		t.Fatalf("changed retained body: %v", err)
	}
}

func TestTrashDirectoryRequiresCompleteTreeBaseline(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	if err := os.Mkdir(filepath.Join(root, "folder"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "folder", "child"), []byte("data"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	folder := importObject(t, c, "folder", "folder", parent.ID)
	child := importObject(t, c, "folder/child", "child", folder.ID)
	request := mutation(folder, "trash-folder", "trash", "", "", "")
	if _, err := c.Apply(ctx, request, nil); !errors.Is(err, ErrConflict) {
		t.Fatalf("missing tree proof: %v", err)
	}
	tree, err := c.importedTree(ctx, folder)
	if err != nil {
		t.Fatal(err)
	}
	request.ExpectedTreeDigest, err = objectTreeDigest(tree)
	if err != nil {
		t.Fatal(err)
	}
	receipt, err := c.Apply(ctx, request, nil)
	if err != nil {
		t.Fatal(err)
	}
	work, status, err := c.loadWork(ctx, request)
	if err != nil || status.State != "committed" || len(work.Tree) != 2 || len(work.Protected) != 1 {
		t.Fatalf("incomplete trash tree: %+v, %v", status, err)
	}
	trash, err := c.TrashObject(ctx, "mac", folder.ID, receipt.Object.Revision)
	if err != nil || len(trash.Descendants) != 1 || trash.Descendants[0].Observation.Path != "folder/child" {
		t.Fatalf("trash tree lookup: %+v, %v", trash, err)
	}
	snapshot, original, err := c.SnapshotTrashFile(ctx, "mac", folder.ID, receipt.Object.Revision, child.ID)
	if err != nil || original.ID != child.ID {
		t.Fatalf("child snapshot: %+v, %v", original, err)
	}
	body, err := io.ReadAll(snapshot)
	snapshot.Close()
	if err != nil || string(body) != "data" {
		t.Fatalf("child snapshot body: %q, %v", body, err)
	}
}

func TestPermanentDeleteNeverAppearsAsTrash(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	if err := os.WriteFile(filepath.Join(root, "file"), []byte("data"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "file", "file", parent.ID)
	receipt, err := c.Apply(ctx, mutation(file, "permanent", "delete", "", "", ""), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.TrashObject(ctx, "mac", file.ID, receipt.Object.Revision); !errors.Is(err, ErrConflict) {
		t.Fatalf("permanent deletion appeared in trash: %v", err)
	}
}

func TestEmptyTrashedDirectoryMustRemainEmpty(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	if err := os.Mkdir(filepath.Join(root, "empty"), 0700); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	folder := importObject(t, c, "empty", "empty", parent.ID)
	request := mutation(folder, "trash-empty", "trash", "", "", "")
	receipt, err := c.Apply(ctx, request, nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = c.TrashObject(ctx, "mac", folder.ID, receipt.Object.Revision); err != nil {
		t.Fatal(err)
	}
	work, _, err := c.loadWork(ctx, request)
	if err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(stage, work.OldName, "unexpected"), []byte("data"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = c.TrashObject(ctx, "mac", folder.ID, receipt.Object.Revision); !errors.Is(err, ErrRecoveryNeedsReview) {
		t.Fatalf("unexpected child accepted: %v", err)
	}
}
