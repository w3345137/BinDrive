//go:build linux

package syncledger

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestBaselineBatchPartialCommitAndResume(t *testing.T) {
	catalog, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, catalog, "", "root", "")
	for _, name := range []string{"first", "changed"} {
		if err := os.Mkdir(filepath.Join(root, name), 0700); err != nil {
			t.Fatal(err)
		}
	}
	requests := make([]BaselineObservationRequest, 0, 2)
	for _, name := range []string{"first", "changed"} {
		o, err := catalog.Observe(ctx, name)
		if err != nil {
			t.Fatal(err)
		}
		requests = append(requests, BaselineObservationRequest{Path: name, Kind: o.Kind, Device: o.Device, Inode: o.Inode})
	}
	observed, err := catalog.ObserveBaselineBatch(ctx, "mac", requests)
	if err != nil || len(observed) != 2 || observed[0].Observation == nil || observed[1].Observation == nil {
		t.Fatalf("observe: %+v, %v", observed, err)
	}
	submissions := make([]BaselineSubmission, 0, len(observed))
	for _, result := range observed {
		r := BaselineImport{Scope: "scope", Client: "mac", Decision: result.Path, NativeID: result.Path,
			Parent: parent.ID, LocalGeneration: "g1", LocalPresence: "placeholder",
			EvidenceDigest: hashBody("batch"), Expected: *result.Observation}
		submissions = append(submissions, BaselineSubmission{Request: r, Seal: result.Seal})
	}
	if err := os.Rename(filepath.Join(root, "changed"), filepath.Join(root, "moved-by-user")); err != nil {
		t.Fatal(err)
	}
	reply, err := catalog.ImportBaselineBatch(ctx, "mac", submissions)
	if err != nil || len(reply) != 2 || reply[0].Receipt == nil || reply[1].Receipt != nil {
		t.Fatalf("partial batch: %+v, %v", reply, err)
	}
	original := *reply[0].Receipt
	submissions[0].Seal = "" // A new client process has only its saved intent.
	reply, err = catalog.ImportBaselineBatch(ctx, "mac", submissions)
	if err != nil || reply[0].Receipt == nil || *reply[0].Receipt != original || reply[1].Receipt != nil {
		t.Fatalf("resumed batch: %+v, %v", reply, err)
	}
	entries, err := os.ReadDir(root)
	if err != nil || len(entries) != 2 || entries[0].Name() != "first" || entries[1].Name() != "moved-by-user" {
		t.Fatalf("migration changed the directory: %v, %v", entries, err)
	}
	if _, err := catalog.ObserveBaselineBatch(ctx, "mac", []BaselineObservationRequest{{Path: ".DS_Store", Kind: "file", Device: 1, Inode: 1}}); err == nil {
		t.Fatal("policy-excluded metadata was accepted")
	}
}

