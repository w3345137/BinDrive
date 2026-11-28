//go:build linux

package syncledger

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const MaxBaselineBatch = 64
const MaxBaselineBatchBytes = 64 << 20

type BaselineObservationRequest struct {
	Path     string `json:"path"`
	Kind     string `json:"kind"`
	Device   uint64 `json:"device"`
	Inode    uint64 `json:"inode"`
	Size     int64  `json:"size"`
	MTime    int64  `json:"mtime_ns"`
	CTime    int64  `json:"ctime_ns"`
	ObjectID string `json:"object_id,omitempty"`
	Revision string `json:"revision,omitempty"`
}

type BaselineObservationResult struct {
	Path        string             `json:"path"`
	Observation *ObjectObservation `json:"observation,omitempty"`
	Record      *ObjectRecord      `json:"record,omitempty"`
	Seal        string             `json:"seal,omitempty"`
	Code        string             `json:"code,omitempty"`
}

type BaselineSubmission struct {
	Request     BaselineImport `json:"request"`
	Seal        string         `json:"seal"`
	RequireSeal bool           `json:"require_seal,omitempty"`
}

var errBaselineObservationRequired = errors.New("fresh baseline observation required")

type BaselineBatchResult struct {
	Decision string           `json:"decision"`
	Receipt  *BaselineReceipt `json:"receipt,omitempty"`
	Code     string           `json:"code,omitempty"`
}

// A seal avoids reading the same body twice. It is valid only for this
// process and this complete observation. A restart falls back to hashing.
// Commit still checks the live inode, ctime, and ancestry under the fence.
type baselineSealKey struct {
	once sync.Once
	key  [32]byte
	err  error
}

func (k *baselineSealKey) sign(observation ObjectObservation) string {
	k.once.Do(func() { _, k.err = rand.Read(k.key[:]) })
	if k.err != nil {
		return ""
	}
	raw, err := json.Marshal(observation)
	if err != nil {
		return ""
	}
	mac := hmac.New(sha256.New, k.key[:])
	mac.Write(raw)
	return hex.EncodeToString(mac.Sum(nil))
}

func (k *baselineSealKey) valid(observation ObjectObservation, seal string) bool {
	return objectHash(seal) && hmac.Equal([]byte(seal), []byte(k.sign(observation)))
}

func baselineMigrationPath(path string) bool {
	if path == "" || discoveryExcluded(path) || strings.EqualFold(strings.Split(path, "/")[0], ".trash") ||
		strings.EqualFold(filepath.Base(path), ".DS_Store") {
		return false
	}
	_, err := parentParts(path)
	return err == nil
}

func baselineBatchSize(count int, sizes []int64) bool {
	if count == 0 || count > MaxBaselineBatch {
		return false
	}
	var total int64
	for _, size := range sizes {
		if size < 0 || (count > 1 && size > MaxBaselineBatchBytes-total) {
			return false
		}
		total += size
	}
	return true
}

func baselineBatchCode(err error) string {
	switch {
	case IsRetryable(err), errors.Is(err, errBaselineObservationRequired), errors.Is(err, context.DeadlineExceeded), errors.Is(err, context.Canceled):
		return "retry"
	case errors.Is(err, ErrInFlight):
		return "pending"
	case errors.Is(err, ErrUncertain), errors.Is(err, ErrRecoveryNeedsReview):
		return "review"
	case errors.Is(err, ErrScope):
		return "scope"
	default:
		return "held"
	}
}

func (c *ObjectCatalog) ObserveBaselineBatch(ctx context.Context, client string, requests []BaselineObservationRequest) ([]BaselineObservationResult, error) {
	sizes := make([]int64, 0, len(requests))
	paths := make(map[string]bool, len(requests))
	for _, request := range requests {
		key := pathKey(request.Path)
		if !baselineMigrationPath(request.Path) || paths[key] ||
			(request.Kind != "file" && request.Kind != "directory") ||
			(request.Kind == "directory" && request.Size != 0) ||
			request.Device == 0 || request.Inode == 0 ||
			(request.ObjectID == "") != (request.Revision == "") ||
			(request.ObjectID != "" && (!objectToken(request.ObjectID) || !objectHash(request.Revision))) {
			return nil, ErrConflict
		}
		paths[key] = true
		sizes = append(sizes, request.Size)
	}
	if !baselineBatchSize(len(requests), sizes) {
		return nil, ErrConflict
	}
	results := make([]BaselineObservationResult, 0, len(requests))
	for _, request := range requests {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		result := BaselineObservationResult{Path: request.Path}
		observation, record, err := c.observeBaselineCandidate(ctx, client, request)
		if err != nil {
			result.Code = baselineBatchCode(err)
		} else {
			result.Observation = &observation
			result.Record = record
			result.Seal = c.baselineSeals.sign(observation)
		}
		results = append(results, result)
	}
	return results, nil
}

