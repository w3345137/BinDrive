// Package syncledger is a durable planning component, not a runnable server.
// It never opens or writes user files. Claims are deliberately conservative.
package syncledger

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"

	"golang.org/x/text/cases"
	"golang.org/x/text/unicode/norm"
	"modernc.org/sqlite"
)

var ErrConflict = errors.New("identity, name or operation conflict; all contents retained")
var ErrScope = errors.New("scope identity mismatch")

// ErrResyncRequired means the client cursor is older than the retained change
// journal. The client must reconcile a full manifest while protecting local
// unsynced edits; an empty page is never a valid substitute.
var ErrResyncRequired = errors.New("change cursor older than retained journal; full resync required")
var ErrInFlight = errors.New("a prior generation for this source is still in progress")
var ErrUnknownOperation = errors.New("operation is not present in this ledger")
var ErrSchema = errors.New("ledger schema is missing or unsupported; retained for inspection")

// SQLite contention is scheduling backpressure, not a file conflict. Callers
// must retry the same operation ID with bounded backoff rather than manufacture
// a new operation or clear the pending request.
func IsRetryable(err error) bool {
	var sqliteError *sqlite.Error
	if !errors.As(err, &sqliteError) {
		return false
	}
	code := sqliteError.Code() & 0xff
	return code == 5 || code == 6 // SQLITE_BUSY / SQLITE_LOCKED
}

type Request struct {
	Scope          string `json:"scope"`
	Client         string `json:"client"`
	Operation      string `json:"operation"`
	Parent         string `json:"parent"`
	Name           string `json:"name"`
	SourceIdentity string `json:"source_identity"`
	Generation     string `json:"generation"`
	ContentSHA256  string `json:"content_sha256"`
	// Empty retains the v1 file wire encoding and persisted request digest.
	Kind string `json:"kind,omitempty"`
}
type Receipt struct {
	Operation     string
	State         string
	RequestDigest string
}
type Ledger struct {
	db    *sql.DB
	scope string
}

// Health checks the opened identity without creating or repairing any record.
func (l *Ledger) Health(ctx context.Context, scope string) error {
	if scope != l.scope {
		return ErrScope
	}
	var stored string
	if err := l.db.QueryRowContext(ctx, `SELECT scope FROM identity WHERE slot=1`).Scan(&stored); err != nil {
		return err
	}
	if stored != scope {
		return ErrScope
	}
	return nil
}

// Create is explicit and never opens an existing database. An interrupted
// initialization is retained for inspection, never silently reset.
func Create(path, expectedScope string) (*Ledger, error) {
	if expectedScope == "" {
		return nil, ErrScope
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return nil, err
	}
	if err = f.Sync(); err != nil {
		_ = f.Close()
		return nil, err
	}
	if err = f.Close(); err != nil {
		return nil, err
	}
	dir, err := os.Open(filepath.Dir(path))
	if err != nil {
		return nil, err
	}
	err = dir.Sync()
	closeErr := dir.Close()
	if err != nil {
		return nil, err
	}
	if closeErr != nil {
		return nil, closeErr
	}
	return open(path, expectedScope, true)
}

// Open requires an existing database with a previously committed identity.
func Open(path, expectedScope string) (*Ledger, error) {
	return open(path, expectedScope, false)
}

