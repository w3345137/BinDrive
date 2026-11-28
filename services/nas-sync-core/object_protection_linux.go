//go:build linux

package syncledger

import (
	"context"
	"golang.org/x/sys/unix"
	"io"
	"os"
)

type objectProtection struct {
	ObjectID string            `json:"object_id"`
	Name     string            `json:"name"`
	Snapshot ObjectObservation `json:"snapshot"`
}

// A rename does not revoke an external writer's already-open descriptor. Keep
// an independent, fsynced copy before replacing/deleting any imported file.
// The journal maps these private copies to the exact baseline tree. Never use
// an open descriptor to the evacuated original as the sole recovery copy.
func (c *ObjectCatalog) protectBefore(ctx context.Context, w *objectWork) error {
	if w.Before == nil || (w.Request.Action != "replace" && !evacuatesObject(w.Request.Action) && w.Request.Action != "set-mtime") {
		return nil
	}
	records := []ObjectRecord{*w.Before}
	if len(w.Tree) > 0 {
		records = w.Tree
	}
	for _, record := range records {
		if record.Observation.Kind != "file" {
			continue
		}
		if _, err := c.check(ctx, record); err != nil {
			return err
		}
		parent, name, err := c.parent(record.Observation.Path)
		if err != nil {
			return err
		}
		fd, err := unix.Openat(int(parent.Fd()), name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
		parent.Close()
		if err != nil {
			return err
		}
		source := os.NewFile(uintptr(fd), "baseline-protection-source")
		var stat unix.Stat_t
		err = unix.Fstat(fd, &stat)
		if err != nil || stat.Mode&unix.S_IFMT != unix.S_IFREG || stat.Nlink != 1 || uint64(stat.Dev) != record.Observation.Device || stat.Ino != record.Observation.Inode {
			source.Close()
			return ErrConflict
		}
		nonce, err := randomHex()
		if err != nil {
			source.Close()
			return err
		}
		protectedName := "v2-protected-" + nonce
		out, err := unix.Openat(int(c.stage.Fd()), protectedName, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
		if err != nil {
			source.Close()
			return err
		}
		destination := os.NewFile(uintptr(out), "baseline-protection-copy")
		count, err := io.Copy(destination, io.LimitReader(source, record.Observation.Size+1))
		source.Close()
		if err == nil {
			err = destination.Chmod(0400)
		}
		if err == nil {
			err = destination.Sync()
		}
		destination.Close()
		if err != nil {
			return err
		}
		if count != record.Observation.Size {
			return ErrConflict
		}
		snapshot, err := observeEntry(ctx, c.stage, protectedName, record.Observation.Path, c.max)
		if err != nil {
			return err
		}
		if !record.Observation.matchesBody(snapshot.SHA256, snapshot.MD5, snapshot.Size) || snapshot.Inode == record.Observation.Inode {
			return ErrConflict
		}
		if _, err = c.check(ctx, record); err != nil {
			return err
		}
		w.Protected = append(w.Protected, objectProtection{record.ID, protectedName, snapshot})
	}
	return c.stage.Sync()
}
func (c *ObjectCatalog) verifyProtection(ctx context.Context, w objectWork) error {
	if w.Before == nil || (w.Request.Action != "replace" && !evacuatesObject(w.Request.Action) && w.Request.Action != "set-mtime") {
		return nil
	}
	records := []ObjectRecord{*w.Before}
	if len(w.Tree) > 0 {
		records = w.Tree
	}
	expected := map[string]ObjectRecord{}
	for _, record := range records {
		if record.Observation.Kind == "file" {
			expected[record.ID] = record
		}
	}
	if len(expected) != len(w.Protected) {
		return ErrRecoveryNeedsReview
	}
	for _, protected := range w.Protected {
		record, ok := expected[protected.ObjectID]
		if !ok {
			return ErrRecoveryNeedsReview
		}
		delete(expected, protected.ObjectID)
		parts, err := parentParts(protected.Name)
		if err != nil || len(parts) != 1 {
			return ErrRecoveryNeedsReview
		}
		now, err := observeEntry(ctx, c.stage, protected.Name, record.Observation.Path, c.max)
		if err != nil || !sameObjectBytes(now, protected.Snapshot) || now.SHA256 != record.Observation.SHA256 || now.Size != record.Observation.Size {
			return ErrRecoveryNeedsReview
		}
	}
	return nil
}
