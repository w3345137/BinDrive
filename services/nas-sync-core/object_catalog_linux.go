//go:build linux

package syncledger

import (
	"context"
	"crypto/md5"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf8"

	"golang.org/x/sys/unix"
	"golang.org/x/text/cases"
	"golang.org/x/text/unicode/norm"
)

// ObjectObservation is current physical evidence, never a historical pathname
// claim. Import hashes it under the same root, then rechecks the sealed
// filesystem observation under its commit fence before accepting a baseline.
type ObjectObservation struct {
	Path          string `json:"path"`
	Kind          string `json:"kind"`
	Device        uint64 `json:"device"`
	Inode         uint64 `json:"inode"`
	Size          int64  `json:"size"`
	MTime         int64  `json:"mtime_ns"`
	CTime         int64  `json:"ctime_ns"`
	SHA256        string `json:"sha256"`
	MD5           string `json:"md5"`
	PhysicalID    string `json:"physical_id,omitempty"`
	DigestVersion int    `json:"digest_version,omitempty"`
}
type ObjectRecord struct {
	ID          string            `json:"id"`
	Client      string            `json:"client"`
	NativeID    string            `json:"native_id"`
	Parent      string            `json:"parent"`
	Revision    string            `json:"revision"`
	Observation ObjectObservation `json:"observation"`
	Deleted     bool              `json:"deleted"`
}

// LegacyFileBaseline records the client's retained proof of an old published
// version: a historical upload receipt or an exact native callback base version.
// It permits importing a dirty materialized file without claiming its current
// bytes equal the NAS version. It never acknowledges or applies the local edit.
type LegacyFileBaseline struct {
	Scope         string `json:"scope"`
	NativeID      string `json:"native_id"`
	Generation    string `json:"generation"`
	ETag          string `json:"etag"`
	CTag          string `json:"ctag"`
	Size          int64  `json:"size"`
	MD5           string `json:"md5"`
	ReceiptDigest string `json:"receipt_digest"`
}

type BaselineImport struct {
	Scope            string              `json:"scope"`
	Client           string              `json:"client"`
	Decision         string              `json:"decision"`
	NativeID         string              `json:"native_id"`
	Parent           string              `json:"parent"`
	LocalGeneration  string              `json:"local_generation"`
	LocalPresence    string              `json:"local_presence"`
	LocalSHA256      string              `json:"local_sha256"`
	EvidenceDigest   string              `json:"evidence_digest"`
	Expected         ObjectObservation   `json:"expected"`
	LegacyBase       *LegacyFileBaseline `json:"legacy_base,omitempty"`
	ExpectedRevision string              `json:"expected_revision,omitempty"`
}
type BaselineReceipt struct {
	Decision      string       `json:"decision"`
	RequestDigest string       `json:"request_digest"`
	Object        ObjectRecord `json:"object"`
}

// A separate, explicitly provisioned catalog avoids upgrading the running v1
// ledger implicitly. Public operations use bounded, cancellable admission and
// retain the same cross-process advisory fence for filesystem/catalog safety.
type ObjectCatalog struct {
	db            *sql.DB
	scope         string
	root, stage   *os.File
	walker        *ParentRegistry
	validateRoot  func() error
	max           int64
	admission     chan struct{}
	importReads   chan struct{}
	baselineSeals baselineSealKey
}

const objectSchemaV1 = `CREATE TABLE identity(slot INTEGER PRIMARY KEY CHECK(slot=1),scope TEXT NOT NULL,root_dev INTEGER NOT NULL,root_ino INTEGER NOT NULL,stage_dev INTEGER NOT NULL,stage_ino INTEGER NOT NULL);
CREATE TABLE objects(id TEXT PRIMARY KEY,client TEXT NOT NULL,native_id TEXT NOT NULL,path_key TEXT NOT NULL,deleted INTEGER NOT NULL,payload TEXT NOT NULL,UNIQUE(client,native_id));
CREATE UNIQUE INDEX object_live_paths ON objects(path_key) WHERE deleted=0;
CREATE TABLE imports(client TEXT NOT NULL,decision TEXT NOT NULL,digest TEXT NOT NULL,receipt TEXT NOT NULL,PRIMARY KEY(client,decision));
CREATE TABLE mutations(client TEXT NOT NULL,operation TEXT NOT NULL,object_id TEXT NOT NULL,digest TEXT NOT NULL,state TEXT NOT NULL,payload TEXT NOT NULL,receipt TEXT,PRIMARY KEY(client,operation));
CREATE UNIQUE INDEX object_pending_mutation ON mutations(object_id) WHERE state='prepared';
PRAGMA user_version=1;`

