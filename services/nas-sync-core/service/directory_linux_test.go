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
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestMutualTLSDirectoryNestedUploadAndStatusProjectionRecovery(t *testing.T) {
	root := t.TempDir()
	for _, name := range []string{"stage", "dest"} {
		if err := os.Mkdir(filepath.Join(root, name), 0700); err != nil {
			t.Fatal(err)
		}
	}
	stage, err := os.Open(filepath.Join(root, "stage"))
	if err != nil {
		t.Fatal(err)
	}
	defer stage.Close()
	dest, err := ledger.OpenRegistryRoot(filepath.Join(root, "dest"))
	if err != nil {
		t.Fatal(err)
	}
	defer dest.Close()
	l, err := ledger.Create(filepath.Join(root, "ledger.sqlite"), "scope")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	registry, err := ledger.CreateParentRegistry(filepath.Join(root, "parents.sqlite"), "scope", dest)
	if err != nil {
		t.Fatal(err)
	}
	defer registry.Close()
	var st unix.Stat_t
	if err = unix.Fstat(int(dest.Fd()), &st); err != nil {
		t.Fatal(err)
	}
	if err = registry.BindForWrite(context.Background(), "root", "", uint64(st.Dev), st.Ino); err != nil {
		t.Fatal(err)
	}
	ca, cert := certificates(t)
	fingerprint := sha256.Sum256(cert.Certificate[0])
	validateRoot := func() error {
		var now unix.Stat_t
		if e := unix.Lstat(filepath.Join(root, "dest"), &now); e != nil {
			return e
		}
		if now.Dev != st.Dev || now.Ino != st.Ino {
			return ledger.ErrUncertain
		}
		return nil
	}
	h := &Handler{Ledger: l, Stage: stage, Resolver: RegistryResolver{Registry: registry, ValidateRoot: validateRoot},
		ClientCertificates: map[string]string{"mac": hex.EncodeToString(fingerprint[:])}, MaxBytes: 1024, Slots: make(chan struct{}, 2)}
	server := httptest.NewUnstartedServer(h)
	server.TLS = &tls.Config{MinVersion: tls.VersionTLS12, ClientAuth: tls.RequireAndVerifyClientCert, ClientCAs: ca}
	server.StartTLS()
	defer server.Close()
	roots := x509.NewCertPool()
	roots.AddCert(server.Certificate())
	client := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: roots, Certificates: []tls.Certificate{cert}}}, Timeout: 10 * time.Second}
	send := func(path string, r ledger.Request, body string) (int, []byte) {
		t.Helper()
		raw, e := json.Marshal(r)
		if e != nil {
			t.Fatal(e)
		}
		q, e := http.NewRequest("POST", server.URL+path, bytes.NewBufferString(body))
		if e != nil {
			t.Fatal(e)
		}
		q.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(raw))
		response, e := client.Do(q)
		if e != nil {
			t.Fatal(e)
		}
		defer response.Body.Close()
		data, e := io.ReadAll(io.LimitReader(response.Body, 8192))
		if e != nil {
			t.Fatal(e)
		}
		return response.StatusCode, data
	}
	r := ledger.Request{Scope: "scope", Client: "mac", Operation: "dir1", Parent: "root", Name: "folder", SourceIdentity: "fp-folder", Generation: "g1", Kind: "directory"}
	if status, _ := send("/v1/status", r, ""); status != 404 {
		t.Fatalf("unknown status %d", status)
	}
	if status, _ := send("/v1/directory", r, "body"); status != 400 {
		t.Fatalf("body accepted %d", status)
	}
	if status, _ := send("/v1/create", r, ""); status != 400 {
		t.Fatalf("wrong endpoint %d", status)
	}
	status, raw := send("/v1/directory", r, "")
	if status != 200 {
		t.Fatalf("create %d %s", status, raw)
	}
	var first ledger.DirectoryEvidence
	if err = json.Unmarshal(raw, &first); err != nil {
		t.Fatal(err)
	}
	if first.ObjectID != ledger.ObjectID(r) || first.Kind != "directory" || len(first.Revision) != 64 {
		t.Fatal("invalid receipt")
	}
	if status, again := send("/v1/directory", r, ""); status != 200 || !bytes.Equal(raw, again) {
		t.Fatal("replay changed receipt")
	}
	second := r
	second.Parent = first.ObjectID
	second.Operation = "dir2"
	second.SourceIdentity = "fp-child-folder"
	second.Name = "child-folder"
	// Emulate service death after ledger commit, before registry projection.
	parent, guard, _, err := registry.ResolveWithAccess(context.Background(), first.ObjectID)
	if err != nil {
		t.Fatal(err)
	}
	_, err = l.CreateDirectory(context.Background(), second, second.Parent, stage, parent, guard)
	parent.Close()
	if err != nil {
		t.Fatal(err)
	}
	status, raw = send("/v1/status", second, "")
	if status != 200 {
		t.Fatalf("projection recovery %d %s", status, raw)
	}
	var child ledger.DirectoryEvidence
	if err = json.Unmarshal(raw, &child); err != nil {
		t.Fatal(err)
	}
	file := r
	file.Kind = ""
	file.Parent = child.ObjectID
	file.Operation = "file1"
	file.SourceIdentity = "fp-file"
	file.Name = "file"
	hash := sha256.Sum256([]byte("body"))
	file.ContentSHA256 = hex.EncodeToString(hash[:])
	if status, raw = send("/v1/create", file, "body"); status != 200 {
		t.Fatalf("nested file %d %s", status, raw)
	}
	if body, e := os.ReadFile(filepath.Join(root, "dest", "folder", "child-folder", "file")); e != nil || string(body) != "body" {
		t.Fatal("nested body missing")
	}
	if status, _ = send("/v1/status", r, ""); status != 200 {
		t.Fatal("child creation invalidated parent")
	}
	changed := r
	changed.Name = "other"
	if status, _ = send("/v1/status", changed, ""); status != 409 {
		t.Fatal("request drift accepted")
	}
}
