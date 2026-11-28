//go:build linux

package syncledger

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"path/filepath"
	"sort"
	"strings"
)

// ObjectRefresh journals observed NAS-side changes. It never edits a business
// file, invents deletion from absence, or treats a different inode as a move.
// Atomic-save replacement and new/deleted objects need separate reconciliation.
type ObjectRefresh struct {
	Scope            string            `json:"scope"`
	Client           string            `json:"client"`
	Operation        string            `json:"operation"`
	ObjectID         string            `json:"object_id"`
	ExpectedRevision string            `json:"expected_revision"`
	Parent           string            `json:"parent"`
	Expected         ObjectObservation `json:"expected"`
}
type ObjectRefreshReceipt struct {
	Sequence      int64          `json:"sequence"`
	Request       ObjectRefresh  `json:"request"`
	RequestDigest string         `json:"request_digest"`
	Before        []ObjectRecord `json:"before"`
	After         []ObjectRecord `json:"after"`
}
type ObjectChangePage struct {
	After  int64                  `json:"after"`
	Next   int64                  `json:"next"`
	Events []ObjectRefreshReceipt `json:"events"`
}

// Explicit upgrade, called with the daemon stopped and the catalog backup
// independently verified by the deployment workflow. Ordinary open never
// changes an existing schema. The catalog's cross-process lock also fences
// helpers that do not own the daemon's process lock.
func (c *ObjectCatalog) UpgradeV1(ctx context.Context) error {
	lock, e := c.lockContext(ctx)
	if e != nil {
		return e
	}
	defer lock.Close()
	tx, e := c.db.BeginTx(ctx, nil)
	if e != nil {
		return e
	}
	defer tx.Rollback()
	var version int
	if e = tx.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); e != nil {
		return e
	}
	switch version {
	case 3, 4:
		return nil
	case 2:
		// Existing refresh catalogs gain only the retention table; the
		// historical receipts stay untouched.
		if _, e = tx.ExecContext(ctx, objectRefreshRetentionSchema); e != nil {
			return e
		}
	case 1:
		if _, e = tx.ExecContext(ctx, objectRefreshSchemaV3); e != nil {
			return e
		}
	default:
		return ErrSchema
	}
	return tx.Commit()
}
func (c *ObjectCatalog) requireRefreshSchema(ctx context.Context) error {
	var version int
	if e := c.db.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); e != nil {
		return e
	}
	if version < 2 || version > 4 {
		return ErrSchema
	}
	return nil
}

