package mobile

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestReaderRangeVerifiesForegroundVersionAndDigest(t *testing.T) {
	body := []byte("BinDrive file")
	sum := sha256.Sum256(body)
	v := readVersion{Object: "object", Revision: "rev", Size: int64(len(body)), SHA256: hex.EncodeToString(sum[:])}
	proof, _ := json.Marshal(map[string]any{"id": v.Object, "revision": v.Revision, "observation": map[string]any{"size": v.Size, "sha256": v.SHA256}})
	for _, good := range []bool{true, false} {
		srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Header.Get("X-Bindrive-Read-Mode") != "media-preview" || r.Header.Get("X-Bindrive-Priority") != "foreground" || r.Header.Get("Range") != "bytes=0-12" {
				http.Error(w, "bad range", 400)
				return
			}
			w.Header().Set("X-Bindrive-Object", base64.RawURLEncoding.EncodeToString(proof))
			if good {
				w.Header().Set("X-Bindrive-Chunk-SHA256", v.SHA256)
			}
			w.Header().Set("Content-Range", "bytes 0-12/13")
			w.WriteHeader(206)
			w.Write(body)
		}))
		u, _ := url.Parse(srv.URL)
		reader := &SyncReader{profile: readerProfile{Peer: u.Host}, transport: srv.Client()}
		seek := &versionSeeker{s: reader, ctx: context.Background(), v: v}
		b, err := io.ReadAll(seek)
		srv.Close()
		if good && (err != nil || string(b) != string(body)) {
			t.Fatal("verified range failed", err)
		}
		if !good && (err == nil || len(b) > 0) {
			t.Fatal("unverified bytes delivered")
		}
	}
}

func TestReaderPlaybackPreparesAndSharesVerifiedFirstRange(t *testing.T) {
	body := []byte("verified first video range")
	sum := sha256.Sum256(body)
	v := readVersion{Object: "video-id", Revision: hex.EncodeToString(sum[:]), SHA256: hex.EncodeToString(sum[:]), Size: int64(len(body))}
	raw, _ := json.Marshal(v)
	proof, _ := json.Marshal(map[string]any{"id": v.Object, "revision": v.Revision, "observation": map[string]any{"size": v.Size, "sha256": v.SHA256}})
	var calls atomic.Int32
	upstream := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.Header().Set("X-Bindrive-Object", base64.RawURLEncoding.EncodeToString(proof))
		w.Header().Set("X-Bindrive-Chunk-SHA256", v.SHA256)
		w.Header().Set("Content-Range", fmt.Sprintf("bytes 0-%d/%d", v.Size-1, v.Size))
		w.WriteHeader(http.StatusPartialContent)
		w.Write(body)
	}))
	defer upstream.Close()
	u, _ := url.Parse(upstream.URL)
	reader := &SyncReader{client: &Client{}, profile: readerProfile{Peer: u.Host}, transport: upstream.Client()}
	stream, err := reader.StreamURL(string(raw), "蜂窝播放.rmvb")
	if err != nil {
		t.Fatal(err)
	}
	defer reader.client.stream.Close()
	if calls.Load() != 1 {
		t.Fatal("player URL escaped before first range was verified")
	}
	for _, method := range []string{"HEAD", "GET"} {
		req, _ := http.NewRequest(method, stream, nil)
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		b, err := io.ReadAll(res.Body)
		res.Body.Close()
		if res.StatusCode != 200 || err != nil || (method == "GET" && string(b) != string(body)) {
			t.Fatal(method, err)
		}
	}
	if calls.Load() != 1 {
		t.Fatal("metadata probe or playback refetched the primed range")
	}
	bad := v
	bad.SHA256 = strings.Repeat("b", 64)
	wrong, _ := json.Marshal(bad)
	if _, err = reader.StreamURL(string(wrong), "video.avi"); err == nil {
		t.Fatal("wrong version proof admitted")
	}
	next, err := reader.StreamURL(string(raw), "next.mp4")
	if err != nil {
		t.Fatal(err)
	}
	defer reader.EndStream(next)
	reader.EndStream(stream)
	res, err := http.Head(next)
	if err != nil {
		t.Fatalf("closing the old player interrupted the current stream: %v", err)
	}
	res.Body.Close()
	reader.EndStream(next)
	if reader.client.stream != nil || reader.client.streamStop != nil {
		t.Fatal("closing the current player kept the stream active")
	}
}

