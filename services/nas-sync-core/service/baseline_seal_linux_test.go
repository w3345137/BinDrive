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
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"
)

func TestMutualTLSRequiredBaselineSeal(t *testing.T) {
	const scope, clientID = "scope", "mac"
	base := t.TempDir()
	rootPath, stagePath := filepath.Join(base, "root"), filepath.Join(base, "stage")
	for _, path := range []string{rootPath, stagePath} {
		if err := os.Mkdir(path, 0700); err != nil {
			t.Fatal(err)
		}
	}
	root, err := ledger.OpenRegistryRoot(rootPath)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	stage, err := os.Open(stagePath)
	if err != nil {
		t.Fatal(err)
	}
	defer stage.Close()
	l, err := ledger.Create(filepath.Join(base, "ledger.sqlite"), scope)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	guard := func() error { return nil }
	objects, err := ledger.OpenObjectCatalog(filepath.Join(base, "objects.sqlite"), scope, root, stage, 2<<30, guard, true)
	if err != nil {
		t.Fatal(err)
	}
	defer objects.Close()
	ctx := context.Background()
	rootObservation, err := objects.Observe(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	digest := sha256.Sum256([]byte("fixture evidence"))
	evidence := hex.EncodeToString(digest[:])
	parent, err := objects.Import(ctx, ledger.BaselineImport{Scope: scope, Client: clientID, Decision: "root",
		NativeID: "nas-root", LocalGeneration: "generation", LocalPresence: "placeholder", EvidenceDigest: evidence, Expected: rootObservation})
	if err != nil {
		t.Fatal(err)
	}
	bodyPath := filepath.Join(rootPath, "cloud.bin")
	body, err := os.OpenFile(bodyPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		t.Fatal(err)
	}
	if err := body.Truncate(1 << 30); err != nil {
		body.Close()
		t.Fatal(err)
	}
	if err := body.Close(); err != nil {
		t.Fatal(err)
	}
	// Use filesystem metadata only for the request. The HTTP observation is
	// the sole full read before signing.
	listing, err := objects.Inventory(ctx, "", "", 0, 1)
	if err != nil || len(listing.Entries) != 1 {
		t.Fatalf("fixture inventory: %v", err)
	}
	entry := listing.Entries[0]
	ca, cert := certificates(t)
	fingerprint := sha256.Sum256(cert.Certificate[0])
	h := &Handler{Objects: objects, Ledger: l, ServiceID: "seal-fixture", ValidateRoot: guard,
		ClientCertificates: map[string]string{clientID: hex.EncodeToString(fingerprint[:])}}
	server := httptest.NewUnstartedServer(h)
	server.TLS = &tls.Config{MinVersion: tls.VersionTLS12, ClientAuth: tls.RequireAndVerifyClientCert, ClientCAs: ca}
	server.StartTLS()
	defer server.Close()
	roots := x509.NewCertPool()
	roots.AddCert(server.Certificate())
	httpClient := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12,
		RootCAs: roots, Certificates: []tls.Certificate{cert}}}, Timeout: 90 * time.Second}
	defer httpClient.CloseIdleConnections()
	call := func(method, path string, input, output any) time.Duration {
		t.Helper()
		data, err := json.Marshal(input)
		if err != nil {
			t.Fatal(err)
		}
		req, err := http.NewRequest(method, server.URL+path, bytes.NewReader(data))
		if err != nil {
			t.Fatal(err)
		}
		envelope, _ := json.Marshal(objectRequest{Scope: scope, Client: clientID})
		req.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(envelope))
		req.Header.Set("X-Bindrive-Scope", scope)
		req.Header.Set("X-Bindrive-Client", clientID)
		start := time.Now()
		res, err := httpClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		if res.StatusCode != http.StatusOK {
			t.Fatalf("%s returned %d", path, res.StatusCode)
		}
		if err := json.NewDecoder(res.Body).Decode(output); err != nil {
			t.Fatal(err)
		}
		return time.Since(start)
	}
	var health struct{ Capabilities []string }
	call(http.MethodGet, "/v1/health", nil, &health)
	if !slices.Contains(health.Capabilities, "baseline-required-seal-v1") {
		t.Fatal("required seal capability missing")
	}
	var observed []ledger.BaselineObservationResult
	observedTime := call(http.MethodPost, "/v2/baselines/observe", []ledger.BaselineObservationRequest{{Path: entry.Name,
		Kind: entry.Kind, Device: entry.Device, Inode: entry.Inode, Size: entry.Size, MTime: entry.MTime, CTime: entry.CTime}}, &observed)
	if len(observed) != 1 || observed[0].Observation == nil || observed[0].Seal == "" {
		t.Fatalf("observation was not signed: %+v", observed)
	}
	o := *observed[0].Observation
	request := ledger.BaselineImport{Scope: scope, Client: clientID, Decision: "cloud", NativeID: ledger.RemoteNamespaceNativeID(scope, o),
		Parent: parent.Object.ID, LocalGeneration: "generation", LocalPresence: "placeholder", EvidenceDigest: evidence, Expected: o}
	submission := ledger.BaselineSubmission{Request: request, RequireSeal: true}
	var reply []ledger.BaselineBatchResult
	missingTime := call(http.MethodPost, "/v2/baselines/import", []ledger.BaselineSubmission{submission}, &reply)
	if len(reply) != 1 || reply[0].Receipt != nil || reply[0].Code != "retry" {
		t.Fatalf("unsealed submission: %+v", reply)
	}
	submission.Seal = observed[0].Seal
	commitTime := call(http.MethodPost, "/v2/baselines/import", []ledger.BaselineSubmission{submission}, &reply)
	if len(reply) != 1 || reply[0].Receipt == nil || reply[0].Receipt.Object.Observation != o {
		t.Fatalf("sealed submission: %+v", reply)
	}
	first := *reply[0].Receipt
	submission.Seal = ""
	call(http.MethodPost, "/v2/baselines/import", []ledger.BaselineSubmission{submission}, &reply)
	if len(reply) != 1 || reply[0].Receipt == nil || *reply[0].Receipt != first {
		t.Fatalf("committed receipt changed: %+v", reply)
	}
	final, err := objects.Inventory(ctx, "", "", 0, 1)
	if err != nil || len(final.Entries) != 1 || final.Entries[0] != entry {
		t.Fatalf("fixture namespace changed: %v", err)
	}
	t.Logf("1 GiB observation=%s missing seal=%s sealed commit=%s", observedTime, missingTime, commitTime)
}
