//go:build linux && bindrive_trash_experimental

package syncledger

import (
	"context"
	"crypto/md5"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"

	"golang.org/x/sys/unix"
)

// SnapshotTrashFile returns an anonymous, stable snapshot of a protected
// file in the exact current trash revision. File IDs must belong to that
// journaled tree; callers cannot name a private stage path. It does not
// publish a download or grant permission to restore.
func (c *ObjectCatalog) SnapshotTrashFile(ctx context.Context, client, trashID, revision, fileID string) (*os.File, ObjectRecord, error) {
	var empty ObjectRecord
	if !objectToken(client) || !objectToken(trashID) || !objectToken(fileID) || !objectHash(revision) {
		return nil, empty, ErrConflict
	}
	lock, err := c.lockContext(ctx)
	if err != nil {
		return nil, empty, err
	}
	defer lock.Close()
	entry, work, err := c.trashObjectLocked(ctx, client, trashID, revision, true)
	if err != nil {
		return nil, empty, err
	}
	var original *ObjectRecord
	if entry.Original.ID == fileID {
		value := entry.Original
		original = &value
	}
	for _, child := range entry.Descendants {
		if child.ID == fileID {
			if original != nil {
				return nil, empty, ErrConflict
			}
			value := child
			original = &value
		}
	}
	if original == nil || original.Observation.Kind != "file" {
		return nil, empty, ErrConflict
	}
	var protection *objectProtection
	for _, item := range work.Protected {
		if item.ObjectID == fileID {
			if protection != nil {
				return nil, empty, ErrConflict
			}
			value := item
			protection = &value
		}
	}
	if protection == nil {
		return nil, empty, ErrRecoveryNeedsReview
	}
	fd, err := unix.Openat(int(c.stage.Fd()), protection.Name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, empty, err
	}
	source := os.NewFile(uintptr(fd), "protected-trash-source")
	defer source.Close()
	var before, after, atPath unix.Stat_t
	if unix.Fstat(fd, &before) != nil || before.Mode&unix.S_IFMT != unix.S_IFREG || before.Nlink != 1 ||
		uint64(before.Dev) != protection.Snapshot.Device || before.Ino != protection.Snapshot.Inode || before.Size != protection.Snapshot.Size {
		return nil, empty, ErrConflict
	}
	identity, err := physicalIdentity(fd)
	if err != nil || (protection.Snapshot.PhysicalID != "" && identity != protection.Snapshot.PhysicalID) {
		return nil, empty, ErrConflict
	}
	nonce, err := randomHex()
	if err != nil {
		return nil, empty, err
	}
	name := ".trash-download-" + nonce
	out, err := unix.Openat(int(c.stage.Fd()), name, unix.O_RDWR|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return nil, empty, err
	}
	snapshot := os.NewFile(uintptr(out), "private-trash-snapshot")
	success := false
	defer func() {
		if !success {
			snapshot.Close()
		}
	}()
	if err = unix.Unlinkat(int(c.stage.Fd()), name, 0); err != nil {
		return nil, empty, err
	}
	sha, md := sha256.New(), md5.New()
	writer := io.MultiWriter(snapshot, sha, md)
	count, err := io.Copy(writer, io.LimitReader(contextBodyReader{ctx: ctx, body: source}, original.Observation.Size+1))
	if err != nil {
		return nil, empty, err
	}
	if unix.Fstat(fd, &after) != nil || unix.Fstatat(int(c.stage.Fd()), protection.Name, &atPath, unix.AT_SYMLINK_NOFOLLOW) != nil ||
		before.Dev != after.Dev || before.Ino != after.Ino || before.Size != after.Size || before.Mtim != after.Mtim || before.Ctim != after.Ctim ||
		after.Dev != atPath.Dev || after.Ino != atPath.Ino || after.Ctim != atPath.Ctim || count != original.Observation.Size ||
		!original.Observation.matchesBody(hex.EncodeToString(sha.Sum(nil)), hex.EncodeToString(md.Sum(nil)), count) || c.validateRoot() != nil {
		return nil, empty, ErrUncertain
	}
	if _, err = snapshot.Seek(0, io.SeekStart); err != nil {
		return nil, empty, err
	}
	success = true
	return snapshot, *original, nil
}