func TestBaselineBatchSealRejectsRewrittenFileAndHistoricalDelete(t *testing.T) {
	catalog, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, catalog, "", "root", "")
	dir := filepath.Join(root, "held")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	held := importObject(t, catalog, "held", "held", parent.ID)
	request := mutation(held, "historic-delete", "delete", "", "", "")
	work := objectWork{Request: request, Before: &held}
	raw, err := json.Marshal(work)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := catalog.db.Exec("INSERT INTO mutations VALUES(?,?,?,?,'prepared',?,NULL)",
		request.Client, request.Operation, request.ObjectID, hashBody("historic-delete"), string(raw)); err != nil {
		t.Fatal(err)
	}
	obs, err := catalog.Observe(ctx, "held")
	if err != nil {
		t.Fatal(err)
	}
	requests := []BaselineObservationRequest{{Path: "held", Kind: obs.Kind, Device: obs.Device, Inode: obs.Inode}}
	observed, err := catalog.ObserveBaselineBatch(ctx, "mac", requests)
	if err != nil || len(observed) != 1 || observed[0].Code != "pending" || observed[0].Observation != nil {
		t.Fatalf("historical delete did not fence migration: %+v, %v", observed, err)
	}

	path := filepath.Join(root, "body")
	if err := os.WriteFile(path, []byte("first"), 0600); err != nil {
		t.Fatal(err)
	}
	o, err := catalog.Observe(ctx, "body")
	if err != nil {
		t.Fatal(err)
	}
	observed, err = catalog.ObserveBaselineBatch(ctx, "mac", []BaselineObservationRequest{
		{Path: o.Path, Kind: o.Kind, Device: o.Device, Inode: o.Inode, Size: o.Size, MTime: o.MTime, CTime: o.CTime},
	})
	if err != nil || observed[0].Observation == nil {
		t.Fatalf("observe body: %+v, %v", observed, err)
	}
	o = *observed[0].Observation
	s := BaselineSubmission{Request: BaselineImport{Scope: "scope", Client: "mac", Decision: "file",
		NativeID: RemoteNamespaceNativeID("scope", o), Parent: parent.ID, LocalGeneration: "g1",
		LocalPresence: "placeholder", EvidenceDigest: hashBody("batch"), Expected: o}, Seal: observed[0].Seal, RequireSeal: true}
	time.Sleep(20 * time.Millisecond)
	if err := os.WriteFile(path, []byte("later"), 0600); err != nil {
		t.Fatal(err)
	}
	mtime := time.Unix(0, o.MTime)
	if err := os.Chtimes(path, mtime, mtime); err != nil {
		t.Fatal(err)
	}
	result, err := catalog.ImportBaselineBatch(ctx, "mac", []BaselineSubmission{s})
	if err != nil || len(result) != 1 || result[0].Receipt != nil || result[0].Code == "" {
		t.Fatalf("stale seal was accepted: %+v, %v", result, err)
	}
	if _, err := os.Stat(dir); err != nil {
		t.Fatalf("historic delete was replayed: %v", err)
	}
}

func TestBaselineBatchRequiredSealSkipsRehashAndReplaysReceipt(t *testing.T) {
	catalog, root, _ := objectFixture(t)
	parent := importObject(t, catalog, "", "root", "")
	ctx := context.Background()
	if err := os.WriteFile(filepath.Join(root, "body"), []byte("original"), 0600); err != nil {
		t.Fatal(err)
	}
	o, err := catalog.Observe(ctx, "body")
	if err != nil || o.PhysicalID == "" {
		t.Fatalf("observe physical identity: %+v, %v", o, err)
	}
	request := BaselineImport{Scope: "scope", Client: "mac", Decision: "file", NativeID: RemoteNamespaceNativeID("scope", o),
		Parent: parent.ID, LocalGeneration: "g1", LocalPresence: "placeholder", EvidenceDigest: hashBody("batch"), Expected: o}
	submission := BaselineSubmission{Request: request, RequireSeal: true}
	// Block the full-body lane. All three strict requests must complete
	// without acquiring it, even when the seal was lost during a restart.
	catalog.importReads <- struct{}{}
	defer func() { <-catalog.importReads }()
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	result, err := catalog.ImportBaselineBatch(ctx, "mac", []BaselineSubmission{submission})
	if err != nil || result[0].Code != "retry" || result[0].Receipt != nil || ctx.Err() != nil {
		t.Fatalf("missing seal must fail before hashing: %+v, %v", result, err)
	}
	submission.Seal = catalog.baselineSeals.sign(o)
	result, err = catalog.ImportBaselineBatch(ctx, "mac", []BaselineSubmission{submission})
	if err != nil || result[0].Receipt == nil {
		t.Fatalf("valid seal: %+v, %v", result, err)
	}
	receipt := *result[0].Receipt
	submission.Seal = ""
	result, err = catalog.ImportBaselineBatch(ctx, "mac", []BaselineSubmission{submission})
	if err != nil || result[0].Receipt == nil || *result[0].Receipt != receipt {
		t.Fatalf("durable receipt replay: %+v, %v", result, err)
	}
}

