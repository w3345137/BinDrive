//go:build linux

package service

import (
	ledger "bindrive-nas-sync-core"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"golang.org/x/sys/unix"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func certificates(t *testing.T) (*x509.CertPool, tls.Certificate) {
	t.Helper()
	key, e := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if e != nil {
		t.Fatal(e)
	}
	now := time.Now()
	ca := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "fixture CA"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	der, e := x509.CreateCertificate(rand.Reader, ca, ca, &key.PublicKey, key)
	if e != nil {
		t.Fatal(e)
	}
	ca, e = x509.ParseCertificate(der)
	if e != nil {
		t.Fatal(e)
	}
	clientKey, e := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if e != nil {
		t.Fatal(e)
	}
	leaf := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: "BinDrive isolated Mac client"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth}}
	leafDER, e := x509.CreateCertificate(rand.Reader, leaf, ca, &clientKey.PublicKey, key)
	if e != nil {
		t.Fatal(e)
	}
	encoded, e := x509.MarshalPKCS8PrivateKey(clientKey)
	if e != nil {
		t.Fatal(e)
	}
	cert, e := tls.X509KeyPair(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER}), pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: encoded}))
	if e != nil {
		t.Fatal(e)
	}
	pool := x509.NewCertPool()
	pool.AddCert(ca)
	return pool, cert
}
func TestMutualTLSUploadReplayAndCollision(t *testing.T) {
	root := t.TempDir()
	stage := filepath.Join(root, "stage")
	dest := filepath.Join(root, "dest")
	if e := os.Mkdir(stage, 0700); e != nil {
		t.Fatal(e)
	}
	if e := os.Mkdir(dest, 0700); e != nil {
		t.Fatal(e)
	}
	sf, e := os.Open(stage)
	if e != nil {
		t.Fatal(e)
	}
	defer sf.Close()
	df, e := os.Open(dest)
	if e != nil {
		t.Fatal(e)
	}
	defer df.Close()
	l, e := ledger.Create(filepath.Join(root, "ledger.sqlite"), "scope")
	if e != nil {
		t.Fatal(e)
	}
	defer l.Close()
	ca, cert := certificates(t)
	fingerprint := sha256.Sum256(cert.Certificate[0])
	h := &Handler{Ledger: l, Stage: sf, Parents: map[string]Parent{"root": {ID: "root", Directory: df, AllowWrite: true, Validate: func() error { return nil }}}, ClientCertificates: map[string]string{"mac": hex.EncodeToString(fingerprint[:])}, MaxBytes: 1024, Slots: make(chan struct{}, 2)}
	server := httptest.NewUnstartedServer(h)
	server.TLS = &tls.Config{MinVersion: tls.VersionTLS12, ClientAuth: tls.RequireAndVerifyClientCert, ClientCAs: ca}
	server.StartTLS()
	defer server.Close()
	roots := x509.NewCertPool()
	roots.AddCert(server.Certificate())
	client := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: roots, Certificates: []tls.Certificate{cert}}}, Timeout: 10 * time.Second}
	sum := sha256.Sum256([]byte("body"))
	req := ledger.Request{Scope: "scope", Client: "mac", Operation: "op", Parent: "root", Name: "target", SourceIdentity: "src", Generation: "1", ContentSHA256: hex.EncodeToString(sum[:])}
	var lastReceipt map[string]json.RawMessage
	send := func(path string, r ledger.Request, content string) int {
		t.Helper()
		b, e := json.Marshal(r)
		if e != nil {
			t.Fatal(e)
		}
		q, e := http.NewRequest("POST", server.URL+path, bytes.NewBufferString(content))
		if e != nil {
			t.Fatal(e)
		}
		q.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(b))
		resp, e := client.Do(q)
		if e != nil {
			t.Fatal(e)
		}
		defer resp.Body.Close()
		lastReceipt = nil
		if resp.StatusCode == http.StatusOK {
			if err := json.NewDecoder(resp.Body).Decode(&lastReceipt); err != nil {
				t.Fatal(err)
			}
		}
		return resp.StatusCode
	}
	if status := send("/v1/status", req, ""); status != 404 {
		t.Fatalf("unknown %d", status)
	}
	existing := req
	existing.Name = "unowned-existing"
	existing.Operation = "equivalence-only"
	existing.SourceIdentity = "equivalence-source"
	if e = os.WriteFile(filepath.Join(dest, existing.Name), []byte("body"), 0600); e != nil {
		t.Fatal(e)
	}
	if status := send("/v1/equivalent", existing, ""); status != 200 {
		t.Fatalf("equivalence %d", status)
	}
	if len(lastReceipt) != 3 || lastReceipt["object_id"] != nil || lastReceipt["revision"] != nil {
		t.Fatal("equivalence must not grant commit identity")
	}
	if _, e = l.Lookup(context.Background(), existing.Scope, existing.Client, existing.Operation); !errors.Is(e, ledger.ErrUnknownOperation) {
		t.Fatalf("equivalence made a claim %v", e)
	}
	if e = os.WriteFile(filepath.Join(dest, existing.Name), []byte("else"), 0600); e != nil {
		t.Fatal(e)
	}
	if status := send("/v1/equivalent", existing, ""); status != 409 {
		t.Fatalf("different content %d", status)
	}
	if data, e := os.ReadFile(filepath.Join(dest, existing.Name)); e != nil || string(data) != "else" {
		t.Fatal("equivalence changed existing content")
	}
	if e = os.Symlink(existing.Name, filepath.Join(dest, "link")); e != nil {
		t.Fatal(e)
	}
	link := existing
	link.Name = "link"
	if status := send("/v1/equivalent", link, ""); status != 409 {
		t.Fatalf("symlink accepted %d", status)
	}
	missing := existing
	missing.Name = "missing"
	if status := send("/v1/equivalent", missing, ""); status != 404 {
		t.Fatalf("missing %d", status)
	}
	wrongScope := existing
	wrongScope.Scope = "wrong-scope"
	if status := send("/v1/equivalent", wrongScope, ""); status != 403 {
		t.Fatalf("scope %d", status)
	}
	if status := send("/v1/create", req, "body"); status != 200 {
		t.Fatalf("upload %d", status)
	}
	encoded, _ := json.Marshal(lastReceipt)
	var committed ledger.FileEvidence
	if e = json.Unmarshal(encoded, &committed); e != nil {
		t.Fatal(e)
	}
	wire, _ := json.Marshal(req)
	wireDigest := sha256.Sum256(wire)
	if committed.Operation != req.Operation || committed.RequestDigest != hex.EncodeToString(wireDigest[:]) ||
		committed.ObjectID != ledger.ObjectID(req) || committed.Kind != "file" || len(committed.Revision) != 64 ||
		committed.Device == 0 || committed.Inode == 0 || committed.Size != 4 || committed.SHA256 != req.ContentSHA256 {
		t.Fatalf("incomplete positive receipt: %+v", committed)
	}
	// A read-only service may return an exact committed version; neither an
	// omitted version nor an unrelated version may return any business bytes.
	h.ReadOnly = true
	for _, revision := range []string{committed.Revision, "", "wrong-version"} {
		q, err := http.NewRequest("POST", server.URL+"/v1/content", nil)
		if err != nil {
			t.Fatal(err)
		}
		q.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(wire))
		q.Header.Set("X-Bindrive-Revision", revision)
		response, err := client.Do(q)
		if err != nil {
			t.Fatal(err)
		}
		data, err := io.ReadAll(response.Body)
		response.Body.Close()
		if err != nil {
			t.Fatal(err)
		}
		if revision == committed.Revision {
			if response.StatusCode != 200 || string(data) != "body" {
				t.Fatal("versioned content failed", response.StatusCode)
			}
			proofData, err := base64.RawURLEncoding.DecodeString(response.Header.Get("X-Bindrive-Receipt"))
			var proof ledger.FileEvidence
			if err != nil || json.Unmarshal(proofData, &proof) != nil || proof != committed {
				t.Fatal("content receipt mismatch")
			}
		} else if response.StatusCode != 409 {
			t.Fatal("unavailable version accepted", response.StatusCode)
		}
	}
	h.ReadOnly = false
	if status := send("/v1/status", req, ""); status != 200 {
		t.Fatalf("status %d", status)
	}
	statusEncoded, _ := json.Marshal(lastReceipt)
	if !bytes.Equal(encoded, statusEncoded) {
		t.Fatal("status changed commit identity")
	}
	if status := send("/v1/create", req, "body"); status != 200 {
		t.Fatalf("replay %d", status)
	}
	req.Operation = "other"
	req.SourceIdentity = "other"
	if status := send("/v1/create", req, "body"); status != 409 {
		t.Fatalf("collision %d", status)
	}
	got, e := os.ReadFile(filepath.Join(dest, "target"))
	if e != nil || string(got) != "body" {
		t.Fatal("target changed")
	}
	req.Client = "unauthorized"
	if status := send("/v1/status", req, ""); status != 401 {
		t.Fatalf("identity %d", status)
	}
	req.Client = "mac"
	req.Operation = "parent-moved"
	req.SourceIdentity = "parent-moved"
	req.Name = "must-not-publish"
	checks := 0
	h.Parents["root"] = Parent{ID: "root", Directory: df, AllowWrite: true, Validate: func() error {
		checks++
		if checks > 1 {
			return errors.New("moved")
		}
		return nil
	}}
	if status := send("/v1/create", req, "body"); status != 409 {
		t.Fatalf("changed parent %d", status)
	}
	if _, err := os.Stat(filepath.Join(dest, "must-not-publish")); !os.IsNotExist(err) {
		t.Fatal("published into changed parent")
	}
	rootFD, e := os.Open(root)
	if e != nil {
		t.Fatal(e)
	}
	defer rootFD.Close()
	registry, e := ledger.CreateParentRegistry(filepath.Join(root, "parents.sqlite"), "scope", rootFD)
	if e != nil {
		t.Fatal(e)
	}
	defer registry.Close()
	var parentStat unix.Stat_t
	if e = unix.Stat(dest, &parentStat); e != nil {
		t.Fatal(e)
	}
	if e = registry.BindForWrite(context.Background(), "registry-parent", "dest", uint64(parentStat.Dev), uint64(parentStat.Ino)); e != nil {
		t.Fatal(e)
	}
	h.Resolver = RegistryResolver{Registry: registry, ValidateRoot: func() error { return nil }}
	req.Parent = "registry-parent"
	req.Operation = "registry-op"
	req.SourceIdentity = "registry-source"
	req.Name = "registry-target"
	if status := send("/v1/create", req, "body"); status != 200 {
		t.Fatalf("registry upload %d", status)
	}
	ro := filepath.Join(root, "read-only")
	if e = os.Mkdir(ro, 0700); e != nil {
		t.Fatal(e)
	}
	if e = os.WriteFile(filepath.Join(ro, "existing"), []byte("body"), 0600); e != nil {
		t.Fatal(e)
	}
	var roStat unix.Stat_t
	if e = unix.Stat(ro, &roStat); e != nil {
		t.Fatal(e)
	}
	if e = registry.Bind(context.Background(), "readonly-parent", "read-only", uint64(roStat.Dev), uint64(roStat.Ino)); e != nil {
		t.Fatal(e)
	}
	readonly := req
	readonly.Parent = "readonly-parent"
	readonly.Operation = "read-only-op"
	readonly.SourceIdentity = "read-only-source"
	readonly.Name = "existing"
	if status := send("/v1/equivalent", readonly, ""); status != 200 {
		t.Fatalf("read-only equivalence %d", status)
	}
	readonly.Name = "must-not-write"
	if status := send("/v1/create", readonly, "body"); status != 403 {
		t.Fatalf("read-only write %d", status)
	}
	if _, e = os.Stat(filepath.Join(ro, "must-not-write")); !os.IsNotExist(e) {
		t.Fatal("read-only parent changed")
	}
	if e = os.Rename(dest, filepath.Join(root, "moved")); e != nil {
		t.Fatal(e)
	}
	if e = os.Mkdir(dest, 0700); e != nil {
		t.Fatal(e)
	}
	if status := send("/v1/status", req, ""); status != 403 {
		t.Fatalf("registry replaced parent %d", status)
	}
	noCert := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots}}, Timeout: 10 * time.Second}
	if resp, e := noCert.Post(server.URL+"/v1/create", "application/octet-stream", nil); e == nil {
		resp.Body.Close()
		t.Fatal("accepted missing certificate")
	}
}
