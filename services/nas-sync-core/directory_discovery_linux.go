//go:build linux

package syncledger

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"golang.org/x/sys/unix"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// DirectoryDiscovery persists complete metadata observations independently of
// the mutation ledger. Missing is an observation, never a delete instruction.
// Tokens/revisions here do not assert logical identity or content verification.
type DirectoryDiscovery struct {
	db      *sql.DB
	catalog *ObjectCatalog
}
type DirectoryDiscoveryEvent struct {
	Sequence  int64           `json:"sequence"`
	Directory string          `json:"directory"`
	Name      string          `json:"name"`
	Kind      string          `json:"kind"` // appeared, changed, missing
	Before    *InventoryEntry `json:"before,omitempty"`
	After     *InventoryEntry `json:"after,omitempty"`
}

const discoverySchema = `CREATE TABLE identity(slot INTEGER PRIMARY KEY CHECK(slot=1),scope TEXT NOT NULL,device INTEGER NOT NULL,inode INTEGER NOT NULL);
CREATE TABLE directories(path TEXT PRIMARY KEY,snapshot TEXT NOT NULL);
CREATE TABLE entries(directory TEXT NOT NULL,name TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(directory,name));
CREATE TABLE events(sequence INTEGER PRIMARY KEY AUTOINCREMENT,directory TEXT NOT NULL,name TEXT NOT NULL,kind TEXT NOT NULL,before_entry TEXT,after_entry TEXT);
CREATE TABLE work(path TEXT PRIMARY KEY,state TEXT NOT NULL,not_before INTEGER NOT NULL DEFAULT 0);
CREATE INDEX work_ready_order ON work(length(path),path,not_before) WHERE state IN ('pending','held');
INSERT INTO work VALUES('','pending',0);
PRAGMA user_version=1;`

func OpenDirectoryDiscovery(path string, catalog *ObjectCatalog, create bool) (*DirectoryDiscovery, error) {
	if catalog == nil || catalog.validateRoot() != nil {
		return nil, ErrScope
	}
	dev, ino, e := rootIdentity(catalog.root)
	if e != nil {
		return nil, e
	}
	if create {
		f, e := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if e != nil {
			return nil, e
		}
		e = f.Sync()
		f.Close()
		if e != nil {
			return nil, e
		}
		p, e := os.Open(filepath.Dir(path))
		if e != nil {
			return nil, e
		}
		e = p.Sync()
		p.Close()
		if e != nil {
			return nil, e
		}
	}
	s, e := os.Lstat(path)
	if e != nil {
		return nil, e
	}
	if !s.Mode().IsRegular() || s.Mode().Perm()&0077 != 0 {
		return nil, ErrConflict
	}
	var st unix.Stat_t
	if unix.Lstat(path, &st) != nil || st.Nlink != 1 || st.Uid != uint32(os.Geteuid()) {
		return nil, ErrConflict
	}
	abs, e := filepath.Abs(path)
	if e != nil {
		return nil, e
	}
	db, e := sql.Open("sqlite", (&url.URL{Scheme: "file", Path: abs}).String()+"?mode=rw")
	if e != nil {
		return nil, e
	}
	db.SetMaxOpenConns(1)
	fail := func(e error) (*DirectoryDiscovery, error) { db.Close(); return nil, e }
	if _, e = db.Exec("PRAGMA busy_timeout=5000"); e != nil {
		return fail(e)
	}
	if create {
		tx, e := db.Begin()
		if e != nil {
			return fail(e)
		}
		if _, e = tx.Exec(discoverySchema); e == nil {
			_, e = tx.Exec("INSERT INTO identity VALUES(1,?,?,?)", catalog.scope, dev, ino)
		}
		if e != nil {
			tx.Rollback()
			return fail(e)
		}
		if e = tx.Commit(); e != nil {
			return fail(e)
		}
	}
	var scope string
	var gotDev, gotIno uint64
	var version int
	if e = db.QueryRow("PRAGMA user_version").Scan(&version); e != nil {
		return fail(e)
	}
	if version != 1 {
		return fail(ErrSchema)
	}
	if e = db.QueryRow("SELECT scope,device,inode FROM identity WHERE slot=1").Scan(&scope, &gotDev, &gotIno); e != nil {
		return fail(e)
	}
	if scope != catalog.scope || gotDev != dev || gotIno != ino {
		return fail(ErrScope)
	}
	if _, e = db.Exec("PRAGMA journal_mode=WAL"); e != nil {
		return fail(e)
	}
	if _, e = db.Exec("PRAGMA synchronous=FULL"); e != nil {
		return fail(e)
	}
	return &DirectoryDiscovery{db, catalog}, nil
}
func (d *DirectoryDiscovery) Close() error { return d.db.Close() }

