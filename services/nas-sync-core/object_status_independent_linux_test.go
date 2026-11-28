//go:build linux

package syncledger

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestMutationStatusRemainsReadableWhileMutationFencesHeld(t *testing.T) {
	c, root, _ := objectFixture(t)
	os.WriteFile(filepath.Join(root, "f"), []byte("body"), 0600)
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "f", "file", parent.ID)
	request := mutation(file, "status-lock-test", "delete", "", "", "")
	receipt, err := c.Apply(context.Background(), request, nil)
	if err != nil {
		t.Fatal(err)
	}
	stream, err := c.mutationStreamLock(request)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	lock, err := c.lockContext(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer lock.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	status, err := c.MutationStatus(ctx, request)
	if err != nil || status.Receipt == nil || status.Receipt.RequestDigest != receipt.RequestDigest {
		t.Fatal("status blocked or lost receipt", err)
	}
}

func TestObjectMetadataAndObservationDoNotWaitForUnrelatedCatalogWork(t *testing.T) {
	c, root, _ := objectFixture(t)
	if err := os.WriteFile(filepath.Join(root, "f"), []byte("body"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "f", "file", parent.ID)
	lock, err := c.lockContext(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer lock.Close()
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	current, err := c.Object(ctx, "mac", file.ID)
	if err != nil || current != file {
		t.Fatal("metadata blocked or changed", err)
	}
	observation, err := c.Observe(ctx, "f")
	if err != nil || observation != file.Observation {
		t.Fatal("independent evidence read blocked", err)
	}
	snapshot, snapRecord, err := c.SnapshotObject(ctx, "mac", file.ID, file.Revision)
	if err != nil {
		t.Fatal("download snapshot waited for unrelated writer", err)
	}
	data := make([]byte, 4)
	n, readErr := snapshot.Read(data)
	snapshot.Close()
	if snapRecord != file || n != 4 || readErr != nil || string(data) != "body" {
		t.Fatal("independent snapshot lost verified body", n, readErr)
	}
	// It remains evidence only: an external edit must be observable, rather
	// than returning cached baseline bytes just to avoid contention.
	if err = os.WriteFile(filepath.Join(root, "f"), []byte("edit"), 0600); err != nil {
		t.Fatal(err)
	}
	changed, err := c.Observe(ctx, "f")
	if err != nil || changed.SHA256 == file.Observation.SHA256 {
		t.Fatal("changed bytes hidden", err)
	}
}
