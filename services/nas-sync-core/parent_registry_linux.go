//go:build linux

package syncledger

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

// ParentRegistry binds administrator-verified IDs to observed directory
// identities. It cannot establish that a legacy Finder ID belongs to a path.
type ParentRegistry struct {
	db               *sql.DB
	scope            string
	root             *os.File
	rootDev, rootIno uint64
}

// OpenRegistryRoot never follows symlinks in any path component.
func OpenRegistryRoot(path string) (*os.File, error) {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return nil, ErrConflict
	}
	fd, err := unix.Open("/", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	for _, part := range strings.Split(strings.TrimPrefix(path, "/"), "/") {
		if part == "" {
			continue
		}
		next, e := unix.Openat(fd, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		unix.Close(fd)
		if e != nil {
			return nil, e
		}
		fd = next
	}
	return os.NewFile(uintptr(fd), "registry-root"), nil
}

func rootIdentity(root *os.File) (uint64, uint64, error) {
	if root == nil {
		return 0, 0, errors.New("missing root")
	}
	var st unix.Stat_t
	if err := unix.Fstat(int(root.Fd()), &st); err != nil {
		return 0, 0, err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFDIR {
		return 0, 0, errors.New("root is not a directory")
	}
	return uint64(st.Dev), uint64(st.Ino), nil
}
func registryOpen(path, scope string, root *os.File, create bool) (*ParentRegistry, error) {
	if scope == "" || len(scope) > 256 || strings.ContainsRune(scope, 0) || !utf8.ValidString(scope) {
		return nil, ErrScope
	}
	dev, ino, err := rootIdentity(root)
	if err != nil {
		return nil, err
	}
	if create {
		f, e := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if e != nil {
			return nil, e
		}
		if e = f.Sync(); e != nil {
			f.Close()
			return nil, e
		}
		if e = f.Close(); e != nil {
			return nil, e
		}
		d, e := os.Open(filepath.Dir(path))
		if e != nil {
			return nil, e
		}
		e = d.Sync()
		d.Close()
		if e != nil {
			return nil, e
		}
	}
	var st unix.Stat_t
	if err = unix.Lstat(path, &st); err != nil {
		return nil, err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 || st.Uid != uint32(os.Geteuid()) || st.Mode&0077 != 0 {
		return nil, errors.New("invalid registry file")
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	dsn := (&url.URL{Scheme: "file", Path: filepath.ToSlash(abs)}).String() + "?mode=rw"
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	fail := func(e error) (*ParentRegistry, error) { db.Close(); return nil, e }
	for _, q := range []string{"PRAGMA busy_timeout=5000"} {
		if _, err = db.Exec(q); err != nil {
			return fail(err)
		}
	}
	if create {
		tx, e := db.Begin()
		if e != nil {
			return fail(e)
		}
		_, e = tx.Exec(`CREATE TABLE identity(slot INTEGER PRIMARY KEY CHECK(slot=1),scope TEXT NOT NULL,root_dev INTEGER NOT NULL,root_ino INTEGER NOT NULL);
CREATE TABLE parents(scope TEXT NOT NULL,id TEXT NOT NULL,relative_path TEXT NOT NULL,dev INTEGER NOT NULL,ino INTEGER NOT NULL,can_write INTEGER NOT NULL CHECK(can_write IN (0,1)),PRIMARY KEY(scope,id),UNIQUE(scope,relative_path),UNIQUE(scope,dev,ino));
PRAGMA user_version=2;`)
		if e == nil {
			_, e = tx.Exec(`INSERT INTO identity VALUES(1,?,?,?)`, scope, dev, ino)
		}
		if e != nil {
			tx.Rollback()
			return fail(e)
		}
		if e = tx.Commit(); e != nil {
			return fail(e)
		}
	} else {
		var v int
		var storedScope string
		var rd, ri uint64
		if e := db.QueryRow(`PRAGMA user_version`).Scan(&v); e != nil || v != 2 {
			return fail(ErrSchema)
		}
		if e := db.QueryRow(`SELECT scope,root_dev,root_ino FROM identity WHERE slot=1`).Scan(&storedScope, &rd, &ri); e != nil || storedScope != scope || rd != dev || ri != ino {
			return fail(ErrScope)
		}
		var count int
		if e := db.QueryRow(`SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('identity','parents')`).Scan(&count); e != nil || count != 2 {
			return fail(ErrSchema)
		}
		var definition string
		if e := db.QueryRow(`SELECT sql FROM sqlite_master WHERE type='table' AND name='parents'`).Scan(&definition); e != nil || strings.Join(strings.Fields(strings.ToLower(definition)), " ") != `create table parents(scope text not null,id text not null,relative_path text not null,dev integer not null,ino integer not null,can_write integer not null check(can_write in (0,1)),primary key(scope,id),unique(scope,relative_path),unique(scope,dev,ino))` {
			return fail(ErrSchema)
		}
	}
	for _, q := range []string{"PRAGMA journal_mode=WAL", "PRAGMA synchronous=FULL"} {
		if _, err = db.Exec(q); err != nil {
			return fail(err)
		}
	}
	return &ParentRegistry{db: db, scope: scope, root: root, rootDev: dev, rootIno: ino}, nil
}
func CreateParentRegistry(path, scope string, root *os.File) (*ParentRegistry, error) {
	return registryOpen(path, scope, root, true)
}
func OpenParentRegistry(path, scope string, root *os.File) (*ParentRegistry, error) {
	return registryOpen(path, scope, root, false)
}
func (p *ParentRegistry) Close() error { return p.db.Close() }

// A newly published directory becomes a writable parent only through its
// matching durable creation receipt. Registration is replayable after a crash
// between the ledger commit and registry projection; no legacy path is adopted.
func (p *ParentRegistry) RegisterCreatedDirectory(ctx context.Context, l *Ledger, r Request, stage *os.File) (DirectoryEvidence, error) {
	if l == nil || l.scope != p.scope || r.Scope != p.scope {
		return DirectoryEvidence{}, ErrScope
	}
	parent, guard, canWrite, err := p.ResolveWithAccess(ctx, r.Parent)
	if err != nil {
		return DirectoryEvidence{}, err
	}
	defer parent.Close()
	if !canWrite {
		return DirectoryEvidence{}, ErrConflict
	}
	evidence, err := l.DirectoryStatus(ctx, r, r.Parent, stage, parent, guard)
	if err != nil {
		return DirectoryEvidence{}, err
	}
	var path string
	if err = p.db.QueryRowContext(ctx, `SELECT relative_path FROM parents WHERE scope=? AND id=? AND can_write=1`, p.scope, r.Parent).Scan(&path); err != nil {
		return DirectoryEvidence{}, err
	}
	if path != "" {
		path += "/"
	}
	path += r.Name
	if guard() != nil {
		return DirectoryEvidence{}, ErrUncertain
	}
	if err = p.BindForWrite(ctx, evidence.ObjectID, path, evidence.Device, evidence.Inode); err != nil {
		return DirectoryEvidence{}, err
	}
	// Bind verifies the current path and all subsequent uses revalidate it. The
	// final receipt also must not advertise a parent that changed during binding.
	return l.DirectoryStatus(ctx, r, r.Parent, stage, parent, guard)
}
func parentParts(path string) ([]string, error) {
	if path == "" {
		return nil, nil
	}
	if len(path) > 4096 || !utf8.ValidString(path) {
		return nil, ErrConflict
	}
	parts := strings.Split(path, "/")
	for _, v := range parts {
		if v == "" || v == "." || v == ".." || pathKey(v) == ".bindrive-system" || strings.ContainsRune(v, 0) {
			return nil, ErrConflict
		}
	}
	return parts, nil
}
func (p *ParentRegistry) openPath(path string) (*os.File, error) {
	parts, err := parentParts(path)
	if err != nil {
		return nil, err
	}
	dev, ino, err := rootIdentity(p.root)
	if err != nil || dev != p.rootDev || ino != p.rootIno {
		return nil, ErrUncertain
	}
	// openat creates an independent directory stream; dup would share the
	// root descriptor offset with enumeration and skip later namespace checks.
	fd, err := unix.Openat(int(p.root.Fd()), ".", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	for _, part := range parts {
		next, e := unix.Openat(fd, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		unix.Close(fd)
		if e != nil {
			return nil, e
		}
		fd = next
	}
	return os.NewFile(uintptr(fd), "registered-parent"), nil
}

// Bind must be called by an offline authority only after independently
// verifying the ID and physical identity; matching a path is not enough.
func (p *ParentRegistry) Bind(ctx context.Context, id, path string, expectedDev, expectedIno uint64) error {
	return p.bind(ctx, id, path, expectedDev, expectedIno, false)
}

// BindForWrite requires independently established write authority; equality
// observations and historical path receipts alone are not sufficient.
func (p *ParentRegistry) BindForWrite(ctx context.Context, id, path string, expectedDev, expectedIno uint64) error {
	return p.bind(ctx, id, path, expectedDev, expectedIno, true)
}
func (p *ParentRegistry) bind(ctx context.Context, id, path string, expectedDev, expectedIno uint64, canWrite bool) error {
	if id == "" || len(id) > 256 || strings.ContainsRune(id, 0) || !utf8.ValidString(id) || expectedDev == 0 || expectedIno == 0 {
		return ErrConflict
	}
	f, err := p.openPath(path)
	if err != nil {
		return err
	}
	defer f.Close()
	dev, ino, err := rootIdentity(f)
	if err != nil || dev != expectedDev || ino != expectedIno {
		return ErrUncertain
	}
	tx, err := p.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var oldPath string
	var oldDev, oldIno uint64
	var oldWrite bool
	err = tx.QueryRowContext(ctx, `SELECT relative_path,dev,ino,can_write FROM parents WHERE scope=? AND id=?`, p.scope, id).Scan(&oldPath, &oldDev, &oldIno, &oldWrite)
	if err == nil {
		if oldPath != path || oldDev != dev || oldIno != ino || oldWrite != canWrite {
			return ErrConflict
		}
		return tx.Commit()
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	if _, err = tx.ExecContext(ctx, `INSERT INTO parents VALUES(?,?,?,?,?,?)`, p.scope, id, path, dev, ino, canWrite); err != nil {
		if IsRetryable(err) {
			return err
		}
		return fmt.Errorf("%w: registry insertion", ErrConflict)
	}
	return tx.Commit()
}
func (p *ParentRegistry) Resolve(ctx context.Context, id string) (*os.File, func() error, error) {
	f, guard, _, err := p.ResolveWithAccess(ctx, id)
	return f, guard, err
}
func (p *ParentRegistry) ResolveWithAccess(ctx context.Context, id string) (*os.File, func() error, bool, error) {
	var path string
	var expectedDev, expectedIno uint64
	var canWrite bool
	if err := p.db.QueryRowContext(ctx, `SELECT relative_path,dev,ino,can_write FROM parents WHERE scope=? AND id=?`, p.scope, id).Scan(&path, &expectedDev, &expectedIno, &canWrite); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, nil, false, ErrUnknownOperation
		}
		return nil, nil, false, err
	}
	f, err := p.openPath(path)
	if err != nil {
		return nil, nil, false, err
	}
	dev, ino, err := rootIdentity(f)
	if err != nil || dev != expectedDev || ino != expectedIno {
		f.Close()
		return nil, nil, false, ErrUncertain
	}
	validate := func() error {
		current, e := p.openPath(path)
		if e != nil {
			return e
		}
		defer current.Close()
		d, i, e := rootIdentity(current)
		if e != nil || d != expectedDev || i != expectedIno {
			return ErrUncertain
		}
		return nil
	}
	return f, validate, canWrite, nil
}
