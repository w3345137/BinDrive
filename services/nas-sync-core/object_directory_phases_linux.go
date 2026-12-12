//go:build linux

package syncledger

import (
	"context"
	"encoding/json"
	"path/filepath"
)

// Persist a narrow subtree fence before any expensive scans or protection
// copies. The legacy verifier deliberately rejects the sentinel, so an older
// executable cannot treat a partially prepared tree as an empty directory.
func (c *ObjectCatalog) directoryScanIntent(ctx context.Context, r ObjectMutation, old ObjectRecord) (objectWork, error) {
	w := objectWork{Request: r, Before: &old, DirectoryScanPending: true, Protected: []objectProtection{{ObjectID: "pending-directory-scan"}}}
	if old.Client != r.Client || old.NativeID != r.NativeID || old.Revision != r.ExpectedRevision || old.Deleted || old.Observation.Path == "" {
		return w, ErrConflict
	}
	if _, err := c.check(ctx, old); err != nil {
		return w, err
	}
	digest, _ := objectDigest(r)
	w.OldName = "v2-" + digest + "-retained"
	parent := filepath.Dir(old.Observation.Path)
	if parent == "." {
		parent = ""
	}
	var err error
	w.SourceParent, err = c.observe(ctx, parent)
	if err != nil {
		return w, err
	}
	if err = c.verifyMutationMounts(w); err != nil {
		return w, err
	}
	if err = c.rejectOverlappingWork(ctx, w); err != nil {
		return w, err
	}
	return w, nil
}

func (c *ObjectCatalog) resumeDirectoryScan(ctx context.Context, intent objectWork, yield func(func() error) error) (ObjectMutationReceipt, error) {
	var empty ObjectMutationReceipt
	if !intent.DirectoryScanPending || intent.Before == nil || !evacuatesObject(intent.Request.Action) || intent.Before.Observation.Kind != "directory" {
		return empty, ErrRecoveryNeedsReview
	}
	var work objectWork
	err := yield(func() error {
		var err error
		work, err = c.prepareWorkWithStage(ctx, intent.Request, nil, nil, nil)
		return err
	})
	if err != nil {
		return empty, err
	}
	// Re-enter the short commit section and compare the exact object baseline
	// and subtree membership/revisions. Independent sibling work may proceed,
	// but can never authorize a changed subtree or a retargeted operation.
	current, err := c.record(ctx, intent.Before.ID)
	if err != nil || current != *intent.Before || work.Before == nil || *work.Before != current {
		return empty, ErrConflict
	}
	tree, err := c.importedTree(ctx, current)
	if err != nil {
		return empty, err
	}
	digest, err := objectTreeDigest(tree)
	if err != nil || digest != intent.Request.ExpectedTreeDigest {
		return empty, ErrConflict
	}
	if err = c.rejectOverlappingWork(ctx, work); err != nil {
		return empty, err
	}
	payload, err := json.Marshal(work)
	if err != nil {
		return empty, err
	}
	result, err := c.db.ExecContext(ctx, "UPDATE mutations SET payload=? WHERE client=? AND operation=? AND state='prepared'", string(payload), intent.Request.Client, intent.Request.Operation)
	if err != nil {
		return empty, err
	}
	n, err := result.RowsAffected()
	if err != nil || n != 1 {
		return empty, ErrUncertain
	}
	return c.finishWorkYielding(ctx, work, yield)
}
