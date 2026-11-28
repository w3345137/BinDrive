//go:build linux

package syncledger

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func directoryPhaseFixture(t *testing.T) (*ObjectCatalog, string, ObjectRecord, ObjectMutation, objectWork) {
	c, root, _ := objectFixture(t)
	if err := os.Mkdir(filepath.Join(root, "tree"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "tree", "body"), []byte("retained original"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	dir := importObject(t, c, "tree", "tree", parent.ID)
	_ = importObject(t, c, "tree/body", "body", dir.ID)
	tree, err := c.importedTree(context.Background(), dir)
	if err != nil {
		t.Fatal(err)
	}
	digest, err := objectTreeDigest(tree)
	if err != nil {
		t.Fatal(err)
	}
	request := ObjectMutation{Scope: "scope", Client: "mac", Operation: "phased-delete", Action: "delete", NativeID: dir.NativeID, ObjectID: dir.ID, ExpectedRevision: dir.Revision, ExpectedTreeDigest: digest}
	intent, err := c.directoryScanIntent(context.Background(), request, dir)
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := json.Marshal(intent)
	rd, _ := objectDigest(request)
	if _, err = c.db.Exec("INSERT INTO mutations VALUES(?,?,?,?,'prepared',?,NULL)", request.Client, request.Operation, request.ObjectID, rd, string(raw)); err != nil {
		t.Fatal(err)
	}
	return c, root, parent, request, intent
}

func TestDirectoryScanFenceAllowsSiblingsButRejectsOverlapsWhileUnlocked(t *testing.T) {
	c, root, parent, request, intent := directoryPhaseFixture(t)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	lock, err := c.lockContext(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if lock != nil {
			lock.Close()
		}
	}()
	phases := 0
	yield := func(task func() error) error {
		lock.Close()
		lock = nil
		phases++
		id := fmt.Sprintf("independent-%d", phases)
		sibling := ObjectMutation{Scope: "scope", Client: "mac", Operation: id, Action: "create-directory", NativeID: id, ObjectID: objectID("scope", "mac", id), Parent: parent.ID, Name: id}
		if _, e := c.Apply(ctx, sibling, nil); e != nil {
			return fmt.Errorf("unrelated work blocked: %w", e)
		}
		if phases == 1 {
			overlap := ObjectMutation{Scope: "scope", Client: "mac", Operation: "overlap", Action: "create-directory", NativeID: "overlap", ObjectID: objectID("scope", "mac", "overlap"), Parent: intent.Before.ID, Name: "new"}
			if _, e := c.Apply(ctx, overlap, nil); !errors.Is(e, ErrInFlight) {
				return fmt.Errorf("overlap not fenced: %v", e)
			}
		}
		taskErr := task()
		lock, err = c.lockContext(ctx)
		if err != nil {
			return err
		}
		return taskErr
	}
	receipt, err := c.resumeDirectoryScan(ctx, intent, yield)
	if err != nil || !receipt.Object.Deleted {
		t.Fatalf("phase completion: %v", err)
	}
	if phases < 3 {
		t.Fatalf("expected scan, protection and retained-tree yielding: %d", phases)
	}
	if _, err = os.Stat(filepath.Join(root, "tree")); !os.IsNotExist(err) {
		t.Fatal("directory was not evacuated")
	}
	_, status, err := c.loadWork(ctx, request)
	if err != nil || status.State != "committed" {
		t.Fatal(status, err)
	}
}

func TestDirectoryScanIntentSurvivesRestartBeforeAnyEvacuation(t *testing.T) {
	c, root, _, request, intent := directoryPhaseFixture(t)
	if err := c.verifyProtection(context.Background(), intent); err == nil {
		t.Fatal("legacy executors must not treat unfinished scan as empty tree")
	}
	// A persisted intent is resumed by the public entrypoint; no volatile lock or
	// in-memory scan result is required to reconstruct the operation.
	receipt, err := c.Apply(context.Background(), request, nil)
	if err != nil || !receipt.Object.Deleted {
		t.Fatal(receipt, err)
	}
	if _, err = os.Stat(filepath.Join(root, "tree")); !os.IsNotExist(err) {
		t.Fatal("directory remained")
	}
	again, err := c.Apply(context.Background(), request, nil)
	if err != nil || again != receipt {
		t.Fatal("idempotent replay", err)
	}
}

func TestInventoryDoesNotWaitForUnrelatedCatalogWriter(t *testing.T) {
	c, root, _ := objectFixture(t)
	if err := os.Mkdir(filepath.Join(root, "list"), 0700); err != nil {
		t.Fatal(err)
	}
	lock, err := c.lockContext(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer lock.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	if _, err = c.Inventory(ctx, "list", "", 0, 10); err != nil {
		t.Fatalf("read-only double-checked listing blocked: %v", err)
	}
}
