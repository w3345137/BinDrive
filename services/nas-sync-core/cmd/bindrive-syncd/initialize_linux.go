//go:build linux

package main

import (
	ledger "bindrive-nas-sync-core"
	"bindrive-nas-sync-core/internal/pairidentity"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"golang.org/x/sys/unix"
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type bootstrap struct {
	Directory         string `json:"directory"`
	ShareRoot         string `json:"share_root"`
	Listen            string `json:"listen"`
	Scope             string `json:"scope"`
	ClientID          string `json:"client_id"`
	ClientCertificate []byte `json:"client_certificate"`
	Transport         string `json:"transport,omitempty"`
}

// Match the Mac client's deliberately narrow LAN policy. A direct profile is
// bound to one canonical RFC1918 IPv4 address; no DNS or public fallback.
func validLANIPv4(host string) bool {
	ip := net.ParseIP(host)
	if ip == nil || ip.To4() == nil || ip.String() != host {
		return false
	}
	v := ip.To4()
	if v[3] == 0 || v[3] == 255 {
		return false
	}
	return v[0] == 10 || (v[0] == 172 && v[1] >= 16 && v[1] <= 31) || (v[0] == 192 && v[1] == 168)
}

// Initialization requires a new directory. An incomplete attempt is retained,
// never repaired by reset. Configuration is published only after all state.
func initialize(b bootstrap) error {
	host, port, err := net.SplitHostPort(b.Listen)
	if err != nil || port != "9443" || net.ParseIP(host) == nil {
		return errors.New("invalid service listener")
	}
	ip := net.ParseIP(host)
	_, tailnet, _ := net.ParseCIDR("100.64.0.0/10")
	if !ip.IsPrivate() && !tailnet.Contains(ip) && !ip.IsLoopback() {
		return errors.New("private listener required")
	}
	if b.Transport != "" && b.Transport != "tsnet" && b.Transport != "lan" {
		return errors.New("unsupported transport")
	}
	if b.Transport == "lan" && !validLANIPv4(host) {
		return errors.New("LAN transport requires canonical private IPv4")
	}
	if len(b.Scope) == 0 || len(b.Scope) > 256 || len(b.ClientID) == 0 || len(b.ClientID) > 256 || strings.ContainsAny(b.Scope+b.ClientID, "\x00\r\n") {
		return ledger.ErrScope
	}
	block, rest := pem.Decode(b.ClientCertificate)
	if block == nil || block.Type != "CERTIFICATE" || len(strings.TrimSpace(string(rest))) != 0 {
		return errors.New("invalid client certificate")
	}
	client, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return err
	}
	roots := x509.NewCertPool()
	roots.AddCert(client)
	if _, err = client.Verify(x509.VerifyOptions{Roots: roots, KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth}}); err != nil {
		return err
	}
	if !filepath.IsAbs(b.Directory) || filepath.Clean(b.Directory) != b.Directory {
		return errors.New("invalid private state path")
	}
	parent, err := openDirectory(filepath.Dir(b.Directory))
	if err != nil {
		return err
	}
	parent.Close()
	root, err := openDirectory(b.ShareRoot)
	if err != nil {
		return err
	}
	defer root.Close()
	var st unix.Stat_t
	if err = unix.Fstat(int(root.Fd()), &st); err != nil {
		return err
	}
	if err = os.Mkdir(b.Directory, 0700); err != nil {
		return err
	}
	certificate, key, serverDER, err := pairidentity.New(ip)
	if err != nil {
		return err
	}
	server, err := x509.ParseCertificate(serverDER)
	if err != nil {
		return err
	}
	for name, data := range map[string][]byte{"server.pem": certificate, "server-key.pem": key, "client-ca.pem": b.ClientCertificate} {
		if err = privateWrite(filepath.Join(b.Directory, name), data); err != nil {
			return err
		}
	}
	stage := filepath.Join(b.Directory, "stage")
	if err = os.Mkdir(stage, 0700); err != nil {
		return err
	}
	ledgerPath, registryPath := filepath.Join(b.Directory, "ledger.sqlite"), filepath.Join(b.Directory, "parents.sqlite")
	l, err := ledger.Create(ledgerPath, b.Scope)
	if err != nil {
		return err
	}
	if err = l.Close(); err != nil {
		return err
	}
	r, err := ledger.CreateParentRegistry(registryPath, b.Scope, root)
	if err != nil {
		return err
	}
	err = r.Bind(context.Background(), "nas-root", "", uint64(st.Dev), st.Ino)
	closeErr := r.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	random := make([]byte, 16)
	if _, err = rand.Read(random); err != nil {
		return err
	}
	serviceID := "service-" + hex.EncodeToString(random)
	clientSHA := sha256.Sum256(client.Raw)
	c := config{Listen: b.Listen, Scope: b.Scope, Ledger: ledgerPath, Stage: stage, ParentRegistry: registryPath,
		ShareRoot:   parentConfig{Path: b.ShareRoot, Device: uint64(st.Dev), Inode: st.Ino},
		Clients:     map[string]string{b.ClientID: hex.EncodeToString(clientSHA[:])},
		Certificate: filepath.Join(b.Directory, "server.pem"), Key: filepath.Join(b.Directory, "server-key.pem"), ClientCA: filepath.Join(b.Directory, "client-ca.pem"),
		MaxBytes: 64 * 1024 * 1024 * 1024, Concurrency: 2, ServiceID: serviceID, WriteEnabled: false}
	paired := map[string]any{"schema": 1, "scope": b.Scope, "clientID": b.ClientID, "serviceID": serviceID, "host": host, "port": 9443,
		"serverName": host, "serverCertificate": serverDER, "clientCertificateSHA256": hex.EncodeToString(clientSHA[:]), "expiresAt": server.NotAfter.UTC().Format(time.RFC3339)}
	if b.Transport != "" {
		paired["transport"] = b.Transport
	}
	data, err := json.MarshalIndent(paired, "", "  ")
	if err != nil {
		return err
	}
	if err = privateWrite(filepath.Join(b.Directory, "pairing.json"), data); err != nil {
		return err
	}
	data, err = json.MarshalIndent(c, "", "  ")
	if err != nil {
		return err
	}
	return privateWrite(filepath.Join(b.Directory, "config.json"), data)
}

func privateWrite(path string, data []byte) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	_, err = f.Write(data)
	if err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	d, err := os.Open(filepath.Dir(path))
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}
