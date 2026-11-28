//go:build linux

package syncledger

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestBaselineHashAdmissionDoesNotBlockUnrelatedMutation(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	parent := importObject(t, c, "", "root", "")
	path := filepath.Join(root, "baseline")
	if err := os.WriteFile(path, []byte("original"), 0600); err != nil {
		t.Fatal(err)
	}
	observation, err := c.Observe(ctx, "baseline")
	if err != nil {
		t.Fatal(err)
	}
	r := BaselineImport{Scope: "scope", Client: "mac", Decision: "paused", NativeID: RemoteNamespaceNativeID(c.scope, observation),
		Parent: parent.ID, LocalGeneration: "g1", LocalPresence: "placeholder",
		EvidenceDigest: hashBody("proof"), Expected: observation}

	// Hold the read budget as if another import were hashing a large file.
	c.importReads <- struct{}{}
	result := make(chan error, 1)
	go func() { _, err := c.Import(ctx, r); result <- err }()
	wait := time.NewTimer(50 * time.Millisecond)
	defer wait.Stop()
	select {
	case err := <-result:
		t.Fatalf("baseline did not wait for the read budget: %v", err)
	case <-wait.C:
	}
	request := ObjectMutation{Scope: "scope", Client: "mac", Operation: "unrelated",
		Action: "create-directory", NativeID: "sibling", ObjectID: objectID("scope", "mac", "sibling"), Parent: parent.ID, Name: "sibling"}
	finished := make(chan error, 1)
	go func() {
		_, err := c.Apply(ctx, request, nil)
		finished <- err
	}()
	select {
	case err := <-finished:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		t.Fatal("a blocked baseline reader prevented an unrelated directory mutation")
	}
	<-c.importReads
	if err := <-result; err != nil {
		t.Fatal(err)
	}
	// A retry must use the durable receipt even when the body is gone.
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	receipt, err := c.Import(ctx, r)
	if err != nil || receipt.Object.NativeID != r.NativeID {
		t.Fatalf("replay did not return the durable receipt: %v", err)
	}
}

func TestBaselineSealRejectsSameLengthRewriteWithPreservedMtime(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	path := filepath.Join(root, "file")
	if err := os.WriteFile(path, []byte("same1"), 0600); err != nil {
		t.Fatal(err)
	}
	proof, err := c.Observe(ctx, "file")
	if err != nil {
		t.Fatal(err)
	}
	if err := c.verifyImportSeal(ctx, proof); err != nil {
		t.Fatal(err)
	}
	// Cross the filesystem's ctime tick even on coarse tmpfs clocks.
	time.Sleep(20 * time.Millisecond)
	if err := os.WriteFile(path, []byte("same2"), 0600); err != nil {
		t.Fatal(err)
	}
	mtime := time.Unix(0, proof.MTime)
	if err := os.Chtimes(path, mtime, mtime); err != nil {
		t.Fatal(err)
	}
	if err := c.verifyImportSeal(ctx, proof); !errors.Is(err, ErrConflict) {
		t.Fatalf("changed body was not rejected: %v", err)
	}
}