// Observe reads every page before opening the index write transaction. Any
// changed/truncated manifest fails without publishing even a partial removal.
func (d *DirectoryDiscovery) Observe(ctx context.Context, path string) error {
	lock, e := operationLock(d.catalog.stage, Request{Scope: d.catalog.scope, Client: "directory-discovery", Operation: "all-directories"})
	if e != nil {
		return e
	}
	defer lock.Close()
	var all []InventoryEntry
	offset := 0
	snapshot := ""
	for {
		page, e := d.catalog.Inventory(ctx, path, snapshot, offset, 512)
		if e != nil {
			return e
		}
		if offset == 0 {
			snapshot = page.Snapshot
		}
		all = append(all, page.Entries...)
		if page.Next == -1 {
			if len(all) != page.Total {
				return ErrUncertain
			}
			break
		}
		offset = page.Next
	}
	if d.catalog.validateRoot() != nil {
		return ErrScope
	}
	tx, e := d.db.BeginTx(ctx, nil)
	if e != nil {
		return e
	}
	defer tx.Rollback()
	var previous string
	e = tx.QueryRowContext(ctx, "SELECT snapshot FROM directories WHERE path=?", path).Scan(&previous)
	if e != nil && !errors.Is(e, sql.ErrNoRows) {
		return e
	}
	if previous == snapshot {
		if e = d.schedule(ctx, tx, path, all); e != nil {
			return e
		}
		return tx.Commit()
	}
	old := map[string]InventoryEntry{}
	rows, e := tx.QueryContext(ctx, "SELECT name,payload FROM entries WHERE directory=?", path)
	if e != nil {
		return e
	}
	for rows.Next() {
		var name, raw string
		if e = rows.Scan(&name, &raw); e != nil {
			rows.Close()
			return e
		}
		var entry InventoryEntry
		if e = json.Unmarshal([]byte(raw), &entry); e != nil {
			rows.Close()
			return e
		}
		old[name] = entry
	}
	e = rows.Err()
	rows.Close()
	if e != nil {
		return e
	}
	event := func(name, kind string, before, after *InventoryEntry) error {
		var b, a any
		if before != nil {
			raw, e := json.Marshal(before)
			if e != nil {
				return e
			}
			b = string(raw)
		}
		if after != nil {
			raw, e := json.Marshal(after)
			if e != nil {
				return e
			}
			a = string(raw)
		}
		_, e := tx.ExecContext(ctx, "INSERT INTO events(directory,name,kind,before_entry,after_entry) VALUES(?,?,?,?,?)", path, name, kind, b, a)
		return e
	}
	for _, entry := range all {
		before, exists := old[entry.Name]
		delete(old, entry.Name)
		if exists && before.Kind == "directory" && entry.Kind != "directory" {
			child := entry.Name
			if path != "" {
				child = path + "/" + entry.Name
			}
			if _, e = tx.ExecContext(ctx, "UPDATE work SET state='retired',not_before=0 WHERE path=? OR substr(path,1,length(?))=?", child, child+"/", child+"/"); e != nil {
				return e
			}
		}
		if exists && before == entry {
			continue
		}
		kind := "appeared"
		var prior *InventoryEntry
		if exists {
			kind = "changed"
			prior = &before
		}
		if e = event(entry.Name, kind, prior, &entry); e != nil {
			return e
		}
		raw, e := json.Marshal(entry)
		if e != nil {
			return e
		}
		if _, e = tx.ExecContext(ctx, "INSERT INTO entries VALUES(?,?,?) ON CONFLICT(directory,name) DO UPDATE SET payload=excluded.payload", path, entry.Name, string(raw)); e != nil {
			return e
		}
	}
	names := make([]string, 0, len(old))
	for name := range old {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		before := old[name]
		if before.Kind == "directory" {
			child := name
			if path != "" {
				child = path + "/" + name
			}
			if _, e = tx.ExecContext(ctx, "UPDATE work SET state='retired',not_before=0 WHERE path=? OR substr(path,1,length(?))=?", child, child+"/", child+"/"); e != nil {
				return e
			}
		}
		if e = event(name, "missing", &before, nil); e != nil {
			return e
		}
		if _, e = tx.ExecContext(ctx, "DELETE FROM entries WHERE directory=? AND name=?", path, name); e != nil {
			return e
		}
	}
	if _, e = tx.ExecContext(ctx, "INSERT INTO directories VALUES(?,?) ON CONFLICT(path) DO UPDATE SET snapshot=excluded.snapshot", path, snapshot); e != nil {
		return e
	}
	if e = d.schedule(ctx, tx, path, all); e != nil {
		return e
	}
	return tx.Commit()
}

