//go:build linux

package syncledger

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func objectFixture(t *testing.T) (*ObjectCatalog, string, string) {
	t.Helper()
	base := t.TempDir()
	root := filepath.Join(base, "root")
	stage := filepath.Join(base, "stage")
	for _, p := range []string{root, stage} {
		if e := os.Mkdir(p, 0700); e != nil {
			t.Fatal(e)
		}
	}
	rf, e := os.Open(root)
	if e != nil {
		t.Fatal(e)
	}
	sf, e := os.Open(stage)
	if e != nil {
		t.Fatal(e)
	}
	c, e := OpenObjectCatalog(filepath.Join(base, "objects.sqlite"), "scope", rf, sf, 1024, func() error { return nil }, true)
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { c.Close(); rf.Close(); sf.Close() })
	return c, root, stage
}
func importObject(t *testing.T, c *ObjectCatalog, path, native, parent string) ObjectRecord {
	t.Helper()
	obs, e := c.Observe(context.Background(), path)
	if e != nil {
		t.Fatal(e)
	}
	r := BaselineImport{Scope: "scope", Client: "mac", Decision: "import-" + native, NativeID: native, Parent: parent, LocalGeneration: "g1", LocalPresence: "materialized", LocalSHA256: obs.SHA256, EvidenceDigest: hashBody("evidence"), Expected: obs}
	receipt, e := c.Import(context.Background(), r)
	if e != nil {
		t.Fatal(e)
	}
	replay, e := c.Import(context.Background(), r)
	if e != nil || replay != receipt {
		t.Fatal("import replay", e)
	}
	return receipt.Object
}
func hashBody(body string) string { h := sha256.Sum256([]byte(body)); return hex.EncodeToString(h[:]) }
func mutation(o ObjectRecord, id, action, parent, name, body string) ObjectMutation {
	r := ObjectMutation{Scope: "scope", Client: "mac", Operation: id, Action: action, NativeID: o.NativeID, ObjectID: o.ID, ExpectedRevision: o.Revision, Parent: parent, Name: name}
	if action == "replace" || action == "create-file" {
		r.SHA256 = hashBody(body)
		r.Size = int64(len(body))
	}
	return r
}
func TestBaselineRequiresFreshCompleteEvidenceAndParent(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	if e := os.WriteFile(filepath.Join(root, "file"), []byte("old"), 0600); e != nil {
		t.Fatal(e)
	}
	obs, e := c.Observe(ctx, "file")
	if e != nil {
		t.Fatal(e)
	}
	r := BaselineImport{Scope: "scope", Client: "mac", Decision: "import", NativeID: "native", Parent: "missing", LocalGeneration: "g1", LocalPresence: "materialized", LocalSHA256: obs.SHA256, EvidenceDigest: hashBody("proof"), Expected: obs}
	if _, e = c.Import(ctx, r); e == nil {
		t.Fatal("missing parent accepted")
	}
	parent := importObject(t, c, "", "root", "")
	r.Parent = parent.ID
	if e = os.WriteFile(filepath.Join(root, "file"), []byte("new"), 0600); e != nil {
		t.Fatal(e)
	}
	if _, e = c.Import(ctx, r); e == nil {
		t.Fatal("stale observation accepted")
	}
	r.Expected, e = c.Observe(ctx, "file")
	if e != nil {
		t.Fatal(e)
	}
	if _, e = c.Import(ctx, r); e == nil {
		t.Fatal("different local bytes accepted")
	}
	r.LocalSHA256 = r.Expected.SHA256
	receipt, e := c.Import(ctx, r)
	if e != nil {
		t.Fatal(e)
	}
	r.Decision = "other-decision"
	r.NativeID = "other-native"
	if _, e = c.Import(ctx, r); e == nil {
		t.Fatal("same path assigned twice")
	}
	other := r
	other.Client = "other"
	other.Parent = parent.ID
	other.Expected.Path = "not-the-file"
	if _, e = c.Import(ctx, other); e == nil {
		t.Fatal("cross-client baseline")
	}
	reopened, e := OpenObjectCatalog(filepath.Join(filepath.Dir(root), "objects.sqlite"), "scope", c.root, c.stage, 1024, c.validateRoot, false)
	if e != nil {
		t.Fatal(e)
	}
	defer reopened.Close()
	saved, e := reopened.Object(ctx, "mac", receipt.Object.ID)
	if e != nil || saved != receipt.Object {
		t.Fatal("baseline persistence", e)
	}
}

