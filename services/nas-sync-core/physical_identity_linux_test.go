//go:build linux

package syncledger

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

func TestPhysicalIdentitySurvivesMoveAndDistinguishesReplacement(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	if e := os.WriteFile(filepath.Join(root, "a"), []byte("first"), 0600); e != nil {
		t.Fatal(e)
	}
	before, e := c.Observe(ctx, "a")
	if e != nil {
		t.Fatal(e)
	}
	if before.PhysicalID == "" {
		t.Skip("filesystem provides no stable identity")
	}
	if e = os.Mkdir(filepath.Join(root, "dir"), 0700); e != nil {
		t.Fatal(e)
	}
	if e = os.Rename(filepath.Join(root, "a"), filepath.Join(root, "dir", "b")); e != nil {
		t.Fatal(e)
	}
	moved, e := c.Observe(ctx, "dir/b")
	if e != nil || moved.PhysicalID != before.PhysicalID {
		t.Fatal("move identity", e)
	}
	if e = os.WriteFile(filepath.Join(root, "dir", "b"), []byte("edited"), 0600); e != nil {
		t.Fatal(e)
	}
	edited, e := c.Observe(ctx, "dir/b")
	if e != nil || edited.PhysicalID != before.PhysicalID || edited.SHA256 == before.SHA256 {
		t.Fatal("in-place edit", e)
	}
	if e = os.WriteFile(filepath.Join(root, "a"), []byte("edited"), 0600); e != nil {
		t.Fatal(e)
	}
	if e = os.Rename(filepath.Join(root, "a"), filepath.Join(root, "dir", "b")); e != nil {
		t.Fatal(e)
	}
	replaced, e := c.Observe(ctx, "dir/b")
	if e != nil || replaced.PhysicalID == edited.PhysicalID || replaced.SHA256 != edited.SHA256 {
		t.Fatal("atomic replacement identity", e)
	}
	if sameObjectBytes(replaced, edited) {
		t.Fatal("replacement accepted as same physical object")
	}
}

func TestLegacyObservationRemainsExactAndReplayable(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	if e := os.WriteFile(filepath.Join(root, "file"), []byte("old"), 0600); e != nil {
		t.Fatal(e)
	}
	obs, e := c.Observe(ctx, "file")
	if e != nil {
		t.Fatal(e)
	}
	obs.PhysicalID = ""
	r := BaselineImport{Scope: "scope", Client: "mac", Decision: "legacy", NativeID: "legacy", Parent: parent.ID, LocalGeneration: "g1", LocalPresence: "materialized", LocalSHA256: obs.SHA256, EvidenceDigest: hashBody("proof"), Expected: obs}
	receipt, e := c.Import(ctx, r)
	if e != nil || receipt.Object.Observation != obs {
		t.Fatal("legacy receipt changed", e)
	}
	again, e := c.Import(ctx, r)
	if e != nil || again != receipt {
		t.Fatal("legacy replay", e)
	}
	if _, e = c.check(ctx, receipt.Object); e != nil {
		t.Fatal("legacy check", e)
	}
	wrong := receipt.Object
	wrong.Observation.PhysicalID = hashBody("wrong")
	if _, e = c.check(ctx, wrong); e == nil {
		t.Fatal("mismatched identity accepted")
	}
}
