//go:build linux

package syncledger

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"golang.org/x/sys/unix"
	"io"
	"os"
)

// SnapshotObject binds a private anonymous download to the current imported or
// committed object revision. Streaming never reads a mutable business file.
func (c *ObjectCatalog) SnapshotObject(ctx context.Context, client, id, revision string) (*os.File, ObjectRecord, error) {
	return c.snapshotObject(ctx, client, id, revision, copyObjectSnapshot)
}

// copyBody is private and injectable only for deterministic concurrency tests.
func (c *ObjectCatalog) snapshotObject(ctx context.Context, client, id, revision string,
	copyBody func(context.Context, *os.File, *os.File, ObjectObservation) (int64, string, error)) (*os.File, ObjectRecord, error) {
	var empty ObjectRecord
	if !objectToken(client) || !objectHash(revision) {
		return nil, empty, ErrConflict
	}
	if err := ctx.Err(); err != nil {
		return nil, empty, err
	}
	record, err := c.record(ctx, id)
	if err != nil {
		return nil, empty, err
	}
	if record.Client != client || record.Deleted || record.Revision != revision || record.Observation.Kind != "file" {
		return nil, empty, ErrConflict
	}
	expected := record.Observation
	parent, name, err := c.parent(expected.Path)
	if err != nil {
		return nil, empty, err
	}
	defer parent.Close()
	var parentBefore unix.Stat_t
	if err = unix.Fstat(int(parent.Fd()), &parentBefore); err != nil {
		return nil, empty, err
	}
	fd, err := unix.Openat(int(parent.Fd()), name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, empty, err
	}
	source := os.NewFile(uintptr(fd), "object-download-source")
	defer source.Close()
	var before, after, entry unix.Stat_t
	if unix.Fstat(fd, &before) != nil || before.Mode&unix.S_IFMT != unix.S_IFREG || before.Nlink != 1 || objectStat(expected.Path, before, "file").Device != expected.Device || before.Ino != expected.Inode || before.Size != expected.Size || before.Mtim.Nano() != expected.MTime || before.Ctim.Nano() != expected.CTime {
		return nil, empty, ErrConflict
	}
	physical, err := physicalIdentity(fd)
	if err != nil || (expected.PhysicalID != "" && physical != expected.PhysicalID) {
		return nil, empty, ErrUncertain
	}
	// The fd pins the source inode. This is an immutable read snapshot, not
	// a mutation: atomic catalog reads plus full before/after identity and
	// digest checks below must not wait for unrelated writer admission.

	nonce, err := randomHex()
	if err != nil {
		return nil, empty, err
	}
	temporary := ".object-download-" + nonce
	out, err := unix.Openat(int(c.stage.Fd()), temporary, unix.O_RDWR|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return nil, empty, err
	}
	snapshot := os.NewFile(uintptr(out), "private-object-download")
	success := false
	defer func() {
		if !success {
			snapshot.Close()
		}
	}()
	if err = unix.Unlinkat(int(c.stage.Fd()), temporary, 0); err != nil {
		return nil, empty, err
	}
	count, digest, err := copyBody(ctx, source, snapshot, expected)
	if err != nil {
		return nil, empty, err
	}
	current, err := c.record(ctx, id)
	if err != nil || current != record {
		return nil, empty, ErrConflict
	}
	currentPhysical, err := physicalIdentity(fd)
	if err != nil || currentPhysical != physical {
		return nil, empty, ErrUncertain
	}
	if unix.Fstat(fd, &after) != nil || unix.Fstatat(int(parent.Fd()), name, &entry, unix.AT_SYMLINK_NOFOLLOW) != nil || before.Dev != after.Dev || before.Ino != after.Ino || before.Size != after.Size || before.Mtim != after.Mtim || before.Ctim != after.Ctim || after.Dev != entry.Dev || after.Ino != entry.Ino || after.Ctim != entry.Ctim || count != expected.Size || digest != expected.SHA256 || c.validateRoot() != nil {
		return nil, empty, ErrUncertain
	}
	currentParent, _, err := c.parent(expected.Path)
	if err != nil {
		return nil, empty, err
	}
	var parentAfter unix.Stat_t
	err = unix.Fstat(int(currentParent.Fd()), &parentAfter)
	currentParent.Close()
	if err != nil || parentBefore.Dev != parentAfter.Dev || parentBefore.Ino != parentAfter.Ino {
		return nil, empty, ErrUncertain
	}
	if _, err = snapshot.Seek(0, io.SeekStart); err != nil {
		return nil, empty, err
	}
	success = true
	return snapshot, record, nil
}

func copyObjectSnapshot(ctx context.Context, source, snapshot *os.File, expected ObjectObservation) (int64, string, error) {
	var err error
	hash := sha256.New()
	buffer := make([]byte, 256*1024)
	var count int64
	for {
		if err = ctx.Err(); err != nil {
			return 0, "", err
		}
		n, readErr := source.Read(buffer)
		if n > 0 {
			count += int64(n)
			if count > expected.Size {
				return 0, "", ErrUncertain
			}
			if _, err = snapshot.Write(buffer[:n]); err != nil {
				return 0, "", err
			}
			hash.Write(buffer[:n])
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return 0, "", readErr
		}
	}

	return count, hex.EncodeToString(hash.Sum(nil)), nil
}