func TestRemoteOnlyImportReobservesAndRejectsMovesOrStaleEvidence(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	if e := os.WriteFile(filepath.Join(root, "new"), []byte("NAS only"), 0600); e != nil {
		t.Fatal(e)
	}
	obs, e := c.Observe(ctx, "new")
	if e != nil {
		t.Fatal(e)
	}
	if obs.PhysicalID == "" {
		t.Skip("filesystem has no durable physical identity")
	}
	r := BaselineImport{Scope: "scope", Client: "mac", Decision: "remote-only", NativeID: "new-id", Parent: parent.ID,
		LocalGeneration: "verified-absence", LocalPresence: "absent", EvidenceDigest: hashBody("local-absence"), Expected: obs}
	bad := r
	bad.Expected.PhysicalID = ""
	if _, e := c.Import(ctx, bad); e == nil {
		t.Fatal("absent path accepted without physical identity")
	}
	bad = r
	bad.LocalSHA256 = obs.SHA256
	if _, e := c.Import(ctx, bad); e == nil {
		t.Fatal("absent path claimed local content")
	}
	bad = r
	bad.ExpectedRevision = hashBody("old-revision")
	if _, e := c.Import(ctx, bad); e == nil {
		t.Fatal("absent path rebound an existing version")
	}
	bad = r
	bad.Expected.Size++
	if _, e := c.Import(ctx, bad); e == nil {
		t.Fatal("stale NAS observation accepted")
	}
	first, e := c.Import(ctx, r)
	if e != nil {
		t.Fatal(e)
	}
	replayed, e := c.Import(ctx, r)
	if e != nil || replayed != first {
		t.Fatal("lost reply not replayed", e)
	}
	if e = os.Rename(filepath.Join(root, "new"), filepath.Join(root, "moved")); e != nil {
		t.Fatal(e)
	}
	moved, e := c.Observe(ctx, "moved")
	if e != nil {
		t.Fatal(e)
	}
	again := r
	again.Decision = "other"
	again.NativeID = "other-id"
	again.Expected = moved
	if _, e = c.Import(ctx, again); e == nil {
		t.Fatal("tracked move assigned a second native ID")
	}
	got, e := os.ReadFile(filepath.Join(root, "moved"))
	if e != nil || string(got) != "NAS only" {
		t.Fatal("NAS body modified", e)
	}
	if e = os.WriteFile(filepath.Join(root, "legacy"), []byte("older"), 0600); e != nil {
		t.Fatal(e)
	}
	legacyObs, e := c.Observe(ctx, "legacy")
	if e != nil {
		t.Fatal(e)
	}
	legacyObs.PhysicalID = "" // Older accepted records have no enriched identity.
	legacy := BaselineImport{Scope: "scope", Client: "mac", Decision: "legacy", NativeID: "legacy-id", Parent: parent.ID,
		LocalGeneration: "g1", LocalPresence: "materialized", LocalSHA256: legacyObs.SHA256, EvidenceDigest: hashBody("proof"), Expected: legacyObs}
	if _, e = c.Import(ctx, legacy); e != nil {
		t.Fatal(e)
	}
	if e = os.Rename(filepath.Join(root, "legacy"), filepath.Join(root, "legacy-moved")); e != nil {
		t.Fatal(e)
	}
	legacyMoved, e := c.Observe(ctx, "legacy-moved")
	if e != nil {
		t.Fatal(e)
	}
	again.Decision = "legacy-move"
	again.NativeID = "duplicate-id"
	again.Expected = legacyMoved
	if _, e = c.Import(ctx, again); e == nil {
		t.Fatal("unenriched tracked move assigned a second native ID")
	}
}
func TestConditionalReplaceMoveDeleteRetainPriorBodyAndReplay(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	os.WriteFile(filepath.Join(root, "file"), []byte("old"), 0600)
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "file", "file", parent.ID)
	replace := mutation(file, "replace", "replace", parent.ID, "file", "new")
	receipt, e := c.Apply(ctx, replace, bytes.NewBufferString("new"))
	if e != nil {
		t.Fatal(e)
	}
	digest, _ := objectDigest(replace)
	old, e := os.ReadFile(filepath.Join(stage, "v2-"+digest+"-retained"))
	if e != nil || string(old) != "old" {
		t.Fatal("old content not retained", e)
	}
	again, e := c.Apply(ctx, replace, nil)
	if e != nil || again != receipt {
		t.Fatal("replay", e)
	}
	stale := replace
	stale.Operation = "stale"
	if _, e = c.Apply(ctx, stale, bytes.NewBufferString("new")); !errors.Is(e, ErrConflict) {
		t.Fatal("stale version", e)
	}
	move := mutation(receipt.Object, "move", "move", parent.ID, "renamed", "")
	moved, e := c.Apply(ctx, move, nil)
	if e != nil {
		t.Fatal(e)
	}
	if moved.Object.ID != file.ID {
		t.Fatal("move changed identity")
	}
	remove := mutation(moved.Object, "delete", "delete", "", "", "")
	deleted, e := c.Apply(ctx, remove, nil)
	if e != nil || !deleted.Object.Deleted {
		t.Fatal("delete", e)
	}
	digest, _ = objectDigest(remove)
	retained, e := os.ReadFile(filepath.Join(stage, "v2-"+digest+"-retained"))
	if e != nil || string(retained) != "new" {
		t.Fatal("delete was not recoverable", e)
	}
	if _, e = os.Stat(filepath.Join(root, "renamed")); !os.IsNotExist(e) {
		t.Fatal("deleted path still exists")
	}
	status, e := c.MutationStatus(ctx, remove)
	if e != nil || status.Receipt == nil || *status.Receipt != deleted {
		t.Fatal("delete lost receipt", e)
	}
	recreate := ObjectMutation{Scope: "scope", Client: "mac", Operation: "reuse", Action: "create-directory", NativeID: file.NativeID, ObjectID: file.ID, Parent: parent.ID, Name: "elsewhere"}
	if _, e = c.Apply(ctx, recreate, nil); e == nil {
		t.Fatal("reused native identity created a second object")
	}
}
func TestMutationRejectsExternalChangesCollisionLinksAndNonemptyDirectory(t *testing.T) {
	for _, change := range []string{"content", "inode", "symlink", "hardlink", "occupied", "nonempty"} {
		t.Run(change, func(t *testing.T) {
			c, root, _ := objectFixture(t)
			ctx := context.Background()
			os.WriteFile(filepath.Join(root, "file"), []byte("old"), 0600)
			parent := importObject(t, c, "", "root", "")
			file := importObject(t, c, "file", "file", parent.ID)
			r := mutation(file, "change", "replace", parent.ID, "file", "new")
			switch change {
			case "content":
				os.WriteFile(filepath.Join(root, "file"), []byte("external"), 0600)
			case "inode":
				os.Rename(filepath.Join(root, "file"), filepath.Join(root, "original"))
				os.WriteFile(filepath.Join(root, "file"), []byte("old"), 0600)
			case "symlink":
				os.Rename(filepath.Join(root, "file"), filepath.Join(root, "original"))
				os.Symlink("original", filepath.Join(root, "file"))
			case "hardlink":
				os.Link(filepath.Join(root, "file"), filepath.Join(root, "alias"))
			case "occupied":
				os.WriteFile(filepath.Join(root, "destination"), []byte("external"), 0600)
				r = mutation(file, "change", "move", parent.ID, "destination", "")
			case "nonempty":
				os.Mkdir(filepath.Join(root, "dir"), 0700)
				directory := importObject(t, c, "dir", "dir", parent.ID)
				os.WriteFile(filepath.Join(root, "dir/child"), []byte("child"), 0600)
				r = mutation(directory, "change", "delete", "", "", "")
			}
			if _, e := c.Apply(ctx, r, bytes.NewBufferString("new")); e == nil {
				t.Fatal("unsafe mutation accepted")
			}
		})
	}
}
func TestDirectoryMoveKeepsDescendantIdentityAndRelativePath(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	os.Mkdir(filepath.Join(root, "dir"), 0700)
	os.WriteFile(filepath.Join(root, "dir/file"), []byte("body"), 0600)
	parent := importObject(t, c, "", "root", "")
	dir := importObject(t, c, "dir", "dir", parent.ID)
	file := importObject(t, c, "dir/file", "file", dir.ID)
	moved, e := c.Apply(ctx, mutation(dir, "move", "move", parent.ID, "renamed", ""), nil)
	if e != nil {
		t.Fatal(e)
	}
	child, e := c.Object(ctx, "mac", file.ID)
	if e != nil || child.Observation.Path != "renamed/file" || child.Parent != moved.Object.ID || child.Revision != file.Revision {
		t.Fatal("descendant identity", e)
	}
	if _, e = c.check(ctx, child); e != nil {
		t.Fatal("moved child proof", e)
	}
}
func TestInterruptedMutationResumesOriginalOperationWithoutSecondWrite(t *testing.T) {
	for _, phase := range []string{"prepared", "evacuated", "published"} {
		t.Run(phase, func(t *testing.T) {
			c, root, stage := objectFixture(t)
			ctx := context.Background()
			os.WriteFile(filepath.Join(root, "file"), []byte("old"), 0600)
			parent := importObject(t, c, "", "root", "")
			file := importObject(t, c, "file", "file", parent.ID)
			request := mutation(file, "replace", "replace", parent.ID, "file", "new")
			work, e := c.prepareWork(ctx, request, bytes.NewBufferString("new"))
			if e != nil {
				t.Fatal(e)
			}
			digest, _ := objectDigest(request)
			payload, _ := json.Marshal(work)
			if _, e = c.db.Exec("INSERT INTO mutations VALUES(?,?,?,?,'prepared',?,NULL)", request.Client, request.Operation, request.ObjectID, digest, string(payload)); e != nil {
				t.Fatal(e)
			}
			if phase != "prepared" {
				if e = unix.Renameat2(int(c.root.Fd()), "file", int(c.stage.Fd()), work.OldName, unix.RENAME_NOREPLACE); e != nil {
					t.Fatal(e)
				}
			}
			if phase == "published" {
				if e = unix.Renameat2(int(c.stage.Fd()), work.NewName, int(c.root.Fd()), "file", unix.RENAME_NOREPLACE); e != nil {
					t.Fatal(e)
				}
			}
			status, e := c.MutationStatus(ctx, request)
			if e != nil || status.State != "prepared" {
				t.Fatal(e)
			}
			reopened, e := OpenObjectCatalog(filepath.Join(filepath.Dir(root), "objects.sqlite"), "scope", c.root, c.stage, 1024, c.validateRoot, false)
			if e != nil {
				t.Fatal(e)
			}
			defer reopened.Close()
			receipt, e := reopened.Apply(ctx, request, nil)
			if e != nil {
				t.Fatal(e)
			}
			if receipt.Object.Observation.SHA256 != hashBody("new") {
				t.Fatal("wrong resumed body")
			}
			previous, e := os.ReadFile(filepath.Join(stage, work.OldName))
			if e != nil || string(previous) != "old" {
				t.Fatal("old version lost")
			}
		})
	}
}

