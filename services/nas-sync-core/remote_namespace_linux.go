//go:build linux

package syncledger

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"strconv"
	"strings"
)

// RemoteNamespaceNativeID identifies a newly published remote file in a fresh
// scope. Unlike a rescued/legacy native ID, it names the exact NAS observation
// published by the namespace. It is not evidence that any local body matches.
// Once imported, ordinary CAS object versions govern subsequent changes.
func RemoteNamespaceNativeID(scope string, o ObjectObservation) string {
	parts := []string{"bindrive-remote-namespace-v1", scope, o.Path, o.Kind,
		strconv.FormatUint(o.Device, 10), strconv.FormatUint(o.Inode, 10),
		strconv.FormatInt(o.Size, 10), strconv.FormatInt(o.MTime, 10), strconv.FormatInt(o.CTime, 10)}
	sum := sha256.Sum256([]byte(strings.Join(parts, "\x00")))
	return "nas-remote-" + hex.EncodeToString(sum[:])
}

func isFreshRemoteNamespaceBaseline(r BaselineImport) bool {
	return r.Expected.Kind == "file" && r.LocalPresence == "placeholder" &&
		r.LocalSHA256 == "" && r.LegacyBase == nil && r.ExpectedRevision == "" &&
		objectHash(r.Expected.SHA256) && r.Expected.Device != 0 && r.Expected.Inode != 0 &&
		r.NativeID == RemoteNamespaceNativeID(r.Scope, r.Expected)
}

// Called under the catalog lock. Only this client's committed directory moves
// can explain a dormant placeholder's old path-derived identity.
func (c *ObjectCatalog) isRelocatedRemoteNamespaceBaseline(ctx context.Context, r BaselineImport) (bool, error) {
	if isFreshRemoteNamespaceBaseline(r) {
		return true, nil
	}
	if r.Expected.Kind != "file" || r.LocalPresence != "placeholder" || r.LocalSHA256 != "" || r.LegacyBase != nil || r.ExpectedRevision != "" {
		return false, nil
	}
	rows, err := c.db.QueryContext(ctx, "SELECT payload,receipt FROM mutations WHERE client=? AND state='committed' ORDER BY rowid DESC", r.Client)
	if err != nil {
		return false, err
	}
	defer rows.Close()
	observed := r.Expected
	for rows.Next() {
		var raw, rr string
		if err = rows.Scan(&raw, &rr); err != nil {
			return false, err
		}
		var work objectWork
		var receipt ObjectMutationReceipt
		if err = json.Unmarshal([]byte(raw), &work); err != nil {
			return false, err
		}
		if work.Request.Action != "move" || work.Before == nil || work.Before.Observation.Kind != "directory" || work.Request.Scope != r.Scope {
			continue
		}
		if err = json.Unmarshal([]byte(rr), &receipt); err != nil {
			return false, err
		}
		digest, err := objectDigest(work.Request)
		if err != nil {
			return false, err
		}
		if receipt.RequestDigest != digest || receipt.Operation != work.Request.Operation || receipt.Object.ID != work.Before.ID || receipt.Object.Deleted || receipt.Object.Observation.Path != work.Destination {
			return false, ErrConflict
		}
		if work.Destination == "" || !strings.HasPrefix(observed.Path, work.Destination+"/") {
			continue
		}
		observed.Path = work.Before.Observation.Path + strings.TrimPrefix(observed.Path, work.Destination)
		candidate := r
		candidate.Expected = observed
		if isFreshRemoteNamespaceBaseline(candidate) {
			return true, nil
		}
	}
	return false, rows.Err()
}
