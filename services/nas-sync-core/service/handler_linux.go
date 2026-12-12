//go:build linux

// Package service implements a bounded experimental upload endpoint. TLS
// termination must happen here, not at an untrusted reverse proxy.
package service

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"golang.org/x/sys/unix"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"

	ledger "bindrive-nas-sync-core"
)

type Parent struct {
	ID         string
	Directory  *os.File
	AllowWrite bool
	// Resolve and compare the configured path to the pinned descriptor for
	// each request; it must reject missing, replaced or redirected parents.
	Validate func() error
}
type ParentResolver interface {
	ResolveParent(context.Context, string) (Parent, func(), error)
}
type DirectoryRegistrar interface {
	RegisterDirectory(context.Context, *ledger.Ledger, ledger.Request, *os.File) (ledger.DirectoryEvidence, error)
}
type RegistryResolver struct {
	Registry     *ledger.ParentRegistry
	ValidateRoot func() error
}

func (r RegistryResolver) RegisterDirectory(ctx context.Context, l *ledger.Ledger, req ledger.Request, stage *os.File) (ledger.DirectoryEvidence, error) {
	if r.Registry == nil || r.ValidateRoot == nil {
		return ledger.DirectoryEvidence{}, ledger.ErrUncertain
	}
	if err := r.ValidateRoot(); err != nil {
		return ledger.DirectoryEvidence{}, err
	}
	evidence, err := r.Registry.RegisterCreatedDirectory(ctx, l, req, stage)
	if err != nil {
		return ledger.DirectoryEvidence{}, err
	}
	if err = r.ValidateRoot(); err != nil {
		return ledger.DirectoryEvidence{}, err
	}
	return evidence, nil
}

func (r RegistryResolver) ResolveParent(ctx context.Context, id string) (Parent, func(), error) {
	if r.Registry == nil || r.ValidateRoot == nil {
		return Parent{}, nil, ledger.ErrUncertain
	}
	if err := r.ValidateRoot(); err != nil {
		return Parent{}, nil, err
	}
	f, guard, canWrite, err := r.Registry.ResolveWithAccess(ctx, id)
	if err != nil {
		return Parent{}, nil, err
	}
	return Parent{ID: id, Directory: f, AllowWrite: canWrite, Validate: func() error {
		if e := r.ValidateRoot(); e != nil {
			return e
		}
		return guard()
	}}, func() { f.Close() }, nil
}

type Handler struct {
	Discovery *ledger.DirectoryDiscovery
	Objects   *ledger.ObjectCatalog
	Ledger    *ledger.Ledger
	Stage     *os.File
	Parents   map[string]Parent
	Resolver  ParentResolver
	// A client identity is bound to the SHA-256 of its DER certificate.
	Readers               map[string]ReaderGrant
	ClientCertificates    map[string]string
	MaxBytes              int64
	Slots                 chan struct{}
	readAdmissionOnce     sync.Once
	rangeOnce             sync.Once
	previewRanges         chan struct{}
	foregroundRanges      chan struct{}
	foregroundSmallRanges chan struct{}
	backgroundRanges      chan struct{}
	contentSnapshots      contentSnapshots
	identitySlots         chan struct{}
	metadataSlots         chan struct{}
	smallReadSlots        chan struct{}
	bulkReadSlots         chan struct{}
	baselineBatchSlots    chan struct{}
	ServiceID             string
	ReadOnly              bool
	ValidateRoot          func() error
}

func (h *Handler) authenticated(r *http.Request, client string) bool {
	return matchesCertificate(r, h.ClientCertificates[client])
}

func matchesCertificate(r *http.Request, expected string) bool {
	if r.TLS == nil || len(r.TLS.VerifiedChains) == 0 || len(r.TLS.PeerCertificates) == 0 {
		return false
	}
	digest := sha256.Sum256(r.TLS.PeerCertificates[0].Raw)

	actual := hex.EncodeToString(digest[:])
	return len(expected) == len(actual) && subtle.ConstantTimeCompare([]byte(expected), []byte(actual)) == 1
}

