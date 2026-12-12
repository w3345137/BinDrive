//go:build linux

package service

import (
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"net/http/httptest"
	"testing"
)

func TestReaderCannotImpersonateOwnerOrWrite(t *testing.T) {
	cert := &x509.Certificate{Raw: []byte("reader certificate")}
	sum := sha256.Sum256(cert.Raw)
	h := Handler{ClientCertificates: map[string]string{"mac": "different"}, Readers: map[string]ReaderGrant{"iphone": {Owner: "mac", Certificate: hex.EncodeToString(sum[:])}}}
	for _, path := range []string{"/v2/reader-list", "/v2/content", "/v2/apply", "/v2/import", "/v2/refresh", "/v1/create", "/v2/object-feed/head"} {
		r := httptest.NewRequest("POST", path, nil)
		r.TLS = &tls.ConnectionState{VerifiedChains: [][]*x509.Certificate{{cert}}, PeerCertificates: []*x509.Certificate{cert}}
		principal, ok := h.readPrincipal(r, "iphone")
		want := path == "/v2/reader-list" || path == "/v2/content"
		if ok != want || (ok && principal != "mac") || h.authenticated(r, "iphone") || h.authenticated(r, "mac") {
			t.Fatalf("unexpected grant on %s", path)
		}
		if _, ok := h.readPrincipal(r, "mac"); ok {
			t.Fatalf("reader claimed mac on %s", path)
		}
		r.TLS.VerifiedChains = nil
		if _, ok := h.readPrincipal(r, "iphone"); ok {
			t.Fatal("unverified reader")
		}
	}
}