func TestNonemptyDirectoryDeleteRequiresExactImportedSubtreeAndRetainsAllBodies(t *testing.T) {
	for _, external := range []bool{false, true} {
		t.Run(map[bool]string{false: "verified", true: "external-child"}[external], func(t *testing.T) {
			c, root, stage := objectFixture(t)
			ctx := context.Background()
			os.Mkdir(filepath.Join(root, "dir"), 0700)
			os.WriteFile(filepath.Join(root, "dir/file"), []byte("body"), 0600)
			parent := importObject(t, c, "", "root", "")
			dir := importObject(t, c, "dir", "dir", parent.ID)
			file := importObject(t, c, "dir/file", "file", dir.ID)
			tree, e := c.importedTree(ctx, dir)
			if e != nil {
				t.Fatal(e)
			}
			digest, e := objectTreeDigest(tree)
			if e != nil {
				t.Fatal(e)
			}
			request := mutation(dir, "delete-tree", "delete", "", "", "")
			request.ExpectedTreeDigest = digest
			if external {
				os.WriteFile(filepath.Join(root, "dir/unseen"), []byte("new NAS data"), 0600)
			}
			receipt, e := c.Apply(ctx, request, nil)
			if external {
				if e == nil {
					t.Fatal("unseen NAS child deleted")
				}
				if _, e = os.Stat(filepath.Join(root, "dir/unseen")); e != nil {
					t.Fatal("unseen child moved")
				}
				return
			}
			if e != nil || !receipt.Object.Deleted {
				t.Fatal(e)
			}
			child, e := c.Object(ctx, "mac", file.ID)
			if e != nil || !child.Deleted {
				t.Fatal("child tombstone", e)
			}
			requestDigest, _ := objectDigest(request)
			body, e := os.ReadFile(filepath.Join(stage, "v2-"+requestDigest+"-retained", "file"))
			if e != nil || string(body) != "body" {
				t.Fatal("deleted tree not retained", e)
			}
		})
	}
}