func TestBaselineBatchIssuedReferencesExcludeBodyBytes(t *testing.T) {
	c, root, _ := objectFixture(t)
	c.max = 2 * MaxBaselineBatchBytes
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	var submissions []BaselineSubmission
	for _, name := range []string{"large-a", "large-b"} {
		f, err := os.Create(filepath.Join(root, name))
		if err != nil {
			t.Fatal(err)
		}
		err = f.Truncate(MaxBaselineBatchBytes + 1)
		f.Close()
		if err != nil {
			t.Fatal(err)
		}
		o, err := c.Observe(ctx, name)
		if err != nil {
			t.Fatal(err)
		}
		sha := o.SHA256
		o.SHA256, o.MD5, o.PhysicalID = "", "", ""
		n := RemoteNamespaceNativeID(c.scope, o)
		head, err := c.IssueAuditedNamespaceRevision(ctx, "mac", n, objectID(c.scope, "mac", n), parent.ID, sha, o, true)
		if err != nil {
			t.Fatal(err)
		}
		submissions = append(submissions, BaselineSubmission{Request: BaselineImport{Scope: c.scope, Client: "mac", Decision: name, NativeID: n, Parent: parent.ID, Expected: head.Observation, ExpectedRevision: head.Revision, LocalPresence: "placeholder", LocalGeneration: "g", EvidenceDigest: hashBody("audit")}})
	}
	issuedRevision := submissions[1].Request.ExpectedRevision
	submissions[1].Request.ExpectedRevision = hashBody("stale")
	got, err := c.ImportBaselineBatch(ctx, "mac", submissions)
	if err != nil || len(got) != 2 || got[0].Receipt == nil || got[1].Receipt != nil || got[1].Code == "" {
		t.Fatalf("mixed page: %+v %v", got, err)
	}
	// An unchanged catalog head cannot authorize binding a changed file.
	submissions[1].Request.ExpectedRevision = issuedRevision
	// Two fresh decisions were checked under the writer fence. An external
	// edit of the last file before COMMIT must roll back the first insert too.
	lock, err := c.lockContext(ctx)
	if err != nil {
		t.Fatal(err)
	}
	var plans []baselinePlan
	retry := append([]BaselineSubmission(nil), submissions...)
	for i := range retry {
		r := &retry[i].Request
		r.Decision += "-new"
		digest, err := objectDigest(*r)
		if err != nil {
			t.Fatal(err)
		}
		plan, err := c.planBaseline(ctx, *r, digest, r.Expected, true)
		if err != nil || plan.saved {
			t.Fatalf("prepare group: %v", err)
		}
		plans = append(plans, plan)
	}

	if err := os.Truncate(filepath.Join(root, "large-b"), 1); err != nil {
		t.Fatal(err)
	}
	if err := c.commitBaselinePlans(ctx, plans); err == nil {
		t.Fatal("committed changed file")
	}
	lock.Close()
	var saved int
	if err := c.db.QueryRow("SELECT COUNT(*) FROM imports WHERE decision IN (?,?)", retry[0].Request.Decision, retry[1].Request.Decision).Scan(&saved); err != nil || saved != 0 {
		t.Fatalf("failed group left %d decisions: %v", saved, err)
	}
	page, err := c.ImportBaselineBatch(ctx, "mac", retry)
	if err != nil || len(page) != 2 || page[0].Receipt == nil || page[1].Receipt != nil {
		t.Fatalf("group retry: %+v %v", page, err)
	}
	replayed, err := c.ImportBaselineBatch(ctx, "mac", retry)
	if err != nil || len(replayed) != 2 || replayed[0].Receipt == nil || *replayed[0].Receipt != *page[0].Receipt || replayed[1].Receipt != nil {
		t.Fatalf("group replay changed outcome: %+v %v", replayed, err)
	}

	got, err = c.ImportBaselineBatch(ctx, "mac", submissions[1:])
	if err != nil || len(got) != 1 || got[0].Receipt != nil || got[0].Code == "" {
		t.Fatalf("changed file accepted: %+v %v", got, err)
	}
	var decisions int
	if err := c.db.QueryRow("SELECT count(*) FROM imports WHERE client=? AND decision=?", "mac", "large-b").Scan(&decisions); err != nil || decisions != 0 {
		t.Fatalf("rejected decision persisted: %d %v", decisions, err)
	}
}
