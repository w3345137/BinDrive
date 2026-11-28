//go:build linux

package syncledger

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func refreshRequest(t *testing.T, c *ObjectCatalog, old ObjectRecord, op, path, parent string) ObjectRefresh {
	t.Helper()
	obs, e := c.Observe(context.Background(), path)
	if e != nil {
		t.Fatal(e)
	}
	if obs.PhysicalID == "" {
		t.Skip("filesystem lacks persistent identity")
	}
	return ObjectRefresh{"scope", "mac", op, old.ID, old.Revision, parent, obs}
}
func TestNASExternalEditRefreshReplaysAndSurvivesRestart(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	os.WriteFile(filepath.Join(root, "a"), []byte("old"), 0600)
	old := importObject(t, c, "a", "a", parent.ID)
	os.WriteFile(filepath.Join(root, "a"), []byte("new"), 0600)
	request := refreshRequest(t, c, old, "refresh", "a", parent.ID)
	receipt, e := c.Refresh(ctx, request)
	if e != nil || len(receipt.After) != 1 || receipt.Sequence != 1 || receipt.Before[0] != old || receipt.After[0].Observation.SHA256 != hashBody("new") {
		t.Fatal("refresh", e)
	}
	os.WriteFile(filepath.Join(root, "a"), []byte("newer"), 0600)
	again, e := c.Refresh(ctx, request)
	a, _ := json.Marshal(again)
	b, _ := json.Marshal(receipt)
	if e != nil || !bytes.Equal(a, b) {
		t.Fatal("lost reply replay changed", e)
	}
	changed := request
	changed.Parent = "another"
	if _, e = c.Refresh(ctx, changed); !errors.Is(e, ErrConflict) {
		t.Fatal("reused operation", e)
	}
	if _, e = c.Apply(ctx, mutation(old, "stale", "replace", parent.ID, "a", "overwrite"), bytes.NewBufferString("overwrite")); !errors.Is(e, ErrConflict) {
		t.Fatal("stale CAS", e)
	}
	reopened, e := OpenObjectCatalog(filepath.Join(filepath.Dir(root), "objects.sqlite"), "scope", c.root, c.stage, 1024, c.validateRoot, false)
	if e != nil {
		t.Fatal(e)
	}
	defer reopened.Close()
	page, e := reopened.Changes(ctx, "mac", 0, 1)
	if e != nil || page.Next != 1 || len(page.Events) != 1 {
		t.Fatal("restart cursor", e)
	}
	page, e = reopened.Changes(ctx, "mac", 1, 1)
	if e != nil || page.Next != 1 || len(page.Events) != 0 {
		t.Fatal("cursor duplicated", e)
	}
	if _, e = reopened.Changes(ctx, "mac", receipt.Sequence+1, 1); !errors.Is(e, ErrConflict) {
		t.Fatal("future/restored cursor silently accepted", e)
	}
	page, e = reopened.Changes(ctx, "other", 0, 128)
	if e != nil || page.Next != 0 || len(page.Events) != 0 {
		t.Fatal("cross-client feed", e)
	}
}
func TestNASExternalDirectoryMovePreservesAllKnownIdentities(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	os.Mkdir(filepath.Join(root, "dir"), 0700)
	os.WriteFile(filepath.Join(root, "dir", "file"), []byte("body"), 0600)
	dir := importObject(t, c, "dir", "dir", parent.ID)
	child := importObject(t, c, "dir/file", "file", dir.ID)
	os.Rename(filepath.Join(root, "dir"), filepath.Join(root, "moved"))
	r := refreshRequest(t, c, dir, "move", "moved", parent.ID)
	receipt, e := c.Refresh(ctx, r)
	if e != nil || len(receipt.After) != 2 {
		t.Fatal("directory refresh", e)
	}
	got, e := c.Object(ctx, "mac", child.ID)
	if e != nil || got.NativeID != child.NativeID || got.Observation.Path != "moved/file" || got.Observation.PhysicalID != child.Observation.PhysicalID || got.Observation.SHA256 != child.Observation.SHA256 || got.Revision == child.Revision {
		t.Fatal("child identity/version", e)
	}
	if path := os.Getenv("BINDRIVE_REFRESH_VECTOR"); path != "" {
		data, _ := json.Marshal(receipt)
		if e := os.WriteFile(path, data, 0600); e != nil {
			t.Fatal(e)
		}
	}
	stream, record, e := c.SnapshotObject(ctx, "mac", got.ID, got.Revision)
	if e != nil || record != got {
		t.Fatal("refreshed download", e)
	}
	stream.Close()
}
func TestNASRefreshRejectsReplacementAndPendingLocalWork(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	os.WriteFile(filepath.Join(root, "a"), []byte("body"), 0600)
	old := importObject(t, c, "a", "a", parent.ID)
	os.WriteFile(filepath.Join(root, "new"), []byte("body"), 0600)
	os.Rename(filepath.Join(root, "new"), filepath.Join(root, "a"))
	if _, e := c.Refresh(ctx, refreshRequest(t, c, old, "replaced", "a", parent.ID)); !errors.Is(e, ErrConflict) {
		t.Fatal("replacement adopted", e)
	}
	got, e := c.Object(ctx, "mac", old.ID)
	if e != nil || got != old {
		t.Fatal("failed refresh modified catalog", e)
	}
	os.WriteFile(filepath.Join(root, "b"), []byte("body"), 0600)
	file := importObject(t, c, "b", "b", parent.ID)
	work := objectWork{Before: &file, Destination: "b", Request: mutation(file, "pending", "replace", parent.ID, "b", "edit")}
	raw, _ := json.Marshal(work)
	_, e = c.db.Exec("INSERT INTO mutations VALUES(?,?,?,?,'review',?,NULL)", "mac", "pending", file.ID, hashBody("pending"), string(raw))
	if e != nil {
		t.Fatal(e)
	}
	os.WriteFile(filepath.Join(root, "b"), []byte("external"), 0600)
	if _, e = c.Refresh(ctx, refreshRequest(t, c, file, "pending-refresh", "b", parent.ID)); !errors.Is(e, ErrInFlight) {
		t.Fatal("pending work bypassed", e)
	}
	page, e := c.Changes(ctx, "mac", 0, 128)
	if e != nil || len(page.Events) != 0 {
		t.Fatal("failed refresh published", e)
	}
}
func TestPruneChangesRequiresExplicitResync(t *testing.T) {
	c, _, _ := objectFixture(t)
	ctx := context.Background()
	for i := 1; i <= 5; i++ {
		raw, e := json.Marshal(ObjectRefreshReceipt{Sequence: int64(i), Request: ObjectRefresh{Scope: "scope", Client: "mac"}})
		if e != nil {
			t.Fatal(e)
		}
		if _, e = c.db.Exec("INSERT INTO refreshes(client,operation,digest,receipt) VALUES(?,?,?,?)", "mac", fmt.Sprintf("op-%d", i), "digest", string(raw)); e != nil {
			t.Fatal(e)
		}
	}
	page, e := c.Changes(ctx, "mac", 0, 128)
	if e != nil || len(page.Events) != 5 {
		t.Fatal("initial feed", len(page.Events), e)
	}
	floor, e := c.PruneChanges(ctx, "mac", 4)
	if e != nil || floor != 4 {
		t.Fatal("prune", floor, e)
	}
	if _, e = c.Changes(ctx, "mac", 2, 128); !errors.Is(e, ErrResyncRequired) {
		t.Fatal("stale cursor must resync", e)
	}
	page, e = c.Changes(ctx, "mac", 3, 128)
	if e != nil || len(page.Events) != 2 || page.Events[0].Sequence != 4 {
		t.Fatal("retained feed", len(page.Events), e)
	}
	if floor, e = c.PruneChanges(ctx, "mac", 2); e != nil || floor != 4 {
		t.Fatal("floor moved backwards", floor, e)
	}
	if _, e = c.PruneChanges(ctx, "mac", 7); !errors.Is(e, ErrConflict) {
		t.Fatal("prune beyond high water", e)
	}
}

