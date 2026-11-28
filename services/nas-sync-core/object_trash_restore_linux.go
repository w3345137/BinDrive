//go:build linux && bindrive_trash_experimental

package syncledger

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

// Restore uses the same durable mutation journal and object IDs as the
// original trash operation. This remains experimental until Finder, content,
// listing, and independent multi-client recovery are implemented.
func (c *ObjectCatalog) prepareExperimentalRestore(ctx context.Context, r ObjectMutation) (objectWork, error) {
	var empty objectWork
	entry, trash, err := c.trashObjectLocked(ctx, r.Client, r.ObjectID, r.ExpectedRevision, true)
	if err != nil {
		return empty, err
	}
	if entry.Object.NativeID != r.NativeID || trash.Before == nil {
		return empty, ErrConflict
	}
	parent, err := c.record(ctx, r.Parent)
	if err != nil {
		return empty, err
	}
	if parent.Client != r.Client || parent.Deleted || parent.Observation.Kind != "directory" {
		return empty, ErrConflict
	}
	parentObservation, err := c.check(ctx, parent)
	if err != nil {
		return empty, err
	}
	destination := filepath.Join(parent.Observation.Path, r.Name)
	if err = c.uniqueName(destination, false); err != nil {
		return empty, err
	}
	if _, err = c.observe(ctx, destination); !errors.Is(err, os.ErrNotExist) {
		if err == nil {
			return empty, ErrOccupied
		}
		return empty, err
	}
	work := objectWork{Request: r, Before: &entry.Object, Destination: destination,
		DestinationParent: parentObservation, OldName: trash.OldName, RestoreTrash: &trash.Request}
	if err = c.rejectOverlappingWork(ctx, work); err != nil {
		return empty, err
	}
	if err = c.checkRestoreCatalogVacant(ctx, destination, trash); err != nil {
		return empty, err
	}
	return work, nil
}

func (c *ObjectCatalog) checkRestoreCatalogVacant(ctx context.Context, destination string, trash objectWork) error {
	paths := []string{destination}
	for _, prior := range trash.Tree {
		if prior.ID == trash.Request.ObjectID {
			continue
		}
		prefix := trash.Before.Observation.Path + "/"
		if !strings.HasPrefix(prior.Observation.Path, prefix) {
			return ErrConflict
		}
		paths = append(paths, destination+"/"+strings.TrimPrefix(prior.Observation.Path, prefix))
	}
	for _, path := range paths {
		var occupied int
		if err := c.db.QueryRowContext(ctx, "SELECT count(*) FROM objects WHERE path_key=? AND deleted=0", pathKey(path)).Scan(&occupied); err != nil {
			return err
		}
		if occupied != 0 {
			return ErrOccupied
		}
	}
	return nil
}