func open(path, expectedScope string, initialize bool) (*Ledger, error) {
	if expectedScope == "" {
		return nil, ErrScope
	}
	st, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !st.Mode().IsRegular() {
		return nil, errors.New("ledger must be a regular file")
	}
	absolute, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	dsn := (&url.URL{Scheme: "file", Path: filepath.ToSlash(absolute)}).String() + "?mode=rw"
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	fail := func(e error) (*Ledger, error) { db.Close(); return nil, e }
	for _, q := range []string{"PRAGMA foreign_keys=ON", "PRAGMA busy_timeout=5000"} {
		if _, err = db.Exec(q); err != nil {
			return fail(err)
		}
	}
	if !initialize {
		var scope string
		if err = db.QueryRow(`SELECT scope FROM identity WHERE slot=1`).Scan(&scope); err != nil {
			return fail(ErrScope)
		}
		if scope != expectedScope {
			return fail(ErrScope)
		}
		var version, schemaCount int
		if err = db.QueryRow(`PRAGMA user_version`).Scan(&version); err != nil || version != 2 {
			return fail(ErrSchema)
		}
		if err = db.QueryRow(`SELECT count(*) FROM sqlite_master WHERE (type='table' AND name IN ('identity','operations','source_claims','name_claims','publication_stages')) OR (type='index' AND name='operations_one_prepared_per_source')`).Scan(&schemaCount); err != nil || schemaCount != 6 {
			return fail(ErrSchema)
		}
		var indexSQL string
		if err = db.QueryRow(`SELECT sql FROM sqlite_master WHERE type='index' AND name='operations_one_prepared_per_source'`).Scan(&indexSQL); err != nil || strings.Join(strings.Fields(strings.ToLower(indexSQL)), " ") != `create unique index operations_one_prepared_per_source on operations(scope,client,source_identity) where state='prepared'` {
			return fail(ErrSchema)
		}
	}
	for _, q := range []string{"PRAGMA journal_mode=WAL", "PRAGMA synchronous=FULL"} {
		if _, err = db.Exec(q); err != nil {
			return fail(err)
		}
	}
	if !initialize {
		return &Ledger{db: db, scope: expectedScope}, nil
	}
	tx, err := db.Begin()
	if err != nil {
		return fail(err)
	}
	defer tx.Rollback()
	failTx := func(e error) (*Ledger, error) { _ = tx.Rollback(); return fail(e) }
	_, err = tx.Exec(`CREATE TABLE IF NOT EXISTS identity(slot INTEGER PRIMARY KEY CHECK(slot=1), scope TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS operations(scope TEXT NOT NULL, client TEXT NOT NULL, operation TEXT NOT NULL, digest TEXT NOT NULL, payload BLOB NOT NULL, state TEXT NOT NULL, source_identity TEXT NOT NULL, PRIMARY KEY(scope,client,operation));
CREATE UNIQUE INDEX IF NOT EXISTS operations_one_prepared_per_source ON operations(scope,client,source_identity) WHERE state='prepared';
CREATE TABLE IF NOT EXISTS source_claims(scope TEXT NOT NULL, client TEXT NOT NULL, identity TEXT NOT NULL, parent TEXT NOT NULL, name_key TEXT NOT NULL, PRIMARY KEY(scope,client,identity));
CREATE TABLE IF NOT EXISTS name_claims(scope TEXT NOT NULL,parent TEXT NOT NULL,name_key TEXT NOT NULL,client TEXT NOT NULL,identity TEXT NOT NULL,PRIMARY KEY(scope,parent,name_key));
CREATE TABLE IF NOT EXISTS publication_stages(scope TEXT NOT NULL,client TEXT NOT NULL,operation TEXT NOT NULL,stage_name TEXT NOT NULL,token TEXT NOT NULL,dev INTEGER NOT NULL,ino INTEGER NOT NULL,size INTEGER NOT NULL,stage_dev INTEGER NOT NULL,stage_ino INTEGER NOT NULL,dest_dev INTEGER NOT NULL,dest_ino INTEGER NOT NULL,state TEXT NOT NULL,PRIMARY KEY(scope,client,operation),FOREIGN KEY(scope,client,operation) REFERENCES operations(scope,client,operation));`)
	if err != nil {
		return failTx(err)
	}
	if initialize {
		if _, err = tx.Exec(`INSERT INTO identity(slot,scope) VALUES(1,?)`, expectedScope); err != nil {
			return failTx(err)
		}
		if _, err = tx.Exec(`PRAGMA user_version=2`); err != nil {
			return failTx(err)
		}
	}
	if err = tx.Commit(); err != nil {
		return failTx(err)
	}
	return &Ledger{db: db, scope: expectedScope}, nil
}
func (l *Ledger) Close() error { return l.db.Close() }

// ValidateRequest checks the paired scope and request shape without creating a
// claim or implying that any historical operation succeeded.
func (l *Ledger) ValidateRequest(r Request) error {
	if !valid(r) {
		return errors.New("invalid request")
	}
	if r.Scope != l.scope {
		return ErrScope
	}
	return nil
}

// Lookup is a read-only historical operation receipt. The returned state does
// not prove that the current remote file still exists or matches the receipt.
func (l *Ledger) Lookup(ctx context.Context, scope, client, operation string) (Receipt, error) {
	if scope != l.scope {
		return Receipt{}, ErrScope
	}
	if client == "" || operation == "" {
		return Receipt{}, errors.New("invalid lookup")
	}
	var digest, state string
	err := l.db.QueryRowContext(ctx, `SELECT digest,state FROM operations WHERE scope=? AND client=? AND operation=?`, scope, client, operation).Scan(&digest, &state)
	if errors.Is(err, sql.ErrNoRows) {
		return Receipt{}, ErrUnknownOperation
	}
	if err != nil {
		return Receipt{}, err
	}
	return Receipt{operation, state, digest}, nil
}
func valid(r Request) bool {
	for _, id := range []string{r.Scope, r.Client, r.Operation, r.Parent, r.SourceIdentity, r.Generation} {
		if id == "" || len(id) > 256 || !utf8.ValidString(id) || strings.ContainsRune(id, '\x00') {
			return false
		}
	}
	if r.Name == "" || !utf8.ValidString(r.Name) {
		return false
	}
	if r.Name == "." || r.Name == ".." || strings.ContainsAny(r.Name, "/\x00") || len(r.Name) > 255 {
		return false
	}
	if cases.Fold().String(norm.NFC.String(r.Name)) == ".bindrive-system" {
		return false
	}
	if r.Kind == "directory" {
		return r.ContentSHA256 == ""
	}
	if r.Kind != "" {
		return false
	}
	if len(r.ContentSHA256) != 64 || strings.ToLower(r.ContentSHA256) != r.ContentSHA256 {
		return false
	}
	_, err := hex.DecodeString(r.ContentSHA256)
	return err == nil
}