const objectRefreshSchemaV2 = `CREATE TABLE refreshes(sequence INTEGER PRIMARY KEY AUTOINCREMENT,client TEXT NOT NULL,operation TEXT NOT NULL,digest TEXT NOT NULL,receipt TEXT NOT NULL,UNIQUE(client,operation));
CREATE INDEX refreshes_client_sequence ON refreshes(client,sequence);
PRAGMA user_version=2;`

// v3 adds the durable retention floor. A cursor below the floor must perform
// a full resync; it must never look like an empty, idle change stream.
const objectRefreshRetentionSchema = `CREATE TABLE refresh_retention(client TEXT PRIMARY KEY,floor INTEGER NOT NULL CHECK(floor>0));
PRAGMA user_version=3;`

var objectRefreshSchemaV3 = strings.Replace(objectRefreshSchemaV2, "PRAGMA user_version=2;", objectRefreshRetentionSchema, 1)

var objectSchema = strings.Replace(objectSchemaV1, "PRAGMA user_version=1;", objectRefreshSchemaV3, 1)

func OpenObjectCatalog(path, scope string, root, stage *os.File, max int64, guard func() error, create bool) (*ObjectCatalog, error) {
	if !objectToken(scope) || max <= 0 || guard == nil || guard() != nil {
		return nil, ErrScope
	}
	dev, ino, err := rootIdentity(root)
	if err != nil {
		return nil, err
	}
	ss, err := privateDirectory(stage)
	if err != nil || uint64(ss.Dev) != dev || ss.Ino == ino {
		return nil, ErrConflict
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
		parent, e := os.Open(filepath.Dir(path))
		if e != nil {
			return nil, e
		}
		e = parent.Sync()
		parent.Close()
		if e != nil {
			return nil, e
		}
	}
	var info unix.Stat_t
	if unix.Lstat(path, &info) != nil || info.Mode&unix.S_IFMT != unix.S_IFREG || info.Nlink != 1 || info.Uid != uint32(os.Geteuid()) || info.Mode&0077 != 0 {
		return nil, ErrConflict
	}
	absolute, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	db, err := sql.Open("sqlite", (&url.URL{Scheme: "file", Path: absolute}).String()+"?mode=rw")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	fail := func(e error) (*ObjectCatalog, error) { db.Close(); return nil, e }
	if _, err = db.Exec("PRAGMA busy_timeout=5000"); err != nil {
		return fail(err)
	}
	if create {
		tx, e := db.Begin()
		if e != nil {
			return fail(e)
		}
		if _, e = tx.Exec(objectSchema); e == nil {
			_, e = tx.Exec("INSERT INTO identity VALUES(1,?,?,?,?,?)", scope, dev, ino, uint64(ss.Dev), ss.Ino)
		}
		if e != nil {
			tx.Rollback()
			return fail(e)
		}
		if e = tx.Commit(); e != nil {
			return fail(e)
		}
	} else {
		var version int
		var saved string
		var rd, ri, sd, si uint64
		if db.QueryRow("PRAGMA user_version").Scan(&version) != nil || (version != 1 && version != 2 && version != 3 && version != 4) {
			return fail(ErrSchema)
		}
		if db.QueryRow("SELECT scope,root_dev,root_ino,stage_dev,stage_ino FROM identity WHERE slot=1").Scan(&saved, &rd, &ri, &sd, &si) != nil || saved != scope || rd != dev || ri != ino || sd != uint64(ss.Dev) || si != ss.Ino {
			return fail(ErrScope)
		}
		// Compare normalized SQLite definitions, including partial uniqueness.
		expected, e := sql.Open("sqlite", ":memory:")
		if e != nil {
			return fail(e)
		}
		defer expected.Close()
		expectedSchema := objectSchema
		switch version {
		case 4:
			expectedSchema = objectSchema + objectFeedV4
		case 1:
			expectedSchema = objectSchemaV1
		case 2:
			expectedSchema = strings.Replace(objectSchemaV1, "PRAGMA user_version=1;", objectRefreshSchemaV2, 1)
		}
		// An optional non-unique lookup index has no effect on mutation semantics.
		// Include its exact DDL in the strict schema comparison when present.
		var indexed int
		if e = db.QueryRow("SELECT count(*) FROM sqlite_master WHERE name='mutation_work_state'").Scan(&indexed); e != nil {
			return fail(e)
		}
		if indexed == 1 {
			expectedSchema += mutationLookupDDL + ";"
		}
		if _, e = expected.Exec(expectedSchema); e != nil {
			return fail(e)
		}
		definitions := func(d *sql.DB) (string, error) {
			rows, e := d.Query("SELECT name,sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY name")
			if e != nil {
				return "", e
			}
			defer rows.Close()
			var out strings.Builder
			for rows.Next() {
				var n, s string
				if e = rows.Scan(&n, &s); e != nil {
					return "", e
				}
				out.WriteString(n + ":" + s + "\n")
			}
			return out.String(), rows.Err()
		}
		a, e := definitions(db)
		if e != nil {
			return fail(e)
		}
		b, e := definitions(expected)
		if e != nil || a != b {
			return fail(ErrSchema)
		}
	}
	if _, err = db.Exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;"); err != nil {
		return fail(err)
	}
	return &ObjectCatalog{db: db, scope: scope, root: root, stage: stage, walker: &ParentRegistry{root: root, rootDev: dev, rootIno: ino}, validateRoot: guard, max: max, admission: make(chan struct{}, 1), importReads: make(chan struct{}, 1)}, nil
}
func (c *ObjectCatalog) Close() error { return c.db.Close() }
func objectToken(s string) bool {
	return s != "" && len(s) <= 256 && utf8.ValidString(s) && !strings.ContainsAny(s, "\x00\r\n")
}
func objectHash(s string) bool {
	b, e := hex.DecodeString(s)
	return e == nil && len(b) == 32 && strings.ToLower(s) == s
}
func objectDigest(v any) (string, error) {
	b, e := json.Marshal(v)
	if e != nil {
		return "", e
	}
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:]), nil
}
func objectID(scope, client, native string) string {
	h := sha256.Sum256([]byte(scope + "\x00" + client + "\x00" + native))
	return "object-" + hex.EncodeToString(h[:])
}

