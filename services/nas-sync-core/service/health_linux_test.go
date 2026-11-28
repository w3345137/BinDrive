//go:build linux

package service

import (
	ledger "bindrive-nas-sync-core"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestHealthAuthenticationScopeAndWriteGate(t *testing.T) {
	root := t.TempDir()
	l, err := ledger.Create(filepath.Join(root, "ledger"), "scope")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	stage, err := os.Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer stage.Close()
	_, cert := certificates(t)
	leaf, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		t.Fatal(err)
	}
	digest := sha256.Sum256(leaf.Raw)
	h := &Handler{Ledger: l, Stage: stage, ServiceID: "service", ReadOnly: true, ValidateRoot: func() error { return nil }, MaxBytes: 1024, Slots: make(chan struct{}, 1), ClientCertificates: map[string]string{"client": hex.EncodeToString(digest[:])}}
	state := &tls.ConnectionState{PeerCertificates: []*x509.Certificate{leaf}, VerifiedChains: [][]*x509.Certificate{{leaf}}}
	request := func(client, scope string) *http.Request {
		r := httptest.NewRequest("GET", "/v1/health", nil)
		r.TLS = state
		r.Header.Set("X-Bindrive-Client", client)
		r.Header.Set("X-Bindrive-Scope", scope)
		return r
	}
	for _, tc := range []struct {
		client, scope string
		status        int
	}{{"client", "scope", 200}, {"wrong", "scope", 401}, {"client", "wrong", 503}} {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, request(tc.client, tc.scope))
		if w.Code != tc.status {
			t.Fatalf("health %d", w.Code)
		}
		if w.Code == 200 {
			var body map[string]any
			if err = json.Unmarshal(w.Body.Bytes(), &body); err != nil {
				t.Fatal(err)
			}
			if body["write_enabled"] != false || body["service_id"] != "service" {
				t.Fatal("incorrect health")
			}
		}
	}
	r := request("client", "scope")
	r.TLS = nil
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != 401 {
		t.Fatal("unauthenticated health")
	}
	for _, kind := range []string{"", "directory"} {
		req := ledger.Request{Scope: "scope", Client: "client", Operation: "op", Parent: "root", Name: "name", SourceIdentity: "source", Generation: "generation", ContentSHA256: stringsRepeat64(), Kind: kind}
		path := "/v1/create"
		if kind == "directory" {
			path = "/v1/directory"
			req.ContentSHA256 = ""
		}
		data, _ := json.Marshal(req)
		r := httptest.NewRequest("POST", path, nil)
		r.TLS = state
		r.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(data))
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != 503 {
			t.Fatalf("write gate %d", w.Code)
		}
		if _, err = l.Lookup(context.Background(), "scope", "client", "op"); !errors.Is(err, ledger.ErrUnknownOperation) {
			t.Fatal("disabled write created a claim")
		}
	}
	h.ValidateRoot = func() error { return ledger.ErrUncertain }
	w = httptest.NewRecorder()
	h.ServeHTTP(w, request("client", "scope"))
	if w.Code != 503 {
		t.Fatal("changed root reported healthy")
	}
}
func stringsRepeat64() string {
	return "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
}
