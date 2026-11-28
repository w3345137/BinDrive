//go:build linux

package syncledger

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestFreshDirectoryDeleteRetainsTreeAndFencesOriginal(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	path := filepath.Join(root, "dir 2")
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(path, "child"), []byte("body"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(root, "dir"), 0700); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	dir := importObject(t, c, "dir 2", "dir2", parent.ID)
	importObject(t, c, "dir 2/child", "child", dir.ID)
	old := mutation(dir, "old-delete", "delete", "", "", "")
	old.ExpectedTreeDigest = strings.Repeat("1", 64)
	if _, err := c.Apply(ctx, old, nil); err == nil {
		t.Fatal("stale proof accepted")
	}
	tree, err := c.importedTree(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	digest, err := objectTreeDigest(tree)
	if err != nil {
		t.Fatal(err)
	}
	for _, v := range [][2]string{{"dir", digest}, {"dir 2", old.ExpectedTreeDigest}} {
		if _, err = c.PrepareDirectoryDeleteSuccessor(ctx, old, "fresh-delete", v[0], v[1]); err == nil {
			t.Fatal("bad evidence")
		}
	}
	next, err := c.PrepareDirectoryDeleteSuccessor(ctx, old, "fresh-delete", "dir 2", digest)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = c.Apply(ctx, old, nil); err == nil {
		t.Fatal("old operation replayed")
	}
	if _, err = os.Stat(path); err != nil {
		t.Fatal(err)
	}
	if _, err = c.Apply(ctx, next, nil); err != nil {
		t.Fatal(err)
	}
	if _, err = c.PrepareDirectoryDeleteSuccessor(ctx, old, "fresh-delete", "dir 2", digest); err != nil {
		t.Fatal(err)
	}
	if _, err = os.Stat(filepath.Join(root, "dir")); err != nil {
		t.Fatal(err)
	}
	rd, _ := objectDigest(next)
	body, err := os.ReadFile(filepath.Join(stage, "v2-"+rd+"-retained", "child"))
	if err != nil || string(body) != "body" {
		t.Fatal("retained body", err)
	}
}

func TestKeepDirectoryCancelsOnlyUnstartedDelete(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	path := filepath.Join(root, "keep")
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	child := filepath.Join(path, "child")
	if err := os.WriteFile(child, []byte("keep both"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	dir := importObject(t, c, "keep", "keep", parent.ID)
	importObject(t, c, "keep/child", "child", dir.ID)
	old := mutation(dir, "original-delete", "delete", "", "", "")
	old.ExpectedTreeDigest = strings.Repeat("1", 64)
	if _, err := c.Apply(ctx, old, nil); err == nil {
		t.Fatal("accepted stale tree")
	}
	if c.KeepPreparedDirectory(ctx, old, "wrong") == nil {
		t.Fatal("wrong path")
	}
	digest, _ := objectDigest(old)
	slot := filepath.Join(stage, "v2-"+digest+"-retained")
	if err := os.Mkdir(slot, 0700); err != nil {
		t.Fatal(err)
	}
	if c.KeepPreparedDirectory(ctx, old, "keep") == nil {
		t.Fatal("accepted occupied retention slot")
	}
	if err := os.Remove(slot); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 2; i++ {
		if err := c.KeepPreparedDirectory(ctx, old, "keep"); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := c.Apply(ctx, old, nil); err == nil {
		t.Fatal("replayed cancelled request")
	}
	if _, s, err := c.loadWork(ctx, old); err != nil || s.State != "cancelled" || s.Receipt != nil {
		t.Fatal(s, err)
	}
	if data, err := os.ReadFile(child); err != nil || string(data) != "keep both" {
		t.Fatal("source changed", err)
	}
}
