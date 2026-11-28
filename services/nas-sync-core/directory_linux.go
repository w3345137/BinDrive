//go:build linux

package syncledger

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"

	"golang.org/x/sys/unix"
)

type DirectoryEvidence struct {
	Operation     string `json:"operation"`
	RequestDigest string `json:"request_digest"`
	ObjectID      string `json:"object_id"`
	Revision      string `json:"revision"`
	Kind          string `json:"kind"`
	Device        uint64 `json:"device"`
	Inode         uint64 `json:"inode"`
}

// Directory revisions identify this creation, not an immutable child listing.
// Child writes must not invalidate the positive identity of their parent.
func directoryEvidence(r Request, s stageRecord) DirectoryEvidence {
	payload, _ := json.Marshal(r)
	digest := sha256.Sum256(payload)
	revision := sha256.Sum256([]byte("directory-create\x00" + s.token))
	return DirectoryEvidence{r.Operation, hex.EncodeToString(digest[:]), ObjectID(r), hex.EncodeToString(revision[:]), "directory", uint64(s.dev), uint64(s.ino)}
}

func directoryMatches(dir *os.File, name string, s stageRecord) bool {
	fd, err := unix.Openat(int(dir.Fd()), name, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return false
	}
	defer unix.Close(fd)
	var st, entry unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Mode&unix.S_IFMT != unix.S_IFDIR || st.Uid != uint32(os.Geteuid()) ||
		int64(st.Dev) != s.dev || int64(st.Ino) != s.ino {
		return false
	}
	token := make([]byte, 65)
	n, err := unix.Fgetxattr(fd, ownershipAttribute, token)
	if err != nil || string(token[:n]) != s.token {
		return false
	}
	return unix.Fstatat(int(dir.Fd()), name, &entry, unix.AT_SYMLINK_NOFOLLOW) == nil &&
		entry.Mode&unix.S_IFMT == unix.S_IFDIR && entry.Dev == st.Dev && entry.Ino == st.Ino
}

func (l *Ledger) validateDirectory(r Request, parent string, guard func() error) error {
	if err := l.ValidateRequest(r); err != nil {
		return err
	}
	if r.Kind != "directory" || r.Parent != parent || guard == nil {
		return ErrConflict
	}
	return guard()
}

// Creates only a new directory, never adopts a same-name object. Publication is
// same-filesystem RENAME_NOREPLACE after durable staging identity and marker.
func (l *Ledger) CreateDirectory(ctx context.Context, r Request, parent string, stageDir, destDir *os.File, guard func() error) (DirectoryEvidence, error) {
	return l.createDirectory(ctx, r, parent, stageDir, destDir, guard, nil)
}