// ObjectID is independent of operation/generation/path. It is not a legacy
// Finder ID; the Mac keeps an explicit mapping to its existing published ID.
func ObjectID(r Request) string {
	sum := sha256.Sum256([]byte(r.Scope + "\x00" + r.Client + "\x00" + r.SourceIdentity))
	return "object-" + hex.EncodeToString(sum[:])
}
func (l *Ledger) Prepare(ctx context.Context, r Request) (Receipt, error) {
	if !valid(r) {
		return Receipt{}, errors.New("invalid request")
	}
	if r.Scope != l.scope {
		return Receipt{}, ErrScope
	}
	payload, err := json.Marshal(r)
	if err != nil {
		return Receipt{}, err
	}
	sum := sha256.Sum256(payload)
	digest := hex.EncodeToString(sum[:])
	nameKey := norm.NFC.String(cases.Fold().String(norm.NFC.String(r.Name)))
	tx, err := l.db.BeginTx(ctx, nil)
	if err != nil {
		return Receipt{}, err
	}
	defer tx.Rollback()
	var oldDigest, oldState string
	err = tx.QueryRowContext(ctx, `SELECT digest,state FROM operations WHERE scope=? AND client=? AND operation=?`, r.Scope, r.Client, r.Operation).Scan(&oldDigest, &oldState)
	if err == nil {
		if oldDigest != digest {
			return Receipt{}, ErrConflict
		}
		return Receipt{r.Operation, oldState, oldDigest}, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return Receipt{}, err
	}
	var oldParent, oldName string
	err = tx.QueryRowContext(ctx, `SELECT parent,name_key FROM source_claims WHERE scope=? AND client=? AND identity=?`, r.Scope, r.Client, r.SourceIdentity).Scan(&oldParent, &oldName)
	if err == nil && (oldParent != r.Parent || oldName != nameKey) {
		return Receipt{}, ErrConflict
	}
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return Receipt{}, err
	}
	var pending string
	err = tx.QueryRowContext(ctx, `SELECT operation FROM operations WHERE scope=? AND client=? AND source_identity=? AND state='prepared'`, r.Scope, r.Client, r.SourceIdentity).Scan(&pending)
	if err == nil {
		return Receipt{}, ErrInFlight
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return Receipt{}, err
	}
	var oldClient, oldIdentity string
	err = tx.QueryRowContext(ctx, `SELECT client,identity FROM name_claims WHERE scope=? AND parent=? AND name_key=?`, r.Scope, r.Parent, nameKey).Scan(&oldClient, &oldIdentity)
	if err == nil && (oldClient != r.Client || oldIdentity != r.SourceIdentity) {
		return Receipt{}, ErrConflict
	}
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return Receipt{}, err
	}
	if _, err = tx.ExecContext(ctx, `INSERT OR IGNORE INTO source_claims VALUES(?,?,?,?,?)`, r.Scope, r.Client, r.SourceIdentity, r.Parent, nameKey); err != nil {
		return Receipt{}, err
	}
	if _, err = tx.ExecContext(ctx, `INSERT OR IGNORE INTO name_claims VALUES(?,?,?,?,?)`, r.Scope, r.Parent, nameKey, r.Client, r.SourceIdentity); err != nil {
		return Receipt{}, err
	}
	if _, err = tx.ExecContext(ctx, `INSERT INTO operations VALUES(?,?,?,?,?,?,?)`, r.Scope, r.Client, r.Operation, digest, payload, "prepared", r.SourceIdentity); err != nil {
		return Receipt{}, fmt.Errorf("record operation: %w", err)
	}
	if err = tx.Commit(); err != nil {
		return Receipt{}, err
	}
	return Receipt{r.Operation, "prepared", digest}, nil
}
