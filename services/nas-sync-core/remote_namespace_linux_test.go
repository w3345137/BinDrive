//go:build linux

package syncledger

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

func TestFreshRemoteNamespaceBaselineIsConditionalAndDoesNotWriteBody(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	path := filepath.Join(root, "remote.txt")
	if e := os.WriteFile(path, []byte("original"), 0600); e != nil {
		t.Fatal(e)
	}
	obs, e := c.Observe(ctx, "remote.txt")
	if e != nil {
		t.Fatal(e)
	}
	r := BaselineImport{Scope: "scope", Client: "mac", Decision: "remote-publish", NativeID: RemoteNamespaceNativeID("scope", obs), Parent: parent.ID, LocalGeneration: "namespace-version", LocalPresence: "placeholder", EvidenceDigest: hashBody("namespace evidence"), Expected: obs}
	for _, change := range []func(*BaselineImport){
		func(q *BaselineImport) { q.NativeID = "legacy-file" },
		func(q *BaselineImport) { q.Expected.Inode++ },
		func(q *BaselineImport) { q.Expected.CTime++ },
		func(q *BaselineImport) { q.NativeID = RemoteNamespaceNativeID("other-scope", obs) },
		func(q *BaselineImport) { q.LocalSHA256 = obs.SHA256 },
	} {
		q := r
		change(&q)
		if _, e = c.Import(ctx, q); e == nil {
			t.Fatal("invalid namespace baseline accepted", q)
		}
	}
	got, e := c.Import(ctx, r)
	if e != nil {
		t.Fatal(e)
	}
	if got.Object.NativeID != r.NativeID || got.Object.Observation != obs {
		t.Fatal("wrong version", got)
	}
	replay, e := c.Import(ctx, r)
	if e != nil || replay != got {
		t.Fatal("non-idempotent import", e)
	}
	if after, e := c.Observe(ctx, "remote.txt"); e != nil || after != obs {
		t.Fatal("body changed", e)
	}
	// A new observation-derived ID cannot take ownership from the previous ID.
	if e = os.WriteFile(path, []byte("new NAS content"), 0600); e != nil {
		t.Fatal(e)
	}
	fresh, e := c.Observe(ctx, "remote.txt")
	if e != nil {
		t.Fatal(e)
	}
	stale := r
	stale.Decision = "stale"
	if _, e = c.Import(ctx, stale); e == nil {
		t.Fatal("stale observation accepted")
	}
	q := r
	q.Decision = "competing-owner"
	q.Expected = fresh
	q.NativeID = RemoteNamespaceNativeID(q.Scope, fresh)
	if _, e = c.Import(ctx, q); e == nil {
		t.Fatal("existing owner replaced")
	}
	var n int
	if e = c.db.QueryRow("select count(*) from mutations").Scan(&n); e != nil || n != 0 {
		t.Fatal("unexpected mutations", n, e)
	}
}

func TestRemoteNamespaceIdentityWire(t *testing.T) {
	o := ObjectObservation{Path: "folder/文档.txt", Kind: "file", Device: 2307, Inode: 42, Size: 3, MTime: 100, CTime: 101}
	if got := RemoteNamespaceNativeID("scope", o); got != "nas-remote-bb07d871a738b0c96d8447f2e26a9e5b9b1530250065fd3ea5152333b5e96d43" {
		t.Fatal(got)
	}
}

func TestDormantNamespaceChildAfterCommittedDirectoryMove(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	os.Mkdir(filepath.Join(root, "dir"), 0700)
	os.WriteFile(filepath.Join(root, "dir/file"), []byte("body"), 0600)
	parent := importObject(t, c, "", "root", "")
	dir := importObject(t, c, "dir", "dir", parent.ID)
	before, err := c.Observe(ctx, "dir/file")
	if err != nil {
		t.Fatal(err)
	}
	moved, err := c.Apply(ctx, mutation(dir, "move", "move", parent.ID, "newdir", ""), nil)
	if err != nil {
		t.Fatal(err)
	}
	after, err := c.Observe(ctx, "newdir/file")
	if err != nil {
		t.Fatal(err)
	}
	r := BaselineImport{Scope: "scope", Client: "mac", Decision: "dormant-child", NativeID: RemoteNamespaceNativeID("scope", before), Parent: moved.Object.ID, LocalGeneration: "namespace-version", LocalPresence: "placeholder", EvidenceDigest: hashBody("proof"), Expected: after}
	bad := r
	bad.NativeID = RemoteNamespaceNativeID("other-scope", before)
	if _, err = c.Import(ctx, bad); err == nil {
		t.Fatal("wrong scope accepted")
	}
	got, err := c.Import(ctx, r)
	if err != nil {
		t.Fatal(err)
	}
	if got.Object.NativeID != r.NativeID || got.Object.Observation != after {
		t.Fatal("identity changed")
	}
	if bytes, err := os.ReadFile(filepath.Join(root, "newdir/file")); err != nil || string(bytes) != "body" {
		t.Fatal("body changed", err)
	}
}