func TestInterleavedAVIRequiresSequentiallyDecodableHeader(t *testing.T) {
	b := make([]byte, 88)
	copy(b, "RIFF")
	copy(b[8:], "AVI LIST")
	copy(b[20:], "hdrlavih")
	b[28] = 56
	binary.LittleEndian.PutUint32(b[32:], 40000)
	binary.LittleEndian.PutUint32(b[48:], 250)
	for _, tc := range []struct {
		flags   uint32
		seconds float64
	}{{0x110, 10}, {0x130, 0}, {0x10, 0}} {
		binary.LittleEndian.PutUint32(b[44:], tc.flags)
		if got := interleavedAVIDuration(b); got != tc.seconds {
			t.Fatalf("flags %x: got %f", tc.flags, got)
		}
	}
	if interleavedAVIDuration(b[:36]) != 0 {
		t.Fatal("truncated header accepted")
	}
}

func TestInterleavedAVIOpensSequentiallyAndRetainsIndexedSeekURL(t *testing.T) {
	body := make([]byte, 128)
	copy(body, "RIFF")
	copy(body[8:], "AVI LIST")
	copy(body[20:], "hdrlavih")
	body[28] = 56
	binary.LittleEndian.PutUint32(body[32:], 40000)
	binary.LittleEndian.PutUint32(body[44:], 0x110)
	binary.LittleEndian.PutUint32(body[48:], 250)
	sum := sha256.Sum256(body)
	digest := hex.EncodeToString(sum[:])
	v := readVersion{Object: "clip", Revision: digest, SHA256: digest, Size: int64(len(body))}
	ref, _ := json.Marshal(v)
	proof, _ := json.Marshal(map[string]any{"id": v.Object, "revision": v.Revision, "observation": map[string]any{"size": v.Size, "sha256": digest}})
	upstream := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Bindrive-Object", base64.RawURLEncoding.EncodeToString(proof))
		w.Header().Set("X-Bindrive-Chunk-SHA256", digest)
		w.Header().Set("Content-Range", "bytes 0-127/128")
		w.WriteHeader(206)
		w.Write(body)
	}))
	defer upstream.Close()
	u, _ := url.Parse(upstream.URL)
	reader := &SyncReader{client: &Client{}, profile: readerProfile{Peer: u.Host}, transport: upstream.Client()}
	raw, err := reader.StreamURL(string(ref), "clip.AVI")
	if err != nil {
		t.Fatal(err)
	}
	defer reader.client.stream.Close()
	local, _ := url.Parse(raw)
	if local.Query().Get("linear") != "1" {
		t.Fatal("missing sequential URL")
	}
	for _, linear := range []bool{true, false} {
		if !linear {
			local.RawQuery = ""
		}
		req, _ := http.NewRequest("GET", local.String(), nil)
		req.Header.Set("Range", "bytes=26-31")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		data, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil {
			t.Fatal(err)
		}
		if linear && (resp.StatusCode != 200 || resp.Header.Get("Accept-Ranges") != "none" || !bytes.Equal(data, body)) {
			t.Fatal("sequential response advertised seeking")
		}
		if !linear && (resp.StatusCode != 206 || !bytes.Equal(data, body[26:32])) {
			t.Fatal("indexed seek unavailable")
		}
	}
}

func TestStreamCacheSharesVerifiedBlocksAcrossRangesAndPrefetches(t *testing.T) {
	const totalSize = 2*1024*1024 + 12345 // > 2 MiB across ramp + steady 512 KiB blocks
	body := make([]byte, totalSize)
	for i := range body {
		body[i] = byte((i*31 + i>>9) & 0xff)
	}
	sum := sha256.Sum256(body)
	digest := hex.EncodeToString(sum[:])
	v := readVersion{Object: "movie-4k", Revision: digest, SHA256: digest, Size: int64(len(body))}
	ref, _ := json.Marshal(v)
	proof, _ := json.Marshal(map[string]any{"id": v.Object, "revision": v.Revision, "observation": map[string]any{"size": v.Size, "sha256": digest}})

	var mu sync.Mutex
	rangeHits := make(map[string]int)
	upstream := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rng := r.Header.Get("Range")
		parts := strings.Split(strings.TrimPrefix(rng, "bytes="), "-")
		if len(parts) != 2 {
			http.Error(w, "bad range", 400)
			return
		}
		start, err1 := strconv.ParseInt(parts[0], 10, 64)
		end, err2 := strconv.ParseInt(parts[1], 10, 64)
		if err1 != nil || err2 != nil || start < 0 || end < start || end >= int64(len(body)) {
			http.Error(w, "invalid bounds", 416)
			return
		}
		mu.Lock()
		rangeHits[rng]++
		mu.Unlock()
		chunk := body[start : end+1]
		chunkSum := sha256.Sum256(chunk)
		w.Header().Set("X-Bindrive-Object", base64.RawURLEncoding.EncodeToString(proof))
		w.Header().Set("X-Bindrive-Chunk-SHA256", hex.EncodeToString(chunkSum[:]))
		w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, len(body)))
		w.WriteHeader(http.StatusPartialContent)
		_, _ = w.Write(chunk)
	}))
	defer upstream.Close()
	u, _ := url.Parse(upstream.URL)
	client := &Client{}
	defer client.Close()
	reader := &SyncReader{client: client, profile: readerProfile{Peer: u.Host}, transport: upstream.Client()}

	stream, err := reader.StreamURL(string(ref), "recording.mp4")
	if err != nil {
		t.Fatal(err)
	}

	readRange := func(start, end int64) []byte {
		t.Helper()
		req, _ := http.NewRequest("GET", stream, nil)
		req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", start, end))
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusPartialContent {
			t.Fatalf("unexpected status %d", resp.StatusCode)
		}
		got, err := io.ReadAll(resp.Body)
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(got, body[start:end+1]) {
			t.Fatalf("range %d-%d mismatch", start, end)
		}
		return got
	}

	// Simulate CoreMedia / AVPlayer: 2-byte probe, header read, tail moov probe, then full sequential playback.
	readRange(0, 1)
	readRange(0, 32767)
	readRange(int64(len(body))-8192, int64(len(body))-1)
	readRange(32768, 200000)
	readRange(200001, int64(len(body))-1)

	// Re-read middle and start ranges to confirm shared cache hits without duplicate upstream calls.
	readRange(100000, 300000)
	readRange(600000, 900000)

	// Allow any background prefetch goroutines to settle before checking duplicate counts.
	time.Sleep(80 * time.Millisecond)
	mu.Lock()
	defer mu.Unlock()
	for rng, count := range rangeHits {
		if count != 1 {
			t.Fatalf("upstream range %s fetched %d times (expected 1)", rng, count)
		}
	}
}

