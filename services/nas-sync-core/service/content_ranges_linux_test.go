//go:build linux

package service

import (
	ledger "bindrive-nas-sync-core"
	"context"
	"os"
	"testing"
)

func TestSnapshotCapacityEvictsIdleButNeverPinned(t *testing.T) {
	var cache contentSnapshots
	makeSnapshot := func() (*os.File, ledger.ObjectRecord, error) {
		f, err := os.CreateTemp(t.TempDir(), "snapshot")
		return f, ledger.ObjectRecord{}, err
	}
	var releases []func()
	for _, key := range []string{"a", "b", "c", "d", "e", "f", "g"} {
		_, release, err := cache.acquire(context.Background(), key, 1, false, makeSnapshot)
		if err != nil {
			t.Fatal(err)
		}
		releases = append(releases, release)
	}
	if _, _, err := cache.acquire(context.Background(), "blocked", 1, false, makeSnapshot); err != errContentBusy {
		t.Fatalf("background reserve: %v", err)
	}
	entry, release, err := cache.acquire(context.Background(), "foreground", 1, true, makeSnapshot)
	if err != nil {
		t.Fatal(err)
	}
	release()
	// A completed idle foreground snapshot is reclaimable immediately, while
	// every pinned background entry remains open and addressable.
	next, done, err := cache.acquire(context.Background(), "next", 1, true, makeSnapshot)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = entry.file.Stat(); err == nil {
		t.Fatal("idle entry was not evicted")
	}
	for _, key := range []string{"a", "b", "c", "d", "e", "f", "g"} {
		if _, err = cache.entries[key].file.Stat(); err != nil {
			t.Fatal("pinned entry closed", err)
		}
	}
	done()
	for _, r := range releases {
		r()
	}
	next.file.Close()
	for _, e := range cache.entries {
		e.file.Close()
	}
}