func (c *ObjectCatalog) Refresh(ctx context.Context, r ObjectRefresh) (ObjectRefreshReceipt, error) {
	var empty ObjectRefreshReceipt
	if r.Scope != c.scope {
		return empty, ErrScope
	}
	if !objectToken(r.Client) || !objectToken(r.Operation) || !objectToken(r.ObjectID) || !objectHash(r.ExpectedRevision) || !objectHash(r.Expected.PhysicalID) {
		return empty, ErrConflict
	}
	lock, e := c.lockContext(ctx)
	if e != nil {
		return empty, e
	}
	defer lock.Close()
	if e = c.requireRefreshSchema(ctx); e != nil {
		return empty, e
	}
	digest, e := objectDigest(r)
	if e != nil {
		return empty, e
	}
	var priorDigest, raw string
	e = c.db.QueryRowContext(ctx, "SELECT digest,receipt FROM refreshes WHERE client=? AND operation=?", r.Client, r.Operation).Scan(&priorDigest, &raw)
	if e == nil {
		if priorDigest != digest {
			return empty, ErrConflict
		}
		e = json.Unmarshal([]byte(raw), &empty)
		return empty, e
	}
	if !errors.Is(e, sql.ErrNoRows) {
		return empty, e
	}
	old, e := c.record(ctx, r.ObjectID)
	if e != nil {
		return empty, e
	}
	if old.Client != r.Client || old.Deleted || old.Revision != r.ExpectedRevision || old.Observation.Kind != r.Expected.Kind {
		return empty, ErrConflict
	}
	if old.Observation.Path == "" && (r.Expected.Path != "" || r.Parent != "") {
		return empty, ErrConflict
	}
	if e = c.rejectOverlappingWork(ctx, objectWork{Before: &old, Destination: r.Expected.Path}); e != nil {
		return empty, e
	}
	if e = c.uniqueName(r.Expected.Path, true); e != nil {
		return empty, e
	}
	fresh, e := c.observe(ctx, r.Expected.Path)
	if e != nil {
		return empty, e
	}
	if fresh.receiptFormat(r.Expected) != r.Expected {
		return empty, ErrConflict
	}
	if old.Observation.PhysicalID == "" {
		// An old baseline can only acquire identity at its unchanged location with
		// all its old physical/content evidence intact. It cannot authorize a move.
		// The scope root is already pinned by daemon configuration and the
		// catalog identity. Child insertions may change its times; enrichment
		// of this one root is not adoption of a moved/replaced child inode.
		pinnedScopeRoot := old.Observation.Path == "" && fresh.Path == "" && old.Observation.Kind == "directory" && fresh.Kind == "directory" && old.Observation.Device == fresh.Device && old.Observation.Inode == fresh.Inode
		if !pinnedScopeRoot && !observationMatches(fresh, old.Observation) {
			return empty, ErrConflict
		}
	} else if old.Observation.PhysicalID != fresh.PhysicalID || old.Observation.Device != fresh.Device || old.Observation.Inode != fresh.Inode {
		return empty, ErrConflict
	}
	if fresh.Path != "" {
		parent, e := c.record(ctx, r.Parent)
		if e != nil {
			return empty, e
		}
		if parent.Deleted || parent.Client != r.Client || parent.Observation.Kind != "directory" {
			return empty, ErrConflict
		}
		if _, e = c.check(ctx, parent); e != nil {
			return empty, e
		}
		expectedParent := filepath.Dir(fresh.Path)
		if expectedParent == "." {
			expectedParent = ""
		}
		if parent.Observation.Path != expectedParent {
			return empty, ErrConflict
		}
	}
	before := []ObjectRecord{old}
	if old.Observation.Kind == "directory" && fresh.Path != old.Observation.Path {
		if strings.HasPrefix(fresh.Path, old.Observation.Path+"/") {
			return empty, ErrConflict
		}
		before, e = c.importedTree(ctx, old)
		if e != nil {
			return empty, e
		}
		if len(before) > 10000 {
			return empty, ErrConflict
		}
	}
	sort.Slice(before, func(i, j int) bool { return before[i].ID < before[j].ID })
	after := make([]ObjectRecord, 0, len(before))
	for _, previous := range before {
		next := previous
		if previous.ID == old.ID {
			next.Observation = fresh.receiptFormat(previous.Observation)
			next.Parent = r.Parent
			next.Revision = digest
		} else {
			path := fresh.Path + strings.TrimPrefix(previous.Observation.Path, old.Observation.Path)
			observed, err := c.observe(ctx, path)
			if err != nil {
				return empty, err
			}
			if previous.Observation.PhysicalID == "" || observed.PhysicalID != previous.Observation.PhysicalID || observed.Kind != previous.Observation.Kind || observed.Device != previous.Observation.Device || observed.Inode != previous.Observation.Inode {
				return empty, ErrConflict
			}
			if e = c.uniqueName(path, true); e != nil {
				return empty, e
			}
			observed = observed.receiptFormat(previous.Observation)
			next.Observation = observed
			next.Revision, e = objectDigest(struct {
				Refresh     string            `json:"refresh"`
				Object      string            `json:"object"`
				Observation ObjectObservation `json:"observation"`
			}{digest, next.ID, observed})
			if e != nil {
				return empty, e
			}
		}
		after = append(after, next)
	}
	// Double observation checks the hashed bytes and every candidate path before
	// committing metadata. This is evidence under an external writer, not an
	// assertion that the entire filesystem was frozen atomically.
	for _, next := range after {
		now, err := c.observe(ctx, next.Observation.Path)
		if err != nil {
			return empty, err
		}
		if now != next.Observation {
			return empty, ErrUncertain
		}
	}
	tx, e := c.db.BeginTx(ctx, nil)
	if e != nil {
		return empty, e
	}
	defer tx.Rollback()
	for _, next := range after {
		body, err := json.Marshal(next)
		if err != nil {
			return empty, err
		}
		if _, e = tx.ExecContext(ctx, "UPDATE objects SET path_key=?,payload=? WHERE id=?", pathKey(next.Observation.Path), string(body), next.ID); e != nil {
			return empty, ErrConflict
		}
	}
	inserted, e := tx.ExecContext(ctx, "INSERT INTO refreshes(client,operation,digest,receipt) VALUES(?,?,?,'')", r.Client, r.Operation, digest)
	if e != nil {
		return empty, e
	}
	sequence, e := inserted.LastInsertId()
	if e != nil {
		return empty, e
	}
	receipt := ObjectRefreshReceipt{sequence, r, digest, before, after}
	body, e := json.Marshal(receipt)
	if e != nil {
		return empty, e
	}
	if _, e = tx.ExecContext(ctx, "UPDATE refreshes SET receipt=? WHERE sequence=?", string(body), sequence); e != nil {
		return empty, e
	}
	if c.validateRoot() != nil {
		return empty, ErrUncertain
	}
	if e = tx.Commit(); e != nil {
		return empty, e
	}
	return receipt, nil
}

