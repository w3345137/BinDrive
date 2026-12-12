//go:build linux

package service

import (
	ledger "bindrive-nas-sync-core"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// Explicitly enabled bounded fixture for the actual compiled Mac transport.
// Nothing listens unless the caller supplies a new private scratch directory.
func TestMacObjectTransportFixture(t *testing.T) {
	root := os.Getenv("BINDRIVE_MAC_OBJECT_LAB")
	if root == "" {
		t.Skip("explicit Mac integration fixture only")
	}
	if !filepath.IsAbs(root) || filepath.Clean(root) != root {
		t.Fatal("invalid scratch")
	}
	if err := os.Mkdir(root, 0700); err != nil {
		t.Fatal(err)
	}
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
	l, err := ledger.Create(filepath.Join(root, "ledger.sqlite"), "isolated-object-lab")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	registry, err := ledger.CreateParentRegistry(filepath.Join(root, "parents.sqlite"), "isolated-object-lab", dest)
	if err != nil {
		t.Fatal(err)
	}
	defer registry.Close()
	var original unix.Stat_t
	if err = unix.Fstat(int(dest.Fd()), &original); err != nil {
		t.Fatal(err)
	}
	if err = registry.BindForWrite(context.Background(), "root", "", uint64(original.Dev), original.Ino); err != nil {
		t.Fatal(err)
	}
	guard := func() error {
		var now unix.Stat_t
		if e := unix.Lstat(filepath.Join(root, "dest"), &now); e != nil {
			return e
		}
		if now.Dev != original.Dev || now.Ino != original.Ino {
			return ledger.ErrUncertain
		}
		return nil
	}

	if err = os.Mkdir(filepath.Join(root, "dest", "existing-parent"), 0700); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(root, "dest", "existing-parent", "existing-file"), []byte("original-object-body"), 0600); err != nil {
		t.Fatal(err)
	}
	objects, err := ledger.OpenObjectCatalog(filepath.Join(root, "objects.sqlite"), "isolated-object-lab", dest, stage, 1024, guard, true)
	if err != nil {
		t.Fatal(err)
	}
	defer objects.Close()
	discoveryOnly := os.Getenv("BINDRIVE_MAC_DISCOVERY_LAB") == "1"
	var discovery *ledger.DirectoryDiscovery
	if discoveryOnly {
		discovery, err = ledger.OpenDirectoryDiscovery(filepath.Join(root, "discovery.sqlite"), objects, true)
		if err != nil {
			t.Fatal(err)
		}
		defer discovery.Close()
		if err = discovery.Observe(context.Background(), ""); err != nil {
			t.Fatal(err)
		}
		if err = os.WriteFile(filepath.Join(root, "dest", "remote-only.txt"), []byte("NAS-only fixture"), 0600); err != nil {
			t.Fatal(err)
		}
		if err = discovery.Observe(context.Background(), ""); err != nil {
			t.Fatal(err)
		}
	}
	ca, cert := certificates(t)
	fingerprint := sha256.Sum256(cert.Certificate[0])
	h := &Handler{Objects: objects, Discovery: discovery, ValidateRoot: guard, Ledger: l, Stage: stage, Resolver: RegistryResolver{Registry: registry, ValidateRoot: guard},
		ClientCertificates: map[string]string{"mac-lab": hex.EncodeToString(fingerprint[:])}, MaxBytes: 1024, Slots: make(chan struct{}, 2)}
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		recorded := httptest.NewRecorder()
		h.ServeHTTP(recorded, r)
		if recorded.Code != http.StatusOK {
			t.Logf("isolated request %s returned %d: %s", r.URL.Path, recorded.Code, recorded.Body.String())
		}
		for name, values := range recorded.Header() {
			for _, value := range values {
				w.Header().Add(name, value)
			}
		}
		w.WriteHeader(recorded.Code)
		_, _ = w.Write(recorded.Body.Bytes())
	}))
	if discoveryOnly {
		server.Config.ErrorLog = log.New(os.Stdout, "isolated-tls: ", 0)
	}
	address := net.IPv4(127, 0, 0, 1)
	if value := os.Getenv("BINDRIVE_MAC_LAB_ADDRESS"); value != "" {
		address = net.ParseIP(value)
		_, tailnet, _ := net.ParseCIDR("100.64.0.0/10")
		if address == nil || (!address.IsPrivate() && !tailnet.Contains(address)) {
			t.Fatal("private test address required")
		}
		_ = server.Listener.Close()
		port := "0"
		if configured := os.Getenv("BINDRIVE_MAC_LAB_PORT"); configured != "" {
			n, e := strconv.Atoi(configured)
			if e != nil || n < 1024 || n > 65535 {
				t.Fatal("invalid lab port")
			}
			port = configured
		}
		server.Listener, err = net.Listen("tcp", net.JoinHostPort(value, port))
		if err != nil {
			t.Fatal(err)
		}
	}
	// Go's shared httptest certificate dates from 1970 and is not an Apple
	// transport fixture. Use a short-lived, isolated certificate and exact pin.
	serverKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	serverTemplate := &x509.Certificate{SerialNumber: big.NewInt(3), Subject: pkix.Name{CommonName: "BinDrive isolated NAS test"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true, IsCA: true, IPAddresses: []net.IP{address}}
	serverDER, err := x509.CreateCertificate(rand.Reader, serverTemplate, serverTemplate, &serverKey.PublicKey, serverKey)
	if err != nil {
		t.Fatal(err)
	}
	server.TLS = &tls.Config{MinVersion: tls.VersionTLS12, ClientAuth: tls.RequireAndVerifyClientCert, ClientCAs: ca,
		Certificates: []tls.Certificate{{Certificate: [][]byte{serverDER}, PrivateKey: serverKey}}}
	server.StartTLS()
	defer server.Close()
	key, err := x509.MarshalPKCS8PrivateKey(cert.PrivateKey)
	if err != nil {
		t.Fatal(err)
	}
	files := map[string][]byte{"client.pem": pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: cert.Certificate[0]}),
		"client-key.pem": pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: key}), "server.der": server.Certificate().Raw}
	for name, body := range files {
		if err = os.WriteFile(filepath.Join(root, name), body, 0600); err != nil {
			t.Fatal(err)
		}
	}
	ready, _ := json.Marshal(map[string]string{"endpoint": server.URL})
	if err = os.WriteFile(filepath.Join(root, "ready.json"), ready, 0600); err != nil {
		t.Fatal(err)
	}
	deadline := time.NewTimer(150 * time.Second)
	defer deadline.Stop()
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-deadline.C:
			t.Fatal("Mac fixture timed out")
		case <-ticker.C:
			if _, e := os.Stat(filepath.Join(root, "finished")); e == nil {
				if discoveryOnly {
					body, e := os.ReadFile(filepath.Join(root, "dest", "remote-only.txt"))
					if e != nil || string(body) != "NAS-only fixture" {
						t.Fatal("remote body changed", e)
					}
					before, e := os.ReadFile(filepath.Join(root, "dest", "existing-parent", "existing-file"))
					if e != nil || string(before) != "original-object-body" {
						t.Fatal("unrelated body changed", e)
					}
					return
				}

				items, e := os.ReadDir(filepath.Join(root, "dest"))
				if e != nil || len(items) != 0 {
					t.Fatal("unexpected final namespace")
				}
				protected := map[string]bool{}
				entries, e := os.ReadDir(filepath.Join(root, "stage"))
				if e != nil {
					t.Fatal(e)
				}
				for _, entry := range entries {
					if !strings.HasSuffix(entry.Name(), "-retained") {
						continue
					}
					err := filepath.WalkDir(filepath.Join(root, "stage", entry.Name()), func(path string, item os.DirEntry, err error) error {
						if err != nil {
							return err
						}
						if item.IsDir() {
							return nil
						}
						body, err := os.ReadFile(path)
						if err != nil {
							return err
						}
						protected[string(body)] = true
						return nil
					})
					if err != nil {
						t.Fatal(err)
					}
				}
				for _, body := range []string{"original-object-body", "updated-object-body", "final-object-body"} {
					if !protected[body] {
						t.Fatal("prior/deleted body not retained")
					}
				}
				return
			}
		}
	}
}