func (l *Ledger) createDirectory(ctx context.Context, r Request, parent string, stageDir, destDir *os.File, guard func() error, afterRename func()) (DirectoryEvidence, error) {
	if err := l.validateDirectory(r, parent, guard); err != nil {
		return DirectoryEvidence{}, err
	}
	if err := ctx.Err(); err != nil {
		return DirectoryEvidence{}, err
	}
	lock, err := operationLock(stageDir, r)
	if err != nil {
		return DirectoryEvidence{}, err
	}
	defer lock.Close()
	stage, err := privateDirectory(stageDir)
	if err != nil {
		return DirectoryEvidence{}, err
	}
	dest, err := targetDirectory(destDir)
	if err != nil {
		return DirectoryEvidence{}, err
	}
	if stage.Dev != dest.Dev {
		return DirectoryEvidence{}, ErrConflict
	}
	receipt, err := l.Prepare(ctx, r)
	if err != nil {
		return DirectoryEvidence{}, err
	}
	s, err := readStage(ctx, l.db, r)
	if errors.Is(err, sql.ErrNoRows) && receipt.State == "prepared" {
		token, e := randomHex()
		if e != nil {
			return DirectoryEvidence{}, e
		}
		name := ".directory-" + token
		if e = unix.Mkdirat(int(stageDir.Fd()), name, 0700); e != nil {
			return DirectoryEvidence{}, e
		}
		fd, e := unix.Openat(int(stageDir.Fd()), name, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		if e != nil {
			return DirectoryEvidence{}, e
		}
		defer unix.Close(fd)
		if e = unix.Fsetxattr(fd, ownershipAttribute, []byte(token), unix.XATTR_CREATE); e != nil {
			return DirectoryEvidence{}, e
		}
		if e = unix.Fsync(fd); e != nil {
			return DirectoryEvidence{}, e
		}
		if e = unix.Fsync(int(stageDir.Fd())); e != nil {
			return DirectoryEvidence{}, e
		}
		var st unix.Stat_t
		if e = unix.Fstat(fd, &st); e != nil {
			return DirectoryEvidence{}, e
		}
		s = stageRecord{name: name, token: token, state: "staged", dev: int64(st.Dev), ino: int64(st.Ino),
			size: 0, stageDev: int64(stage.Dev), stageIno: int64(stage.Ino), destDev: int64(dest.Dev), destIno: int64(dest.Ino)}
		_, err = l.db.ExecContext(ctx, `INSERT INTO publication_stages VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)`,
			r.Scope, r.Client, r.Operation, s.name, s.token, s.dev, s.ino, s.size, s.stageDev, s.stageIno, s.destDev, s.destIno, s.state)
	}
	if err != nil {
		return DirectoryEvidence{}, err
	}
	if err = checkDirs(s, stage, dest); err != nil {
		return DirectoryEvidence{}, err
	}
	if receipt.State == "committed" {
		return l.directoryReceipt(ctx, r, receipt, s, stageDir, destDir, guard)
	}
	if receipt.State != "prepared" || s.state != "staged" {
		return DirectoryEvidence{}, ErrUncertain
	}
	var existing unix.Stat_t
	err = unix.Fstatat(int(stageDir.Fd()), s.name, &existing, unix.AT_SYMLINK_NOFOLLOW)
	if errors.Is(err, unix.ENOENT) {
		// A durable marker/identity at the requested destination can finish the
		// interrupted receipt. No new directory is made in this branch.
		return l.directoryReceipt(ctx, r, receipt, s, stageDir, destDir, guard)
	}
	if err != nil || !directoryMatches(stageDir, s.name, s) {
		return DirectoryEvidence{}, ErrUncertain
	}
	if err = ctx.Err(); err != nil {
		return DirectoryEvidence{}, err
	}
	if guard() != nil {
		return DirectoryEvidence{}, ErrUncertain
	}
	if err = unix.Renameat2(int(stageDir.Fd()), s.name, int(destDir.Fd()), r.Name, unix.RENAME_NOREPLACE); err != nil {
		if errors.Is(err, unix.EEXIST) || errors.Is(err, unix.ENOTEMPTY) {
			return DirectoryEvidence{}, ErrOccupied
		}
		return DirectoryEvidence{}, err
	}
	if afterRename != nil {
		afterRename()
	}
	return l.directoryReceipt(ctx, r, receipt, s, stageDir, destDir, guard)
}

// Status never creates a namespace object. It may finish a receipt for an
// interrupted rename only using the already-persisted operation/stage identity.
func (l *Ledger) DirectoryStatus(ctx context.Context, r Request, parent string, stageDir, destDir *os.File, guard func() error) (DirectoryEvidence, error) {
	if err := l.validateDirectory(r, parent, guard); err != nil {
		return DirectoryEvidence{}, err
	}
	receipt, err := l.Lookup(ctx, r.Scope, r.Client, r.Operation)
	if err != nil {
		return DirectoryEvidence{}, err
	}
	payload, _ := json.Marshal(r)
	digest := sha256.Sum256(payload)
	if receipt.RequestDigest != hex.EncodeToString(digest[:]) {
		return DirectoryEvidence{}, ErrConflict
	}
	lock, err := operationLock(stageDir, r)
	if err != nil {
		return DirectoryEvidence{}, err
	}
	defer lock.Close()
	// Reread after obtaining the operation lock.
	receipt, err = l.Lookup(ctx, r.Scope, r.Client, r.Operation)
	if err != nil {
		return DirectoryEvidence{}, err
	}
	s, err := readStage(ctx, l.db, r)
	if errors.Is(err, sql.ErrNoRows) {
		return DirectoryEvidence{}, ErrInFlight
	}
	if err != nil {
		return DirectoryEvidence{}, err
	}
	stage, err := privateDirectory(stageDir)
	if err != nil {
		return DirectoryEvidence{}, err
	}
	dest, err := targetDirectory(destDir)
	if err != nil {
		return DirectoryEvidence{}, err
	}
	if err = checkDirs(s, stage, dest); err != nil {
		return DirectoryEvidence{}, err
	}
	return l.directoryReceipt(ctx, r, receipt, s, stageDir, destDir, guard)
}

func (l *Ledger) directoryReceipt(ctx context.Context, r Request, receipt Receipt, s stageRecord, stageDir, destDir *os.File, guard func() error) (DirectoryEvidence, error) {
	if receipt.State != "committed" && receipt.State != "prepared" {
		return DirectoryEvidence{}, ErrUncertain
	}
	if receipt.State == "prepared" {
		var info unix.Stat_t
		err := unix.Fstatat(int(stageDir.Fd()), s.name, &info, unix.AT_SYMLINK_NOFOLLOW)
		if err == nil {
			return DirectoryEvidence{}, ErrInFlight
		}
		if !errors.Is(err, unix.ENOENT) || s.state != "staged" {
			return DirectoryEvidence{}, ErrUncertain
		}
	} else if s.state != "committed" {
		return DirectoryEvidence{}, ErrUncertain
	}
	if !directoryMatches(destDir, r.Name, s) || guard() != nil {
		return DirectoryEvidence{}, ErrUncertain
	}
	if receipt.State == "prepared" {
		if unix.Fsync(int(stageDir.Fd())) != nil || unix.Fsync(int(destDir.Fd())) != nil {
			return DirectoryEvidence{}, ErrUncertain
		}
		tx, err := l.db.BeginTx(ctx, nil)
		if err != nil {
			return DirectoryEvidence{}, err
		}
		defer tx.Rollback()
		for _, q := range []string{
			`UPDATE operations SET state='committed' WHERE scope=? AND client=? AND operation=? AND state='prepared'`,
			`UPDATE publication_stages SET state='committed' WHERE scope=? AND client=? AND operation=? AND state='staged'`,
		} {
			result, e := tx.ExecContext(ctx, q, r.Scope, r.Client, r.Operation)
			if e != nil {
				return DirectoryEvidence{}, e
			}
			n, e := result.RowsAffected()
			if e != nil || n != 1 {
				return DirectoryEvidence{}, ErrUncertain
			}
		}
		if !directoryMatches(destDir, r.Name, s) || guard() != nil {
			return DirectoryEvidence{}, ErrUncertain
		}
		if err = tx.Commit(); err != nil {
			return DirectoryEvidence{}, err
		}
	}
	return directoryEvidence(r, s), nil
}
