//go:build linux

package syncledger

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"log"
	"path"
	"time"
)

// IssueAuditedNamespaceRevision binds an already published NAS namespace identity to
// verified NAS bytes. It makes no assertion about Finder's local contents.
func (c *ObjectCatalog) IssueAuditedNamespaceRevision(ctx context.Context, client, native, id, parent, shadowHash string, frozen ObjectObservation, metadataComplete bool) (ObjectRecord, error) {
	var empty ObjectRecord
	if !objectToken(client) || !objectToken(native) || !objectToken(parent) ||
		id != objectID(c.scope, client, native) || !objectHash(shadowHash) ||
		!baselineMigrationPath(frozen.Path) || frozen.Kind != "file" ||
		native != RemoteNamespaceNativeID(c.scope, frozen) {
		return empty, ErrConflict
	}
	fresh, err := c.observePath(ctx, frozen.Path, false)
	if err != nil {
		return empty, err
	}
	metadata := fresh
	metadata.PhysicalID = ""
	if fresh.Kind != "file" || fresh.Device != frozen.Device || fresh.Inode != frozen.Inode || !objectHash(fresh.PhysicalID) {
		return empty, ErrConflict
	}
	// A fresh observation can share a coarse filesystem timestamp with an
	// immediately following same-size edit. Don't issue from metadata alone
	// during that interval, including on retries of an already issued ID.
	if !metadataComplete || metadata != frozen || time.Since(time.Unix(0, fresh.CTime)) < time.Second {
		log.Printf("takeover rehash object=%s size=%d", id, fresh.Size)
		// A content proof cannot identify a replacement or authorize overwriting a change.
		checked, e := c.observeImportBody(ctx, fresh)
		if e != nil {
			return empty, e
		}
		if checked.SHA256 != shadowHash {
			return empty, ErrConflict
		}
		fresh = checked
	}
	fresh.SHA256, fresh.MD5, fresh.DigestVersion = shadowHash, "", 2
	lock, err := c.lockContext(ctx)
	if err != nil {
		return empty, err
	}
	defer lock.Close()
	if err = c.rejectOverlappingWork(ctx, objectWork{Destination: fresh.Path}); err != nil {
		return empty, err
	}
	p, err := c.record(ctx, parent)
	if err != nil {
		return empty, err
	}
	if p.Deleted || p.Client != client || p.Observation.Kind != "directory" ||
		path.Join(p.Observation.Path, path.Base(fresh.Path)) != fresh.Path {
		return empty, ErrConflict
	}
	if _, err = c.check(ctx, p); err != nil {
		return empty, err
	}
	if err = c.uniqueName(fresh.Path, true); err != nil {
		return empty, err
	}
	record := ObjectRecord{ID: id, NativeID: native, Client: client, Parent: parent, Observation: fresh}
	before, err := c.record(ctx, id)
	switch {
	case err == nil:
		record.Revision = before.Revision
		if before.Observation.DigestVersion == 0 && before.Observation.MD5 != "" {
			record.Observation.DigestVersion = 0
			record.Observation.MD5 = before.Observation.MD5
		}
		if before != record {
			return empty, ErrConflict
		}
		return before, c.verifyImportSeal(ctx, fresh)
	case !errors.Is(err, ErrUnknownOperation):
		return empty, err
	}
	record.Revision, err = objectDigest(struct {
		Source string
		Record ObjectRecord
	}{"nas-namespace-takeover-v2", record})
	if err != nil {
		return empty, err
	}
	raw, err := json.Marshal(record)
	if err != nil {
		return empty, err
	}
	tx, err := c.db.BeginTx(ctx, nil)
	if err != nil {
		return empty, err
	}
	defer tx.Rollback()
	if _, err = tx.ExecContext(ctx, "INSERT INTO objects(id,client,native_id,path_key,deleted,payload) VALUES(?,?,?,?,0,?)", id, client, native, pathKey(fresh.Path), string(raw)); err != nil {
		return empty, err
	}
	if err = c.validateRoot(); err != nil {
		return empty, err
	}
	if err = c.verifyImportSeal(ctx, fresh); err != nil {
		return empty, err
	}
	return record, tx.Commit()
}

const mutationLookupDDL = "CREATE INDEX mutation_work_state ON mutations(state) WHERE state IN ('prepared','review')"

// Install only on explicit takeover. Existing historical rows remain immutable.
func (c *ObjectCatalog) EnableMutationLookup(ctx context.Context) error {
	lock, err := c.lockContext(ctx)
	if err != nil {
		return err
	}
	defer lock.Close()
	var ddl string
	err = c.db.QueryRowContext(ctx, "SELECT sql FROM sqlite_master WHERE name='mutation_work_state'").Scan(&ddl)
	if err == nil {
		if ddl != mutationLookupDDL {
			return ErrSchema
		}
		return nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	_, err = c.db.ExecContext(ctx, mutationLookupDDL)
	return err
}
