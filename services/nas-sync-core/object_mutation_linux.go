//go:build linux

package syncledger

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"golang.org/x/sys/unix"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type ObjectMutation struct {
	Scope              string `json:"scope"`
	Client             string `json:"client"`
	Operation          string `json:"operation"`
	Action             string `json:"action"`
	NativeID           string `json:"native_id"`
	ObjectID           string `json:"object_id"`
	ExpectedRevision   string `json:"expected_revision"`
	Parent             string `json:"parent"`
	Name               string `json:"name"`
	SHA256             string `json:"sha256"`
	Size               int64  `json:"size"`
	ExpectedTreeDigest string `json:"expected_tree_digest,omitempty"`
	MTimeNS            *int64 `json:"mtime_ns,omitempty"`
}

// A trash operation has the same conditional evacuation and durable tree
// protection requirements as a deletion, but remains a distinct journaled
// intent. In particular, historical cleanup deletes must never be presented
// as user-recoverable trash entries.
func evacuatesObject(action string) bool { return action == "delete" || action == "trash" }

type ObjectMutationReceipt struct {
	Operation     string       `json:"operation"`
	RequestDigest string       `json:"request_digest"`
	Object        ObjectRecord `json:"object"`
}
type ObjectMutationStatus struct {
	State   string                 `json:"state"`
	Receipt *ObjectMutationReceipt `json:"receipt,omitempty"`
}
type objectWork struct {
	DirectoryScanPending bool               `json:"directory_scan_pending,omitempty"`
	Protected            []objectProtection `json:"protected,omitempty"`
	Request              ObjectMutation     `json:"request"`
	Before               *ObjectRecord      `json:"before,omitempty"`
	Destination          string             `json:"destination"`
	SourceParent         ObjectObservation  `json:"source_parent"`
	DestinationParent    ObjectObservation  `json:"destination_parent"`
	NewName              string             `json:"new_name"`
	OldName              string             `json:"old_name"`
	Staged               *ObjectObservation `json:"staged,omitempty"`
	Tree                 []ObjectRecord     `json:"tree,omitempty"`
	RestoreTrash         *ObjectMutation    `json:"restore_trash,omitempty"`
	Adopted              bool               `json:"adopted,omitempty"`
}

type objectPrestage struct {
	name        string
	stat        unix.Stat_t
	observation ObjectObservation
}

// A bounded set of advisory stripes fences the same operation across service
// processes while its body is received outside the catalog lock. A stripe
// collision may temporarily report pending; it can never report false absence.
func (c *ObjectCatalog) mutationStreamLock(r ObjectMutation) (*os.File, error) {
	if c.validateRoot() != nil {
		return nil, ErrUncertain
	}
	sum := sha256.Sum256([]byte(r.Scope + "\x00" + r.Client + "\x00" + r.Operation))
	return operationLock(c.stage, Request{Scope: c.scope, Client: "catalog-v2-stream", Operation: hex.EncodeToString(sum[:1])})
}

func (c *ObjectCatalog) removeUnpreparedStage(name string, original unix.Stat_t) {
	var current unix.Stat_t
	if unix.Fstatat(int(c.stage.Fd()), name, &current, unix.AT_SYMLINK_NOFOLLOW) == nil &&
		current.Mode&unix.S_IFMT == unix.S_IFREG && current.Dev == original.Dev && current.Ino == original.Ino && current.Nlink == 1 {
		if unix.Unlinkat(int(c.stage.Fd()), name, 0) == nil {
			_ = c.stage.Sync()
		}
	}
}

type contextBodyReader struct {
	ctx  context.Context
	body io.Reader
}

func (r contextBodyReader) Read(p []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.body.Read(p)
}

func (c *ObjectCatalog) prestageBody(ctx context.Context, r ObjectMutation, body io.Reader) (_ *objectPrestage, err error) {
	if body == nil || c.validateRoot() != nil {
		return nil, ErrConflict
	}
	digest, err := objectDigest(r)
	if err != nil {
		return nil, err
	}
	nonce, err := randomHex()
	if err != nil {
		return nil, err
	}
	name := "v2-" + digest + "-" + nonce
	fd, err := unix.Openat(int(c.stage.Fd()), name, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), "retained-new-content")
	var created unix.Stat_t
	if err = unix.Fstat(fd, &created); err != nil {
		f.Close()
		return nil, err
	}
	keep := false
	defer func() {
		_ = f.Close()
		if !keep {
			c.removeUnpreparedStage(name, created)
		}
	}()
	n, err := io.Copy(f, io.LimitReader(contextBodyReader{ctx: ctx, body: body}, r.Size+1))
	if err != nil {
		return nil, err
	}
	if n != r.Size {
		return nil, ErrConflict
	}
	if err = f.Sync(); err != nil {
		return nil, err
	}
	if err = c.stage.Sync(); err != nil {
		return nil, err
	}
	observed, err := observeEntry(ctx, c.stage, name, "", c.max)
	if err != nil {
		return nil, err
	}
	if observed.Kind != "file" || observed.SHA256 != r.SHA256 || observed.Size != r.Size {
		return nil, ErrConflict
	}
	keep = true
	return &objectPrestage{name: name, stat: created, observation: observed}, nil
}

