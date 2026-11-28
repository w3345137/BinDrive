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

// FileStatus recovers only the receipt of our already-published staged inode.
// It never prepares a new claim, renames a file, or adopts equal bytes. A
// missing stage alone is insufficient: request digest, both directory pins,
// inode, random ownership marker and full content must all still agree.
func (l *Ledger) FileStatus(ctx context.Context, r Request, parent string, stageDir, destDir *os.File, guard func() error) (PublicationEvidence, error) {
	if err := l.ValidateRequest(r); err != nil {
		return PublicationEvidence{}, err
	}
	if r.Kind != "" || r.Parent != parent || guard == nil {
		return PublicationEvidence{}, ErrConflict
	}
	if err := guard(); err != nil {
		return PublicationEvidence{}, err
	}
	rec, err := l.Lookup(ctx, r.Scope, r.Client, r.Operation)
	if err != nil {
		return PublicationEvidence{}, err
	}
	payload, _ := json.Marshal(r)
	digest := sha256.Sum256(payload)
	if rec.RequestDigest != hex.EncodeToString(digest[:]) {
		return PublicationEvidence{}, ErrConflict
	}
	lock, err := operationLock(stageDir, r)
	if err != nil {
		return PublicationEvidence{}, err
	}
	defer lock.Close()
	rec, err = l.Lookup(ctx, r.Scope, r.Client, r.Operation)
	if err != nil {
		return PublicationEvidence{}, err
	}
	if rec.State == "committed" {
		ev, err := l.VerifyCommitted(ctx, r, parent, stageDir, destDir)
		if err != nil {
			return PublicationEvidence{}, err
		}
		if guard() != nil {
			return PublicationEvidence{}, ErrUncertain
		}
		return ev, nil
	}
	if rec.State != "prepared" {
		return PublicationEvidence{}, ErrUncertain
	}
	s, err := readStage(ctx, l.db, r)
	if errors.Is(err, sql.ErrNoRows) {
		return PublicationEvidence{}, ErrInFlight
	}
	if err != nil {
		return PublicationEvidence{}, err
	}
	if s.state != "staged" {
		return PublicationEvidence{}, ErrUncertain
	}
	stage, err := privateDirectory(stageDir)
	if err != nil {
		return PublicationEvidence{}, err
	}
	dest, err := targetDirectory(destDir)
	if err != nil {
		return PublicationEvidence{}, err
	}
	if err = checkDirs(s, stage, dest); err != nil {
		return PublicationEvidence{}, err
	}
	var info unix.Stat_t
	err = unix.Fstatat(int(stageDir.Fd()), s.name, &info, unix.AT_SYMLINK_NOFOLLOW)
	if err == nil {
		return PublicationEvidence{}, ErrInFlight
	}
	if !errors.Is(err, unix.ENOENT) {
		return PublicationEvidence{}, ErrUncertain
	}
	match, err := currentStageMatches(destDir, r.Name, s, r.ContentSHA256)
	if err != nil || !match || guard() != nil {
		return PublicationEvidence{}, ErrUncertain
	}
	// The publisher already synced the file before rename. Complete directory
	// durability before making the receipt durable in the SQLite transaction.
	if unix.Fsync(int(stageDir.Fd())) != nil || unix.Fsync(int(destDir.Fd())) != nil {
		return PublicationEvidence{}, ErrUncertain
	}
	tx, err := l.db.BeginTx(ctx, nil)
	if err != nil {
		return PublicationEvidence{}, err
	}
	defer tx.Rollback()
	for _, q := range []string{
		`UPDATE operations SET state='committed' WHERE scope=? AND client=? AND operation=? AND state='prepared'`,
		`UPDATE publication_stages SET state='committed' WHERE scope=? AND client=? AND operation=? AND state='staged'`,
	} {
		result, e := tx.ExecContext(ctx, q, r.Scope, r.Client, r.Operation)
		if e != nil {
			return PublicationEvidence{}, e
		}
		count, e := result.RowsAffected()
		if e != nil || count != 1 {
			return PublicationEvidence{}, ErrUncertain
		}
	}
	match, err = currentStageMatches(destDir, r.Name, s, r.ContentSHA256)
	if err != nil || !match || guard() != nil {
		return PublicationEvidence{}, ErrUncertain
	}
	if err = tx.Commit(); err != nil {
		return PublicationEvidence{}, err
	}
	return PublicationEvidence{Device: uint64(s.dev), Inode: uint64(s.ino), Size: s.size, SHA256: r.ContentSHA256}, nil
}