func TestStreamCacheRetriesTransientFailureWithoutCachingCorruptBlock(t *testing.T) {
	body := make([]byte, 512<<10)
	for i := range body {
		body[i] = byte(i & 0xff)
	}
	sum := sha256.Sum256(body)
	digest := hex.EncodeToString(sum[:])
	v := readVersion{Object: "retry-clip", Revision: digest, SHA256: digest, Size: int64(len(body))}
	ref, _ := json.Marshal(v)
	proof, _ := json.Marshal(map[string]any{"id": v.Object, "revision": v.Revision, "observation": map[string]any{"size": v.Size, "sha256": digest}})

	var secondBlockAttempts atomic.Int32
	var thirdBlockAttempts atomic.Int32
	upstream := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rng := r.Header.Get("Range")
		parts := strings.Split(strings.TrimPrefix(rng, "bytes="), "-")
		start, _ := strconv.ParseInt(parts[0], 10, 64)
		end, _ := strconv.ParseInt(parts[1], 10, 64)
		if start == streamPrimeBytes && secondBlockAttempts.Add(1) == 1 {
			http.Error(w, "temporary busy", http.StatusServiceUnavailable)
			return
		}
		chunk := body[start : end+1]
		chunkSum := sha256.Sum256(chunk)
		w.Header().Set("X-Bindrive-Object", base64.RawURLEncoding.EncodeToString(proof))
		w.Header().Set("X-Bindrive-Chunk-SHA256", hex.EncodeToString(chunkSum[:]))
		w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, len(body)))
		w.Header().Set("Content-Length", strconv.Itoa(len(chunk)))
		w.WriteHeader(http.StatusPartialContent)
		if start == streamWarmBytes && thirdBlockAttempts.Add(1) == 1 {
			_, _ = w.Write(chunk[:len(chunk)/2])
			return
		}
		_, _ = w.Write(chunk)
	}))
	defer upstream.Close()
	u, _ := url.Parse(upstream.URL)
	client := &Client{}
	defer client.Close()
	reader := &SyncReader{client: client, profile: readerProfile{Peer: u.Host}, transport: upstream.Client()}

	// Also verify HTTP 503 maps to retryable network failure so streamCache retries once.
	stream, err := reader.StreamURL(string(ref), "clip.mp4")
	if err != nil {
		t.Fatal(err)
	}
	res, err := http.Get(stream)
	if err != nil {
		t.Fatal(err)
	}
	got, err := io.ReadAll(res.Body)
	res.Body.Close()
	if err != nil || !bytes.Equal(got, body) {
		t.Fatalf("stream failed after transient 503: err=%v len=%d", err, len(got))
	}
	if secondBlockAttempts.Load() < 2 {
		t.Fatalf("expected retry on second block, got %d attempts", secondBlockAttempts.Load())
	}
	if thirdBlockAttempts.Load() != 2 {
		t.Fatalf("expected one retry after truncated transfer, got %d attempts", thirdBlockAttempts.Load())
	}
}