func (c *ObjectCatalog) validateMutation(r ObjectMutation) error {
	if r.Scope != c.scope {
		return ErrScope
	}
	if !objectToken(r.Client) || !objectToken(r.Operation) || !objectToken(r.NativeID) || r.Size < 0 || r.Size > c.max {
		return ErrConflict
	}
	switch r.Action {
	case "create-file", "create-directory":
		if r.ExpectedRevision != "" || r.ObjectID != objectID(c.scope, r.Client, r.NativeID) {
			return ErrConflict
		}
	case "replace", "move", "delete", "trash", "restore-trash", "set-mtime":
		if !objectHash(r.ExpectedRevision) || r.ObjectID != objectID(c.scope, r.Client, r.NativeID) {
			return ErrConflict
		}
	default:
		return ErrConflict
	}
	// Until listing, restore, File Provider enumeration and end-to-end
	// recovery are complete, no normal build may accept a trash operation.
	if (r.Action == "trash" || r.Action == "restore-trash") && !experimentalTrashEnabled {
		return ErrConflict
	}
	if !evacuatesObject(r.Action) {
		parts, e := parentParts(r.Name)
		if e != nil || len(parts) != 1 || !objectToken(r.Parent) {
			return ErrConflict
		}
	} else if r.Parent != "" || r.Name != "" {
		return ErrConflict
	}
	if r.ExpectedTreeDigest != "" && (!evacuatesObject(r.Action) || !objectHash(r.ExpectedTreeDigest)) {
		return ErrConflict
	}
	if (r.Action == "set-mtime") != (r.MTimeNS != nil) {
		return ErrConflict
	}
	if r.Action == "replace" || r.Action == "create-file" {
		if !objectHash(r.SHA256) {
			return ErrConflict
		}
	} else if r.SHA256 != "" || r.Size != 0 {
		return ErrConflict
	}
	return nil
}
func (c *ObjectCatalog) loadWork(ctx context.Context, r ObjectMutation) (objectWork, ObjectMutationStatus, error) {
	var work objectWork
	var state ObjectMutationStatus
	var digest, payload string
	var receipt sql.NullString
	e := c.db.QueryRowContext(ctx, "SELECT digest,state,payload,receipt FROM mutations WHERE client=? AND operation=?", r.Client, r.Operation).Scan(&digest, &state.State, &payload, &receipt)
	if errors.Is(e, sql.ErrNoRows) {
		return work, state, ErrUnknownOperation
	}
	if e != nil {
		return work, state, e
	}
	want, e := objectDigest(r)
	if e != nil || want != digest {
		return work, state, ErrConflict
	}
	if e = json.Unmarshal([]byte(payload), &work); e != nil {
		return work, state, e
	}
	if receipt.Valid {
		state.Receipt = &ObjectMutationReceipt{}
		e = json.Unmarshal([]byte(receipt.String), state.Receipt)
	}
	return work, state, e
}

