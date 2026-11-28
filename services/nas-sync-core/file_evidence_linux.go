//go:build linux

package syncledger

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
)

// FileEvidence identifies a service-owned commit. Content equality alone must
// never produce this receipt (in particular, /v1/equivalent cannot use it).
type FileEvidence struct {
	Operation     string `json:"operation"`
	RequestDigest string `json:"request_digest"`
	ObjectID      string `json:"object_id"`
	Revision      string `json:"revision"`
	Kind          string `json:"kind"`
	Device        uint64 `json:"device"`
	Inode         uint64 `json:"inode"`
	Size          int64  `json:"size"`
	SHA256        string `json:"sha256"`
}

// CommittedFileEvidence binds freshly verified publication evidence to the
// durable request and staging identity. Call after VerifyCommitted or
// PublishStagedChecked; it does not replace their current filesystem checks.
func (l *Ledger) CommittedFileEvidence(ctx context.Context, r Request, ev PublicationEvidence) (FileEvidence, error) {
	if err := l.ValidateRequest(r); err != nil {
		return FileEvidence{}, err
	}
	if r.Kind != "" {
		return FileEvidence{}, ErrConflict
	}
	payload, err := json.Marshal(r)
	if err != nil {
		return FileEvidence{}, err
	}
	digest := sha256.Sum256(payload)
	rec, err := l.Lookup(ctx, r.Scope, r.Client, r.Operation)
	if err != nil {
		return FileEvidence{}, err
	}
	if rec.RequestDigest != hex.EncodeToString(digest[:]) {
		return FileEvidence{}, ErrConflict
	}
	if rec.State != "committed" {
		return FileEvidence{}, ErrInFlight
	}
	s, err := readStage(ctx, l.db, r)
	if err != nil {
		return FileEvidence{}, err
	}
	if s.state != "committed" || ev.Device != uint64(s.dev) || ev.Inode != uint64(s.ino) || ev.Size != s.size || ev.SHA256 != r.ContentSHA256 {
		return FileEvidence{}, ErrUncertain
	}
	revision := sha256.Sum256([]byte("file-create\x00" + s.token))
	return FileEvidence{r.Operation, hex.EncodeToString(digest[:]), ObjectID(r), hex.EncodeToString(revision[:]), "file", ev.Device, ev.Inode, ev.Size, ev.SHA256}, nil
}