func TestCaseOnlyRenameAndCaseAliasCollision(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	os.WriteFile(filepath.Join(root, "name"), []byte("body"), 0600)
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "name", "file", parent.ID)
	moved, e := c.Apply(ctx, mutation(file, "case", "move", parent.ID, "Name", ""), nil)
	if e != nil {
		t.Fatal(e)
	}
	if moved.Object.ID != file.ID || moved.Object.Observation.Path != "Name" {
		t.Fatal("case rename identity")
	}
	create := ObjectMutation{Scope: "scope", Client: "mac", Operation: "duplicate", Action: "create-directory", NativeID: "duplicate", ObjectID: objectID("scope", "mac", "duplicate"), Parent: parent.ID, Name: "NAME"}
	if _, e = c.Apply(ctx, create, nil); e == nil {
		t.Fatal("case alias created")
	}
}

func TestIndependentProtectionSurvivesWriterHoldingEvacuatedFileOpen(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	os.WriteFile(filepath.Join(root, "file"), []byte("baseline-body"), 0600)
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "file", "file", parent.ID)
	writer, err := os.OpenFile(filepath.Join(root, "file"), os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer writer.Close()
	request := mutation(file, "replace-open-file", "replace", parent.ID, "file", "new-body")
	if _, err = c.Apply(ctx, request, bytes.NewBufferString("new-body")); err != nil {
		t.Fatal(err)
	}
	if _, err = writer.WriteAt([]byte("external-edit"), 0); err != nil {
		t.Fatal(err)
	}
	work, status, err := c.loadWork(ctx, request)
	if err != nil || status.State != "committed" || len(work.Protected) != 1 {
		t.Fatal("missing independent backup", err)
	}
	original, err := os.ReadFile(filepath.Join(stage, work.Protected[0].Name))
	if err != nil || string(original) != "baseline-body" {
		t.Fatal("open writer damaged backup", err)
	}
	body, err := os.ReadFile(filepath.Join(root, "file"))
	if err != nil || string(body) != "new-body" {
		t.Fatal("new body changed", err)
	}
}

