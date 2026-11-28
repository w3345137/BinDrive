//go:build linux

package syncledger

import (
	"context"
	"encoding/json"
	"errors"

	"golang.org/x/sys/unix"
)

// PrepareDirectoryDeleteSuccessor transfers a scan-only fence to a separately
// authorized delete. Both operation IDs remain durable. This does no file I/O
// that changes the source; Apply performs the normal full-tree checks later.
func (c *ObjectCatalog) PrepareDirectoryDeleteSuccessor(ctx context.Context, old ObjectMutation, operation, path, treeDigest string) (ObjectMutation, error) {
	var zero ObjectMutation
	next := old
	next.Operation = operation
	next.ExpectedTreeDigest = treeDigest
	if old.Action != "delete" || old.Operation == operation || !objectHash(treeDigest) || c.validateMutation(next) != nil || c.validateMutation(old) != nil {
		return zero, ErrConflict
	}
	stream, e := c.mutationStreamLock(old)
	if e != nil {
		return zero, e
	}
	defer stream.Close()
	lock, e := c.lockContext(ctx)
	if e != nil {
		return zero, e
	}
	defer lock.Close()
	w, status, e := c.loadWork(ctx, old)
	if e != nil {
		return zero, e
	}
	if w.Before == nil || w.Before.Observation.Path != path || w.Before.Observation.Kind != "directory" || w.Before.Deleted || w.Before.ID != next.ObjectID || w.Before.Revision != next.ExpectedRevision {
		return zero, ErrConflict
	}
	if status.State == "superseded" {
		successor, s, e := c.loadWork(ctx, next)
		if e != nil || successor.Before == nil || *successor.Before != *w.Before || (s.State != "prepared" && s.State != "committed") {
			return zero, ErrRecoveryNeedsReview
		}
		return next, nil
	}
	oldDigest, e := objectDigest(old)
	if e != nil {
		return zero, e
	}
	if e = c.requireUnstartedDirectoryDelete(w, status, oldDigest); e != nil {
		return zero, e
	}
	if _, _, e = c.loadWork(ctx, next); !errors.Is(e, ErrUnknownOperation) {
		return zero, ErrConflict
	}
	head, e := c.record(ctx, old.ObjectID)
	if e != nil || head != *w.Before {
		return zero, ErrConflict
	}
	if _, e = c.check(ctx, head); e != nil {
		return zero, e
	}
	tree, e := c.importedTree(ctx, head)
	if e != nil {
		return zero, e
	}
	digest, e := objectTreeDigest(tree)
	if e != nil || digest != treeDigest {
		return zero, ErrConflict
	}
	nextDigest, e := objectDigest(next)
	if e != nil {
		return zero, e
	}
	for _, name := range []string{w.OldName, "v2-" + nextDigest + "-retained"} {
		var st unix.Stat_t
		if e = unix.Fstatat(int(c.stage.Fd()), name, &st, unix.AT_SYMLINK_NOFOLLOW); !errors.Is(e, unix.ENOENT) {
			return zero, ErrRecoveryNeedsReview
		}
	}
	w.Request = next
	w.OldName = "v2-" + nextDigest + "-retained"
	payload, e := json.Marshal(w)
	if e != nil {
		return zero, e
	}
	tx, e := c.db.BeginTx(ctx, nil)
	if e != nil {
		return zero, e
	}
	defer tx.Rollback()
	r, e := tx.ExecContext(ctx, "UPDATE mutations SET state='superseded' WHERE client=? AND operation=? AND digest=? AND state='prepared' AND receipt IS NULL", old.Client, old.Operation, oldDigest)
	if e != nil {
		return zero, e
	}
	n, e := r.RowsAffected()
	if e != nil || n != 1 {
		return zero, ErrConflict
	}
	if _, e = tx.ExecContext(ctx, "INSERT INTO mutations VALUES(?,?,?,?,'prepared',?,NULL)", next.Client, next.Operation, next.ObjectID, nextDigest, string(payload)); e != nil {
		return zero, e
	}
	if e = tx.Commit(); e != nil {
		return zero, e
	}
	return next, nil
}

// Both paths hold the original operation and catalog locks before this check.
func (c *ObjectCatalog) requireUnstartedDirectoryDelete(w objectWork, status ObjectMutationStatus, oldDigest string) error {
	if status.State != "prepared" || status.Receipt != nil || !w.DirectoryScanPending || w.Staged != nil || len(w.Tree) != 0 || len(w.Protected) != 1 || w.Protected[0].ObjectID != "pending-directory-scan" || w.OldName != "v2-"+oldDigest+"-retained" {
		return ErrRecoveryNeedsReview
	}
	var st unix.Stat_t
	if e := unix.Fstatat(int(c.stage.Fd()), w.OldName, &st, unix.AT_SYMLINK_NOFOLLOW); !errors.Is(e, unix.ENOENT) {
		return ErrRecoveryNeedsReview
	}
	return nil
}

// KeepPreparedDirectory closes only the scan reservation. It never applies a
// mutation, edits a catalog head, or moves an entry in the managed share.
func (c *ObjectCatalog) KeepPreparedDirectory(ctx context.Context, old ObjectMutation, path string) error {
	if path == "" || old.Action != "delete" || c.validateMutation(old) != nil {
		return ErrConflict
	}
	stream, e := c.mutationStreamLock(old)
	if e != nil {
		return e
	}
	defer stream.Close()
	lock, e := c.lockContext(ctx)
	if e != nil {
		return e
	}
	defer lock.Close()
	w, status, e := c.loadWork(ctx, old)
	if e != nil {
		return e
	}
	if w.Before == nil || w.Before.ID != old.ObjectID || w.Before.Deleted || w.Before.Observation.Kind != "directory" || w.Before.Observation.Path != path || w.Before.Revision != old.ExpectedRevision {
		return ErrConflict
	}
	if status.State == "cancelled" && status.Receipt == nil {
		return nil
	}
	digest, e := objectDigest(old)
	if e != nil {
		return e
	}
	if e = c.requireUnstartedDirectoryDelete(w, status, digest); e != nil {
		return e
	}
	head, e := c.record(ctx, old.ObjectID)
	if e != nil {
		return e
	}
	if head != *w.Before {
		return ErrConflict
	}
	if _, e = c.check(ctx, head); e != nil {
		return e
	}
	result, e := c.db.ExecContext(ctx, "UPDATE mutations SET state='cancelled' WHERE client=? AND operation=? AND digest=? AND state='prepared' AND receipt IS NULL", old.Client, old.Operation, digest)
	if e != nil {
		return e
	}
	n, e := result.RowsAffected()
	if e != nil || n != 1 {
		return ErrConflict
	}
	return nil
}