// Status never initiates a mutation. An explicit Apply of the SAME request
// resumes its durable journal; an unknown request does not authorize retry.
func (c *ObjectCatalog) MutationStatus(ctx context.Context, r ObjectMutation) (ObjectMutationStatus, error) {
	if e := c.validateMutation(r); e != nil {
		return ObjectMutationStatus{}, e
	}
	// A single SQLite journal row is an atomic committed snapshot. Status
	// must remain observable while Apply hashes a large tree under its fence.
	// "prepared" is nonterminal; this read never resumes or mutates the work.
	_, state, e := c.loadWork(ctx, r)
	if errors.Is(e, ErrUnknownOperation) {
		// Receiving/preparing work precedes the durable row. Report pending
		// while that exact operation's stream fence is held, never absence.
		// Already durable receipts above need neither fence nor global lock.
		stream, lockErr := c.mutationStreamLock(r)
		if lockErr != nil {
			return ObjectMutationStatus{}, lockErr
		}
		defer stream.Close()
		// Older in-flight executors can own the catalog before persisting
		// their intent. A nonblocking check preserves conservative absence.
		catalog, lockErr := c.lock()
		if lockErr != nil {
			return ObjectMutationStatus{}, lockErr
		}
		defer catalog.Close()
		_, state, e = c.loadWork(ctx, r)
	}
	return state, e
}
func (c *ObjectCatalog) Apply(ctx context.Context, r ObjectMutation, body io.Reader) (ObjectMutationReceipt, error) {
	var empty ObjectMutationReceipt
	if e := c.validateMutation(r); e != nil {
		return empty, e
	}
	streamLock, e := c.mutationStreamLock(r)
	if e != nil {
		return empty, e
	}
	defer streamLock.Close()
	lock, e := c.lockContext(ctx)
	if e != nil {
		return empty, e
	}
	defer func() {
		if lock != nil {
			lock.Close()
		}
	}()
	yield := func(task func() error) error {
		lock.Close()
		lock = nil
		taskErr := task()
		var lockErr error
		lock, lockErr = c.lockContext(ctx)
		if lockErr != nil {
			return lockErr
		}
		return taskErr
	}
	finish := func(work objectWork) (ObjectMutationReceipt, error) {
		if work.DirectoryScanPending {
			return c.resumeDirectoryScan(ctx, work, yield)
		}
		return c.finishWorkYielding(ctx, work, yield)
	}
	work, status, e := c.loadWork(ctx, r)
	if e == nil {
		if status.State == "committed" && status.Receipt != nil {
			return *status.Receipt, nil
		}
		if status.State != "prepared" {
			return empty, ErrRecoveryNeedsReview
		}
		return finish(work)
	}
	if !errors.Is(e, ErrUnknownOperation) {
		lock.Close()
		return empty, e
	}
	if evacuatesObject(r.Action) && r.ExpectedTreeDigest != "" {
		old, err := c.record(ctx, r.ObjectID)
		if err != nil {
			return empty, err
		}
		if old.Observation.Kind == "directory" {
			intent, err := c.directoryScanIntent(ctx, r, old)
			if err != nil {
				return empty, err
			}
			digest, _ := objectDigest(r)
			payload, _ := json.Marshal(intent)
			if _, err = c.db.ExecContext(ctx, "INSERT INTO mutations VALUES(?,?,?,?,'prepared',?,NULL)", r.Client, r.Operation, r.ObjectID, digest, string(payload)); err != nil {
				return empty, err
			}
			return finish(intent)
		}
	}
	var staged *objectPrestage
	retained := false
	if r.Action == "create-file" || r.Action == "replace" {
		// Receiving and hashing an untrusted body may take minutes. Keep the
		// same-operation fence, but release the global catalog for other work.
		lock.Close()
		staged, e = c.prestageBody(ctx, r, body)
		if e != nil {
			return empty, e
		}
		defer func() {
			if !retained && staged != nil {
				c.removeUnpreparedStage(staged.name, staged.stat)
			}
		}()
		lock, e = c.lockContext(ctx)
		if e != nil {
			return empty, e
		}
		work, status, e = c.loadWork(ctx, r)
		if e == nil {
			if status.State == "committed" && status.Receipt != nil {
				return *status.Receipt, nil
			}
			if status.State != "prepared" {
				return empty, ErrRecoveryNeedsReview
			}
			return finish(work)
		}
		if !errors.Is(e, ErrUnknownOperation) {
			lock.Close()
			return empty, e
		}
	}
	work, e = c.prepareWorkWithStage(ctx, r, body, staged, yield)
	if e != nil {
		return empty, e
	}
	if work.Adopted && staged != nil {
		// The existing bytes were adopted; the uploaded body is not published.
		c.removeUnpreparedStage(staged.name, staged.stat)
		staged = nil
	}
	digest, _ := objectDigest(r)
	payload, _ := json.Marshal(work)
	// An ambiguous database result may have persisted the journal. Never
	// remove its staged body after attempting the durable insert.
	retained = true
	if _, e = c.db.ExecContext(ctx, "INSERT INTO mutations VALUES(?,?,?,?,'prepared',?,NULL)", r.Client, r.Operation, r.ObjectID, digest, string(payload)); e != nil {
		if IsRetryable(e) {
			return empty, e
		}
		return empty, ErrInFlight
	}
	return finish(work)
}
func (c *ObjectCatalog) prepareWork(ctx context.Context, r ObjectMutation, body io.Reader) (objectWork, error) {
	return c.prepareWorkWithStage(ctx, r, body, nil, nil)
}