// Unicode folding is stateless; keep the same NFC-then-fold key across all
// catalog operations without constructing a caser for each directory entry.
var objectPathFold = cases.Fold()

func pathKey(path string) string { return objectPathFold.String(norm.NFC.String(path)) }
func (c *ObjectCatalog) lock() (*os.File, error) {
	if c.validateRoot() != nil {
		return nil, ErrUncertain
	}
	return operationLock(c.stage, Request{Scope: c.scope, Client: "catalog-v2", Operation: "all-objects"})
}
func (c *ObjectCatalog) parent(path string) (*os.File, string, error) {
	parts, e := parentParts(path)
	if e != nil || len(parts) == 0 {
		return nil, "", ErrConflict
	}
	f, e := c.walker.openPath(strings.Join(parts[:len(parts)-1], "/"))
	return f, parts[len(parts)-1], e
}
func (c *ObjectCatalog) Observe(ctx context.Context, path string) (ObjectObservation, error) {
	if err := ctx.Err(); err != nil {
		return ObjectObservation{}, err
	}
	// An observation is evidence, not a commit. Descriptor identity, complete
	// hash and final ancestry checks reject concurrent changes. Imports/writes
	// must still verify this evidence inside their conditional commit.
	return c.observe(ctx, path)
}
func (c *ObjectCatalog) observe(ctx context.Context, path string) (ObjectObservation, error) {
	return c.observePath(ctx, path, true)
}