// An absence reply permits only the same digest-bound operation. A late first
// sender and its replay serialize through the catalog lock and share a receipt.
func TestAbsentObjectOperationReplayAndLateSenderCommitOnlyOnce(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	request := ObjectMutation{Scope: "scope", Client: "mac", Operation: "original-operation", Action: "create-file", NativeID: "native", ObjectID: objectID("scope", "mac", "native"), Parent: parent.ID, Name: "new-file", SHA256: hashBody("body"), Size: 4}
	if _, err := c.MutationStatus(ctx, request); !errors.Is(err, ErrUnknownOperation) {
		t.Fatal("not an explicit absence", err)
	}
	other, err := OpenObjectCatalog(filepath.Join(filepath.Dir(root), "objects.sqlite"), "scope", c.root, c.stage, 1024, c.validateRoot, false)
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	lock, err := c.lock()
	if err != nil {
		t.Fatal(err)
	}
	bounded, cancel := context.WithTimeout(ctx, 30*time.Millisecond)
	defer cancel()
	_, busy := other.MutationStatus(bounded, request)
	lock.Close()
	if !errors.Is(busy, ErrInFlight) {
		t.Fatal("inflight request must report pending without waiting for the global lock", busy)
	}
	// The original sender commits immediately after the absence response.
	first, err := c.Apply(ctx, request, bytes.NewBufferString("body"))
	if err != nil {
		t.Fatal(err)
	}
	before, err := os.Stat(filepath.Join(root, "new-file"))
	if err != nil {
		t.Fatal(err)
	}
	replay, err := other.Apply(ctx, request, nil)
	if err != nil || replay != first {
		t.Fatal("same request did not return original receipt", err)
	}
	after, err := os.Stat(filepath.Join(root, "new-file"))
	if err != nil || !os.SameFile(before, after) {
		t.Fatal("replayed mutation replaced inode", err)
	}
	entries, err := os.ReadDir(root)
	if err != nil || len(entries) != 1 {
		t.Fatal("duplicate file", err)
	}
	var count int
	if err = c.db.QueryRow("SELECT count(*) FROM mutations").Scan(&count); err != nil || count != 1 {
		t.Fatal("duplicate operation", count, err)
	}
	changed := request
	changed.Name = "different-file"
	if _, err = other.Apply(ctx, changed, bytes.NewBufferString("body")); !errors.Is(err, ErrConflict) {
		t.Fatal("same operation accepted a different request", err)
	}
}

