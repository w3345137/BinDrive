//go:build linux

package syncledger

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

func TestDiscoveryPersistsCompleteNewChangedMissingObservations(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	path := filepath.Join(stage, "discovery.sqlite")
	d, e := OpenDirectoryDiscovery(path, c, true)
	if e != nil {
		t.Fatal(e)
	}
	f := filepath.Join(root, "file")
	if e = os.WriteFile(f, []byte("one"), 0600); e != nil {
		t.Fatal(e)
	}
	if e = d.Observe(ctx, ""); e != nil {
		t.Fatal(e)
	}
	first, e := d.Changes(ctx, 0, 512)
	if e != nil || len(first) != 1 || first[0].Kind != "appeared" {
		t.Fatal(first, e)
	}
	if e = d.Observe(ctx, ""); e != nil {
		t.Fatal(e)
	}
	if again, e := d.Changes(ctx, first[0].Sequence, 512); e != nil || len(again) != 0 {
		t.Fatal(again, e)
	}
	if e = os.WriteFile(f, []byte("updated bytes"), 0600); e != nil {
		t.Fatal(e)
	}
	if e = d.Observe(ctx, ""); e != nil {
		t.Fatal(e)
	}
	changed, e := d.Changes(ctx, first[0].Sequence, 512)
	if e != nil || len(changed) != 1 || changed[0].Kind != "changed" || changed[0].After.Size != 13 {
		t.Fatal(changed, e)
	}
	d.Close()
	d, e = OpenDirectoryDiscovery(path, c, false)
	if e != nil {
		t.Fatal(e)
	}
	defer d.Close()
	if e = os.Remove(f); e != nil {
		t.Fatal(e)
	}
	if e = d.Observe(ctx, ""); e != nil {
		t.Fatal(e)
	}
	missing, e := d.Changes(ctx, changed[0].Sequence, 512)
	if e != nil || len(missing) != 1 || missing[0].Kind != "missing" || missing[0].Before == nil || missing[0].After != nil {
		t.Fatal(missing, e)
	}
	var count int
	if e = c.db.QueryRow("SELECT count(*) FROM objects").Scan(&count); e != nil || count != 0 {
		t.Fatal("discovery must not invent mutation baselines", count, e)
	}
}

func TestDiscoveryUnknownOrUnscannedDirectoryNeverEmitsAbsence(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	d, e := OpenDirectoryDiscovery(filepath.Join(stage, "discovery.sqlite"), c, true)
	if e != nil {
		t.Fatal(e)
	}
	defer d.Close()
	os.Mkdir(filepath.Join(root, "folder"), 0700)
	os.WriteFile(filepath.Join(root, "folder", "body"), []byte("preserved"), 0600)
	if e = d.Observe(ctx, "folder"); e != nil {
		t.Fatal(e)
	}
	os.Rename(filepath.Join(root, "folder"), filepath.Join(root, "moved"))
	if e = d.Observe(ctx, "folder"); e == nil {
		t.Fatal("unknown directory accepted as empty")
	}
	events, e := d.Changes(ctx, 0, 512)
	if e != nil || len(events) != 1 {
		t.Fatal(events, e)
	}
	if b, e := os.ReadFile(filepath.Join(root, "moved", "body")); e != nil || string(b) != "preserved" {
		t.Fatal("business body changed", e)
	}
}

func TestDiscoveryWalkResumesAndRescansAllDirectories(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	path := filepath.Join(stage, "discovery.sqlite")
	os.MkdirAll(filepath.Join(root, "nested", "child"), 0700)
	os.Mkdir(filepath.Join(root, "#recycle"), 0700)
	os.WriteFile(filepath.Join(root, "nested", "child", "file"), []byte("body"), 0600)
	d, e := OpenDirectoryDiscovery(path, c, true)
	if e != nil {
		t.Fatal(e)
	}
	if work, e := d.Step(ctx); e != nil || !work {
		t.Fatal(work, e)
	}
	d.Close()
	d, e = OpenDirectoryDiscovery(path, c, false)
	if e != nil {
		t.Fatal(e)
	}
	defer d.Close()
	for i := 0; i < 10; i++ {
		work, e := d.Step(ctx)
		if e != nil {
			t.Fatal(e)
		}
		if !work {
			break
		}
	}
	s, e := d.Status(ctx)
	if e != nil || s.States["observed"] != 3 || s.States["pending"] != 0 {
		t.Fatal(s, e)
	}
	if e = d.BeginCycle(ctx); e != nil {
		t.Fatal(e)
	}
	s, e = d.Status(ctx)
	if e != nil || s.States["pending"] != 3 {
		t.Fatal("cycle skipped directories", s, e)
	}
	os.RemoveAll(filepath.Join(root, "nested"))
	if _, e = d.Step(ctx); e != nil {
		t.Fatal(e)
	}
	s, e = d.Status(ctx)
	if e != nil || s.States["retired"] != 2 || s.States["pending"] != 0 {
		t.Fatal("missing subtree still blocks walk", s, e)
	}
	os.MkdirAll(filepath.Join(root, "nested", "child"), 0700)
	for _, path := range []string{"", "nested", "nested/child"} {
		if e = d.Observe(ctx, path); e != nil {
			t.Fatal(e)
		}
	}
	os.RemoveAll(filepath.Join(root, "nested"))
	os.WriteFile(filepath.Join(root, "nested"), []byte("replacement"), 0600)
	if e = d.Observe(ctx, ""); e != nil {
		t.Fatal(e)
	}
	s, e = d.Status(ctx)
	if e != nil || s.States["retired"] != 2 {
		t.Fatal("directory replaced by file still blocks walk", s, e)
	}
}