func (c *ObjectCatalog) observePath(ctx context.Context, path string, hashContents bool) (ObjectObservation, error) {
	if c.validateRoot() != nil {
		return ObjectObservation{}, ErrUncertain
	}
	if path == "" {
		var s unix.Stat_t
		if e := unix.Fstat(int(c.root.Fd()), &s); e != nil {
			return ObjectObservation{}, e
		}
		result := objectStat(path, s, "directory")
		identity, e := physicalIdentity(int(c.root.Fd()))
		result.PhysicalID = identity
		return result, e
	}
	parent, name, e := c.parent(path)
	if e != nil {
		return ObjectObservation{}, e
	}
	defer parent.Close()
	result, e := observeEntryWithMode(ctx, parent, name, path, c.max, hashContents)
	if e != nil {
		return ObjectObservation{}, e
	}
	// Reject an ancestor switched during the observation, not merely a matching
	// final inode reached through a now-unlinked directory descriptor.
	check, _, e := c.parent(path)
	if e != nil {
		return ObjectObservation{}, e
	}
	defer check.Close()
	a, b := unix.Stat_t{}, unix.Stat_t{}
	if unix.Fstat(int(parent.Fd()), &a) != nil || unix.Fstat(int(check.Fd()), &b) != nil || a.Dev != b.Dev || a.Ino != b.Ino || c.validateRoot() != nil {
		return ObjectObservation{}, ErrUncertain
	}
	return result, nil
}
func objectStat(path string, s unix.Stat_t, kind string) ObjectObservation {
	size := s.Size
	if kind == "directory" {
		size = 0
	}
	return ObjectObservation{Path: path, Kind: kind, Device: uint64(s.Dev), Inode: s.Ino, Size: size, MTime: s.Mtim.Nano(), CTime: s.Ctim.Nano()}
}
func observeEntry(ctx context.Context, parent *os.File, name, path string, max int64) (ObjectObservation, error) {
	return observeEntryWithMode(ctx, parent, name, path, max, true)
}