// PruneChanges removes receipts strictly older than before and raises the
// durable floor. A client whose cursor is below the new floor must resync; this
// method never silently turns a lost history into an empty page.
func (c *ObjectCatalog) PruneChanges(ctx context.Context, client string, before int64) (int64, error) {
	if !objectToken(client) || before < 1 {
		return 0, ErrConflict
	}
	lock, e := c.lockContext(ctx)
	if e != nil {
		return 0, e
	}
	defer lock.Close()
	var version int
	if e = c.db.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); e != nil {
		return 0, e
	}
	if version != 3 && version != 4 {
		return 0, ErrSchema
	}
	var highWater int64
	if e = c.db.QueryRowContext(ctx, "SELECT COALESCE(MAX(sequence),0) FROM refreshes WHERE client=?", client).Scan(&highWater); e != nil {
		return 0, e
	}
	if before > highWater+1 {
		return 0, ErrConflict
	}
	tx, e := c.db.BeginTx(ctx, nil)
	if e != nil {
		return 0, e
	}
	defer tx.Rollback()
	if _, e = tx.ExecContext(ctx, "DELETE FROM refreshes WHERE client=? AND sequence<?", client, before); e != nil {
		return 0, e
	}
	var floor int64
	if e = tx.QueryRowContext(ctx, "SELECT COALESCE((SELECT floor FROM refresh_retention WHERE client=?),1)", client).Scan(&floor); e != nil {
		return 0, e
	}
	next := floor
	if before > next {
		next = before
	}
	var exists int
	if e = tx.QueryRowContext(ctx, "SELECT COUNT(*) FROM refresh_retention WHERE client=?", client).Scan(&exists); e != nil {
		return 0, e
	}
	if exists == 0 {
		_, e = tx.ExecContext(ctx, "INSERT INTO refresh_retention(client,floor) VALUES(?,?)", client, next)
	} else {
		_, e = tx.ExecContext(ctx, "UPDATE refresh_retention SET floor=? WHERE client=?", next, client)
	}
	if e != nil {
		return 0, e
	}
	if e = tx.Commit(); e != nil {
		return 0, e
	}
	return next, nil
}

func (c *ObjectCatalog) Changes(ctx context.Context, client string, after int64, limit int) (ObjectChangePage, error) {
	page := ObjectChangePage{After: after, Next: after, Events: []ObjectRefreshReceipt{}}
	if !objectToken(client) || after < 0 || limit < 1 || limit > 128 {
		return page, ErrConflict
	}
	// The feed reads committed rows only. A single SQLite snapshot keeps the
	// retention floor, high water and page consistent with concurrent pruning.
	// Directory mutations need the filesystem fence; this read does not.
	tx, e := c.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if e != nil {
		return page, e
	}
	defer tx.Rollback()
	var version int
	if e = tx.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); e != nil {
		return page, e
	}
	if version < 2 || version > 4 {
		return page, ErrSchema
	}
	var highWater int64
	if e = tx.QueryRowContext(ctx, "SELECT COALESCE(MAX(sequence),0) FROM refreshes WHERE client=?", client).Scan(&highWater); e != nil {
		return page, e
	}
	floor := int64(1) // Version 2 catalogs have no pruning.
	if version >= 3 {
		if e = tx.QueryRowContext(ctx, "SELECT COALESCE((SELECT floor FROM refresh_retention WHERE client=?),1)", client).Scan(&floor); e != nil {
			return page, e
		}
	}
	// A restored/truncated or pruned server journal must not look like an idle
	// stream to a client whose durable cursor is behind or ahead of it.
	if after < floor-1 || after > highWater {
		if after < floor-1 {
			return page, ErrResyncRequired
		}
		return page, ErrConflict
	}
	rows, e := tx.QueryContext(ctx, "SELECT sequence,receipt FROM refreshes WHERE client=? AND sequence>? ORDER BY sequence LIMIT ?", client, after, limit)
	if e != nil {
		return page, e
	}
	defer rows.Close()
	bytes := 0
	for rows.Next() {
		var sequence int64
		var raw string
		var receipt ObjectRefreshReceipt
		if e = rows.Scan(&sequence, &raw); e != nil {
			return page, e
		}
		if bytes+len(raw) > 24*1024*1024 {
			if len(page.Events) == 0 {
				return page, ErrConflict
			}
			break
		}
		if e = json.Unmarshal([]byte(raw), &receipt); e != nil {
			return page, e
		}
		if receipt.Sequence != sequence || receipt.Request.Client != client {
			return page, ErrUncertain
		}
		page.Events = append(page.Events, receipt)
		bytes += len(raw)
		page.Next = sequence
	}
	return page, rows.Err()
}

func (c *ObjectCatalog) RefreshEnabled(ctx context.Context) bool {
	return c.requireRefreshSchema(ctx) == nil
}