func TestRestartBeforeJournalReusesIndependentProtection(t *testing.T) {
	c, root, stage := objectFixture(t)
	ctx := context.Background()
	if e := os.WriteFile(filepath.Join(root, "a"), []byte("old"), 0600); e != nil {
		t.Fatal(e)
	}
	parent := importObject(t, c, "", "root", "")
	f := importObject(t, c, "a", "file", parent.ID)
	op := mutation(f, "removal", "delete", "", "", "")
	one, e := c.prepareWork(ctx, op, nil)
	if e != nil || len(one.Protected) != 1 {
		t.Fatal(e)
	}
	two, e := c.prepareWork(ctx, op, nil)
	if e != nil || len(two.Protected) != 1 || one.Protected[0] != two.Protected[0] {
		t.Fatal("protected body was not reused", e)
	}
	raw, e := os.ReadFile(filepath.Join(stage, one.Protected[0].Name))
	if e != nil || string(raw) != "old" {
		t.Fatal(e)
	}
}

func TestPublicationRejectsExternalEditDuringLockReentry(t *testing.T) {
	c, root, _ := objectFixture(t)
	file := filepath.Join(root, "a")
	if e := os.WriteFile(file, []byte("old"), 0600); e != nil {
		t.Fatal(e)
	}
	_, e := c.observePublication(context.Background(), "a", func(read func() error) error {
		if e := read(); e != nil {
			return e
		}
		return os.WriteFile(file, []byte("changed"), 0600)
	})
	if !errors.Is(e, ErrConflict) {
		t.Fatalf("external change accepted: %v", e)
	}
}

