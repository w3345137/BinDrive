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
	record, err := c.withObjectSource(ctx, client, id, revision, func(source *os.File, expected ObjectObservation) error {
		count, digest, err := copyBody(ctx, source, snapshot, expected)
		if err == nil && (count != expected.Size || digest != expected.SHA256) {
			return ErrUncertain
		}
		return err
	})
	if err != nil {
		return nil, empty, err
	}
	if _, err = snapshot.Seek(0, io.SeekStart); err != nil {
		return nil, empty, err
	}
	success = true
	return snapshot, record, nil
}

// withObjectSource pins the inode and checks the catalog, root, parent and
// physical observation again before the caller can release verified bytes.
func (c *ObjectCatalog) withObjectSource(ctx context.Context, client, id, revision string, read func(*os.File, ObjectObservation) error) (ObjectRecord, error) {
	var empty ObjectRecord
	if !objectToken(client) || !objectHash(revision) {
		return empty, ErrConflict
	}
	if err := ctx.Err(); err != nil {
		return empty, err
	}
	record, err := c.record(ctx, id)
	if err != nil {
		return empty, err
	}
	if record.Client != client || record.Deleted || record.Revision != revision || record.Observation.Kind != "file" {
		return empty, ErrConflict
	}
	expected := record.Observation
	parent, name, err := c.parent(expected.Path)
	if err != nil {
		return empty, err
	}
	defer parent.Close()
	var parentBefore unix.Stat_t
	if err = unix.Fstat(int(parent.Fd()), &parentBefore); err != nil {
		return empty, err
	}
	fd, err := unix.Openat(int(parent.Fd()), name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return empty, err
	}
	source := os.NewFile(uintptr(fd), "object-download-source")
	defer source.Close()
	var before, after, entry unix.Stat_t
	if unix.Fstat(fd, &before) != nil || before.Mode&unix.S_IFMT != unix.S_IFREG || before.Nlink != 1 || objectStat(expected.Path, before, "file").Device != expected.Device || before.Ino != expected.Inode || before.Size != expected.Size || before.Mtim.Nano() != expected.MTime || before.Ctim.Nano() != expected.CTime {
		return empty, ErrConflict
	}
	physical, err := physicalIdentity(fd)
	if err != nil || (expected.PhysicalID != "" && physical != expected.PhysicalID) {
		return empty, ErrUncertain
	}
	if err := read(source, expected); err != nil {
		return empty, err
	}
	current, err := c.record(ctx, id)
	if err != nil || current != record {
		return empty, ErrConflict
	}
	currentPhysical, err := physicalIdentity(fd)
	if err != nil || currentPhysical != physical {
		return empty, ErrUncertain
	}
	if unix.Fstat(fd, &after) != nil || unix.Fstatat(int(parent.Fd()), name, &entry, unix.AT_SYMLINK_NOFOLLOW) != nil || before.Dev != after.Dev || before.Ino != after.Ino || before.Size != after.Size || before.Mtim != after.Mtim || before.Ctim != after.Ctim || after.Dev != entry.Dev || after.Ino != entry.Ino || after.Ctim != entry.Ctim || c.validateRoot() != nil {
		return empty, ErrUncertain
	}
	currentParent, _, err := c.parent(expected.Path)
	if err != nil {
		return empty, err
	}
	var parentAfter unix.Stat_t
	err = unix.Fstat(int(currentParent.Fd()), &parentAfter)
	currentParent.Close()
	if err != nil || parentBefore.Dev != parentAfter.Dev || parentBefore.Ino != parentAfter.Ino {
		return empty, ErrUncertain
	}
	return record, nil
}

// PreviewRange verifies the live catalog revision and pinned inode around one
// bounded positional read. Unlike a sync snapshot it does not certify unseen
// bytes. A changed source or parent invalidates the entire response.
func (c *ObjectCatalog) PreviewRange(ctx context.Context, expected ObjectRecord, start, end int64) ([]byte, error) {
	if start < 0 || end < start || end >= expected.Observation.Size || end-start >= 2<<20 {
		return nil, ErrConflict
	}
	data := make([]byte, end-start+1)
	record, err := c.withObjectSource(ctx, expected.Client, expected.ID, expected.Revision, func(source *os.File, o ObjectObservation) error {
		if o != expected.Observation {
			return ErrConflict
		}
		_, err := source.ReadAt(data, start)
		return err
	})
	if err != nil {
		return nil, err
	}
	if record != expected {
		return nil, ErrConflict
	}
	return data, nil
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
