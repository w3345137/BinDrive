//go:build linux

package syncledger

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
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
		// One stable private name per operation and source revision. A crash
		// after copying but before journaling must not make a second copy.
		digest, err := objectDigest(struct {
			Request ObjectMutation
			Source  ObjectRecord
		}{w.Request, record})
		if err != nil {
			return err
		}
		protectedName := "v2-protected-" + digest
		if err = c.checkMutationSource(ctx, record); err != nil {
			return err
		}
		if err = c.ensureProtection(ctx, record, protectedName); err != nil {
			return err
		}
		snapshot, err := observeEntry(ctx, c.stage, protectedName, record.Observation.Path, c.max)
		if err != nil {
			return err
		}
		if !record.Observation.matchesBody(snapshot.SHA256, snapshot.MD5, snapshot.Size) || (snapshot.Device == record.Observation.Device && snapshot.Inode == record.Observation.Inode) {
			return ErrConflict
		}
		if err = c.checkMutationSource(ctx, record); err != nil {
			return err
		}
		w.Protected = append(w.Protected, objectProtection{record.ID, protectedName, snapshot})
	}
	return c.stage.Sync()
}

// Only unpublished, operation-specific scratch files may be retired. Published
// protection is immutable, even if its bytes fail verification on the next run.
func (c *ObjectCatalog) ensureProtection(ctx context.Context, record ObjectRecord, name string) error {
	stage := int(c.stage.Fd())
	var entry unix.Stat_t
	if err := unix.Fstatat(stage, name, &entry, unix.AT_SYMLINK_NOFOLLOW); err == nil {
		if entry.Mode&unix.S_IFMT != unix.S_IFREG || entry.Mode&0222 != 0 || entry.Nlink != 1 {
			return ErrConflict
		}
		return nil
	} else if !errors.Is(err, unix.ENOENT) {
		return err
	}
	parent, leaf, err := c.parent(record.Observation.Path)
	if err != nil {
		return err
	}
	fd, err := unix.Openat(int(parent.Fd()), leaf, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	parent.Close()
	if err != nil {
		return err
	}
	source := os.NewFile(uintptr(fd), "baseline-protection-source")
	defer source.Close()
	var stat unix.Stat_t
	if unix.Fstat(fd, &stat) != nil || stat.Mode&unix.S_IFMT != unix.S_IFREG || stat.Nlink != 1 || uint64(stat.Dev) != record.Observation.Device || stat.Ino != record.Observation.Inode {
		return ErrConflict
	}
	// The operation stripe is held through publication. No journal, past or
	// present, refers to a .copying path. Never unlink an alias or a foreign file.
	temporary := name + ".copying"
	if unix.Fstatat(stage, temporary, &entry, unix.AT_SYMLINK_NOFOLLOW) == nil && entry.Uid == uint32(os.Geteuid()) {
		c.removeUnpreparedStage(temporary, entry)
	}
	out, err := unix.Openat(stage, temporary, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return err
	}
	destination := os.NewFile(uintptr(out), "baseline-protection-copy")
	defer destination.Close()
	if err = unix.Fstat(out, &entry); err != nil {
		return err
	}
	published := false
	defer func() {
		if !published {
			c.removeUnpreparedStage(temporary, entry)
		}
	}()
	digest := sha256.New()
	count, err := io.Copy(io.MultiWriter(destination, digest), io.LimitReader(contextBodyReader{ctx: ctx, body: source}, record.Observation.Size+1))
	if err != nil {
		return err
	}
	if count != record.Observation.Size || hex.EncodeToString(digest.Sum(nil)) != record.Observation.SHA256 {
		return ErrConflict
	}
	if err = destination.Chmod(0400); err != nil {
		return err
	}
	if err = destination.Sync(); err != nil {
		return err
	}
	if err = unix.Renameat2(stage, temporary, stage, name, unix.RENAME_NOREPLACE); err != nil {
		return err
	}
	published = true
	return nil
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
