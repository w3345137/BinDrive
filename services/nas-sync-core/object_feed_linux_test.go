//go:build linux

package syncledger

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

func TestObjectFeedFrozenSnapshotAndDelta(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	r := importObject(t, c, "", "root", "")
	if e := c.EnableObjectFeed(ctx); e != nil {
		t.Fatal(e)
	}
	if !c.RefreshEnabled(ctx) {
		t.Fatal("existing changes unavailable")
	}
	head, e := c.ObjectFeedHead(ctx, "mac")
	if e != nil || head.Through != 0 {
		t.Fatal(head, e)
	}
	if e = os.WriteFile(filepath.Join(root, "invoice"), []byte("old"), 0600); e != nil {
		t.Fatal(e)
	}
	file := importObject(t, c, "invoice", "item", r.ID)
	fence, e := c.ObjectFeedHead(ctx, "mac")
	if e != nil || fence.Through == 0 {
		t.Fatal(fence, e)
	}
	before := ObjectFeedRequest{Epoch: head.Epoch, Through: fence.Through, Limit: 1}
	if _, e = c.Apply(ctx, mutation(file, "rename", "move", r.ID, "renamed", ""), nil); e != nil {
		t.Fatal(e)
	}
	if _, e = c.db.Exec("BEGIN; UPDATE objects SET payload='invalid' WHERE id=?; ROLLBACK", r.ID); e != nil {
		t.Fatal(e)
	}
	items := map[string]string{}
	for {
		p, e := c.ObjectFeedPage(ctx, "mac", before, false)
		if e != nil {
			t.Fatal(e)
		}
		for _, row := range p.Rows {
			items[row.ID] = row.Record.Observation.Path
		}
		if p.Complete {
			break
		}
		if p.NextID <= before.AfterID {
			t.Fatal("stuck page")
		}
		before.AfterID = p.NextID
	}
	if len(items) != 2 || items[file.ID] != "invoice" {
		t.Fatal(items)
	}
	now, e := c.ObjectFeedHead(ctx, "mac")
	if e != nil {
		t.Fatal(e)
	}
	delta, e := c.ObjectFeedPage(ctx, "mac", ObjectFeedRequest{Epoch: now.Epoch, Through: now.Through, AfterSeq: fence.Through, Limit: 8}, true)
	if e != nil || len(delta.Rows) != 1 || !delta.Complete || delta.Rows[0].Record.Observation.Path != "renamed" {
		t.Fatal(delta, e)
	}
	original, e := c.ObjectFeedPage(ctx, "mac", ObjectFeedRequest{Epoch: head.Epoch, Through: 0, Limit: 15}, false)
	if e != nil || len(original.Rows) != 1 || original.Rows[0].ID != r.ID {
		t.Fatal(original, e)
	}
	if _, e = c.ObjectFeedPage(ctx, "mac", ObjectFeedRequest{Epoch: hashBody("other"), Limit: 1}, false); e == nil {
		t.Fatal("foreign epoch accepted")
	}
	if _, e = c.Changes(ctx, "mac", 0, 1); e != nil {
		t.Fatal(e)
	}
}

func TestFeedPagesRetainTreeAtWatermarkAcrossRecursiveTrash(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	if err := os.MkdirAll(filepath.Join(root, "invoices", "empty"), 0700); err != nil {
		t.Fatal(err)
	}
	dir := importObject(t, c, "invoices", "parent", parent.ID)
	child := importObject(t, c, "invoices/empty", "child", dir.ID)
	if err := c.EnableObjectFeed(ctx); err != nil {
		t.Fatal(err)
	}
	head, err := c.ObjectFeedHead(ctx, "mac")
	if err != nil {
		t.Fatal(err)
	}
	req := ObjectFeedRequest{Epoch: head.Epoch, Through: head.Through, Limit: 1}
	p, err := c.ObjectFeedPage(ctx, "mac", req, false)
	if err != nil || len(p.Rows) != 1 || p.Complete {
		t.Fatal(p, err)
	}
	snapshot := map[string]ObjectRecord{p.Rows[0].ID: *p.Rows[0].Record}
	req.AfterID = p.NextID
	del := mutation(dir, "trash-directory", "delete", "", "", "")
	del.ExpectedTreeDigest, err = objectTreeDigest([]ObjectRecord{dir, child})
	if err != nil {
		t.Fatal(err)
	}
	if _, err = c.Apply(ctx, del, nil); err != nil {
		t.Fatal(err)
	}
	for {
		p, err = c.ObjectFeedPage(ctx, "mac", req, false)
		if err != nil || len(p.Rows) != 1 || p.NextID <= req.AfterID {
			t.Fatal(p, err)
		}
		snapshot[p.Rows[0].ID] = *p.Rows[0].Record
		if p.Complete {
			break
		}
		req.AfterID = p.NextID
	}
	if len(snapshot) != 3 || snapshot[dir.ID] != dir || snapshot[child.ID] != child {
		t.Fatal(snapshot)
	}
	now, err := c.ObjectFeedHead(ctx, "mac")
	if err != nil {
		t.Fatal(err)
	}
	q := ObjectFeedRequest{Epoch: head.Epoch, Through: now.Through, AfterSeq: head.Through, Limit: 1}
	retired := map[string]bool{}
	for {
		p, err = c.ObjectFeedPage(ctx, "mac", q, true)
		if err != nil || len(p.Rows) != 1 || p.NextSeq <= q.AfterSeq {
			t.Fatal(p, err)
		}
		row := p.Rows[0]
		if row.Record == nil || !row.Record.Deleted || retired[row.ID] {
			t.Fatal(row)
		}
		retired[row.ID] = true
		if p.Complete {
			break
		}
		q.AfterSeq = p.NextSeq
	}
	if len(retired) != 2 || !retired[dir.ID] || !retired[child.ID] {
		t.Fatal(retired)
	}
}
