//go:build linux

package syncledger

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestDirectoryWatchDiscoversExternalWriteWithoutFullCycle(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	d, e := OpenDirectoryDiscovery(filepath.Join(stage, "watch.sqlite"), c, true)
	if e != nil {
		t.Fatal(e)
	}
	defer d.Close()
	if e = d.Observe(ctx, ""); e != nil {
		t.Fatal(e)
	}
	w, e := d.OpenWatch(ctx)
	if e != nil {
		t.Fatal(e)
	}
	defer w.Close()
	if _, e = w.ObserveNext(ctx); e != nil {
		t.Fatal(e)
	}
	if e = os.WriteFile(filepath.Join(root, "new.txt"), []byte("external"), 0600); e != nil {
		t.Fatal(e)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if _, e = w.ObserveNext(ctx); e != nil {
			t.Fatal(e)
		}
		changes, e := d.Changes(ctx, 0, 10)
		if e != nil {
			t.Fatal(e)
		}
		for _, v := range changes {
			if v.Name == "new.txt" && v.Kind == "appeared" {
				return
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("external close-write not observed")
}

func TestDirectoryWatchPrioritizesLiveEventsAndRecoversNewTrees(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	d, e := OpenDirectoryDiscovery(filepath.Join(stage, "watch.sqlite"), c, true)
	if e != nil {
		t.Fatal(e)
	}
	defer d.Close()
	if e = d.Observe(ctx, ""); e != nil {
		t.Fatal(e)
	}
	w, e := d.OpenWatch(ctx)
	if e != nil {
		t.Fatal(e)
	}
	defer w.Close()
	if _, e = w.ObserveNext(ctx); e != nil {
		t.Fatal(e)
	}
	w.initial = append(w.initial, "unrelated-slow-tree")
	if e = os.Mkdir(filepath.Join(root, "new-dir"), 0700); e != nil {
		t.Fatal(e)
	}
	if e = os.WriteFile(filepath.Join(root, "new-dir", "child.txt"), []byte("one"), 0600); e != nil {
		t.Fatal(e)
	}
	if _, e = w.ObserveNext(ctx); e != nil {
		t.Fatal(e)
	}
	var count int
	if e = d.db.QueryRow("SELECT count(*) FROM entries WHERE directory='' AND name='new-dir'").Scan(&count); e != nil || count != 1 {
		t.Fatal("live event was not prioritized", count, e)
	}
	w.initial = []string{"new-dir"}
	if _, e = w.ObserveNext(ctx); e != nil {
		t.Fatal(e)
	}
	if e = d.db.QueryRow("SELECT count(*) FROM entries WHERE directory='new-dir' AND name='child.txt'").Scan(&count); e != nil || count != 1 {
		t.Fatal(count, e)
	}
	if e = os.Rename(filepath.Join(root, "new-dir"), filepath.Join(root, "moved-dir")); e != nil {
		t.Fatal(e)
	}
	for i := 0; i < 8; i++ {
		w.ObserveNext(ctx)
	}
	if e = d.db.QueryRow("SELECT count(*) FROM entries WHERE directory='' AND name='moved-dir'").Scan(&count); e != nil || count != 1 {
		t.Fatal(count, e)
	}
	if _, ok := w.watched["new-dir"]; ok {
		t.Fatal("stale inode/path watch retained")
	}
	if _, ok := w.watched["moved-dir"]; !ok {
		t.Fatal("destination not watched")
	}
	w.scheduleRecovery()
	if !w.Overflowed() || len(w.initial) == 0 {
		t.Fatal("overflow did not schedule recovery")
	}
	if got, e := os.ReadFile(filepath.Join(root, "moved-dir", "child.txt")); e != nil || string(got) != "one" {
		t.Fatal("observer modified content", e)
	}
}
