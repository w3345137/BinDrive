//go:build linux

package service

import (
	ledger "bindrive-nas-sync-core"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

func TestObjectEndpointsAuthenticateScopeAndKeepReadOnlyBusinessGate(t *testing.T) {
	base := t.TempDir()
	for _, name := range []string{"root", "stage"} {
		if e := os.Mkdir(filepath.Join(base, name), 0700); e != nil {
			t.Fatal(e)
		}
	}
	root, e := os.Open(filepath.Join(base, "root"))
	if e != nil {
		t.Fatal(e)
	}
	defer root.Close()
	if e = os.Mkdir(filepath.Join(base, "root", ".bindrive-system"), 0700); e != nil {
		t.Fatal(e)
	}
	if e = os.WriteFile(filepath.Join(base, "root", ".bindrive-system", "private"), []byte("fixture-private-state"), 0600); e != nil {
		t.Fatal(e)
	}
	stage, e := os.Open(filepath.Join(base, "stage"))
	if e != nil {
		t.Fatal(e)
	}
	defer stage.Close()
	guard := func() error { return nil }
	objects, e := ledger.OpenObjectCatalog(filepath.Join(base, "objects.sqlite"), "scope", root, stage, 2<<20, guard, true)
	if e != nil {
		t.Fatal(e)
	}
	defer objects.Close()
	l, e := ledger.Create(filepath.Join(base, "v1.sqlite"), "scope")
	if e != nil {
		t.Fatal(e)
	}
	defer l.Close()
	_, cert := certificates(t)
	leaf, e := x509.ParseCertificate(cert.Certificate[0])
	if e != nil {
		t.Fatal(e)
	}
	fingerprint := sha256.Sum256(leaf.Raw)
	h := Handler{Objects: objects, Ledger: l, Stage: stage, ClientCertificates: map[string]string{"mac": hex.EncodeToString(fingerprint[:])}, MaxBytes: 1024, Slots: make(chan struct{}, 2), ReadOnly: true, ValidateRoot: guard}
	discovery, e := ledger.OpenDirectoryDiscovery(filepath.Join(base, "discovery.sqlite"), objects, true)
	if e != nil {
		t.Fatal(e)
	}
	defer discovery.Close()
	h.Discovery = discovery
	state := &tls.ConnectionState{PeerCertificates: []*x509.Certificate{leaf}, VerifiedChains: [][]*x509.Certificate{{leaf}}}
	sendBatch := func(path, client string, body []byte, authenticated bool) *httptest.ResponseRecorder {
		envelope, _ := json.Marshal(objectRequest{Scope: "scope", Client: client})
		request := httptest.NewRequest("POST", path, bytes.NewReader(body))
		request.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(envelope))
		if authenticated {
			request.TLS = state
		}
		response := httptest.NewRecorder()
		h.ServeHTTP(response, request)
		return response
	}
	for _, route := range []string{"/v2/baselines/observe", "/v2/baselines/import"} {
		if w := sendBatch(route, "mac", []byte("[]"), false); w.Code != 401 {
			t.Fatalf("unauthenticated baseline batch got %d", w.Code)
		}
		if w := sendBatch(route, "other", []byte("[]"), true); w.Code != 401 {
			t.Fatalf("mismatched batch client got %d", w.Code)
		}
		if w := sendBatch(route, "mac", []byte("[{\"unexpected\":true}]"), true); w.Code != 400 {
			t.Fatalf("malformed baseline batch got %d", w.Code)
		}
	}
	send := func(path string, payload any, authenticated bool) *httptest.ResponseRecorder {
		data, e := json.Marshal(payload)
		if e != nil {
			t.Fatal(e)
		}
		r := httptest.NewRequest("POST", path, nil)
		if authenticated {
			r.TLS = state
		}
		r.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(data))
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w
	}

	// A full request budget queues instead of manufacturing an ambiguous
	// failure. Cancellation leaves both slots and the NAS journal untouched.
	if err := os.Mkdir(filepath.Join(base, "root", "queued-probe"), 0700); err != nil {
		t.Fatal(err)
	}
	admissionData, _ := json.Marshal(objectRequest{Scope: "scope", Client: "mac", Path: "queued-probe"})
	queuedRequest := func(ctx context.Context) *httptest.ResponseRecorder {
		request := httptest.NewRequest("POST", "/v2/observe", nil).WithContext(ctx)
		request.TLS = state
		request.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(admissionData))
		recorder := httptest.NewRecorder()
		h.ServeHTTP(recorder, request)
		return recorder
	}
	h.Slots <- struct{}{}
	h.Slots <- struct{}{}
	queuedContext, cancelQueued := context.WithCancel(context.Background())
	canceledDone := make(chan struct{})
	go func() { queuedRequest(queuedContext); close(canceledDone) }()
	select {
	case <-canceledDone:
		t.Fatal("full budget rejected instead of waiting")
	case <-time.After(20 * time.Millisecond):
	}
	cancelQueued()
	select {
	case <-canceledDone:
	case <-time.After(time.Second):
		t.Fatal("queued request ignored cancellation")
	}
	if len(h.Slots) != 2 {
		t.Fatal("canceled waiter stole a slot")
	}
	liveDone := make(chan *httptest.ResponseRecorder, 1)
	go func() { liveDone <- queuedRequest(context.Background()) }()
	select {
	case <-liveDone:
		t.Fatal("request bypassed full budget")
	case <-time.After(20 * time.Millisecond):
	}
	<-h.Slots
	select {
	case result := <-liveDone:
		if result.Code != 200 {
			t.Fatal("queued request failed", result.Code)
		}
	case <-time.After(time.Second):
		t.Fatal("request did not enter freed slot")
	}
	<-h.Slots
	if err := os.Remove(filepath.Join(base, "root", "queued-probe")); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		scope, client string
		auth          bool
		status        int
	}{{"scope", "mac", true, 200}, {"wrong", "mac", true, 403}, {"scope", "wrong", true, 401}, {"scope", "mac", false, 401}} {
		if w := send("/v2/observe", objectRequest{Scope: tc.scope, Client: tc.client}, tc.auth); w.Code != tc.status {
			t.Fatalf("observe auth %d", w.Code)
		}
		if w := send("/v2/inventory", objectRequest{Scope: tc.scope, Client: tc.client, Limit: 512}, tc.auth); w.Code != tc.status {
			t.Fatalf("inventory auth %d", w.Code)
		}
	}
	// Even an authenticated client must not observe or traverse private state.
	for _, path := range []string{".bindrive-system", ".bindrive-system/private", ".BINDRIVE-SYSTEM", ".BinDrive-System/private"} {
		for _, endpoint := range []string{"/v2/observe", "/v2/inventory"} {
			w := send(endpoint, objectRequest{Scope: "scope", Client: "mac", Path: path, Limit: 16}, true)
			if (w.Code != 400 && w.Code != 409) || bytes.Contains(w.Body.Bytes(), []byte("fixture-private-state")) {
				t.Fatalf("private state exposed for %s: %d", endpoint, w.Code)
			}
		}
	}
	listing := send("/v2/inventory", objectRequest{Scope: "scope", Client: "mac", Limit: 16}, true)
	var inventory ledger.DirectoryInventory
	if listing.Code != 200 || json.Unmarshal(listing.Body.Bytes(), &inventory) != nil || len(inventory.Entries) != 1 ||
		inventory.Entries[0].Kind != "excluded" || bytes.Contains(listing.Body.Bytes(), []byte("fixture-private-state")) {
		t.Fatal("private directory was not excluded from root inventory")
	}
	for _, tc := range []struct {
		scope, client string
		auth          bool
		status        int
	}{{"scope", "mac", true, 200}, {"wrong", "mac", true, 403}, {"scope", "wrong", true, 401}, {"scope", "mac", false, 401}} {
		if w := send("/v2/changes", objectRequest{Scope: tc.scope, Client: tc.client, Limit: 1}, tc.auth); w.Code != tc.status {
			t.Fatalf("changes auth %d", w.Code)
		}
	}
	for _, path := range []string{"/v2/discovery-status", "/v2/discovery-changes"} {
		for _, tc := range []struct {
			scope, client string
			auth          bool
			status        int
		}{{"scope", "mac", true, 200}, {"wrong", "mac", true, 403}, {"scope", "wrong", true, 401}, {"scope", "mac", false, 401}} {
			q := objectRequest{Scope: tc.scope, Client: tc.client}
			if path == "/v2/discovery-changes" {
				q.Limit = 2
			}
			if w := send(path, q, tc.auth); w.Code != tc.status {
				t.Fatalf("discovery auth %s %d", path, w.Code)
			}
		}
	}
	observed, e := objects.Observe(context.Background(), "")
	if e != nil {
		t.Fatal(e)
	}
	hash := sha256.Sum256([]byte("mac-verified-evidence"))
	imp := ledger.BaselineImport{Scope: "scope", Client: "mac", Decision: "import", NativeID: "native-root", LocalGeneration: "g1", LocalPresence: "materialized", EvidenceDigest: hex.EncodeToString(hash[:]), Expected: observed}
	w := send("/v2/import", objectRequest{Scope: "scope", Client: "mac", Import: &imp}, true)
	if w.Code != 200 {
		t.Fatalf("private baseline import %d", w.Code)
	}
	var receipt ledger.BaselineReceipt
	if e = json.Unmarshal(w.Body.Bytes(), &receipt); e != nil {
		t.Fatal(e)
	}
	if observed.PhysicalID != "" {
		refresh := ledger.ObjectRefresh{Scope: "scope", Client: "mac", Operation: "refresh-root", ObjectID: receipt.Object.ID, ExpectedRevision: receipt.Object.Revision, Expected: observed}
		w = send("/v2/refresh", objectRequest{Scope: "scope", Client: "mac", Refresh: &refresh}, true)
		if w.Code != 200 {
			t.Fatalf("read-only metadata refresh %d: %s", w.Code, w.Body.String())
		}
		var update ledger.ObjectRefreshReceipt
		if e = json.Unmarshal(w.Body.Bytes(), &update); e != nil || update.Sequence != 1 {
			t.Fatal("refresh receipt", e)
		}
		w = send("/v2/changes", objectRequest{Scope: "scope", Client: "mac", Limit: 1}, true)
		var page ledger.ObjectChangePage
		if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &page) != nil || page.Next != 1 || len(page.Events) != 1 {
			t.Fatal("refresh feed")
		}
		refresh.Client = "wrong"
		if w = send("/v2/refresh", objectRequest{Scope: "scope", Client: "mac", Refresh: &refresh}, true); w.Code != 400 {
			t.Fatal("nested refresh client bypass")
		}
	}
	id := sha256.Sum256([]byte("scope\x00mac\x00new-native"))
	mutation := ledger.ObjectMutation{Scope: "scope", Client: "mac", Operation: "create", Action: "create-directory", NativeID: "new-native", ObjectID: "object-" + hex.EncodeToString(id[:]), Parent: receipt.Object.ID, Name: "new"}
	w = send("/v2/apply", objectRequest{Scope: "scope", Client: "mac", Mutation: &mutation}, true)
	if w.Code != 503 {
		t.Fatalf("write gate %d", w.Code)
	}
	w = send("/v2/status", objectRequest{Scope: "scope", Client: "mac", Mutation: &mutation}, true)
	if w.Code != 404 {
		t.Fatalf("disabled write claimed work %d", w.Code)
	}
	// The superseded v1 writer stays closed even if v2 writes are later enabled.
	h.ReadOnly = false
	old := ledger.Request{Scope: "scope", Client: "mac", Operation: "legacy", Parent: "root", Name: "new", SourceIdentity: "legacy", Generation: "g1", ContentSHA256: hex.EncodeToString(hash[:])}
	if w = send("/v1/create", old, true); w.Code != 503 {
		t.Fatalf("v1 writer reopened %d", w.Code)
	}
	// Occupied bulk/write slots cannot block status or a small verified read.
	if e = os.WriteFile(filepath.Join(base, "root", "small.txt"), []byte("small"), 0600); e != nil {
		t.Fatal(e)
	}
	fileObservation, e := objects.Observe(context.Background(), "small.txt")
	if e != nil {
		t.Fatal(e)
	}
	fileImport := ledger.BaselineImport{Scope: "scope", Client: "mac", Decision: "import-small", NativeID: "native-small", LocalGeneration: "g1", LocalPresence: "materialized", LocalSHA256: fileObservation.SHA256, EvidenceDigest: hex.EncodeToString(hash[:]), Parent: receipt.Object.ID, Expected: fileObservation}
	fileReceipt, e := objects.Import(context.Background(), fileImport)
	if e != nil {
		t.Fatal(e)
	}
	h.Slots <- struct{}{}
	h.Slots <- struct{}{}

	h.metadataSlots <- struct{}{}
	h.metadataSlots <- struct{}{}
	for _, path := range []string{"/v2/object", "/v2/observe", "/v2/content"} {
		data, _ := json.Marshal(objectRequest{Scope: "scope", Client: "mac", Object: fileReceipt.Object.ID, Revision: fileReceipt.Object.Revision})
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		r := httptest.NewRequest("POST", path, nil).WithContext(ctx)
		r.TLS = state
		if path == "/v2/observe" {
			data, _ = json.Marshal(objectRequest{Scope: "scope", Client: "mac"})
		}
		r.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(data))
		out := httptest.NewRecorder()
		h.ServeHTTP(out, r)
		cancel()
		if out.Code != 200 || out.Body.Len() == 0 {
			t.Fatalf("independent read %s: %d %s", path, out.Code, out.Body.String())
		}
		if path == "/v2/observe" {
			var observed ledger.ObjectObservation
			if err := json.Unmarshal(out.Body.Bytes(), &observed); err != nil || observed.Path != "" || observed.Kind != "directory" {
				t.Fatal("root identity check did not observe the directory")
			}
		}
		if path == "/v2/content" && out.Body.String() != "small" {
			t.Fatal("wrong read bytes")
		}
	}

	<-h.metadataSlots
	<-h.metadataSlots
	<-h.Slots
	<-h.Slots
	// One ordinary work slot is already occupied. A real response stream
	// must not consume the remaining slot and block namespace writes.
	h.Slots <- struct{}{}
	defer func() { <-h.Slots }()
	large := bytes.Repeat([]byte("x"), (1<<20)+1)
	if e = os.WriteFile(filepath.Join(base, "root", "large.bin"), large, 0600); e != nil {
		t.Fatal(e)
	}
	obs, e := objects.Observe(context.Background(), "large.bin")
	if e != nil {
		t.Fatal(e)
	}
	imported, e := objects.Import(context.Background(), ledger.BaselineImport{Scope: "scope", Client: "mac", Decision: "import-large", NativeID: "native-large", LocalGeneration: "g1", LocalPresence: "materialized", LocalSHA256: obs.SHA256, EvidenceDigest: hex.EncodeToString(hash[:]), Parent: receipt.Object.ID, Expected: obs})
	if e != nil {
		t.Fatal(e)
	}
	slow := &blockedObjectResponse{ResponseRecorder: httptest.NewRecorder(), started: make(chan struct{}), resume: make(chan struct{})}
	done := make(chan struct{})
	data, _ := json.Marshal(objectRequest{Scope: "scope", Client: "mac", Object: imported.Object.ID, Revision: imported.Object.Revision})
	r := httptest.NewRequest("POST", "/v2/content", nil)
	r.TLS = state
	r.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(data))
	go func() { defer close(done); h.ServeHTTP(slow, r) }()
	defer func() { close(slow.resume); <-done }()
	select {
	case <-slow.started:
	case <-done:
		t.Fatalf("large response failed %d %s", slow.Code, slow.Body.String())
	case <-time.After(3 * time.Second):
		t.Fatal("large response never started")
	}
	rangeRequest := func(value, priority string) *httptest.ResponseRecorder {
		payload, _ := json.Marshal(objectRequest{Scope: "scope", Client: "mac", Object: imported.Object.ID, Revision: imported.Object.Revision})
		req := httptest.NewRequest("POST", "/v2/content", nil)
		req.TLS = state
		req.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(payload))
		req.Header.Set("Range", value)
		req.Header.Set("X-Bindrive-Priority", priority)
		out := httptest.NewRecorder()
		h.ServeHTTP(out, req)
		return out
	}
	for _, value := range []string{"bytes=0-65535", "bytes=65536-131071"} {
		out := rangeRequest(value, "foreground")
		if out.Code != 206 || out.Body.Len() != 65536 || out.Body.String() != string(large[:65536]) {
			t.Fatalf("range bypass blocked legacy bulk: %d", out.Code)
		}
		hash := sha256.Sum256(out.Body.Bytes())
		if out.Header().Get("X-Bindrive-Chunk-SHA256") != hex.EncodeToString(hash[:]) {
			t.Fatal("missing chunk digest")
		}
	}
	h.backgroundRanges <- struct{}{}
	h.backgroundRanges <- struct{}{}
	if out := rangeRequest("bytes=0-3", "background"); out.Code != 503 || out.Header().Get("Retry-After") == "" {
		t.Fatal("busy must be bounded")
	}
	if out := rangeRequest("bytes=0-3", "foreground"); out.Code != 206 {
		t.Fatal("interactive reservation blocked by background")
	}
	<-h.backgroundRanges
	<-h.backgroundRanges
	// A large foreground response cannot monopolize interactive tiny files.
	h.foregroundRanges <- struct{}{}
	smallPayload, _ := json.Marshal(objectRequest{Scope: "scope", Client: "mac", Object: fileReceipt.Object.ID, Revision: fileReceipt.Object.Revision})
	smallRequest := httptest.NewRequest("POST", "/v2/content", nil)
	smallRequest.TLS = state
	smallRequest.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(smallPayload))
	smallRequest.Header.Set("Range", "bytes=0-4")
	smallRequest.Header.Set("X-Bindrive-Priority", "foreground")
	smallResponse := httptest.NewRecorder()
	h.ServeHTTP(smallResponse, smallRequest)
	<-h.foregroundRanges
	if smallResponse.Code != 206 || smallResponse.Body.String() != "small" {
		t.Fatal("tiny foreground blocked by large foreground")
	}
	for _, value := range []string{"bytes=-1-5", "bytes=0-9999999", "bytes=0-1,4-5", "bytes=9-1"} {
		if out := rangeRequest(value, "foreground"); out.Code != 416 {
			t.Fatalf("invalid range accepted: %s", value)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	data, _ = json.Marshal(objectRequest{Scope: "scope", Client: "mac", Mutation: &mutation})
	r = httptest.NewRequest("POST", "/v2/apply", nil).WithContext(ctx)
	r.TLS = state
	r.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(data))
	result := httptest.NewRecorder()
	h.ServeHTTP(result, r)
	if result.Code != 200 || result.Body.Len() == 0 {
		t.Fatalf("mutation blocked by stream: %d %s", result.Code, result.Body.String())
	}

}

// Block only transmission, after the server has verified the complete body.
type blockedObjectResponse struct {
	*httptest.ResponseRecorder
	started, resume chan struct{}
	once            sync.Once
}

func (w *blockedObjectResponse) Write(b []byte) (int, error) {
	w.once.Do(func() { close(w.started) })
	<-w.resume
	return w.ResponseRecorder.Write(b)
}
