//go:build linux

package syncledger

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"

	"golang.org/x/sys/unix"
)

// SnapshotCommitted returns an unlinked private copy, never a live business
// path. The caller owns the descriptor. No newer bytes can be labelled with an
// old receipt during HTTP streaming; the client must also verify size/hash.
func (l *Ledger) SnapshotCommitted(ctx context.Context, r Request, parent, revision string, stageDir, destDir *os.File, max int64, guard func() error) (*os.File, FileEvidence, error) {
	if guard == nil || guard() != nil || max <= 0 {
		return nil, FileEvidence{}, ErrUncertain
	}
	if err := l.ValidateRequest(r); err != nil {
		return nil, FileEvidence{}, err
	}
	lock, err := operationLock(stageDir, r)
	if err != nil {
		return nil, FileEvidence{}, err
	}
	defer lock.Close()
	ev, err := l.VerifyCommitted(ctx, r, parent, stageDir, destDir)
	if err != nil {
		return nil, FileEvidence{}, err
	}
	proof, err := l.CommittedFileEvidence(ctx, r, ev)
	if err != nil {
		return nil, FileEvidence{}, err
	}
	if revision != proof.Revision || ev.Size > max {
		return nil, FileEvidence{}, ErrConflict
	}
	fd, err := unix.Openat(int(destDir.Fd()), r.Name, unix.O_RDONLY|unix.O_NONBLOCK|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, FileEvidence{}, ErrUncertain
	}
	source := os.NewFile(uintptr(fd), "committed-source")
	defer source.Close()
	var before, after, entry unix.Stat_t
	if unix.Fstat(fd, &before) != nil || before.Mode&unix.S_IFMT != unix.S_IFREG || uint64(before.Dev) != ev.Device || before.Ino != ev.Inode || before.Size != ev.Size {
		return nil, FileEvidence{}, ErrUncertain
	}
	nonce, err := randomHex()
	if err != nil {
		return nil, FileEvidence{}, err
	}
	name := ".download-" + nonce
	out, err := unix.Openat(int(stageDir.Fd()), name, unix.O_RDWR|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return nil, FileEvidence{}, err
	}
	copy := os.NewFile(uintptr(out), "private-download")
	success := false
	defer func() {
		if !success {
			copy.Close()
		}
	}()
	if err = unix.Unlinkat(int(stageDir.Fd()), name, 0); err != nil {
		return nil, FileEvidence{}, err
	}
	hash := sha256.New()
	buffer := make([]byte, 256*1024)
	var total int64
	for {
		if err = ctx.Err(); err != nil {
			return nil, FileEvidence{}, err
		}
		n, e := source.Read(buffer)
		if n > 0 {
			total += int64(n)
			if total > ev.Size {
				return nil, FileEvidence{}, ErrUncertain
			}
			if _, err = copy.Write(buffer[:n]); err != nil {
				return nil, FileEvidence{}, err
			}
			_, _ = hash.Write(buffer[:n])
		}
		if e == io.EOF {
			break
		}
		if e != nil {
			return nil, FileEvidence{}, e
		}
	}
	if unix.Fstat(fd, &after) != nil || unix.Fstatat(int(destDir.Fd()), r.Name, &entry, unix.AT_SYMLINK_NOFOLLOW) != nil ||
		before.Dev != after.Dev || before.Ino != after.Ino || before.Size != after.Size || before.Mtim != after.Mtim || before.Ctim != after.Ctim ||
		after.Dev != entry.Dev || after.Ino != entry.Ino || after.Size != entry.Size || after.Mtim != entry.Mtim || after.Ctim != entry.Ctim ||
		total != ev.Size || hex.EncodeToString(hash.Sum(nil)) != ev.SHA256 || guard() != nil {
		return nil, FileEvidence{}, ErrUncertain
	}
	if _, err = copy.Seek(0, io.SeekStart); err != nil {
		return nil, FileEvidence{}, err
	}
	success = true
	return copy, proof, nil
}