func discoveryExcluded(path string) bool {
	parts := strings.Split(path, "/")
	if parts[0] == "#recycle" || parts[0] == ".bindrive-backup" {
		return true
	}
	for _, p := range parts {
		if p == "@eaDir" || strings.EqualFold(p, ".bindrive-system") || strings.Contains(p, ".bindrive-partial-") || strings.Contains(p, ".bindrive-resumable-") {
			return true
		}
	}
	return false
}
func (d *DirectoryDiscovery) schedule(ctx context.Context, tx *sql.Tx, path string, all []InventoryEntry) error {
	for _, entry := range all {
		child := entry.Name
		if path != "" {
			child = path + "/" + entry.Name
		}
		if entry.Kind != "directory" || discoveryExcluded(child) {
			continue
		}
		if _, e := tx.ExecContext(ctx, "INSERT INTO work VALUES(?,'pending',0) ON CONFLICT(path) DO UPDATE SET state=CASE WHEN work.state='retired' THEN 'pending' ELSE work.state END", child); e != nil {
			return e
		}
	}
	_, e := tx.ExecContext(ctx, "INSERT INTO work VALUES(?,'observed',0) ON CONFLICT(path) DO UPDATE SET state='observed',not_before=0", path)
	return e
}

type DiscoveryStatus struct {
	States   map[string]int `json:"states"`
	Entries  int            `json:"entries"`
	Sequence int64          `json:"sequence"`
}

func (d *DirectoryDiscovery) Status(ctx context.Context) (DiscoveryStatus, error) {
	s := DiscoveryStatus{States: map[string]int{}}
	rows, e := d.db.QueryContext(ctx, "SELECT state,count(*) FROM work GROUP BY state")
	if e != nil {
		return s, e
	}
	for rows.Next() {
		var state string
		var count int
		if e = rows.Scan(&state, &count); e != nil {
			rows.Close()
			return s, e
		}
		s.States[state] = count
	}
	e = rows.Err()
	rows.Close()
	if e != nil {
		return s, e
	}
	if e = d.db.QueryRowContext(ctx, "SELECT count(*) FROM entries").Scan(&s.Entries); e != nil {
		return s, e
	}
	e = d.db.QueryRowContext(ctx, "SELECT coalesce(max(sequence),0) FROM events").Scan(&s.Sequence)
	return s, e
}

// Step resumes one directory, including after a daemon restart. Errors retain
// the work item; an unreadable directory is never committed as an empty one.
func (d *DirectoryDiscovery) Step(ctx context.Context) (bool, error) {
	var path string
	e := d.db.QueryRowContext(ctx, "SELECT path FROM work WHERE state IN ('pending','held') AND not_before<=? ORDER BY length(path),path LIMIT 1", time.Now().Unix()).Scan(&path)
	if errors.Is(e, sql.ErrNoRows) {
		return false, nil
	}
	if e != nil {
		return false, e
	}
	e = d.Observe(ctx, path)
	if e != nil {
		_, save := d.db.ExecContext(ctx, "UPDATE work SET state='held',not_before=? WHERE path=?", time.Now().Add(30*time.Second).Unix(), path)
		if save != nil {
			return true, save
		}
	}
	return true, e
}
func (d *DirectoryDiscovery) BeginCycle(ctx context.Context) error {
	tx, e := d.db.BeginTx(ctx, nil)
	if e != nil {
		return e
	}
	defer tx.Rollback()
	var n int
	if e = tx.QueryRowContext(ctx, "SELECT count(*) FROM work WHERE state='pending'").Scan(&n); e != nil {
		return e
	}
	if n != 0 {
		return tx.Commit()
	}
	if _, e = tx.ExecContext(ctx, "UPDATE work SET state='pending',not_before=0 WHERE state='observed'"); e != nil {
		return e
	}
	return tx.Commit()
}

func (d *DirectoryDiscovery) Changes(ctx context.Context, after int64, limit int) ([]DirectoryDiscoveryEvent, error) {
	if after < 0 || limit < 1 || limit > 512 {
		return nil, ErrConflict
	}
	rows, e := d.db.QueryContext(ctx, "SELECT sequence,directory,name,kind,before_entry,after_entry FROM events WHERE sequence>? ORDER BY sequence LIMIT ?", after, limit)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	result := []DirectoryDiscoveryEvent{}
	for rows.Next() {
		var v DirectoryDiscoveryEvent
		var b, a sql.NullString
		if e = rows.Scan(&v.Sequence, &v.Directory, &v.Name, &v.Kind, &b, &a); e != nil {
			return nil, e
		}
		if b.Valid {
			if e = json.Unmarshal([]byte(b.String), &v.Before); e != nil {
				return nil, e
			}
		}
		if a.Valid {
			if e = json.Unmarshal([]byte(a.String), &v.After); e != nil {
				return nil, e
			}
		}
		result = append(result, v)
	}
	return result, rows.Err()
}
