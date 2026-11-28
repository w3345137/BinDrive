//go:build linux

package syncledger

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"golang.org/x/sys/unix"
	"io"
	"math"
	"os"
)

const ownershipAttribute = "user.bindrive.operation"

var ErrRecoveryNeedsReview = errors.New("uploaded bytes may exist; current ownership needs independent confirmation")

type stageRecord struct {
	name, token, state                                   string
	dev, ino, size, stageDev, stageIno, destDev, destIno int64
}

func privateDirectory(f *os.File) (unix.Stat_t, error) {
	var st unix.Stat_t
	if f == nil {
		return st, errors.New("missing directory")
	}
	if err := unix.Fstat(int(f.Fd()), &st); err != nil {
		return st, err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFDIR || st.Uid != uint32(os.Geteuid()) || st.Mode&0077 != 0 {
		return st, errors.New("stage directory is not private and owned")
	}
	return st, nil
}
func targetDirectory(f *os.File) (unix.Stat_t, error) {
	var st unix.Stat_t
	if f == nil {
		return st, errors.New("missing directory")
	}
	if err := unix.Fstat(int(f.Fd()), &st); err != nil {
		return st, err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFDIR {
		return st, errors.New("target is not a directory")
	}
	return st, nil
}
func randomHex() (string, error) {
	var b [32]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(b[:]), nil
}

// Lock files are retained; no existing object is truncated or removed.
func operationLock(dir *os.File, r Request) (*os.File, error) {
	return operationLockMode(dir, r, unix.LOCK_EX)
}
func operationLockMode(dir *os.File, r Request, mode int) (*os.File, error) {
	if mode != unix.LOCK_EX && mode != unix.LOCK_SH {
		return nil, ErrConflict
	}
	if _, err := privateDirectory(dir); err != nil {
		return nil, err
	}
	sum := sha256.Sum256([]byte(r.Scope + "\x00" + r.Client + "\x00" + r.Operation))
	name := ".lock-" + hex.EncodeToString(sum[:])
	fd, err := unix.Openat(int(dir.Fd()), name, unix.O_RDWR|unix.O_CREAT|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return nil, err
	}
	file := os.NewFile(uintptr(fd), "operation-lock")
	var st unix.Stat_t
	if err = unix.Fstat(fd, &st); err != nil || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 || st.Uid != uint32(os.Geteuid()) || st.Mode&0077 != 0 {
		file.Close()
		return nil, errors.New("invalid operation lock")
	}
	if err = unix.Flock(fd, mode|unix.LOCK_NB); err != nil {
		file.Close()
		if errors.Is(err, unix.EWOULDBLOCK) {
			return nil, ErrInFlight
		}
		return nil, err
	}
	return file, nil
}
func readStage(ctx context.Context, db *sql.DB, r Request) (stageRecord, error) {
	var s stageRecord
	err := db.QueryRowContext(ctx, `SELECT stage_name,token,dev,ino,size,stage_dev,stage_ino,dest_dev,dest_ino,state FROM publication_stages WHERE scope=? AND client=? AND operation=?`, r.Scope, r.Client, r.Operation).Scan(&s.name, &s.token, &s.dev, &s.ino, &s.size, &s.stageDev, &s.stageIno, &s.destDev, &s.destIno, &s.state)
	return s, err
}
func checkDirs(s stageRecord, stage, dest unix.Stat_t) error {
	if s.stageDev != int64(stage.Dev) || s.stageIno != int64(stage.Ino) || s.destDev != int64(dest.Dev) || s.destIno != int64(dest.Ino) {
		return ErrUncertain
	}
	return nil
}

// Only newly created files in an owned private staging directory are written.
// Caller must authenticate/resolve the stable parent ID and descriptor.
func (l *Ledger) StageCreate(ctx context.Context, r Request, authorizedParent string, stageDir, destDir *os.File, body io.Reader, maxBytes int64) (string, error) {
	if !valid(r) || r.Kind != "" {
		return "", errors.New("invalid request")
	}
	if r.Scope != l.scope {
		return "", ErrScope
	}
	if authorizedParent != r.Parent || body == nil || maxBytes <= 0 || maxBytes == math.MaxInt64 {
		return "", errors.New("invalid parent or size bound")
	}
	lock, err := operationLock(stageDir, r)
	if err != nil {
		return "", err
	}
	defer lock.Close()
	stageStat, err := privateDirectory(stageDir)
	if err != nil {
		return "", err
	}
	destStat, err := targetDirectory(destDir)
	if err != nil {
		return "", err
	}
	receipt, err := l.Prepare(ctx, r)
	if err != nil {
		return "", err
	}
	if receipt.State != "prepared" {
		return "", ErrConflict
	}
	existing, err := readStage(ctx, l.db, r)
	if err == nil {
		if e := checkDirs(existing, stageStat, destStat); e != nil {
			return "", e
		}
		return existing.name, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return "", err
	}
	nonce, err := randomHex()
	if err != nil {
		return "", err
	}
	name := ".payload-" + nonce
	fd, err := unix.Openat(int(stageDir.Fd()), name, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return "", err
	}
	f := os.NewFile(uintptr(fd), "private-stage")
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(f, h), io.LimitReader(body, maxBytes+1))
	if err != nil {
		return "", err
	}
	if n > maxBytes || hex.EncodeToString(h.Sum(nil)) != r.ContentSHA256 {
		return "", errors.New("content size or digest does not match; staging file retained")
	}
	if err = unix.Fsetxattr(fd, ownershipAttribute, []byte(nonce), 0); err != nil {
		return "", fmt.Errorf("ownership marker unavailable: %w", err)
	}
	if err = unix.Fsync(fd); err != nil {
		return "", err
	}
	if err = unix.Fsync(int(stageDir.Fd())); err != nil {
		return "", err
	}
	var st unix.Stat_t
	if err = unix.Fstat(fd, &st); err != nil {
		return "", err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 || st.Uid != uint32(os.Geteuid()) || st.Size != n {
		return "", ErrUncertain
	}
	_, err = l.db.ExecContext(ctx, `INSERT INTO publication_stages VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)`, r.Scope, r.Client, r.Operation, name, nonce, int64(st.Dev), int64(st.Ino), st.Size, int64(stageStat.Dev), int64(stageStat.Ino), int64(destStat.Dev), int64(destStat.Ino), "staged")
	if err != nil {
		return "", err
	}
	return name, nil
}
func currentStageMatches(destDir *os.File, name string, s stageRecord, expected string) (bool, error) {
	fd, err := unix.Openat(int(destDir.Fd()), name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		if errors.Is(err, unix.ENOENT) {
			return false, nil
		}
		return false, err
	}
	f := os.NewFile(uintptr(fd), "published")
	defer f.Close()
	var a, b, entry unix.Stat_t
	if err = unix.Fstat(fd, &a); err != nil {
		return false, err
	}
	if a.Mode&unix.S_IFMT != unix.S_IFREG || a.Nlink != 1 || a.Uid != uint32(os.Geteuid()) || int64(a.Dev) != s.dev || int64(a.Ino) != s.ino || a.Size != s.size {
		return false, nil
	}
	marker := make([]byte, 128)
	n, err := unix.Fgetxattr(fd, ownershipAttribute, marker)
	if err != nil || n < 0 || n > len(marker) || string(marker[:n]) != s.token {
		return false, nil
	}
	h := sha256.New()
	if _, err = io.Copy(h, f); err != nil {
		return false, err
	}
	if err = unix.Fstat(fd, &b); err != nil {
		return false, err
	}
	if a.Dev != b.Dev || a.Ino != b.Ino || a.Size != b.Size || a.Mtim != b.Mtim || a.Ctim != b.Ctim || hex.EncodeToString(h.Sum(nil)) != expected {
		return false, nil
	}
	if err = unix.Fstatat(int(destDir.Fd()), name, &entry, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		return false, err
	}
	return entry.Dev == b.Dev && entry.Ino == b.Ino && entry.Size == b.Size && entry.Mtim == b.Mtim && entry.Ctim == b.Ctim, nil
}

// VerifyCommitted never creates a claim, lock, file or receipt. A historic
// receipt is returned only when the full request and current file still match.
func (l *Ledger) VerifyCommitted(ctx context.Context, r Request, authorizedParent string, stageDir, destDir *os.File) (PublicationEvidence, error) {
	if !valid(r) || r.Kind != "" {
		return PublicationEvidence{}, errors.New("invalid request")
	}
	if r.Scope != l.scope {
		return PublicationEvidence{}, ErrScope
	}
	if r.Parent != authorizedParent {
		return PublicationEvidence{}, ErrConflict
	}
	payload, err := json.Marshal(r)
	if err != nil {
		return PublicationEvidence{}, err
	}
	sum := sha256.Sum256(payload)
	var digest, operationState string
	err = l.db.QueryRowContext(ctx, `SELECT digest,state FROM operations WHERE scope=? AND client=? AND operation=?`, r.Scope, r.Client, r.Operation).Scan(&digest, &operationState)
	if errors.Is(err, sql.ErrNoRows) {
		return PublicationEvidence{}, ErrUnknownOperation
	}
	if err != nil {
		return PublicationEvidence{}, err
	}
	if digest != hex.EncodeToString(sum[:]) {
		return PublicationEvidence{}, ErrConflict
	}
	if operationState != "committed" {
		return PublicationEvidence{}, ErrInFlight
	}
	s, err := readStage(ctx, l.db, r)
	if err != nil {
		return PublicationEvidence{}, ErrUncertain
	}
	if s.state != "committed" {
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
	ok, err := currentStageMatches(destDir, r.Name, s, r.ContentSHA256)
	if err != nil {
		return PublicationEvidence{}, err
	}
	if !ok {
		return PublicationEvidence{}, ErrUncertain
	}
	return PublicationEvidence{Device: uint64(s.dev), Inode: uint64(s.ino), Size: s.size, SHA256: r.ContentSHA256}, nil
}

// Recovery observes an interrupted rename but does not grant ownership or mutation rights.
func (l *Ledger) PublishStaged(ctx context.Context, r Request, authorizedParent string, stageDir, destDir *os.File) (PublicationEvidence, error) {
	return l.publishStaged(ctx, r, authorizedParent, stageDir, destDir, nil, nil)
}
func (l *Ledger) PublishStagedChecked(ctx context.Context, r Request, authorizedParent string, stageDir, destDir *os.File, guard func() error) (PublicationEvidence, error) {
	if guard == nil {
		return PublicationEvidence{}, errors.New("missing parent guard")
	}
	return l.publishStaged(ctx, r, authorizedParent, stageDir, destDir, guard, nil)
}
func (l *Ledger) publishStaged(ctx context.Context, r Request, authorizedParent string, stageDir, destDir *os.File, guard func() error, afterRename func()) (PublicationEvidence, error) {
	if !valid(r) || r.Kind != "" {
		return PublicationEvidence{}, errors.New("invalid request")
	}
	if r.Scope != l.scope {
		return PublicationEvidence{}, ErrScope
	}
	if authorizedParent != r.Parent {
		return PublicationEvidence{}, ErrConflict
	}
	lock, err := operationLock(stageDir, r)
	if err != nil {
		return PublicationEvidence{}, err
	}
	defer lock.Close()
	stageStat, err := privateDirectory(stageDir)
	if err != nil {
		return PublicationEvidence{}, err
	}
	destStat, err := targetDirectory(destDir)
	if err != nil {
		return PublicationEvidence{}, err
	}
	receipt, err := l.Prepare(ctx, r)
	if err != nil {
		return PublicationEvidence{}, err
	}
	s, err := readStage(ctx, l.db, r)
	if err != nil {
		return PublicationEvidence{}, err
	}
	if err = checkDirs(s, stageStat, destStat); err != nil {
		return PublicationEvidence{}, err
	}
	if s.state == "committed" {
		if receipt.State != "committed" {
			return PublicationEvidence{}, ErrUncertain
		}
		ok, e := currentStageMatches(destDir, r.Name, s, r.ContentSHA256)
		if e != nil {
			return PublicationEvidence{}, e
		}
		if !ok {
			return PublicationEvidence{}, ErrUncertain
		}
		if guard != nil && guard() != nil {
			return PublicationEvidence{}, ErrUncertain
		}
		return PublicationEvidence{Device: uint64(s.dev), Inode: uint64(s.ino), Size: s.size, SHA256: r.ContentSHA256}, nil
	}
	if receipt.State != "prepared" || s.state != "staged" {
		return PublicationEvidence{}, ErrUncertain
	}
	var local unix.Stat_t
	err = unix.Fstatat(int(stageDir.Fd()), s.name, &local, unix.AT_SYMLINK_NOFOLLOW)
	if errors.Is(err, unix.ENOENT) {
		ok, e := currentStageMatches(destDir, r.Name, s, r.ContentSHA256)
		if e != nil {
			return PublicationEvidence{}, e
		}
		if ok {
			return PublicationEvidence{}, ErrRecoveryNeedsReview
		}
		return PublicationEvidence{}, ErrUncertain
	}
	if err != nil || int64(local.Dev) != s.dev || int64(local.Ino) != s.ino || local.Size != s.size {
		return PublicationEvidence{}, ErrUncertain
	}
	stagedOK, err := currentStageMatches(stageDir, s.name, s, r.ContentSHA256)
	if err != nil || !stagedOK {
		return PublicationEvidence{}, ErrUncertain
	}
	if guard != nil && guard() != nil {
		return PublicationEvidence{}, ErrUncertain
	}
	result, err := PublishNew(stageDir, destDir, s.name, r.Name, r.ContentSHA256)
	if err != nil {
		return PublicationEvidence{}, err
	}
	if afterRename != nil {
		afterRename()
	}
	ok, err := currentStageMatches(destDir, r.Name, s, r.ContentSHA256)
	if err != nil || !ok {
		return PublicationEvidence{}, ErrUncertain
	}
	if guard != nil && guard() != nil {
		return PublicationEvidence{}, ErrUncertain
	}
	tx, err := l.db.BeginTx(ctx, nil)
	if err != nil {
		return PublicationEvidence{}, fmt.Errorf("%w: receipt transaction: %v", ErrUncertain, err)
	}
	defer tx.Rollback()
	update, err := tx.ExecContext(ctx, `UPDATE publication_stages SET state='committed' WHERE scope=? AND client=? AND operation=? AND state='staged'`, r.Scope, r.Client, r.Operation)
	if err != nil {
		return PublicationEvidence{}, fmt.Errorf("%w: stage receipt: %v", ErrUncertain, err)
	}
	count, err := update.RowsAffected()
	if err != nil || count != 1 {
		return PublicationEvidence{}, ErrUncertain
	}
	update, err = tx.ExecContext(ctx, `UPDATE operations SET state='committed' WHERE scope=? AND client=? AND operation=? AND state='prepared'`, r.Scope, r.Client, r.Operation)
	if err != nil {
		return PublicationEvidence{}, fmt.Errorf("%w: operation receipt: %v", ErrUncertain, err)
	}
	count, err = update.RowsAffected()
	if err != nil || count != 1 {
		return PublicationEvidence{}, ErrUncertain
	}
	if err = tx.Commit(); err != nil {
		return PublicationEvidence{}, fmt.Errorf("%w: receipt commit: %v", ErrUncertain, err)
	}
	return result, nil
}
