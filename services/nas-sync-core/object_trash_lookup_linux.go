//go:build linux && bindrive_trash_experimental

package syncledger

import (
	"context"
	"encoding/json"
	"io"
	"os"

	"golang.org/x/sys/unix"
)

// TrashedObject is evidence about one still-current trash operation. Private
// stage paths are deliberately not returned to callers.
type TrashedObject struct {
	Object      ObjectRecord   `json:"object"`
	Original    ObjectRecord   `json:"original"`
	Descendants []ObjectRecord `json:"descendants"`
}

// TrashObject resolves only an explicit trash intent whose exact resulting
// revision is still the current tombstone. A historical permanent deletion,
// an old revision, tampered retained data or an incomplete journal is not a
// recoverable item. This method does not itself restore or publish anything.
func (c *ObjectCatalog) TrashObject(ctx context.Context, client, id, revision string) (TrashedObject, error) {
	var empty TrashedObject
	if !objectToken(client) || !objectToken(id) || !objectHash(revision) {
		return empty, ErrConflict
	}
	lock, err := c.lockContext(ctx)
	if err != nil {
		return empty, err
	}
	defer lock.Close()
	entry, _, err := c.trashObjectLocked(ctx, client, id, revision, true)
	return entry, err
}

// The caller owns the catalog lock. A restore replay can request journal and
// protection verification after the retained inode was already renamed to
// the target, then independently verify that target's identity and tree.
func (c *ObjectCatalog) trashObjectLocked(ctx context.Context, client, id, revision string, verifyStage bool) (TrashedObject, objectWork, error) {
	var empty TrashedObject
	var noWork objectWork
	current, err := c.record(ctx, id)
	if err != nil {
		return empty, noWork, err
	}
	if current.Client != client || !current.Deleted || current.Revision != revision {
		return empty, noWork, ErrConflict
	}
	rows, err := c.db.QueryContext(ctx, "SELECT payload,receipt FROM mutations WHERE client=? AND object_id=? AND state='committed' ORDER BY rowid DESC", client, id)
	if err != nil {
		return empty, noWork, err
	}
	var match *objectWork
	for rows.Next() {
		var payload, receiptRaw string
		if err = rows.Scan(&payload, &receiptRaw); err != nil {
			rows.Close()
			return empty, noWork, err
		}
		var receipt ObjectMutationReceipt
		if err = json.Unmarshal([]byte(receiptRaw), &receipt); err != nil {
			rows.Close()
			return empty, noWork, err
		}
		if receipt.Object.Revision != revision {
			continue
		}
		var work objectWork
		if err = json.Unmarshal([]byte(payload), &work); err != nil {
			rows.Close()
			return empty, noWork, err
		}
		digest, digestErr := objectDigest(work.Request)
		if match != nil || digestErr != nil || work.Request.Action != "trash" || work.Before == nil ||
			work.Request.Client != client || work.Request.ObjectID != id || work.Before.ID != id ||
			work.Before.Deleted || work.Request.ExpectedRevision != work.Before.Revision ||
			work.OldName != "v2-"+digest+"-retained" || receipt.Operation != work.Request.Operation || receipt.RequestDigest != digest || receipt.Object != current {
			rows.Close()
			return empty, noWork, ErrConflict
		}
		copy := work
		match = &copy
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return empty, noWork, err
	}
	if match == nil {
		return empty, noWork, ErrConflict
	}
	work := *match
	for _, prior := range work.Tree {
		now, lookupErr := c.record(ctx, prior.ID)
		expected := prior
		expected.Deleted = true
		expected.Revision = revision
		if prior.ID == id {
			expected = current
		}
		if lookupErr != nil || now != expected {
			return empty, noWork, ErrConflict
		}
	}
	if err = c.verifyProtection(ctx, work); err != nil {
		return empty, noWork, ErrRecoveryNeedsReview
	}
	if verifyStage {
		if err := c.verifyTrashedLocation(ctx, c.stage, work.OldName, work); err != nil {
			return empty, noWork, err
		}
	}
	if c.validateRoot() != nil {
		return empty, noWork, ErrUncertain
	}
	descendants := make([]ObjectRecord, 0, len(work.Tree))
	for _, record := range work.Tree {
		if record.ID != id {
			descendants = append(descendants, record)
		}
	}
	return TrashedObject{Object: current, Original: *work.Before, Descendants: descendants}, work, nil
}

func (c *ObjectCatalog) verifyTrashedLocation(ctx context.Context, parent *os.File, name string, work objectWork) error {
	retained, err := observeEntry(ctx, parent, name, work.Before.Observation.Path, c.max)
	if err != nil || !sameObjectBytes(retained, work.Before.Observation) {
		return ErrRecoveryNeedsReview
	}
	if work.Before.Observation.Kind == "directory" {
		fd, err := unix.Openat(int(parent.Fd()), name, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		if err != nil {
			return ErrRecoveryNeedsReview
		}
		dir := os.NewFile(uintptr(fd), "trashed-tree")
		if len(work.Tree) > 0 {
			err = c.verifyTree(ctx, dir, work.Tree, work.Before.Observation.Path)
		} else {
			var names []string
			names, err = dir.Readdirnames(1)
			if err != io.EOF || len(names) != 0 {
				err = ErrRecoveryNeedsReview
			} else {
				err = nil
			}
		}
		dir.Close()
		if err != nil {
			return ErrRecoveryNeedsReview
		}
	}
	return nil
}