func observeEntryWithMode(ctx context.Context, parent *os.File, name, path string, max int64, hashContents bool) (ObjectObservation, error) {
	fd, e := unix.Openat(int(parent.Fd()), name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if e != nil {
		return ObjectObservation{}, e
	}
	f := os.NewFile(uintptr(fd), "observed-object")
	defer f.Close()
	var before, after, entry unix.Stat_t
	if e = unix.Fstat(fd, &before); e != nil {
		return ObjectObservation{}, e
	}
	kind := "file"
	switch before.Mode & unix.S_IFMT {
	case unix.S_IFDIR:
		kind = "directory"
	case unix.S_IFREG:
		if before.Nlink != 1 || before.Size > max {
			return ObjectObservation{}, ErrConflict
		}
	default:
		return ObjectObservation{}, ErrConflict
	}
	result := objectStat(path, before, kind)
	result.PhysicalID, e = physicalIdentity(fd)
	if e != nil {
		return ObjectObservation{}, e
	}
	if kind == "file" && hashContents {
		h, m := sha256.New(), md5.New()
		buffer := make([]byte, 256*1024)
		var n int64
		for {
			if e = ctx.Err(); e != nil {
				return ObjectObservation{}, e
			}
			count, err := f.Read(buffer)
			if count > 0 {
				n += int64(count)
				if n > before.Size {
					return ObjectObservation{}, ErrUncertain
				}
				h.Write(buffer[:count])
				m.Write(buffer[:count])
			}
			if err == io.EOF {
				break
			}
			if err != nil {
				return ObjectObservation{}, err
			}
		}
		if n != before.Size {
			return ObjectObservation{}, ErrUncertain
		}
		result.SHA256 = hex.EncodeToString(h.Sum(nil))
		result.MD5 = hex.EncodeToString(m.Sum(nil))
	}
	if unix.Fstat(fd, &after) != nil || unix.Fstatat(int(parent.Fd()), name, &entry, unix.AT_SYMLINK_NOFOLLOW) != nil || before.Dev != after.Dev || before.Ino != after.Ino || before.Size != after.Size || before.Mtim != after.Mtim || before.Ctim != after.Ctim || after.Dev != entry.Dev || after.Ino != entry.Ino || after.Ctim != entry.Ctim {
		return ObjectObservation{}, ErrUncertain
	}
	return result, nil
}
func (c *ObjectCatalog) record(ctx context.Context, id string) (ObjectRecord, error) {
	var raw string
	var o ObjectRecord
	e := c.db.QueryRowContext(ctx, "SELECT payload FROM objects WHERE id=?", id).Scan(&raw)
	if errors.Is(e, sql.ErrNoRows) {
		return o, ErrUnknownOperation
	}
	if e != nil {
		return o, e
	}
	e = json.Unmarshal([]byte(raw), &o)
	if e == nil && (o.ID != id || o.ID != objectID(c.scope, o.Client, o.NativeID) || !objectHash(o.Revision)) {
		e = ErrUncertain
	}
	if e == nil {
		_, e = parentParts(o.Observation.Path)
	}
	return o, e
}
func (c *ObjectCatalog) Object(ctx context.Context, client, id string) (ObjectRecord, error) {
	if c.validateRoot() != nil {
		return ObjectRecord{}, ErrUncertain
	}
	// SQLite supplies an atomic committed row; pathname I/O is not involved.
	o, e := c.record(ctx, id)
	if e == nil && o.Client != client {
		e = ErrScope
	}
	return o, e
}
func (c *ObjectCatalog) check(ctx context.Context, o ObjectRecord) (ObjectObservation, error) {
	if o.Deleted {
		return ObjectObservation{}, ErrConflict
	}
	now, e := c.observe(ctx, o.Observation.Path)
	if e != nil {
		return now, e
	}
	old := o.Observation
	if now.Device != old.Device || now.Inode != old.Inode || now.Kind != old.Kind || (old.PhysicalID != "" && now.PhysicalID != old.PhysicalID) {
		return now, ErrUncertain
	}
	if old.Kind == "file" && !observationMatches(now, old) {
		return now, ErrConflict
	}
	return now, nil
}

// importReceipt is safe without the writer fence: committed receipts are
// immutable. It is called again after admission to handle a concurrent retry.
func (c *ObjectCatalog) importReceipt(ctx context.Context, r BaselineImport, digest string) (BaselineReceipt, bool, error) {
	var receipt BaselineReceipt
	var oldDigest, raw string
	err := c.db.QueryRowContext(ctx, "SELECT digest,receipt FROM imports WHERE client=? AND decision=?", r.Client, r.Decision).Scan(&oldDigest, &raw)
	if errors.Is(err, sql.ErrNoRows) {
		return receipt, false, nil
	}
	if err != nil {
		return receipt, false, err
	}
	if digest != oldDigest {
		return receipt, true, ErrConflict
	}
	err = json.Unmarshal([]byte(raw), &receipt)
	return receipt, true, err
}

func (c *ObjectCatalog) observeImportBody(ctx context.Context, expected ObjectObservation) (ObjectObservation, error) {
	// One baseline reader per service bounds spindle contention; a large
	// hash must never hold the catalog writer admission or SQLite transaction.
	select {
	case <-ctx.Done():
		return ObjectObservation{}, ctx.Err()
	case c.importReads <- struct{}{}:
	}
	defer func() { <-c.importReads }()
	if err := ctx.Err(); err != nil {
		return ObjectObservation{}, err
	}
	if expected.Kind == "directory" {
		return c.observe(ctx, expected.Path)
	}
	current, err := c.observePath(ctx, expected.Path, false)
	if err != nil {
		return ObjectObservation{}, err
	}
	stat := expected
	stat.SHA256, stat.MD5, stat.DigestVersion = "", "", 0
	if !observationMatches(current, stat) {
		return ObjectObservation{}, ErrConflict
	}
	return c.observe(ctx, expected.Path)
}

func (c *ObjectCatalog) verifyImportSeal(ctx context.Context, proof ObjectObservation) error {
	current, err := c.observePath(ctx, proof.Path, false)
	if err != nil {
		return err
	}
	proof.SHA256, proof.MD5, proof.DigestVersion = "", "", 0
	// Unlike compatibility matching for a client-supplied observation, keep
	// the filesystem's physical ID in this comparison. ctime also rejects
	// edits that preserve size and restore mtime while waiting for admission.
	if current != proof {
		return ErrConflict
	}
	return nil
}

func (c *ObjectCatalog) Import(ctx context.Context, r BaselineImport) (BaselineReceipt, error) {
	return c.importBaseline(ctx, r, "", false, false)
}

func (c *ObjectCatalog) validateBaselineRequest(r BaselineImport) error {
	if r.Scope != c.scope {
		return ErrScope
	}
	if !objectToken(r.Client) || !objectToken(r.Decision) || !objectToken(r.NativeID) || !objectToken(r.LocalGeneration) || !objectHash(r.EvidenceDigest) || (r.LocalPresence != "materialized" && r.LocalPresence != "placeholder" && r.LocalPresence != "absent") {
		return ErrConflict
	}
	// An absent client path is a new remote-only object, not a common local
	// baseline or an acknowledgement of any native request. A durable physical
	// identity is essential: pathname/inode alone cannot distinguish a move.
	if r.Expected.DigestVersion != 0 && (!r.Expected.shaOnly() || r.LegacyBase != nil || r.ExpectedRevision == "") {
		return ErrConflict
	}
	if r.LocalPresence == "absent" && (r.Expected.Path == "" || !objectHash(r.Expected.PhysicalID) || r.LocalSHA256 != "" || r.LegacyBase != nil || r.ExpectedRevision != "") {
		return ErrConflict
	}
	if r.ExpectedRevision != "" && (!objectHash(r.ExpectedRevision) || r.LegacyBase != nil) {
		return ErrConflict
	}
	if r.LegacyBase != nil {
		base := r.LegacyBase
		version := fmt.Sprintf("nas-%d-%d", time.Unix(0, r.Expected.MTime).Unix(), r.Expected.Size)
		if r.Expected.Kind != "file" || r.LocalPresence != "materialized" ||
			!objectHash(r.LocalSHA256) || r.LocalSHA256 == r.Expected.SHA256 ||
			base.Scope != r.Scope || base.NativeID != r.NativeID || !objectToken(base.Generation) || base.Generation == r.LocalGeneration ||
			base.ETag != version || base.CTag != version || base.Size != r.Expected.Size || base.MD5 != r.Expected.MD5 ||
			!objectHash(base.ReceiptDigest) {
			return ErrConflict
		}
	} else if r.Expected.Kind == "file" {
		if r.LocalPresence == "materialized" {
			if r.LocalSHA256 != r.Expected.SHA256 {
				return ErrConflict
			}
		} else if (r.LocalPresence != "placeholder" && r.LocalPresence != "absent") || r.LocalSHA256 != "" {
			return ErrConflict
		}
	} else if r.Expected.Kind != "directory" || r.LocalSHA256 != "" {
		return ErrConflict
	}
	return nil
}

func (c *ObjectCatalog) importBaseline(ctx context.Context, r BaselineImport, seal string, migration, requireSeal bool) (BaselineReceipt, error) {
	var empty BaselineReceipt
	if err := c.validateBaselineRequest(r); err != nil {
		return empty, err
	}
	digest, e := objectDigest(r)
	if e != nil {
		return empty, e
	}
	if c.validateRoot() != nil {
		return empty, ErrUncertain
	}
	if receipt, found, err := c.importReceipt(ctx, r, digest); err != nil || (found && !migration) {
		return receipt, err
	} else if found {
		return c.verifyMigrationReceipt(ctx, receipt)
	}
	// Reject malformed first-time placeholder requests before hashing. Repeat
	// under the writer fence: a directory move can change this proof.
	if r.Expected.Kind == "file" && r.LocalPresence == "placeholder" && r.ExpectedRevision == "" {
		accepted, err := c.isRelocatedRemoteNamespaceBaseline(ctx, r)
		if err != nil {
			return empty, err
		}
		if !accepted {
			return empty, ErrConflict
		}
	}
	fresh := r.Expected
	pinnedDirectory := migration && r.ExpectedRevision != "" && r.Expected.Kind == "directory"
	// An issued SHA-only revision needs no speculative observation. The
	// writer compares the exact head below and verifies live metadata again
	// immediately before committing the decision.
	pinnedSHA := r.Expected.shaOnly() && r.ExpectedRevision != ""
	if !pinnedSHA && (pinnedDirectory || r.Expected.PhysicalID == "" || !c.baselineSeals.valid(r.Expected, seal)) {
		if requireSeal {
			e = errBaselineObservationRequired
		} else {
			fresh, e = c.observeImportBody(ctx, r.Expected)
			fresh = fresh.receiptFormat(r.Expected)
		}
	}
	if e != nil {
		// A concurrent identical request may have committed and moved the
		// source after our initial lookup. A durable receipt wins over the
		// observation error; an absent receipt does not permit adoption.
		if receipt, found, err := c.importReceipt(ctx, r, digest); err != nil || (found && !migration) {
			return receipt, err
		} else if found {
			return c.verifyMigrationReceipt(ctx, receipt)
		}
		return empty, e
	}
	lock, e := c.lockContext(ctx)
	if e != nil {
		return empty, e
	}
	defer lock.Close()
	plan, e := c.planBaseline(ctx, r, digest, fresh, migration)
	if e != nil {
		return empty, e
	}
	if !plan.saved {
		if e = c.commitBaselinePlans(ctx, []baselinePlan{plan}); e != nil {
			return empty, e
		}
	}
	return plan.receipt, nil
}

type baselinePlan struct {
	receipt BaselineReceipt
	seal    ObjectObservation
	create  bool
	saved   bool
}

// Caller holds catalog admission until the plans are committed.
func (c *ObjectCatalog) planBaseline(ctx context.Context, r BaselineImport, digest string, fresh ObjectObservation, migration bool) (baselinePlan, error) {
	var empty baselinePlan
	var e error
	pinnedDirectory := migration && r.ExpectedRevision != "" && r.Expected.Kind == "directory"
	if receipt, found, err := c.importReceipt(ctx, r, digest); found || err != nil {
		if found && err == nil && migration {
			err = c.verifyMigrationRecord(ctx, receipt.Object)
		}
		return baselinePlan{receipt: receipt, saved: found}, err
	}
	// A first-time import of a Finder placeholder has no local bytes to
	// compare. Path, size, timestamps, and a client-supplied evidence digest
	// do not establish that a rescued file is the previously published object.
	// Require a previously accepted server object revision for a rebind. Keep
	// the receipt lookup above this gate so decisions committed by an older
	// version remain replayable without creating another object or receipt.
	// A fresh namespace uses a separate, observation-derived ID space. It can
	// bind the published NAS version without claiming a local upload. Legacy
	// or rescued IDs still need their previously accepted server revision.
	// The normal unique-name, full re-observation and ownership fences below
	// remain mandatory; this never adopts a competing catalog owner.
	if r.Expected.Kind == "file" && r.LocalPresence == "placeholder" && r.ExpectedRevision == "" {
		accepted, err := c.isRelocatedRemoteNamespaceBaseline(ctx, r)
		if err != nil {
			return empty, err
		}
		if !accepted {
			return empty, ErrConflict
		}
	}
	if e = c.rejectOverlappingWork(ctx, objectWork{Destination: r.Expected.Path}); e != nil {
		return empty, e
	}
	if e = c.uniqueName(r.Expected.Path, true); e != nil {
		return empty, e
	}
	if pinnedDirectory && !sameBaselineDirectory(fresh, r.Expected) ||
		!pinnedDirectory && !observationMatches(fresh, r.Expected) {
		return empty, ErrConflict
	}
	if r.LocalPresence == "absent" {
		// Existing catalog ownership at another path could be a remote move,
		// including an old object whose physical ID has not been enriched yet.
		// Hold such cases for identity-aware reconciliation, never publish a
		// second native ID. This read is inside the same catalog writer fence.
		var owners int
		e = c.db.QueryRowContext(ctx, `SELECT count(*) FROM objects WHERE deleted=0 AND
			(json_extract(payload,'$.observation.physical_id')=? OR
			 (json_extract(payload,'$.observation.device')=? AND json_extract(payload,'$.observation.inode')=?))`,
			fresh.PhysicalID, fresh.Device, fresh.Inode).Scan(&owners)
		if e != nil {
			return empty, e
		}
		if owners != 0 {
			return empty, ErrConflict
		}
	}
	sealed := fresh
	// Preserve the exact observation/digest contract for older import requests.
	// Identity enrichment requires a separately journaled refresh operation.
	fresh.PhysicalID = r.Expected.PhysicalID
	if pinnedDirectory {
		fresh = r.Expected
	}
	if fresh.Path == "" {
		if r.Parent != "" || fresh.Kind != "directory" {
			return empty, ErrConflict
		}
	} else {
		parent, e := c.record(ctx, r.Parent)
		if e != nil {
			return empty, e
		}
		if parent.Client != r.Client || parent.Observation.Kind != "directory" {
			return empty, ErrConflict
		}
		if _, e = c.check(ctx, parent); e != nil {
			return empty, e
		}
		if filepath.Dir(fresh.Path) != "." && filepath.Dir(fresh.Path) != parent.Observation.Path || filepath.Dir(fresh.Path) == "." && parent.Observation.Path != "" {
			return empty, ErrConflict
		}
	}
	id := objectID(c.scope, r.Client, r.NativeID)
	record := ObjectRecord{ID: id, Client: r.Client, NativeID: r.NativeID, Parent: r.Parent, Revision: digest, Observation: fresh}
	// A new Mac ledger/root can bind its own observation to an existing NAS
	// version. Explicit CAS is required; neither the object version nor any
	// business bytes are changed, and no old operation is acknowledged.
	if r.ExpectedRevision != "" {
		prior, err := c.record(ctx, id)
		if err != nil {
			return empty, err
		}
		if prior.Deleted || prior.Client != r.Client || prior.NativeID != r.NativeID || prior.Parent != r.Parent || prior.Revision != r.ExpectedRevision || prior.Observation != fresh {
			return empty, ErrConflict
		}
		var pending int
		if e = c.db.QueryRowContext(ctx, "SELECT count(*) FROM mutations WHERE object_id=? AND state IN ('prepared','review')", id).Scan(&pending); e != nil {
			return empty, e
		}
		if pending != 0 {
			return empty, ErrInFlight
		}
		record = prior
	}
	receipt := BaselineReceipt{Decision: r.Decision, RequestDigest: digest, Object: record}
	return baselinePlan{receipt: receipt, seal: sealed, create: r.ExpectedRevision == ""}, nil
}

func (c *ObjectCatalog) commitBaselinePlans(ctx context.Context, plans []baselinePlan) error {
	tx, err := c.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, plan := range plans {
		record, receipt := plan.receipt.Object, plan.receipt
		if plan.create {
			encoded, err := json.Marshal(record)
			if err != nil {
				return err
			}
			if _, err = tx.ExecContext(ctx, "INSERT INTO objects VALUES(?,?,?,?,0,?)", record.ID, record.Client, record.NativeID, pathKey(record.Observation.Path), string(encoded)); err != nil {
				if IsRetryable(err) {
					return err
				}
				return ErrConflict
			}
		}
		response, err := json.Marshal(receipt)
		if err != nil {
			return err
		}
		if _, err = tx.ExecContext(ctx, "INSERT INTO imports VALUES(?,?,?,?)", record.Client, receipt.Decision, receipt.RequestDigest, string(response)); err != nil {
			return err
		}
	}
	if c.validateRoot() != nil {
		return ErrUncertain
	}
	for _, plan := range plans {
		if err := c.verifyImportSeal(ctx, plan.seal); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// NAS names can differ only by normalization/case while the Mac namespace
// cannot. Refuse such aliases before importing or creating a published item.
func (c *ObjectCatalog) uniqueName(path string, mustExist bool) error {
	if path == "" {
		return nil
	}
	parent, name, e := c.parent(path)
	if e != nil {
		return e
	}
	defer parent.Close()
	key := pathKey(name)
	matches := 0
	exact := false
	for {
		names, err := parent.Readdirnames(256)
		for _, entry := range names {
			if pathKey(entry) == key {
				matches++
				exact = exact || entry == name
			}
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
	}
	if mustExist {
		if matches != 1 || !exact {
			return ErrConflict
		}
	} else if matches != 0 {
		return ErrOccupied
	}
	return nil
}

// A tagged digest is valid only for a file bound to a physical identity.
// Untagged observations keep their original MD5 and wire encoding.
func (o ObjectObservation) shaOnly() bool {
	return o.DigestVersion == 2 && o.Kind == "file" && o.MD5 == "" && objectHash(o.SHA256) && objectHash(o.PhysicalID)
}
func (o ObjectObservation) receiptFormat(previous ObjectObservation) ObjectObservation {
	if previous.shaOnly() && o.Kind == "file" {
		o.DigestVersion, o.MD5 = 2, ""
	}
	return o
}
func (o ObjectObservation) matchesBody(sha, md string, size int64) bool {
	return o.Kind == "file" && objectHash(o.SHA256) && o.SHA256 == sha && size == o.Size &&
		(o.shaOnly() || (o.DigestVersion == 0 && o.MD5 != "" && o.MD5 == md))
}
