//go:build linux

package syncledger

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestPlaceholderFirstImportRequiresPreviouslyAcceptedRevision(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	if err := os.WriteFile(filepath.Join(root, "file"), []byte("same-size-unproven"), 0600); err != nil {
		t.Fatal(err)
	}
	obs, err := c.Observe(ctx, "file")
	if err != nil {
		t.Fatal(err)
	}
	r := BaselineImport{Scope: "scope", Client: "mac", Decision: "placeholder-first", NativeID: "file", Parent: parent.ID,
		LocalGeneration: "placeholder-generation", LocalPresence: "placeholder", EvidenceDigest: hashBody("path-is-not-content-proof"), Expected: obs}
	if _, err = c.Import(ctx, r); !errors.Is(err, ErrConflict) {
		t.Fatalf("placeholder without baseline accepted: %v", err)
	}
	var objects, imports int
	if err = c.db.QueryRow("SELECT count(*) FROM objects WHERE id=?", objectID("scope", "mac", "file")).Scan(&objects); err != nil {
		t.Fatal(err)
	}
	if err = c.db.QueryRow("SELECT count(*) FROM imports WHERE client=? AND decision=?", r.Client, r.Decision).Scan(&imports); err != nil {
		t.Fatal(err)
	}
	if objects != 0 || imports != 0 {
		t.Fatal("rejected import created catalog state")
	}
	if body, err := os.ReadFile(filepath.Join(root, "file")); err != nil || string(body) != "same-size-unproven" {
		t.Fatal("remote body changed", err)
	}

	// A separate verified resident baseline gives the existing NAS object a
	// real revision; placeholder rebind then uses that exact revision.
	verified := importObject(t, c, "file", "file", parent.ID)
	r.Decision, r.ExpectedRevision = "placeholder-rebind", verified.Revision
	receipt, err := c.Import(ctx, r)
	if err != nil || receipt.Object != verified {
		t.Fatal("verified rebind rejected", err)
	}
}

func TestPreviouslyCommittedPlaceholderReceiptStillReplays(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	if err := os.WriteFile(filepath.Join(root, "file"), []byte("existing"), 0600); err != nil {
		t.Fatal(err)
	}
	file := importObject(t, c, "file", "file", parent.ID)
	r := BaselineImport{Scope: "scope", Client: "mac", Decision: "prior-placeholder-decision", NativeID: "file", Parent: parent.ID,
		LocalGeneration: "old-generation", LocalPresence: "placeholder", EvidenceDigest: hashBody("old-evidence"), Expected: file.Observation}
	digest, err := objectDigest(r)
	if err != nil {
		t.Fatal(err)
	}
	want := BaselineReceipt{Decision: r.Decision, RequestDigest: digest, Object: file}
	raw, err := json.Marshal(want)
	if err != nil {
		t.Fatal(err)
	}
	// Simulate a durable receipt written by the previous service version.
	if _, err = c.db.Exec("INSERT INTO imports VALUES(?,?,?,?)", r.Client, r.Decision, digest, string(raw)); err != nil {
		t.Fatal(err)
	}
	got, err := c.Import(ctx, r)
	if err != nil || got != want {
		t.Fatal("prior committed receipt not replayed", err)
	}
	r.LocalGeneration = "different-generation"
	if _, err = c.Import(ctx, r); !errors.Is(err, ErrConflict) {
		t.Fatal("different request replayed", err)
	}
}
