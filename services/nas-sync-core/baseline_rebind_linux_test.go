//go:build linux

package syncledger

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestBaselineRebindRetainsObjectVersionAndRejectsStaleOrUncertainState(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	os.WriteFile(filepath.Join(root, "file"), []byte("body"), 0600)
	file := importObject(t, c, "file", "file", parent.ID)
	var before string
	c.db.QueryRow("SELECT payload FROM objects WHERE id=?", file.ID).Scan(&before)
	r := BaselineImport{Scope: "scope", Client: "mac", Decision: "new-mac-ledger", NativeID: "file", Parent: parent.ID, LocalGeneration: "new-mac-root-generation", LocalPresence: "placeholder", EvidenceDigest: hashBody("new root evidence"), Expected: file.Observation, ExpectedRevision: file.Revision}
	receipt, e := c.Import(ctx, r)
	if e != nil || receipt.Object != file {
		t.Fatal(receipt, e)
	}
	digest, _ := objectDigest(r)
	if receipt.RequestDigest != digest || receipt.Object.Revision == digest {
		t.Fatal("rebind changed NAS version")
	}
	replay, e := c.Import(ctx, r)
	if e != nil || replay != receipt {
		t.Fatal("rebind replay", e)
	}
	var after string
	c.db.QueryRow("SELECT payload FROM objects WHERE id=?", file.ID).Scan(&after)
	if before != after {
		t.Fatal("object record changed")
	}
	stale := r
	stale.Decision = "stale"
	stale.ExpectedRevision = hashBody("stale")
	if _, e = c.Import(ctx, stale); !errors.Is(e, ErrConflict) {
		t.Fatal("stale revision accepted", e)
	}
	changed := r
	changed.Decision = "changed"
	changed.Expected.Size++
	if _, e = c.Import(ctx, changed); e == nil {
		t.Fatal("changed observation accepted")
	}
	if _, e = c.db.Exec("INSERT INTO mutations VALUES(?,?,?,?,?,?,NULL)", "mac", "pending", file.ID, hashBody("pending"), "prepared", "{}"); e != nil {
		t.Fatal(e)
	}
	pending := r
	pending.Decision = "pending-rebind"
	if _, e = c.Import(ctx, pending); !errors.Is(e, ErrInFlight) {
		t.Fatal("uncertain operation ignored", e)
	}
	var state string
	c.db.QueryRow("SELECT state FROM mutations WHERE operation='pending'").Scan(&state)
	if state != "prepared" {
		t.Fatal("operation acknowledged")
	}
	b, e := os.ReadFile(filepath.Join(root, "file"))
	if e != nil || string(b) != "body" {
		t.Fatal("NAS body changed", e)
	}
}

func TestBaselineRebindWireMatchesMac(t *testing.T) {
	r := BaselineImport{Scope: "scope", Client: "mac", Decision: "rebind", NativeID: "root", LocalGeneration: "new-root", LocalPresence: "materialized", EvidenceDigest: strings.Repeat("a", 64), Expected: ObjectObservation{Kind: "directory", Device: 1, Inode: 2, MTime: 3, CTime: 4}, ExpectedRevision: strings.Repeat("b", 64)}
	d, e := objectDigest(r)
	if e != nil || d != "416efa757037a7f04cb44c5f1c95ff3a34ee7745a45102d43bb4fbc46799ad1a" {
		t.Fatal("Mac/NAS digest mismatch", d, e)
	}
}

func TestNamespaceRootCanEnrichPinnedScopeIdentityAfterChildChanges(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	obs, e := c.Observe(ctx, "")
	if e != nil {
		t.Fatal(e)
	}
	obs.PhysicalID = ""
	imported, e := c.Import(ctx, BaselineImport{Scope: "scope", Client: "mac", Decision: "old-root", NativeID: "root", LocalGeneration: "g1", LocalPresence: "materialized", EvidenceDigest: hashBody("root"), Expected: obs})
	if e != nil {
		t.Fatal(e)
	}
	os.Mkdir(filepath.Join(root, "new-child"), 0700)
	fresh, e := c.Observe(ctx, "")
	if e != nil {
		t.Fatal(e)
	}
	if fresh.PhysicalID == "" {
		t.Skip("filesystem has no stable physical identity")
	}
	r := ObjectRefresh{Scope: "scope", Client: "mac", Operation: "root-enrichment", ObjectID: imported.Object.ID, ExpectedRevision: imported.Object.Revision, Expected: fresh}
	receipt, e := c.Refresh(ctx, r)
	if e != nil || len(receipt.After) != 1 || receipt.After[0].ID != imported.Object.ID || receipt.After[0].Observation.PhysicalID != fresh.PhysicalID {
		t.Fatal(receipt, e)
	}
	if _, e = os.Stat(filepath.Join(root, "new-child")); e != nil {
		t.Fatal("child changed", e)
	}
	var mutations int
	c.db.QueryRow("SELECT count(*) FROM mutations").Scan(&mutations)
	if mutations != 0 {
		t.Fatal("enrichment created business operation")
	}
}