func (c *ObjectCatalog) observeBaselineCandidate(ctx context.Context, client string, request BaselineObservationRequest) (ObjectObservation, *ObjectRecord, error) {
	var empty ObjectObservation
	if err := c.rejectOverlappingWork(ctx, objectWork{Destination: request.Path}); err != nil {
		return empty, nil, err
	}
	expected := ObjectObservation{Path: request.Path, Kind: request.Kind, Device: request.Device, Inode: request.Inode,
		Size: request.Size, MTime: request.MTime, CTime: request.CTime}
	var record *ObjectRecord
	if request.ObjectID != "" {
		current, err := c.Object(ctx, client, request.ObjectID)
		if err != nil {
			return empty, nil, err
		}
		if current.Deleted || current.Revision != request.Revision || current.Observation.Path != request.Path ||
			current.Observation.Kind != request.Kind || current.Observation.Device != request.Device ||
			current.Observation.Inode != request.Inode || (request.Kind == "file" &&
			(current.Observation.Size != request.Size || current.Observation.MTime != request.MTime || current.Observation.CTime != request.CTime)) {
			return empty, nil, ErrConflict
		}
		expected = current.Observation
		record = &current
	}
	// A committed file with an exact requested revision already has both body
	// hashes. Before sealing it, verify the inode generation, ctime, and
	// ancestry again. importBaseline repeats this check inside its commit.
	if record != nil && expected.Kind == "file" && objectHash(expected.PhysicalID) {
		if err := c.verifyImportSeal(ctx, expected); err != nil {
			return empty, nil, err
		}
		return expected, record, nil
	}
	observation, err := c.observeImportBody(ctx, expected)
	if err != nil {
		return empty, nil, err
	}
	if observation.Kind != request.Kind || observation.Device != request.Device || observation.Inode != request.Inode ||
		(request.Kind == "file" && (observation.Size != request.Size || observation.MTime != request.MTime || observation.CTime != request.CTime)) ||
		(record != nil && request.Kind == "file" && !observationMatches(observation, expected)) ||
		(record != nil && request.Kind == "directory" && !sameBaselineDirectory(observation, expected)) {
		return empty, nil, ErrConflict
	}
	// Keep the observation encoding used by an existing receipt.
	if record != nil {
		observation = expected
	}
	return observation, record, nil
}

func sameBaselineDirectory(now, expected ObjectObservation) bool {
	return now.Path == expected.Path && now.Kind == "directory" && expected.Kind == "directory" &&
		now.Device == expected.Device && now.Inode == expected.Inode &&
		(expected.PhysicalID == "" || now.PhysicalID == expected.PhysicalID)
}