func TestChangeFeedRemainsReadableWhileFilesystemFenceHeld(t *testing.T) {
	c, _, _ := objectFixture(t)
	receipt := ObjectRefreshReceipt{Sequence: 1, Request: ObjectRefresh{Scope: "scope", Client: "mac"}}
	raw, err := json.Marshal(receipt)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.db.Exec("INSERT INTO refreshes(client,operation,digest,receipt) VALUES(?,?,?,?)",
		"mac", "refresh", "digest", string(raw)); err != nil {
		t.Fatal(err)
	}
	lock, err := c.lockContext(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer lock.Close()
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	page, err := c.Changes(ctx, "mac", 0, 16)
	if err != nil || page.Next != 1 || len(page.Events) != 1 || page.Events[0].Sequence != 1 {
		t.Fatalf("feed unavailable while unrelated filesystem work holds the fence: %+v, %v", page, err)
	}
}

func TestObjectRefreshSchemaRequiresExplicitUpgrade(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	original := importObject(t, c, "", "root", "")
	if _, e := c.db.Exec("DROP TABLE refreshes;DROP TABLE refresh_retention;PRAGMA user_version=1;"); e != nil {
		t.Fatal(e)
	}
	reopened, e := OpenObjectCatalog(filepath.Join(filepath.Dir(root), "objects.sqlite"), "scope", c.root, c.stage, 1024, c.validateRoot, false)
	if e != nil {
		t.Fatal(e)
	}
	defer reopened.Close()
	if _, e = reopened.Changes(ctx, "mac", 0, 128); !errors.Is(e, ErrSchema) {
		t.Fatal("implicit migration", e)
	}
	if e = reopened.UpgradeV1(ctx); e != nil {
		t.Fatal(e)
	}
	if e = reopened.UpgradeV1(ctx); e != nil {
		t.Fatal("repeat upgrade", e)
	}
	var version int
	if e = reopened.db.QueryRow("PRAGMA user_version").Scan(&version); e != nil || version != 3 {
		t.Fatalf("upgrade version %d %v", version, e)
	}
	saved, e := reopened.Object(ctx, "mac", original.ID)
	if e != nil || saved != original {
		t.Fatal("upgrade changed baseline", e)
	}
	if _, e = reopened.Changes(ctx, "mac", 0, 128); e != nil {
		t.Fatal("upgraded feed", e)
	}
}
func TestInventoryReadersShareButStillFenceWriters(t *testing.T) {
	c, _, _ := objectFixture(t)
	first, e := c.inventoryLock()
	if e != nil {
		t.Fatal(e)
	}
	second, e := c.inventoryLock()
	if e != nil {
		first.Close()
		t.Fatal("second reader", e)
	}
	if writer, e := c.lock(); e == nil {
		writer.Close()
		t.Fatal("writer bypassed readers")
	} else if !errors.Is(e, ErrInFlight) {
		t.Fatal(e)
	}
	first.Close()
	second.Close()
	writer, e := c.lock()
	if e != nil {
		t.Fatal(e)
	}
	defer writer.Close()
	if reader, e := c.inventoryLock(); e == nil {
		reader.Close()
		t.Fatal("reader bypassed writer")
	} else if !errors.Is(e, ErrInFlight) {
		t.Fatal(e)
	}
}
