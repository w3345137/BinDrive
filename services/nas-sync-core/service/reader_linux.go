//go:build linux

package service

import "net/http"

// A reader's certificate is independent of the owner of the catalog records.
// Keeping it outside ClientCertificates also denies access to legacy write APIs.
type ReaderGrant struct {
	Owner       string `json:"owner"`
	Certificate string `json:"certificate_sha256"`
}

func (h *Handler) reader(r *http.Request, client string) (ReaderGrant, bool) {
	grant, ok := h.Readers[client]
	return grant, ok && grant.Owner != "" && h.ClientCertificates[grant.Owner] != "" && matchesCertificate(r, grant.Certificate)
}

func (h *Handler) readPrincipal(r *http.Request, client string) (string, bool) {
	if grant, ok := h.reader(r, client); ok {
		switch r.URL.Path {
		case "/v2/reader-list", "/v2/content":
			return grant.Owner, true
		}
		return "", false
	}
	return client, h.authenticated(r, client) && r.URL.Path != "/v2/reader-list"
}