func (c *ObjectCatalog) ImportBaselineBatch(ctx context.Context, client string, submissions []BaselineSubmission) ([]BaselineBatchResult, error) {
	sizes := make([]int64, 0, len(submissions))
	decisions := make(map[string]bool, len(submissions))
	natives := make(map[string]bool, len(submissions))
	paths := make(map[string]bool, len(submissions))
	for _, entry := range submissions {
		r := entry.Request
		path := pathKey(r.Expected.Path)
		if r.Scope != c.scope || r.Client != client {
			return nil, ErrScope
		}
		if !baselineMigrationPath(r.Expected.Path) ||
			(r.LocalPresence != "placeholder" && !(r.LocalPresence == "materialized" && r.Expected.Kind == "file")) ||
			(entry.RequireSeal && r.Expected.Kind != "file") ||
			r.LegacyBase != nil ||
			!objectToken(r.Decision) || decisions[r.Decision] || natives[r.NativeID] || paths[path] ||
			(entry.Seal != "" && !objectHash(entry.Seal)) {
			return nil, ErrConflict
		}
		decisions[r.Decision], natives[r.NativeID], paths[path] = true, true, true
		// An exact SHA-256 revision is checked against its existing head and
		// live metadata. importBaseline rejects mismatches without opening a body.
		size := r.Expected.Size
		if size >= 0 && r.Expected.shaOnly() && objectHash(r.ExpectedRevision) {
			size = 0
		}
		sizes = append(sizes, size)
	}
	if !baselineBatchSize(len(submissions), sizes) {
		return nil, ErrConflict
	}
	results := make([]BaselineBatchResult, 0, len(submissions))
	for len(submissions) > 0 {
		group := 0
		for group < len(submissions) && group < 4 {
			e := submissions[group]
			if e.RequireSeal || e.Seal != "" || e.Request.LocalPresence != "placeholder" || !e.Request.Expected.shaOnly() || !objectHash(e.Request.ExpectedRevision) {
				break
			}
			group++
		}
		if group > 1 {
			page, err := c.importIssuedGroup(ctx, submissions[:group])
			if err == nil {
				results = append(results, page...)
				submissions = submissions[len(page):]
				continue
			}
			if ctx.Err() != nil {
				return nil, ctx.Err()
			}
			// A concurrent edit or lost commit may affect just one member.
			// The original decision lookup in importBaseline handles both.
		}
		entry := submissions[0]
		submissions = submissions[1:]
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		result := BaselineBatchResult{Decision: entry.Request.Decision}
		receipt, err := c.importBaseline(ctx, entry.Request, entry.Seal, true, entry.RequireSeal)
		if err != nil {
			result.Code = baselineBatchCode(err)
		} else {
			result.Receipt = &receipt
		}
		results = append(results, result)
	}
	return results, nil
}

// Only previously issued SHA revisions reach this path. A small writer turn
// amortizes durable commits while allowing ordinary operations between groups.
func (c *ObjectCatalog) importIssuedGroup(ctx context.Context, entries []BaselineSubmission) ([]BaselineBatchResult, error) {
	lock, err := c.lockContext(ctx)
	if err != nil {
		return nil, err
	}
	defer lock.Close()
	if c.validateRoot() != nil {
		return nil, ErrUncertain
	}
	started := time.Now()
	var plans []baselinePlan
	var results []BaselineBatchResult
	for _, entry := range entries {
		r := entry.Request
		if err := c.validateBaselineRequest(r); err != nil {
			return nil, err
		}
		digest, err := objectDigest(r)
		if err != nil {
			return nil, err
		}
		plan, err := c.planBaseline(ctx, r, digest, r.Expected, true)
		if err != nil {
			return nil, err
		}
		if !plan.saved {
			plans = append(plans, plan)
		}
		results = append(results, BaselineBatchResult{Decision: r.Decision, Receipt: &plan.receipt})
		if time.Since(started) >= 50*time.Millisecond {
			break
		}
	}
	if len(plans) > 0 {
		if err := c.commitBaselinePlans(ctx, plans); err != nil {
			return nil, err
		}
	}
	return results, nil
}

func (c *ObjectCatalog) verifyMigrationReceipt(ctx context.Context, receipt BaselineReceipt) (BaselineReceipt, error) {
	lock, err := c.lockContext(ctx)
	if err != nil {
		return BaselineReceipt{}, err
	}
	defer lock.Close()
	return receipt, c.verifyMigrationRecord(ctx, receipt.Object)
}

func (c *ObjectCatalog) verifyMigrationRecord(ctx context.Context, record ObjectRecord) error {
	if err := c.rejectOverlappingWork(ctx, objectWork{Destination: record.Observation.Path}); err != nil {
		return err
	}
	current, err := c.record(ctx, record.ID)
	if err != nil {
		return err
	}
	if current != record || current.Deleted {
		return ErrConflict
	}
	if err := c.uniqueName(record.Observation.Path, true); err != nil {
		return err
	}
	if record.Observation.Kind == "directory" {
		_, err := c.check(ctx, record)
		return err
	}
	now, err := c.observePath(ctx, record.Observation.Path, false)
	if err != nil {
		return err
	}
	expected := record.Observation
	expected.SHA256, expected.MD5, expected.DigestVersion = "", "", 0
	if !observationMatches(now, expected) {
		return ErrConflict
	}
	return nil
}