// capabilityList is the single place that decides what the service actually
// implements. Build-tag-gated actions must not be advertised when absent.
func (h *Handler) capabilityList(ctx context.Context) []string {
	capabilities := []string{"create-file", "create-directory", "operation-status", "equivalence", "versioned-content"}
	if h.Objects != nil {
		capabilities = []string{"object-baselines", "legacy-file-baselines", "directory-inventory", "physical-object-identity", "conditional-object-mutations", "object-versioned-content", "operation-status-v2", "versioned-content", "remote-only-baseline-v1", "conditional-file-mtime-v1"}
		capabilities = append(capabilities, "baseline-rebind", "bounded-content-ranges-v1", "baseline-batch-v1", "baseline-required-seal-v1")
		if ledger.RetainedDeleteEnabled() {
			capabilities = append(capabilities, "retained-delete")
		}
		if h.Objects.ObjectFeedEnabled(ctx) {
			capabilities = append(capabilities, "object-feed-v1")
		}
		if h.Objects.RefreshEnabled(ctx) {
			capabilities = append(capabilities, "external-object-changes")
		}
	}
	if h.Discovery != nil {
		capabilities = append(capabilities, "directory-discovery")
	}
	return capabilities
}

func (h *Handler) health(w http.ResponseWriter, r *http.Request) {
	client := r.Header.Get("X-Bindrive-Client")
	_, reader := h.reader(r, client)
	if !reader && !h.authenticated(r, client) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if h.ServiceID == "" || h.Ledger == nil || h.ValidateRoot == nil || h.ValidateRoot() != nil ||
		h.Ledger.Health(r.Context(), r.Header.Get("X-Bindrive-Scope")) != nil {
		http.Error(w, "identity or storage unavailable", http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	capabilities := h.capabilityList(r.Context())
	_ = json.NewEncoder(w).Encode(struct {
		Protocol     int      `json:"protocol"`
		ServiceID    string   `json:"service_id"`
		Scope        string   `json:"scope"`
		WriteEnabled bool     `json:"write_enabled"`
		Capabilities []string `json:"capabilities"`
	}{1, h.ServiceID, r.Header.Get("X-Bindrive-Scope"), !h.ReadOnly, capabilities})
}

func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if strings.HasPrefix(r.URL.Path, "/v2/") {
		h.serveObjects(w, r)
		return
	}
	if r.Method == http.MethodGet && r.URL.Path == "/v1/health" && r.URL.RawQuery == "" {
		h.health(w, r)
		return
	}
	if r.Method != http.MethodPost || (r.URL.Path != "/v1/create" && r.URL.Path != "/v1/status" && r.URL.Path != "/v1/equivalent" && r.URL.Path != "/v1/directory" && r.URL.Path != "/v1/content") || r.URL.RawQuery != "" {
		http.NotFound(w, r)
		return
	}
	if r.TLS == nil || len(r.TLS.VerifiedChains) == 0 || len(r.TLS.PeerCertificates) == 0 {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if h.Ledger == nil || h.Stage == nil || h.MaxBytes <= 0 || h.Slots == nil {
		http.Error(w, "unavailable", http.StatusServiceUnavailable)
		return
	}
	select {
	case h.Slots <- struct{}{}:
		defer func() { <-h.Slots }()
	default:
		http.Error(w, "busy", http.StatusServiceUnavailable)
		return
	}
	raw := r.Header.Get("X-Bindrive-Request")
	if len(raw) == 0 || len(raw) > 8192 {
		http.Error(w, "invalid request", http.StatusBadRequest)
		return
	}
	decoded, err := base64.RawURLEncoding.DecodeString(raw)
	if err != nil {
		http.Error(w, "invalid request", http.StatusBadRequest)
		return
	}
	var req ledger.Request
	decoder := json.NewDecoder(strings.NewReader(string(decoded)))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&req) != nil || decoder.Decode(&struct{}{}) != io.EOF {
		http.Error(w, "invalid request", http.StatusBadRequest)
		return
	}
	if !h.authenticated(r, req.Client) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}
	if e := h.Ledger.ValidateRequest(req); e != nil {
		respondError(w, e)
		return
	}
	// Stop admission before resolving a parent or making any ledger claim.
	// Status may finish an earlier receipt; it never grants a fresh create.
	if (h.ReadOnly || h.Objects != nil) && (r.URL.Path == "/v1/create" || r.URL.Path == "/v1/directory") {
		http.Error(w, "business writes disabled", http.StatusServiceUnavailable)
		return
	}
	if (req.Kind == "directory" && r.URL.Path != "/v1/directory" && r.URL.Path != "/v1/status") ||
		(req.Kind != "directory" && r.URL.Path == "/v1/directory") {
		http.Error(w, "operation kind mismatch", http.StatusBadRequest)
		return
	}
	parent, ok := h.Parents[req.Parent]
	if h.Resolver != nil {
		var release func()
		parent, release, err = h.Resolver.ResolveParent(r.Context(), req.Parent)
		if err != nil {
			http.Error(w, "unknown or changed parent", http.StatusForbidden)
			return
		}
		if release != nil {
			defer release()
		}
		ok = true
	}
	if !ok || parent.ID != req.Parent || parent.Directory == nil || parent.Validate == nil {
		http.Error(w, "unknown parent", http.StatusForbidden)
		return
	}
	if parent.Validate() != nil {
		http.Error(w, "parent changed", http.StatusConflict)
		return
	}
	if req.Kind == "directory" {
		registrar, supported := h.Resolver.(DirectoryRegistrar)
		if !supported {
			http.Error(w, "directory registry unavailable", http.StatusServiceUnavailable)
			return
		}
		// Directory requests cannot carry a file body. Reject before making claims.
		body, e := io.ReadAll(io.LimitReader(r.Body, 1))
		if e != nil || len(body) != 0 {
			http.Error(w, "unexpected directory body", http.StatusBadRequest)
			return
		}
		if r.URL.Path == "/v1/directory" {
			if !parent.AllowWrite {
				http.Error(w, "parent is read-only", http.StatusForbidden)
				return
			}
			if _, e = h.Ledger.CreateDirectory(r.Context(), req, parent.ID, h.Stage, parent.Directory, parent.Validate); e != nil {
				respondError(w, e)
				return
			}
		}
		evidence, e := registrar.RegisterDirectory(r.Context(), h.Ledger, req, h.Stage)
		if e != nil {
			respondError(w, e)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(evidence)
		return
	}
	if r.URL.Path == "/v1/content" {
		body, e := io.ReadAll(io.LimitReader(r.Body, 1))
		if e != nil || len(body) != 0 {
			http.Error(w, "unexpected body", http.StatusBadRequest)
			return
		}
		copy, proof, e := h.Ledger.SnapshotCommitted(r.Context(), req, parent.ID, r.Header.Get("X-Bindrive-Revision"), h.Stage, parent.Directory, h.MaxBytes, parent.Validate)
		if e != nil {
			respondError(w, e)
			return
		}
		defer copy.Close()
		encoded, e := json.Marshal(proof)
		if e != nil {
			respondError(w, e)
			return
		}
		w.Header().Set("X-Bindrive-Receipt", base64.RawURLEncoding.EncodeToString(encoded))
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Header().Set("Content-Length", strconv.FormatInt(proof.Size, 10))
		w.Header().Set("Cache-Control", "no-store")
		_, _ = io.Copy(w, copy)
		return
	}
	if r.URL.Path == "/v1/equivalent" {
		ev, e := verifyEquivalent(r.Context(), parent.Directory, req, h.MaxBytes)
		if e != nil {
			respondError(w, e)
			return
		}
		if parent.Validate() != nil {
			respondError(w, ledger.ErrUncertain)
			return
		}
		writeReceipt(w, req, ev)
		return
	}
	if r.URL.Path == "/v1/create" && !parent.AllowWrite {
		http.Error(w, "parent is read-only", http.StatusForbidden)
		return
	}
	if r.URL.Path == "/v1/status" {
		ev, e := h.Ledger.FileStatus(r.Context(), req, parent.ID, h.Stage, parent.Directory, parent.Validate)
		if e != nil {
			respondError(w, e)
			return
		}
		if parent.Validate() != nil {
			respondError(w, ledger.ErrUncertain)
			return
		}
		h.writeCommittedFileReceipt(w, r, req, ev)
		return
	}
	rec, err := h.Ledger.Lookup(r.Context(), req.Scope, req.Client, req.Operation)
	if err != nil && !errors.Is(err, ledger.ErrUnknownOperation) {
		respondError(w, err)
		return
	}
	if err == nil && rec.State == "committed" {
		ev, e := h.Ledger.PublishStagedChecked(r.Context(), req, parent.ID, h.Stage, parent.Directory, parent.Validate)
		if e != nil {
			respondError(w, e)
			return
		}
		h.writeCommittedFileReceipt(w, r, req, ev)
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, h.MaxBytes)
	if _, err = h.Ledger.StageCreate(r.Context(), req, parent.ID, h.Stage, parent.Directory, r.Body, h.MaxBytes); err != nil {
		respondError(w, err)
		return
	}
	if parent.Validate() != nil {
		http.Error(w, "parent changed", http.StatusConflict)
		return
	}
	ev, err := h.Ledger.PublishStagedChecked(r.Context(), req, parent.ID, h.Stage, parent.Directory, parent.Validate)
	if err != nil {
		respondError(w, err)
		return
	}
	h.writeCommittedFileReceipt(w, r, req, ev)
}

func (h *Handler) writeCommittedFileReceipt(w http.ResponseWriter, r *http.Request, req ledger.Request, ev ledger.PublicationEvidence) {
	receipt, err := h.Ledger.CommittedFileEvidence(r.Context(), req, ev)
	if err != nil {
		respondError(w, err)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(receipt)
}

// A read-only observation of current bytes; it creates no service claim,
// ownership token or write permission and must be rechecked before use.
func verifyEquivalent(ctx context.Context, dir *os.File, req ledger.Request, max int64) (ledger.PublicationEvidence, error) {
	fd, err := unix.Openat(int(dir.Fd()), req.Name, unix.O_RDONLY|unix.O_NONBLOCK|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if errors.Is(err, unix.ENOENT) {
		return ledger.PublicationEvidence{}, ledger.ErrUnknownOperation
	}
	if err != nil {
		return ledger.PublicationEvidence{}, ledger.ErrUncertain
	}
	f := os.NewFile(uintptr(fd), "equivalence-observation")
	defer f.Close()
	var before, after, entry unix.Stat_t
	if unix.Fstat(fd, &before) != nil || before.Mode&unix.S_IFMT != unix.S_IFREG || before.Size < 0 || before.Size > max {
		return ledger.PublicationEvidence{}, ledger.ErrUncertain
	}
	h := sha256.New()
	buf := make([]byte, 256*1024)
	var total int64
	for {
		if err = ctx.Err(); err != nil {
			return ledger.PublicationEvidence{}, err
		}
		n, e := f.Read(buf)
		if n > 0 {
			total += int64(n)
			if total > max {
				return ledger.PublicationEvidence{}, ledger.ErrUncertain
			}
			_, _ = h.Write(buf[:n])
		}
		if e == io.EOF {
			break
		}
		if e != nil {
			return ledger.PublicationEvidence{}, e
		}
	}
	if unix.Fstat(fd, &after) != nil || unix.Fstatat(int(dir.Fd()), req.Name, &entry, unix.AT_SYMLINK_NOFOLLOW) != nil {
		return ledger.PublicationEvidence{}, ledger.ErrUncertain
	}
	if total != before.Size || before.Dev != after.Dev || before.Ino != after.Ino || before.Size != after.Size || before.Mtim != after.Mtim || before.Ctim != after.Ctim || after.Dev != entry.Dev || after.Ino != entry.Ino || after.Size != entry.Size || after.Mtim != entry.Mtim || after.Ctim != entry.Ctim {
		return ledger.PublicationEvidence{}, ledger.ErrUncertain
	}
	if hex.EncodeToString(h.Sum(nil)) != req.ContentSHA256 {
		return ledger.PublicationEvidence{}, ledger.ErrConflict
	}
	return ledger.PublicationEvidence{Device: uint64(after.Dev), Inode: uint64(after.Ino), Size: after.Size, SHA256: req.ContentSHA256}, nil
}
func writeReceipt(w http.ResponseWriter, req ledger.Request, ev ledger.PublicationEvidence) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(struct {
		Operation string `json:"operation"`
		SHA256    string `json:"sha256"`
		Size      int64  `json:"size"`
	}{req.Operation, ev.SHA256, ev.Size})
}
func respondError(w http.ResponseWriter, err error) {
	status := http.StatusConflict
	code := "held"
	if ledger.IsRetryable(err) {
		status = http.StatusServiceUnavailable
		code = "retry"
	}
	if errors.Is(err, ledger.ErrUnknownOperation) {
		status = http.StatusNotFound
		code = "unknown"
	}
	if errors.Is(err, ledger.ErrInFlight) {
		status = http.StatusConflict
		code = "pending"
	}
	if errors.Is(err, ledger.ErrRecoveryNeedsReview) || errors.Is(err, ledger.ErrUncertain) {
		code = "review"
	}
	if errors.Is(err, ledger.ErrScope) {
		status = http.StatusForbidden
		code = "scope"
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(struct {
		Code string `json:"code"`
	}{code})
}