func (c *ObjectCatalog) finishExperimentalRestore(ctx context.Context, w objectWork) (ObjectMutationReceipt, error) {
	var empty ObjectMutationReceipt
	r := w.Request
	if w.Before == nil || w.RestoreTrash == nil || w.RestoreTrash.Action != "trash" ||
		w.RestoreTrash.Client != r.Client || w.RestoreTrash.ObjectID != r.ObjectID ||
		w.Before.ID != r.ObjectID || !w.Before.Deleted || w.Before.Revision != r.ExpectedRevision {
		return empty, ErrConflict
	}
	entry, trash, err := c.trashObjectLocked(ctx, r.Client, r.ObjectID, r.ExpectedRevision, false)
	if err != nil {
		return empty, err
	}
	if entry.Object != *w.Before || trash.Request != *w.RestoreTrash || trash.OldName != w.OldName {
		return empty, ErrConflict
	}
	parent, err := c.record(ctx, r.Parent)
	if err != nil || parent.Client != r.Client || parent.Deleted || parent.Observation.Kind != "directory" ||
		filepath.Join(parent.Observation.Path, r.Name) != w.Destination {
		return empty, ErrConflict
	}
	if err = c.checkParent(w.DestinationParent); err != nil {
		return empty, err
	}
	if _, err = c.check(ctx, parent); err != nil {
		return empty, err
	}
	if err = c.checkRestoreCatalogVacant(ctx, w.Destination, trash); err != nil {
		if errors.Is(err, ErrOccupied) {
			return empty, c.review(ctx, w)
		}
		return empty, err
	}
	destinationParent, name, err := c.parent(w.Destination)
	if err != nil {
		return empty, err
	}
	defer destinationParent.Close()
	_, stageErr := observeEntry(ctx, c.stage, w.OldName, trash.Before.Observation.Path, c.max)
	if stageErr == nil {
		if err = c.verifyTrashedLocation(ctx, c.stage, w.OldName, trash); err != nil {
			return empty, c.review(ctx, w)
		}
		if err = c.uniqueName(w.Destination, false); err != nil {
			if errors.Is(err, ErrOccupied) {
				return empty, c.review(ctx, w)
			}
			return empty, err
		}
		if err = unix.Renameat2(int(c.stage.Fd()), w.OldName, int(destinationParent.Fd()), name, unix.RENAME_NOREPLACE); err != nil {
			if errors.Is(err, unix.EEXIST) {
				return empty, c.review(ctx, w)
			}
			return empty, err
		}
	} else if !errors.Is(stageErr, os.ErrNotExist) {
		return empty, stageErr
	}
	// This also recognizes the same inode after a crash between rename and
	// receipt. A different object at the path is never adopted by name.
	if err = c.verifyTrashedLocation(ctx, destinationParent, name, trash); err != nil {
		return empty, c.review(ctx, w)
	}
	if err = c.uniqueName(w.Destination, true); err != nil {
		return empty, c.review(ctx, w)
	}
	if err = c.stage.Sync(); err != nil {
		return empty, err
	}
	if err = destinationParent.Sync(); err != nil {
		return empty, err
	}
	if err = c.checkParent(w.DestinationParent); err != nil {
		return empty, err
	}
	observed, err := c.observe(ctx, w.Destination)
	if err != nil || !sameObjectBytes(observed, trash.Before.Observation) {
		return empty, c.review(ctx, w)
	}
	return c.commitExperimentalRestore(ctx, w, trash, observed)
}

func (c *ObjectCatalog) commitExperimentalRestore(ctx context.Context, w, trash objectWork, observed ObjectObservation) (ObjectMutationReceipt, error) {
	var empty ObjectMutationReceipt
	digest, err := objectDigest(w.Request)
	if err != nil {
		return empty, err
	}
	root := *trash.Before
	root.Parent, root.Revision, root.Observation, root.Deleted = w.Request.Parent, digest, observed.receiptFormat(root.Observation), false
	receipt := ObjectMutationReceipt{Operation: w.Request.Operation, RequestDigest: digest, Object: root}
	tx, err := c.db.BeginTx(ctx, nil)
	if err != nil {
		return empty, err
	}
	defer tx.Rollback()
	write := func(value ObjectRecord) error {
		raw, e := json.Marshal(value)
		if e != nil {
			return e
		}
		result, e := tx.ExecContext(ctx, "UPDATE objects SET path_key=?,deleted=0,payload=? WHERE id=? AND client=? AND deleted=1", pathKey(value.Observation.Path), string(raw), value.ID, value.Client)
		if e != nil {
			return e
		}
		count, e := result.RowsAffected()
		if e != nil {
			return e
		}
		if count != 1 {
			return ErrConflict
		}
		return nil
	}
	if err = write(root); err != nil {
		return empty, err
	}
	for _, previous := range trash.Tree {
		if previous.ID == root.ID {
			continue
		}
		prefix := trash.Before.Observation.Path + "/"
		if !strings.HasPrefix(previous.Observation.Path, prefix) {
			return empty, ErrConflict
		}
		previous.Observation.Path = w.Destination + "/" + strings.TrimPrefix(previous.Observation.Path, prefix)
		previous.Revision, previous.Deleted = digest, false
		if err = write(previous); err != nil {
			return empty, err
		}
	}
	raw, err := json.Marshal(receipt)
	if err != nil {
		return empty, err
	}
	result, err := tx.ExecContext(ctx, "UPDATE mutations SET state='committed',receipt=? WHERE client=? AND operation=? AND state='prepared'", string(raw), w.Request.Client, w.Request.Operation)
	if err != nil {
		return empty, err
	}
	count, err := result.RowsAffected()
	if err != nil || count != 1 {
		return empty, ErrConflict
	}
	if c.validateRoot() != nil {
		return empty, ErrUncertain
	}
	if err = tx.Commit(); err != nil {
		return empty, err
	}
	return receipt, nil
}
