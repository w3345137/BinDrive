//go:build linux

package syncledger

import (
	"context"
	"encoding/json"
	"errors"
	"os"

	"golang.org/x/sys/unix"
)

// sameMTimeBody deliberately includes physical identity. Equal content at a
// pathname alone cannot prove a replay belongs to this operation.
func sameMTimeBody(a, b ObjectObservation) bool {
	return a.Kind == "file" && b.Kind == "file" && a.Device == b.Device && a.Inode == b.Inode &&
		(b.PhysicalID == "" || a.PhysicalID == b.PhysicalID) && a.Size == b.Size &&
		a.SHA256 == b.SHA256 && a.receiptFormat(b).MD5 == b.MD5
}

// finishMTime moves the original inode to the private journal directory,
// changes its time, and publishes it with NOREPLACE. A protected independent
// body is retained just as for replace/delete: an already-open outside writer
// can continue writing to an inode even after it has been renamed. We never
// overwrite a competing destination, and uncertain states remain for review.
func (c *ObjectCatalog) finishMTime(ctx context.Context, w objectWork) (ObjectMutationReceipt, error) {
	var empty ObjectMutationReceipt
	if w.Before == nil || w.Request.MTimeNS == nil || w.Before.Observation.Kind != "file" {
		return empty, c.review(ctx, w)
	}
	if e := c.checkParent(w.SourceParent); e != nil {
		return empty, e
	}
	if e := c.checkParent(w.DestinationParent); e != nil {
		return empty, e
	}
	current, e := c.record(ctx, w.Request.ObjectID)
	if e != nil {
		return empty, e
	}
	if current.Deleted || current.Revision != w.Request.ExpectedRevision {
		return empty, c.review(ctx, w)
	}
	before, target := w.Before.Observation, *w.Request.MTimeNS
	staged, stageErr := observeEntry(ctx, c.stage, w.OldName, before.Path, c.max)
	found, foundErr := c.observe(ctx, w.Destination)
	if stageErr != nil && !errors.Is(stageErr, os.ErrNotExist) {
		return empty, stageErr
	}
	if foundErr != nil && !errors.Is(foundErr, os.ErrNotExist) {
		return empty, foundErr
	}
	if stageErr == nil && foundErr == nil {
		return empty, ErrOccupied
	}
	if errors.Is(stageErr, os.ErrNotExist) && foundErr == nil {
		if w.Staged != nil {
			if !sameMTimeBody(found, *w.Staged) || found.MTime != target {
				return empty, c.review(ctx, w)
			}
			if e = c.uniqueName(w.Destination, true); e != nil {
				return empty, c.review(ctx, w)
			}
			return c.commitWork(ctx, w, found)
		}
		// No published stage was journaled. The old object must still be
		// exactly the baseline, including ctime, before any new action.
		if _, e = c.check(ctx, *w.Before); e != nil {
			return empty, e
		}
		if before.MTime == target {
			return c.commitWork(ctx, w, found)
		}
		source, name, err := c.parent(before.Path)
		if err != nil {
			return empty, err
		}
		defer source.Close()
		if err = unix.Renameat2(int(source.Fd()), name, int(c.stage.Fd()), w.OldName, unix.RENAME_NOREPLACE); err != nil {
			return empty, err
		}
		if err = source.Sync(); err != nil {
			return empty, err
		}
		if err = c.stage.Sync(); err != nil {
			return empty, err
		}
		staged, stageErr = observeEntry(ctx, c.stage, w.OldName, before.Path, c.max)
	}
	if stageErr != nil {
		return empty, c.review(ctx, w)
	}
	if !sameMTimeBody(staged, before) {
		return empty, c.review(ctx, w)
	}
	if w.Staged != nil {
		if staged != *w.Staged || staged.MTime != target {
			return empty, c.review(ctx, w)
		}
	} else {
		if staged.MTime != before.MTime && staged.MTime != target {
			return empty, c.review(ctx, w)
		}
		if staged.MTime != target {
			times := []unix.Timespec{{Nsec: unix.UTIME_OMIT}, unix.NsecToTimespec(target)}
			if e = unix.UtimesNanoAt(int(c.stage.Fd()), w.OldName, times, unix.AT_SYMLINK_NOFOLLOW); e != nil {
				return empty, e
			}
			fd, err := unix.Openat(int(c.stage.Fd()), w.OldName, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
			if err != nil {
				return empty, err
			}
			f := os.NewFile(uintptr(fd), "mtime-staged-object")
			err = f.Sync()
			f.Close()
			if err != nil {
				return empty, err
			}
			staged, e = observeEntry(ctx, c.stage, w.OldName, before.Path, c.max)
			if e != nil || !sameMTimeBody(staged, before) || staged.MTime != target {
				return empty, c.review(ctx, w)
			}
		}
		w.Staged = &staged
		payload, err := json.Marshal(w)
		if err != nil {
			return empty, err
		}
		result, err := c.db.ExecContext(ctx, "UPDATE mutations SET payload=? WHERE client=? AND operation=? AND state='prepared'", string(payload), w.Request.Client, w.Request.Operation)
		if err != nil {
			return empty, err
		}
		if n, err := result.RowsAffected(); err != nil || n != 1 {
			return empty, ErrRecoveryNeedsReview
		}
	}
	if e = c.checkParent(w.DestinationParent); e != nil {
		return empty, e
	}
	dest, name, e := c.parent(w.Destination)
	if e != nil {
		return empty, e
	}
	defer dest.Close()
	if e = unix.Renameat2(int(c.stage.Fd()), w.OldName, int(dest.Fd()), name, unix.RENAME_NOREPLACE); e != nil {
		if errors.Is(e, unix.EEXIST) {
			return empty, ErrOccupied
		}
		return empty, e
	}
	if e = c.stage.Sync(); e != nil {
		return empty, e
	}
	if e = dest.Sync(); e != nil {
		return empty, e
	}
	found, e = c.observe(ctx, w.Destination)
	if e != nil || !sameMTimeBody(found, staged) || found.MTime != target {
		return empty, c.review(ctx, w)
	}
	if e = c.uniqueName(w.Destination, true); e != nil {
		return empty, c.review(ctx, w)
	}
	return c.commitWork(ctx, w, found)
}
