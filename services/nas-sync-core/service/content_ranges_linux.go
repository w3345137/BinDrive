//go:build linux

package service

import (
	ledger "bindrive-nas-sync-core"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

const contentChunkLimit int64 = 2 << 20

var errContentBusy = fmt.Errorf("content capacity occupied")

type contentSnapshot struct {
	ready  chan struct{}
	file   *os.File
	record ledger.ObjectRecord
	err    error
	refs   int
	used   time.Time
	bytes  int64
}
type contentSnapshots struct {
	mu      sync.Mutex
	entries map[string]*contentSnapshot
}

// Snapshots are anonymous, immutable files. Only idle entries can be evicted;
// callers pin one through the complete response. Restart loses this cache, not
// the remote object or the client's verified prefix. No business file is edited.
func (s *contentSnapshots) acquire(ctx context.Context, key string, size int64, foreground bool, create func() (*os.File, ledger.ObjectRecord, error)) (*contentSnapshot, func(), error) {
	s.mu.Lock()
	if s.entries == nil {
		s.entries = make(map[string]*contentSnapshot)
	}
	now := time.Now()
	for k, e := range s.entries {
		if e.refs == 0 && now.Sub(e.used) > 2*time.Minute {
			select {
			case <-e.ready:
			default:
				continue
			}
			if e.file != nil {
				e.file.Close()
			}
			delete(s.entries, k)
		}
	}
	e, found := s.entries[key]
	if !found {
		var bytes int64
		for _, other := range s.entries {
			bytes += other.bytes
		}
		budget := int64(8 << 30)
		// Permit one unusually large object plus a reserved interactive allowance.
		for _, other := range s.entries {
			if other.bytes+(64<<20) > budget {
				budget = other.bytes + (64 << 20)
			}
		}
		if size+(64<<20) > budget {
			budget = size + (64 << 20)
		}
		limit := 8
		if !foreground {
			limit = 7
			budget -= 64 << 20
		}
		// Capacity pressure evicts completed, unpinned snapshots immediately.
		// A background backlog must not hold all cache capacity until TTL expiry.
		for len(s.entries) >= limit || bytes+size > budget {
			oldestKey := ""
			var oldest *contentSnapshot
			for k, candidate := range s.entries {
				if candidate.refs != 0 {
					continue
				}
				select {
				case <-candidate.ready:
				default:
					continue
				}
				if oldest == nil || candidate.used.Before(oldest.used) {
					oldestKey, oldest = k, candidate
				}
			}
			if oldest == nil {
				s.mu.Unlock()
				return nil, nil, errContentBusy
			}
			if oldest.file != nil {
				oldest.file.Close()
			}
			bytes -= oldest.bytes
			delete(s.entries, oldestKey)
		}
		e = &contentSnapshot{ready: make(chan struct{}), bytes: size, used: now}
		s.entries[key] = e
	}
	e.refs++
	s.mu.Unlock()
	release := func() { s.mu.Lock(); e.refs--; e.used = time.Now(); s.mu.Unlock() }
	if !found {
		e.file, e.record, e.err = create()
		s.mu.Lock()
		if e.err != nil {
			delete(s.entries, key)
		}
		close(e.ready)
		s.mu.Unlock()
	}
	select {
	case <-e.ready:
		if e.err != nil {
			release()
			return nil, nil, e.err
		}
		return e, release, nil
	case <-ctx.Done():
		release()
		return nil, nil, ctx.Err()
	}
}

func parseContentRange(value string, size int64) (int64, int64, error) {
	if !strings.HasPrefix(value, "bytes=") || strings.Contains(value, ",") {
		return 0, 0, ledger.ErrConflict
	}
	parts := strings.Split(strings.TrimPrefix(value, "bytes="), "-")
	if len(parts) != 2 {
		return 0, 0, ledger.ErrConflict
	}
	start, e := strconv.ParseInt(parts[0], 10, 64)
	if e != nil || start < 0 {
		return 0, 0, ledger.ErrConflict
	}
	end, e := strconv.ParseInt(parts[1], 10, 64)
	if e != nil || end < start || end >= size || end-start >= contentChunkLimit {
		return 0, 0, ledger.ErrConflict
	}
	return start, end, nil
}

// Separate reserved interactive and background slots keep a bulk download from
// monopolizing service. Each range releases its slot, so it is also a scheduling
// quantum. Saturation is explicit and bounded, never an HTTP request stuck for
// the duration of an entire unrelated movie.
func (h *Handler) serveContentRange(w http.ResponseWriter, r *http.Request, q objectRequest) {
	if q.Import != nil || q.Mutation != nil || q.Path != "" {
		http.Error(w, "invalid content request", 400)
		return
	}
	object, err := h.Objects.Object(r.Context(), q.Client, q.Object)
	if err != nil {
		respondError(w, err)
		return
	}
	if object.Deleted || object.Revision != q.Revision || object.Observation.Kind != "file" {
		respondError(w, ledger.ErrConflict)
		return
	}
	start, end, err := parseContentRange(r.Header.Get("Range"), object.Observation.Size)
	if err != nil {
		http.Error(w, "invalid bounded range", 416)
		return
	}
	priority := r.Header.Get("X-Bindrive-Priority")
	if priority != "foreground" && priority != "background" {
		http.Error(w, "invalid priority", 400)
		return
	}
	preview := r.Header.Get("X-Bindrive-Read-Mode") == "media-preview"
	if preview {
		if _, ok := h.reader(r, r.Header.Get("X-Bindrive-Client")); !ok || priority != "foreground" {
			http.Error(w, "preview requires a foreground reader", http.StatusForbidden)
			return
		}
	}
	h.rangeOnce.Do(func() {
		h.previewRanges = make(chan struct{}, 2)
		h.foregroundRanges = make(chan struct{}, 1)
		h.foregroundSmallRanges = make(chan struct{}, 1)
		h.backgroundRanges = make(chan struct{}, 2)
	})
	slots := h.backgroundRanges
	if priority == "foreground" {
		slots = h.foregroundRanges
		if object.Observation.Size <= 1<<20 {
			slots = h.foregroundSmallRanges
		}
	}
	if preview {
		slots = h.previewRanges
	}
	waitBudget := 2 * time.Second
	// A foreground waiter must survive one chunk transmission to retain its
	// place in the channel's waiting queue instead of repeatedly losing it.
	if priority == "foreground" {
		waitBudget = 30 * time.Second
	}
	admissionTimer := time.NewTimer(waitBudget)
	defer admissionTimer.Stop()
	select {
	case slots <- struct{}{}:
		defer func() { <-slots }()
	case <-r.Context().Done():
		return
	case <-admissionTimer.C:
		w.Header().Set("Retry-After", "1")
		http.Error(w, "content busy", 503)
		return
	}
	var body []byte
	if preview {
		body, err = h.Objects.PreviewRange(r.Context(), object, start, end)
		if err != nil {
			respondError(w, err)
			return
		}
	} else {
		key := q.Client + ":" + q.Object + ":" + q.Revision
		entry, release, err := h.contentSnapshots.acquire(r.Context(), key, object.Observation.Size, priority == "foreground", func() (*os.File, ledger.ObjectRecord, error) {
			return h.Objects.SnapshotObject(r.Context(), q.Client, q.Object, q.Revision)
		})
		if err != nil {
			if err == errContentBusy {
				w.Header().Set("Retry-After", "2")
				http.Error(w, "snapshot cache busy", 503)
			} else {
				respondError(w, err)
			}
			return
		}
		defer release()
		// Every chunk is still bound to the live object revision, even on cache hits.
		current, err := h.Objects.Object(r.Context(), q.Client, q.Object)
		if err != nil || current != entry.record || current != object {
			respondError(w, ledger.ErrConflict)
			return
		}
		body = make([]byte, end-start+1)
		if _, err = io.ReadFull(io.NewSectionReader(entry.file, start, int64(len(body))), body); err != nil {
			respondError(w, ledger.ErrUncertain)
			return
		}
	}
	digest := sha256.Sum256(body)
	encoded, err := json.Marshal(object)
	if err != nil {
		respondError(w, err)
		return
	}
	w.Header().Set("X-Bindrive-Object", base64.RawURLEncoding.EncodeToString(encoded))
	w.Header().Set("X-Bindrive-Chunk-SHA256", hex.EncodeToString(digest[:]))
	w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, object.Observation.Size))
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Accept-Ranges", "bytes")
	w.WriteHeader(http.StatusPartialContent)
	_, _ = w.Write(body)
}