func (c *ObjectCatalog) prepareWorkWithStage(ctx context.Context, r ObjectMutation, body io.Reader, prestaged *objectPrestage, yield func(func() error) error) (objectWork, error) {
	if r.Action == "restore-trash" {
		return c.prepareExperimentalRestore(ctx, r)
	}
	work := objectWork{Request: r}
	if r.Action == "create-file" || r.Action == "create-directory" {
		if _, err := c.record(ctx, r.ObjectID); !errors.Is(err, ErrUnknownOperation) {
			if err != nil {
				return work, err
			}
			return work, ErrConflict
		}
	}

	digest, _ := objectDigest(r)
	work.OldName = "v2-" + digest + "-retained"
	if r.Action != "create-file" && r.Action != "create-directory" {
		old, e := c.record(ctx, r.ObjectID)
		if e != nil {
			return work, e
		}
		if old.Client != r.Client || old.NativeID != r.NativeID || old.Revision != r.ExpectedRevision || old.Deleted || old.Observation.Path == "" {
			return work, ErrConflict
		}
		if e = c.checkMutationSource(ctx, old); e != nil {
			return work, e
		}
		if (r.Action == "replace" || r.Action == "set-mtime") && old.Observation.Kind != "file" {
			return work, ErrConflict
		}
		if evacuatesObject(r.Action) && old.Observation.Kind == "directory" {
			tree, err := c.importedTree(ctx, old)
			if err != nil {
				return work, err
			}
			if len(tree) > 1 || c.requireEmpty(old.Observation.Path) != nil || r.ExpectedTreeDigest != "" {
				digest, err := objectTreeDigest(tree)
				if err != nil {
					return work, err
				}
				if digest != r.ExpectedTreeDigest {
					return work, ErrConflict
				}
				directory, err := c.walker.openPath(old.Observation.Path)
				if err != nil {
					return work, err
				}
				err = c.verifyTree(ctx, directory, tree, old.Observation.Path)
				directory.Close()
				if err != nil {
					return work, err
				}
				work.Tree = tree
			}
		} else if r.ExpectedTreeDigest != "" {
			return work, ErrConflict
		}
		work.Before = &old
		parent := filepath.Dir(old.Observation.Path)
		if parent == "." {
			parent = ""
		}
		work.SourceParent, e = c.observe(ctx, parent)
		if e != nil {
			return work, e
		}
	}
	if !evacuatesObject(r.Action) {
		parent, e := c.record(ctx, r.Parent)
		if e != nil {
			return work, e
		}
		if parent.Client != r.Client || parent.Observation.Kind != "directory" {
			return work, ErrConflict
		}
		work.DestinationParent, e = c.check(ctx, parent)
		if e != nil {
			return work, e
		}
		work.Destination = filepath.Join(parent.Observation.Path, r.Name)
		if work.Before != nil && work.Before.Observation.Kind == "directory" && strings.HasPrefix(work.Destination, work.Before.Observation.Path+"/") {
			return work, ErrConflict
		}
		if (r.Action == "replace" || r.Action == "set-mtime") && (work.Destination != work.Before.Observation.Path || r.Parent != work.Before.Parent) {
			return work, ErrConflict
		}
		adopted := false
		if r.Action == "create-file" {
			existing, err := c.observe(ctx, work.Destination)
			if err == nil {
				if existing.Kind != "file" || existing.Size != r.Size || existing.SHA256 != r.SHA256 {
					return work, ErrOccupied
				}
				var owners int
				if err = c.db.QueryRowContext(ctx, "SELECT count(*) FROM objects WHERE path_key=? AND deleted=0", pathKey(work.Destination)).Scan(&owners); err != nil {
					return work, err
				}
				if owners != 0 {
					return work, ErrOccupied
				}
				work.Staged = &existing
				work.Adopted = true
				adopted = true
			} else if !errors.Is(err, os.ErrNotExist) {
				return work, err
			}
		}
		if r.Action != "replace" && r.Action != "set-mtime" && !adopted {
			caseOnly := r.Action == "move" && work.Before.Observation.Path != work.Destination && pathKey(work.Before.Observation.Path) == pathKey(work.Destination)
			if caseOnly {
				if e = c.uniqueName(work.Before.Observation.Path, true); e != nil {
					return work, e
				}
			} else {
				if e = c.uniqueName(work.Destination, false); e != nil {
					return work, e
				}
				if _, e = c.observe(ctx, work.Destination); !errors.Is(e, os.ErrNotExist) {
					if e == nil {
						return work, ErrOccupied
					}
					return work, e
				}
			}
		}
		var occupied int
		if e = c.db.QueryRowContext(ctx, "SELECT count(*) FROM objects WHERE path_key=? AND deleted=0 AND id<>?", pathKey(work.Destination), r.ObjectID).Scan(&occupied); e != nil {
			return work, e
		}
		if occupied != 0 {
			return work, ErrOccupied
		}
	}
	if e := c.verifyMutationMounts(work); e != nil {
		return work, e
	}
	if e := c.rejectOverlappingWork(ctx, work); e != nil {
		return work, e
	}
	if (r.Action == "replace" || r.Action == "create-file" || r.Action == "create-directory") && !work.Adopted {
		var e error
		if prestaged != nil {
			if r.Action == "create-directory" {
				return work, ErrConflict
			}
			work.NewName = prestaged.name
		} else {
			var nonce string
			nonce, e = randomHex()
			if e != nil {
				return work, e
			}
			work.NewName = "v2-" + digest + "-" + nonce
		}
		if r.Action == "create-directory" {
			if e = unix.Mkdirat(int(c.stage.Fd()), work.NewName, 0700); e != nil {
				return work, e
			}
		} else if prestaged == nil {
			fd, e := unix.Openat(int(c.stage.Fd()), work.NewName, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
			if e != nil {
				return work, e
			}
			f := os.NewFile(uintptr(fd), "retained-new-content")
			if body == nil {
				f.Close()
				return work, ErrConflict
			}
			n, e := io.Copy(f, io.LimitReader(body, r.Size+1))
			if e == nil {
				e = f.Sync()
			}
			f.Close()
			if e != nil {
				return work, e
			}
			if n != r.Size {
				return work, ErrConflict
			}
		}
		if e = c.stage.Sync(); e != nil {
			return work, e
		}
		var observed ObjectObservation
		if prestaged != nil {
			observed = prestaged.observation
			observed.Path = work.Destination
			e = c.checkStage(ctx, work.NewName, observed)
		} else {
			observed, e = observeEntry(ctx, c.stage, work.NewName, work.Destination, c.max)
		}
		if e != nil {
			return work, e
		}
		if observed.Kind == "file" && (observed.SHA256 != r.SHA256 || observed.Size != r.Size) {
			return work, ErrConflict
		}
		work.Staged = &observed
	}
	if yield != nil && work.Before != nil && work.Before.Observation.Kind == "file" {
		// The operation stream is exclusive. Do not reserve the entire catalog
		// during the independent protection copy or a same-tick verification.
		before := *work.Before
		if e := yield(func() error {
			if r.Action == "move" && time.Since(time.Unix(0, before.Observation.CTime)) < time.Second {
				_, err := c.check(ctx, before)
				return err
			}
			return c.protectBefore(ctx, &work)
		}); e != nil {
			return work, e
		}
		current, err := c.record(ctx, before.ID)
		if err != nil {
			return work, err
		}
		if current != before {
			return work, ErrConflict
		}
		if err = c.rejectOverlappingWork(ctx, work); err != nil {
			return work, err
		}
		if err = c.checkMutationSource(ctx, current); err != nil {
			return work, err
		}
	} else if e := c.protectBefore(ctx, &work); e != nil {
		return work, e
	}
	return work, nil
}
func (c *ObjectCatalog) checkStage(ctx context.Context, name string, expected ObjectObservation) error {
	now, err := observeEntryWithMode(ctx, c.stage, name, expected.Path, c.max, false)
	if err != nil {
		return err
	}
	expected.SHA256, expected.MD5, expected.DigestVersion = "", "", 0
	if !observationMatches(now, expected) {
		return ErrConflict
	}
	return nil
}

func (c *ObjectCatalog) requireEmpty(path string) error {
	f, e := c.walker.openPath(path)
	if e != nil {
		return e
	}
	defer f.Close()
	names, e := f.Readdirnames(1)
	if len(names) > 0 {
		return ErrConflict
	}
	if e != io.EOF {
		return e
	}
	return nil
}

// The catalog already holds a verified digest. Require the same physical
// object and unchanged stat (including ctime) before reusing that evidence.
// Unidentified legacy files retain the original full comparison.
func (c *ObjectCatalog) checkMutationSource(ctx context.Context, record ObjectRecord) error {
	if record.Observation.Kind == "file" && objectHash(record.Observation.PhysicalID) && objectHash(record.Observation.SHA256) {
		return c.verifyImportSeal(ctx, record.Observation)
	}
	_, err := c.check(ctx, record)
	return err
}

// Hash a published file without occupying the global writer. The prepared
// operation still owns both paths. Recheck the exact observation after yield
// so a same-size external write during admission cannot receive a receipt.
func (c *ObjectCatalog) observePublication(ctx context.Context, path string, yield func(func() error) error) (ObjectObservation, error) {
	found, err := c.observePath(ctx, path, false)
	if err != nil || found.Kind != "file" {
		return found, err
	}
	err = yield(func() error {
		var readErr error
		found, readErr = c.observe(ctx, path)
		return readErr
	})
	if err != nil {
		return ObjectObservation{}, err
	}
	return found, c.verifyImportSeal(ctx, found)
}

func sameObjectBytes(a, b ObjectObservation) bool {
	return a.Kind == b.Kind && a.Device == b.Device && a.Inode == b.Inode && (b.PhysicalID == "" || a.PhysicalID == b.PhysicalID) && a.Size == b.Size && a.SHA256 == b.SHA256 && a.receiptFormat(b).MD5 == b.MD5 && (a.Kind == "directory" || a.MTime == b.MTime)
}
func (c *ObjectCatalog) checkParent(expected ObjectObservation) error {
	now, e := c.observe(context.Background(), expected.Path)
	if e != nil {
		return e
	}
	if now.Kind != "directory" || now.Device != expected.Device || now.Inode != expected.Inode || (expected.PhysicalID != "" && now.PhysicalID != expected.PhysicalID) {
		return ErrUncertain
	}
	return nil
}
func (c *ObjectCatalog) review(ctx context.Context, w objectWork) error {
	_, e := c.db.ExecContext(ctx, "UPDATE mutations SET state='review' WHERE client=? AND operation=? AND state='prepared'", w.Request.Client, w.Request.Operation)
	if e != nil {
		return e
	}
	return ErrRecoveryNeedsReview
}
func (c *ObjectCatalog) finishWork(ctx context.Context, w objectWork) (ObjectMutationReceipt, error) {
	return c.finishWorkYielding(ctx, w, func(task func() error) error { return task() })
}
func (c *ObjectCatalog) finishWorkYielding(ctx context.Context, w objectWork, yield func(func() error) error) (ObjectMutationReceipt, error) {
	var empty ObjectMutationReceipt
	r := w.Request
	if r.Action == "restore-trash" {
		return c.finishExperimentalRestore(ctx, w)
	}
	// Admission failure leaves the original operation prepared for retry.
	// Only a failed proof, observed after successful re-entry, needs review.
	verify := func(task func() error) error {
		var proofErr error
		if err := yield(func() error { proofErr = task(); return nil }); err != nil {
			return err
		}
		if proofErr != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return c.review(ctx, w)
		}
		return nil
	}
	if len(w.Protected) > 0 || w.Before != nil && (evacuatesObject(r.Action) || r.Action == "replace" || r.Action == "set-mtime") {
		if e := verify(func() error { return c.verifyProtection(ctx, w) }); e != nil {
			return empty, e
		}
	}
	retained := func() (ObjectObservation, error) {
		var old ObjectObservation
		read := func() error {
			var err error
			old, err = observeEntry(ctx, c.stage, w.OldName, w.Before.Observation.Path, c.max)
			return err
		}
		var err error
		if w.Before.Observation.Kind == "file" {
			err = yield(read)
		} else {
			err = read()
		}
		return old, err
	}
	if e := ctx.Err(); e != nil {
		return empty, e
	}
	if w.Request.Action == "set-mtime" {
		return c.finishMTime(ctx, w)
	}
	if e := c.verifyMutationMounts(w); e != nil {
		return empty, e
	}
	if w.Before != nil {
		if e := c.checkParent(w.SourceParent); e != nil {
			return empty, e
		}
	}
	if !evacuatesObject(r.Action) {
		if e := c.checkParent(w.DestinationParent); e != nil {
			return empty, e
		}
	}

	if w.Before != nil {
		current, e := c.record(ctx, r.ObjectID)
		if e != nil {
			return empty, e
		}
		if current.Revision != r.ExpectedRevision || current.Deleted {
			return empty, c.review(ctx, w)
		}
	}
	// Recognize a publication made before a crash/receipt by exact inode and
	// content, never merely the same destination path or equal bytes.
	if !evacuatesObject(r.Action) {
		found, e := c.observePublication(ctx, w.Destination, yield)
		expected := w.Staged
		if r.Action == "move" {
			expected = &w.Before.Observation
		}
		if e == nil && sameObjectBytes(found, *expected) {
			if w.Before != nil && r.Action != "move" {
				old, err := retained()
				if err != nil && !errors.Is(err, os.ErrNotExist) {
					return empty, err
				}
				if err != nil || !sameObjectBytes(old, w.Before.Observation) {
					return empty, c.review(ctx, w)
				}
			}
			if e = c.uniqueName(w.Destination, true); e != nil {
				return empty, c.review(ctx, w)
			}
			return c.commitWork(ctx, w, found)
		}
		if e == nil && (r.Action != "replace" || !sameObjectBytes(found, w.Before.Observation)) {
			return empty, ErrOccupied
		}
		if e != nil && !errors.Is(e, os.ErrNotExist) {
			return empty, e
		}
	}
	var movedSource *ObjectObservation
	if w.Before != nil {
		old, e := retained()
		if errors.Is(e, os.ErrNotExist) {
			if e = c.checkParent(w.SourceParent); e != nil {
				return empty, e
			}
			if e = c.checkMutationSource(ctx, *w.Before); e != nil {
				return empty, e
			}
			source, name, openErr := c.parent(w.Before.Observation.Path)
			if openErr != nil {
				return empty, openErr
			}
			defer source.Close()
			if e = unix.Renameat2(int(source.Fd()), name, int(c.stage.Fd()), w.OldName, unix.RENAME_NOREPLACE); e != nil {
				return empty, e
			}
			if e = source.Sync(); e != nil {
				return empty, e
			}
			if e = c.stage.Sync(); e != nil {
				return empty, e
			}
			old, e = retained()
		}
		if e != nil && !errors.Is(e, os.ErrNotExist) {
			return empty, e
		}
		if e != nil || !sameObjectBytes(old, w.Before.Observation) {
			return empty, c.review(ctx, w)
		}
		if r.Action == "move" {
			movedSource = &old
		}
		if evacuatesObject(r.Action) {
			if old.Kind == "directory" {
				fd, e := unix.Openat(int(c.stage.Fd()), w.OldName, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
				if e != nil {
					return empty, e
				}
				f := os.NewFile(uintptr(fd), "retained-directory")
				if len(w.Tree) > 0 {
					err := verify(func() error { return c.verifyTree(ctx, f, w.Tree, w.Before.Observation.Path) })
					f.Close()
					if err != nil {
						return empty, err
					}
				} else {
					names, e := f.Readdirnames(1)
					f.Close()
					if len(names) > 0 || e != io.EOF {
						return empty, c.review(ctx, w)
					}
				}
			}
			if _, e = c.observe(ctx, w.Before.Observation.Path); !errors.Is(e, os.ErrNotExist) {
				return empty, c.review(ctx, w)
			}
			return c.commitWork(ctx, w, old)
		}
	}
	if e := c.checkParent(w.DestinationParent); e != nil {
		return empty, e
	}
	destination, name, e := c.parent(w.Destination)
	if e != nil {
		return empty, e
	}
	defer destination.Close()
	stageName := w.NewName
	expected := w.Staged
	if r.Action == "move" {
		stageName = w.OldName
		expected = &w.Before.Observation
	}
	if movedSource != nil {
		expected = movedSource
	}
	if e = c.checkStage(ctx, stageName, *expected); e != nil {
		return empty, c.review(ctx, w)
	}
	if e = unix.Renameat2(int(c.stage.Fd()), stageName, int(destination.Fd()), name, unix.RENAME_NOREPLACE); e != nil {
		if errors.Is(e, unix.EEXIST) {
			return empty, ErrOccupied
		}
		return empty, e
	}
	if e = c.stage.Sync(); e != nil {
		return empty, e
	}
	if e = destination.Sync(); e != nil {
		return empty, e
	}
	found, e := c.observePublication(ctx, w.Destination, yield)
	if e != nil {
		return empty, e
	}
	if !sameObjectBytes(found, *expected) {
		return empty, c.review(ctx, w)
	}
	if e = c.uniqueName(w.Destination, true); e != nil {
		return empty, c.review(ctx, w)
	}
	return c.commitWork(ctx, w, found)
}
func (c *ObjectCatalog) commitWork(ctx context.Context, w objectWork, observed ObjectObservation) (ObjectMutationReceipt, error) {
	// Also needed when recovering a rename that happened before the original
	// process synced its directories. SQLite FULL alone cannot sync namespace.
	if e := c.stage.Sync(); e != nil {
		return ObjectMutationReceipt{}, e
	}
	parents := []ObjectObservation{}
	if w.Before != nil {
		parents = append(parents, w.SourceParent)
	}
	if !evacuatesObject(w.Request.Action) {
		parents = append(parents, w.DestinationParent)
	}
	for _, expected := range parents {
		if e := c.checkParent(expected); e != nil {
			return ObjectMutationReceipt{}, e
		}
		f, e := c.walker.openPath(expected.Path)
		if e != nil {
			return ObjectMutationReceipt{}, e
		}
		e = f.Sync()
		f.Close()
		if e != nil {
			return ObjectMutationReceipt{}, e
		}
	}

	r := w.Request
	digest, _ := objectDigest(r)
	o := ObjectRecord{ID: r.ObjectID, Client: r.Client, NativeID: r.NativeID, Parent: r.Parent, Revision: digest, Observation: observed, Deleted: evacuatesObject(r.Action)}
	if o.Deleted {
		o.Parent = w.Before.Parent
		observed.Path = w.Before.Observation.Path
	}
	if w.Before != nil {
		observed = observed.receiptFormat(w.Before.Observation)
	}
	o.Observation = observed
	receipt := ObjectMutationReceipt{Operation: r.Operation, RequestDigest: digest, Object: o}
	tx, e := c.db.BeginTx(ctx, nil)
	if e != nil {
		return receipt, e
	}
	defer tx.Rollback()
	save := func(value ObjectRecord) error {
		raw, _ := json.Marshal(value)
		_, err := tx.ExecContext(ctx, "INSERT INTO objects VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET path_key=excluded.path_key,deleted=excluded.deleted,payload=excluded.payload", value.ID, value.Client, value.NativeID, pathKey(value.Observation.Path), value.Deleted, string(raw))
		return err
	}
	if e = save(o); e != nil {
		return receipt, e
	}
	if r.Action == "move" && o.Observation.Kind == "directory" {
		// One set update retains the existing per-object feed triggers. The
		// display path and its folded key can have different Unicode lengths.
		oldPath, newPath := w.Before.Observation.Path, o.Observation.Path
		oldKey := pathKey(oldPath)
		_, e = tx.ExecContext(ctx, `UPDATE objects SET
            path_key=?1 || substr(path_key,length(?2)+1),
            payload=json_set(payload,'$.observation.path',?3 || substr(json_extract(payload,'$.observation.path'),length(?4)+1))
            WHERE deleted=0 AND path_key>=?2||'/' AND path_key<?2||'0'
              AND substr(json_extract(payload,'$.observation.path'),1,length(?4)+1)=?4||'/'`,
			pathKey(newPath), oldKey, newPath, oldPath)
		if e != nil {
			return receipt, e
		}
	}
	if evacuatesObject(r.Action) {
		for _, child := range w.Tree {
			if child.ID != o.ID {
				child.Deleted = true
				child.Revision = digest
				if e = save(child); e != nil {
					return receipt, e
				}
			}
		}
	}

	raw, _ := json.Marshal(receipt)
	result, e := tx.ExecContext(ctx, "UPDATE mutations SET state='committed',receipt=? WHERE client=? AND operation=? AND state='prepared'", string(raw), r.Client, r.Operation)
	if e != nil {
		return receipt, e
	}
	n, e := result.RowsAffected()
	if e != nil || n != 1 {
		return receipt, ErrConflict
	}
	if c.validateRoot() != nil {
		return receipt, ErrUncertain
	}
	e = tx.Commit()
	return receipt, e
}

func (c *ObjectCatalog) rejectOverlappingWork(ctx context.Context, work objectWork) error {
	paths := func(w objectWork) []string {
		var out []string
		if w.Before != nil {
			out = append(out, pathKey(w.Before.Observation.Path))
		}
		if !evacuatesObject(w.Request.Action) {
			out = append(out, pathKey(w.Destination))
		}
		return out
	}
	current := paths(work)
	rows, e := c.db.QueryContext(ctx, "SELECT payload FROM mutations WHERE state IN ('prepared','review')")
	if e != nil {
		return e
	}
	defer rows.Close()
	for rows.Next() {
		var raw string
		if e = rows.Scan(&raw); e != nil {
			return e
		}
		var prior objectWork
		if e = json.Unmarshal([]byte(raw), &prior); e != nil {
			return e
		}
		// Only the same authenticated, digest-checked operation may resume
		// its own durable subtree fence. Refresh/import callers cannot use it.
		if work.Request.Operation != "" && prior.Request.Client == work.Request.Client && prior.Request.Operation == work.Request.Operation {
			continue
		}
		for _, a := range current {
			for _, b := range paths(prior) {
				if a == b || strings.HasPrefix(a, b+"/") || strings.HasPrefix(b, a+"/") {
					return ErrInFlight
				}
			}
		}
	}
	return rows.Err()
}
