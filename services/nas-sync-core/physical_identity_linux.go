//go:build linux

package syncledger

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"

	"golang.org/x/sys/unix"
)

// physicalIdentity reads filesystem identity without changing xattrs or ctime.
// Its scope is the validated filesystem/root, not a global logical object ID.
// Unsupported filesystems return no evidence; callers must not infer a move
// from an inode or pathname alone. No open_by_handle_at privilege is needed.
func physicalIdentity(fd int) (string, error) {
	var stat unix.Stat_t
	var fs unix.Statfs_t
	if err := unix.Fstat(fd, &stat); err != nil {
		return "", err
	}
	if err := unix.Fstatfs(fd, &fs); err != nil {
		return "", err
	}
	if stat.Mode&unix.S_IFMT != unix.S_IFREG && stat.Mode&unix.S_IFMT != unix.S_IFDIR {
		return "", ErrConflict
	}
	handle, _, err := unix.NameToHandleAt(fd, "", unix.AT_EMPTY_PATH)
	var identity string
	if err == nil && handle.Size() > 0 {
		identity = fmt.Sprintf("handle-v1:%d:%v:%d:%d:%x", fs.Type, fs.Fsid, stat.Dev, handle.Type(), handle.Bytes())
	} else {
		if err != nil && !errors.Is(err, unix.ENOSYS) && !errors.Is(err, unix.EOPNOTSUPP) && !errors.Is(err, unix.EOVERFLOW) {
			return "", err
		}
		// Linux ext4 documentation specifies this as the inode generation,
		// rather than the content version. Other filesystems may assign a
		// different meaning to this ioctl and are deliberately not accepted.
		if fs.Type != 0xef53 {
			return "", nil
		}
		// FS_IOC_GETVERSION is _IOR('v', 1, long), whose payload is int.
		// This service supports Linux arm64/amd64 (64-bit long).
		generation, e := unix.IoctlGetInt(fd, 0x80087601)
		if e != nil {
			return "", e
		}
		if uint32(generation) == 0 {
			return "", nil
		}
		identity = fmt.Sprintf("ext4-v1:%v:%d:%d:%08x", fs.Fsid, stat.Dev, stat.Ino, uint32(generation))
	}
	digest := sha256.Sum256([]byte(identity))
	return hex.EncodeToString(digest[:]), nil
}

// Old observations remain replayable byte for byte. Lack of old identity is
// never upgraded into proof of a rename; only an exact old-path observation
// may be used by the explicit baseline-upgrade operation.
func observationMatches(now, expected ObjectObservation) bool {
	if expected.PhysicalID == "" {
		now.PhysicalID = ""
	}
	return now.receiptFormat(expected) == expected
}