func TestDirectoryMovePublishesUnicodeDescendantsInSameFeed(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	if e := os.Mkdir(filepath.Join(root, "Straße"), 0700); e != nil {
		t.Fatal(e)
	}
	if e := os.WriteFile(filepath.Join(root, "Straße/文档"), []byte("body"), 0600); e != nil {
		t.Fatal(e)
	}
	r := importObject(t, c, "", "root", "")
	d := importObject(t, c, "Straße", "dir", r.ID)
	f := importObject(t, c, "Straße/文档", "file", d.ID)
	if e := c.EnableObjectFeed(ctx); e != nil {
		t.Fatal(e)
	}
	if _, e := c.Apply(ctx, mutation(d, "move", "move", r.ID, "新目录", ""), nil); e != nil {
		t.Fatal(e)
	}
	head, e := c.ObjectFeedHead(ctx, "mac")
	if e != nil {
		t.Fatal(e)
	}
	changes, e := c.ObjectFeedPage(ctx, "mac", ObjectFeedRequest{Epoch: head.Epoch, Through: head.Through, Limit: 8}, true)
	if e != nil || len(changes.Rows) != 2 {
		t.Fatal(e, changes)
	}
	child, e := c.Object(ctx, "mac", f.ID)
	if e != nil || child.Observation.Path != "新目录/文档" || child.Revision != f.Revision {
		t.Fatal(child, e)
	}
	var key string
	if e = c.db.QueryRow("select path_key from objects where id=?", f.ID).Scan(&key); e != nil || key != pathKey("新目录/文档") {
		t.Fatal(key, e)
	}
}

// A real prepared move, with a deterministic pause inside its hash window.
// Even with the old name evacuated, another object can commit before resume.
func TestPreparedLargeMoveAdmitsSiblingAndSurvivesLostAdmission(t *testing.T) {
	c, root, stage := objectFixture(t)
	c.max = 32 << 20
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	data := bytes.Repeat([]byte("a"), 16<<20)
	if err := os.WriteFile(filepath.Join(root, "big"), data, 0600); err != nil {
		t.Fatal(err)
	}
	p := importObject(t, c, "", "root", "")
	f := importObject(t, c, "big", "large", p.ID)
	op := mutation(f, "large-move", "move", p.ID, "after", "")
	w, err := c.prepareWork(ctx, op, nil)
	if err != nil {
		t.Fatal(err)
	}
	digest, _ := objectDigest(op)
	payload, _ := json.Marshal(w)
	if _, err = c.db.Exec("INSERT INTO mutations VALUES(?,?,?,?,'prepared',?,NULL)", op.Client, op.Operation, op.ObjectID, digest, string(payload)); err != nil {
		t.Fatal(err)
	}
	sibling := ObjectMutation{Scope: "scope", Client: "mac", Operation: "small-create", Action: "create-file", NativeID: "small", ObjectID: objectID("scope", "mac", "small"), Parent: p.ID, Name: "small", SHA256: hashBody("ok"), Size: 2}
	fence, err := c.lockContext(ctx)
	if err != nil {
		t.Fatal(err)
	}
	progressed := false
	_, err = c.finishWorkYielding(ctx, w, func(task func() error) error {
		fence.Close()
		if _, e := os.Stat(filepath.Join(stage, w.OldName)); e == nil {
			start := time.Now()
			if _, e = c.Apply(ctx, sibling, bytes.NewBufferString("ok")); e != nil {
				t.Fatal(e)
			}
			t.Log("small file committed during retained-body verification", time.Since(start))
			progressed = true
			if e = task(); e != nil {
				t.Fatal(e)
			}
			return context.DeadlineExceeded
		}
		e := task()
		fence, err = c.lockContext(ctx)
		if err != nil {
			t.Fatal(err)
		}
		return e
	})
	fence.Close()
	if !progressed || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatal(progressed, err)
	}
	status, err := c.MutationStatus(ctx, op)
	if err != nil || status.State != "prepared" {
		t.Fatal(status.State, err)
	}
	got, err := c.Apply(ctx, op, nil)
	if err != nil || got.Object.ID != f.ID || got.Object.Observation.SHA256 != f.Observation.SHA256 {
		t.Fatal(err)
	}
	if names, e := os.ReadDir(root); e != nil || len(names) != 2 || names[0].Name() != "after" || names[1].Name() != "small" {
		t.Fatal(names, e)
	}
}
