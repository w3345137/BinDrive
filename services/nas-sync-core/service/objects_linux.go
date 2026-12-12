//go:build linux

package service

import (
	ledger "bindrive-nas-sync-core"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"strconv"
)

type objectRequest struct {
	Feed     *ledger.ObjectFeedRequest `json:"feed,omitempty"`
	Refresh  *ledger.ObjectRefresh     `json:"refresh,omitempty"`
	After    int64                     `json:"after,omitempty"`
	Revision string                    `json:"revision,omitempty"`
	Scope    string                    `json:"scope"`
	Client   string                    `json:"client"`
	Path     string                    `json:"path,omitempty"`
	Object   string                    `json:"object,omitempty"`
	Import   *ledger.BaselineImport    `json:"import,omitempty"`
	Mutation *ledger.ObjectMutation    `json:"mutation,omitempty"`
	Snapshot string                    `json:"snapshot,omitempty"`
	Offset   int                       `json:"offset,omitempty"`
	Limit    int                       `json:"limit,omitempty"`
}

func (h *Handler) serveObjects(w http.ResponseWriter, r *http.Request) {
	if h.Objects == nil || r.Method != "POST" || r.URL.RawQuery != "" {
		http.NotFound(w, r)
		return
	}
	switch r.URL.Path {
	case "/v2/reader-list", "/v2/object-feed/head", "/v2/object-feed/snapshot", "/v2/object-feed/delta", "/v2/observe", "/v2/import", "/v2/object", "/v2/apply", "/v2/status", "/v2/content", "/v2/inventory", "/v2/refresh", "/v2/changes", "/v2/discovery-changes", "/v2/discovery-status", "/v2/baselines/observe", "/v2/baselines/import":
	default:
		http.NotFound(w, r)
		return
	}
	metadata, e := base64.RawURLEncoding.DecodeString(r.Header.Get("X-Bindrive-Request"))
	if e != nil || len(metadata) > 8192 {
		http.Error(w, "invalid request", 400)
		return
	}
	var q objectRequest
	d := json.NewDecoder(bytes.NewReader(metadata))
	d.DisallowUnknownFields()
	if d.Decode(&q) != nil || d.Decode(&struct{}{}) != io.EOF {
		http.Error(w, "invalid request", 400)
		return
	}
	principal, authorized := h.readPrincipal(r, q.Client)
	if !authorized {
		http.Error(w, "unauthorized", 401)
		return
	}
	q.Client = principal
	if h.Ledger == nil || h.Ledger.Health(r.Context(), q.Scope) != nil {
		http.Error(w, "wrong scope", 403)
		return
	}
	if h.ValidateRoot == nil || h.ValidateRoot() != nil {
		respondError(w, ledger.ErrUncertain)
		return
	}
	isFeed := r.URL.Path == "/v2/object-feed/head" || r.URL.Path == "/v2/object-feed/snapshot" || r.URL.Path == "/v2/object-feed/delta"
	if isFeed {
		if h.Objects == nil || !h.Objects.ObjectFeedEnabled(r.Context()) {
			http.NotFound(w, r)
			return
		}
		if q.Path != "" || q.Import != nil || q.Mutation != nil || q.Refresh != nil || q.Object != "" || q.Revision != "" || q.After != 0 || q.Limit != 0 || q.Offset != 0 || q.Snapshot != "" || (q.Feed == nil) != (r.URL.Path == "/v2/object-feed/head") {
			http.Error(w, "invalid object feed request", 400)
			return
		}
	} else if q.Feed != nil {
		http.Error(w, "unexpected feed fields", 400)
		return
	}
	if h.ReadOnly && r.URL.Path == "/v2/apply" {
		http.Error(w, "business writes disabled", 503)
		return
	}
	if r.URL.Path != "/v2/reader-list" && r.URL.Path != "/v2/inventory" && r.URL.Path != "/v2/changes" && r.URL.Path != "/v2/discovery-changes" && (q.Snapshot != "" || q.Offset != 0 || q.Limit != 0) {
		http.Error(w, "unexpected inventory fields", 400)
		return
	}
	if r.URL.Path != "/v2/refresh" && q.Refresh != nil || (r.URL.Path != "/v2/changes" && r.URL.Path != "/v2/discovery-changes") && q.After != 0 {
		http.Error(w, "unexpected refresh fields", 400)
		return
	}
	if r.URL.Path == "/v2/content" && r.Header.Get("Range") != "" {
		body, err := io.ReadAll(io.LimitReader(r.Body, 1))
		if err != nil || len(body) != 0 {
			http.Error(w, "unexpected body", 400)
			return
		}
		h.serveContentRange(w, r, q)
		return
	}
	// Short control reads and bounded small content must remain usable when
	// bulk streams or long mutations occupy the normal request budget.
	h.readAdmissionOnce.Do(func() {
		h.identitySlots = make(chan struct{}, 1)
		h.metadataSlots = make(chan struct{}, 2)
		h.smallReadSlots = make(chan struct{}, 1)
		h.bulkReadSlots = make(chan struct{}, 1)
		h.baselineBatchSlots = make(chan struct{}, 1)
	})
	if r.URL.Path == "/v2/baselines/observe" || r.URL.Path == "/v2/baselines/import" {
		h.serveBaselineBatch(w, r, q)
		return
	}
	slots := h.Slots
	switch r.URL.Path {
	case "/v2/object":
		slots = h.identitySlots
	case "/v2/observe":
		// The mount check only stats the pinned root fd. Other observations may hash a whole file.
		if q.Path == "" {
			slots = h.identitySlots
		}
	case "/v2/object-feed/head", "/v2/object-feed/snapshot", "/v2/object-feed/delta", "/v2/status", "/v2/changes", "/v2/discovery-changes", "/v2/discovery-status":
		slots = h.metadataSlots
	case "/v2/content":
		// A slow response body must not retain mutation admission.
		slots = h.bulkReadSlots
		// Classification uses server-owned metadata, never client-supplied size.
		// SnapshotObject below still validates revision, physical identity and
		// every content byte. The extra read is bounded to one MiB and one slot.
		object, err := h.Objects.Object(r.Context(), q.Client, q.Object)
		if err != nil {
			respondError(w, err)
			return
		}
		if !object.Deleted && object.Observation.Kind == "file" && object.Observation.Size <= 1<<20 {
			slots = h.smallReadSlots
		}
	}
	select {
	case slots <- struct{}{}:
		defer func() { <-slots }()
	case <-r.Context().Done():
		return
	}
	if r.URL.Path != "/v2/apply" {
		body, e := io.ReadAll(io.LimitReader(r.Body, 1))
		if e != nil || len(body) != 0 {
			http.Error(w, "unexpected body", 400)
			return
		}
	}
	if r.URL.Path == "/v2/content" {
		if q.Import != nil || q.Mutation != nil || q.Path != "" {
			http.Error(w, "invalid download", 400)
			return
		}
		snapshot, record, err := h.Objects.SnapshotObject(r.Context(), q.Client, q.Object, q.Revision)
		if err != nil {
			respondError(w, err)
			return
		}
		defer snapshot.Close()
		encoded, err := json.Marshal(record)
		if err != nil {
			respondError(w, err)
			return
		}
		w.Header().Set("X-Bindrive-Object", base64.RawURLEncoding.EncodeToString(encoded))
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Header().Set("Content-Length", strconv.FormatInt(record.Observation.Size, 10))
		w.Header().Set("Cache-Control", "no-store")
		_, _ = io.Copy(w, snapshot)
		return
	}
	var result any
	switch r.URL.Path {
	case "/v2/object-feed/head":
		result, e = h.Objects.ObjectFeedHead(r.Context(), q.Client)
	case "/v2/object-feed/snapshot", "/v2/object-feed/delta":
		result, e = h.Objects.ObjectFeedPage(r.Context(), q.Client, *q.Feed, r.URL.Path == "/v2/object-feed/delta")
	case "/v2/discovery-changes", "/v2/discovery-status":
		if h.Discovery == nil {
			http.NotFound(w, r)
			return
		}
		if q.Import != nil || q.Mutation != nil || q.Object != "" || q.Path != "" || q.Revision != "" || q.Snapshot != "" || q.Offset != 0 {
			http.Error(w, "invalid discovery request", 400)
			return
		}
		if r.URL.Path == "/v2/discovery-status" {
			result, e = h.Discovery.Status(r.Context())
		} else {
			var events []ledger.DirectoryDiscoveryEvent
			events, e = h.Discovery.Changes(r.Context(), q.After, q.Limit)
			next := q.After
			if len(events) > 0 {
				next = events[len(events)-1].Sequence
			}
			result = struct {
				After  int64                            `json:"after"`
				Next   int64                            `json:"next"`
				Events []ledger.DirectoryDiscoveryEvent `json:"events"`
			}{q.After, next, events}
		}
	case "/v2/refresh":
		if q.Refresh == nil || q.Refresh.Scope != q.Scope || q.Refresh.Client != q.Client || q.Import != nil || q.Mutation != nil || q.Object != "" || q.Path != "" || q.Revision != "" {
			http.Error(w, "invalid refresh", 400)
			return
		}
		result, e = h.Objects.Refresh(r.Context(), *q.Refresh)
	case "/v2/changes":
		if q.Import != nil || q.Mutation != nil || q.Object != "" || q.Path != "" || q.Revision != "" || q.Snapshot != "" || q.Offset != 0 {
			http.Error(w, "invalid change cursor", 400)
			return
		}
		result, e = h.Objects.Changes(r.Context(), q.Client, q.After, q.Limit)
	case "/v2/reader-list":
		if q.Object != "" || q.Revision != "" || q.Import != nil || q.Mutation != nil {
			http.Error(w, "invalid listing", 400)
			return
		}
		result, e = h.Objects.ReaderInventory(r.Context(), q.Client, q.Path, q.Snapshot, q.Offset, q.Limit)
	case "/v2/inventory":
		if q.Import != nil || q.Mutation != nil || q.Object != "" || q.Revision != "" {
			http.Error(w, "invalid inventory", 400)
			return
		}
		result, e = h.Objects.Inventory(r.Context(), q.Path, q.Snapshot, q.Offset, q.Limit)
	case "/v2/observe":
		if q.Import != nil || q.Mutation != nil || q.Object != "" {
			http.Error(w, "invalid observation", 400)
			return
		}
		result, e = h.Objects.Observe(r.Context(), q.Path)
	case "/v2/import":
		if q.Import == nil || q.Import.Client != q.Client || q.Import.Scope != q.Scope || q.Mutation != nil {
			http.Error(w, "invalid import", 400)
			return
		}
		result, e = h.Objects.Import(r.Context(), *q.Import)
	case "/v2/object":
		result, e = h.Objects.Object(r.Context(), q.Client, q.Object)
	case "/v2/status", "/v2/apply":
		if q.Mutation == nil || q.Mutation.Client != q.Client || q.Mutation.Scope != q.Scope || q.Import != nil {
			http.Error(w, "invalid mutation", 400)
			return
		}
		if r.URL.Path == "/v2/status" {
			result, e = h.Objects.MutationStatus(r.Context(), *q.Mutation)
		} else {
			r.Body = http.MaxBytesReader(w, r.Body, h.MaxBytes)
			result, e = h.Objects.Apply(r.Context(), *q.Mutation, r.Body)
		}
	}
	if e != nil {
		respondError(w, e)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	json.NewEncoder(w).Encode(result)
}

func (h *Handler) serveBaselineBatch(w http.ResponseWriter, r *http.Request, q objectRequest) {
	if q.Import != nil || q.Mutation != nil || q.Object != "" || q.Path != "" || q.Revision != "" {
		http.Error(w, "invalid baseline batch envelope", http.StatusBadRequest)
		return
	}
	select {
	case h.baselineBatchSlots <- struct{}{}:
		defer func() { <-h.baselineBatchSlots }()
	case <-r.Context().Done():
		return
	default:
		w.Header().Set("Retry-After", "2")
		http.Error(w, "baseline batch busy", http.StatusServiceUnavailable)
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 512<<10)
	decoder := json.NewDecoder(r.Body)
	decoder.DisallowUnknownFields()
	var result any
	var err error
	if r.URL.Path == "/v2/baselines/observe" {
		var batch []ledger.BaselineObservationRequest
		if decoder.Decode(&batch) != nil || decoder.Decode(&struct{}{}) != io.EOF {
			http.Error(w, "invalid baseline observation batch", http.StatusBadRequest)
			return
		}
		result, err = h.Objects.ObserveBaselineBatch(r.Context(), q.Client, batch)
	} else {
		var batch []ledger.BaselineSubmission
		if decoder.Decode(&batch) != nil || decoder.Decode(&struct{}{}) != io.EOF {
			http.Error(w, "invalid baseline import batch", http.StatusBadRequest)
			return
		}
		result, err = h.Objects.ImportBaselineBatch(r.Context(), q.Client, batch)
	}
	if err != nil {
		respondError(w, err)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(result)
}
