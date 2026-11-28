//go:build linux

package syncledger

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"testing"
)

func digestOf(b []byte) string { v := sha256.Sum256(b); return hex.EncodeToString(v[:]) }
func dirs(t *testing.T) (string, string, *os.File, *os.File) {
	t.Helper()
	root := t.TempDir()
	s, d := filepath.Join(root, "stage"), filepath.Join(root, "dest")
	if err := os.Mkdir(s, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(d, 0700); err != nil {
		t.Fatal(err)
	}
	sf, err := os.Open(s)
	if err != nil {
		t.Fatal(err)
	}
	df, err := os.Open(d)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { sf.Close(); df.Close() })
	return s, d, sf, df
}
func TestPublishNewAndCollisionPreserveOriginal(t *testing.T) {
	s, d, sf, df := dirs(t)
	b := []byte("content")
	if err := os.WriteFile(filepath.Join(s, "one"), b, 0600); err != nil {
		t.Fatal(err)
	}
	ev, err := PublishNew(sf, df, "one", "target", digestOf(b))
	if err != nil || ev.Size != int64(len(b)) {
		t.Fatalf("publish: %v", err)
	}
	if err = os.WriteFile(filepath.Join(s, "two"), []byte("different"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = PublishNew(sf, df, "two", "target", digestOf([]byte("different"))); !errors.Is(err, ErrOccupied) {
		t.Fatalf("collision: %v", err)
	}
	got, err := os.ReadFile(filepath.Join(d, "target"))
	if err != nil || string(got) != "content" {
		t.Fatalf("target changed %q %v", got, err)
	}
	if got, err = os.ReadFile(filepath.Join(s, "two")); err != nil || string(got) != "different" {
		t.Fatal("staged source lost")
	}
}
func TestPublishRejectsHardLinkSymlinkAndChangedContent(t *testing.T) {
	s, d, sf, df := dirs(t)
	if err := os.WriteFile(filepath.Join(s, "a"), []byte("one"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(filepath.Join(s, "a"), filepath.Join(s, "hard")); err != nil {
		t.Fatal(err)
	}
	if _, err := PublishNew(sf, df, "a", "target", digestOf([]byte("one"))); err == nil {
		t.Fatal("hardlink accepted")
	}
	if err := os.Symlink("a", filepath.Join(s, "sym")); err != nil {
		t.Fatal(err)
	}
	if _, err := PublishNew(sf, df, "sym", "target", digestOf([]byte("one"))); err == nil {
		t.Fatal("symlink accepted")
	}
	if err := os.WriteFile(filepath.Join(s, "other"), []byte("modified"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := PublishNew(sf, df, "other", "target", digestOf([]byte("expected"))); !errors.Is(err, ErrUncertain) {
		t.Fatalf("hash mismatch %v", err)
	}
	if _, err := os.Stat(filepath.Join(d, "target")); !os.IsNotExist(err) {
		t.Fatal("unexpected target")
	}
}
func TestConcurrentPublishSingleWinner(t *testing.T) {
	s, d, sf, df := dirs(t)
	values := []string{"a", "b"}
	for _, v := range values {
		if err := os.WriteFile(filepath.Join(s, v), []byte(v), 0600); err != nil {
			t.Fatal(err)
		}
	}
	var wg sync.WaitGroup
	result := make(chan error, 2)
	for _, v := range values {
		wg.Add(1)
		go func(v string) {
			defer wg.Done()
			_, err := PublishNew(sf, df, v, "target", digestOf([]byte(v)))
			result <- err
		}(v)
	}
	wg.Wait()
	close(result)
	wins, held := 0, 0
	for err := range result {
		if err == nil {
			wins++
		} else if errors.Is(err, ErrOccupied) {
			held++
		} else {
			t.Fatalf("unexpected %v", err)
		}
	}
	if wins != 1 || held != 1 {
		t.Fatalf("wins %d held %d", wins, held)
	}
	b, err := os.ReadFile(filepath.Join(d, "target"))
	if err != nil || (string(b) != "a" && string(b) != "b") {
		t.Fatal("unexpected target")
	}
}

func TestLostResultReplayNeverCreatesSecondFile(t *testing.T) {
	s, d, sf, df := dirs(t)
	if err := os.WriteFile(filepath.Join(s, "payload"), []byte("body"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := PublishNew(sf, df, "payload", "target", digestOf([]byte("body"))); err != nil {
		t.Fatal(err)
	}
	// The result is deliberately discarded, modeling a lost reply. This
	// primitive cannot prove ownership after process loss and must not invent
	// a new filename or claim that another upload was performed.
	if _, err := PublishNew(sf, df, "payload", "target", digestOf([]byte("body"))); err == nil {
		t.Fatal("lost result replay was incorrectly acknowledged")
	}
	entries, err := os.ReadDir(d)
	if err != nil || len(entries) != 1 || entries[0].Name() != "target" {
		t.Fatal("unexpected destination entries")
	}
	data, err := os.ReadFile(filepath.Join(d, "target"))
	if err != nil || string(data) != "body" {
		t.Fatal("destination content changed")
	}
}

func TestPublishRejectsNonPrivateStageAndInvalidNames(t *testing.T) {
	s, d, sf, df := dirs(t)
	if err := os.WriteFile(filepath.Join(s, "payload"), []byte("body"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := PublishNew(sf, df, "payload", "../target", digestOf([]byte("body"))); err == nil {
		t.Fatal("path escape accepted")
	}
	if err := os.Chmod(s, 0755); err != nil {
		t.Fatal(err)
	}
	if _, err := PublishNew(sf, df, "payload", "target", digestOf([]byte("body"))); err == nil {
		t.Fatal("non-private stage accepted")
	}
	if entries, err := os.ReadDir(d); err != nil || len(entries) != 0 {
		t.Fatal("destination was modified")
	}
}
