//go:build linux

// Experimental daemon: never initializes or repairs an existing ledger.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	ledger "bindrive-nas-sync-core"
	"bindrive-nas-sync-core/service"
	"golang.org/x/sys/unix"
)

type config struct {
	SandboxInternalRoot string                         `json:"sandbox_internal_root,omitempty"`
	SandboxUID          uint32                         `json:"sandbox_uid,omitempty"`
	SandboxGID          uint32                         `json:"sandbox_gid,omitempty"`
	DirectoryDiscovery  string                         `json:"directory_discovery,omitempty"`
	ObjectCatalog       string                         `json:"object_catalog,omitempty"`
	ServiceID           string                         `json:"service_id"`
	WriteEnabled        bool                           `json:"write_enabled"`
	Listen              string                         `json:"listen"`
	Scope               string                         `json:"scope"`
	Ledger              string                         `json:"ledger"`
	Stage               string                         `json:"stage"`
	Parents             map[string]parentConfig        `json:"parents"`
	ParentRegistry      string                         `json:"parent_registry"`
	ShareRoot           parentConfig                   `json:"share_root"`
	Readers             map[string]service.ReaderGrant `json:"readers,omitempty"`
	Clients             map[string]string              `json:"clients"`
	Certificate         string                         `json:"certificate"`
	Key                 string                         `json:"key"`
	ClientCA            string                         `json:"client_ca"`
	MaxBytes            int64                          `json:"max_bytes"`
	Concurrency         int                            `json:"concurrency"`
}

// These are explicitly provisioned identities, not automatically inferred
// from an extant pathname on each service restart.
type parentConfig struct {
	Path   string `json:"path"`
	Device uint64 `json:"device"`
	Inode  uint64 `json:"inode"`
}

func configFile(path string) (config, error) {
	var c config
	fd, e := unix.Open(path, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if e != nil {
		return c, e
	}
	f := os.NewFile(uintptr(fd), "config")
	defer f.Close()
	st, e := f.Stat()
	if e != nil {
		return c, e
	}
	var s unix.Stat_t
	if e = unix.Fstat(fd, &s); e != nil {
		return c, e
	}
	if !st.Mode().IsRegular() || s.Uid != uint32(os.Geteuid()) || s.Nlink != 1 || st.Mode().Perm()&0077 != 0 {
		return c, errors.New("configuration must be an owned private regular file")
	}
	d := json.NewDecoder(io.LimitReader(f, 64*1024))
	d.DisallowUnknownFields()
	if e = d.Decode(&c); e != nil {
		return c, e
	}
	if d.Decode(&struct{}{}) != io.EOF {
		return c, errors.New("extra configuration data")
	}
	if c.Scope == "" || c.Ledger == "" || c.Stage == "" || len(c.Clients) == 0 || c.MaxBytes <= 0 || c.MaxBytes > int64(64)*1024*1024*1024 || c.Concurrency < 1 || c.Concurrency > 8 {
		return c, errors.New("invalid configuration limits")
	}
	if c.DirectoryDiscovery != "" && c.ObjectCatalog == "" {
		return c, errors.New("directory discovery requires object catalog")
	}
	if c.ObjectCatalog != "" && c.ParentRegistry == "" {
		return c, errors.New("object catalog requires the verified share root")
	}
	if (len(c.Parents) == 0) == (c.ParentRegistry == "") {
		return c, errors.New("select exactly one parent resolution method")
	}
	if c.ParentRegistry != "" && (c.ShareRoot.Path == "" || c.ShareRoot.Device == 0 || c.ShareRoot.Inode == 0) {
		return c, errors.New("share root identity required")
	}
	for id, p := range c.Parents {
		if id == "" || p.Path == "" || p.Device == 0 || p.Inode == 0 {
			return c, errors.New("parent identity must be explicitly provisioned")
		}
	}
	if _, _, e = net.SplitHostPort(c.Listen); e != nil {
		return c, e
	}
	return c, nil
}

// Open each component without following symlinks. The mappings themselves
// are administrator-provisioned and must be rebound after parent replacement.
func openDirectory(path string) (*os.File, error) {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return nil, errors.New("directory must be a clean absolute path")
	}
	fd, e := unix.Open("/", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if e != nil {
		return nil, e
	}
	for _, part := range strings.Split(strings.TrimPrefix(path, "/"), "/") {
		if part == "" {
			continue
		}
		next, err := unix.Openat(fd, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		unix.Close(fd)
		if err != nil {
			return nil, err
		}
		fd = next
	}
	return os.NewFile(uintptr(fd), "authorized-directory"), nil
}

func validateDirectory(path string, pinned *os.File) error {
	current, err := openDirectory(path)
	if err != nil {
		return err
	}
	defer current.Close()
	var have, want unix.Stat_t
	if err = unix.Fstat(int(current.Fd()), &have); err != nil {
		return err
	}
	if err = unix.Fstat(int(pinned.Fd()), &want); err != nil {
		return err
	}
	if have.Dev != want.Dev || have.Ino != want.Ino {
		return errors.New("authorized parent identity changed")
	}
	return nil
}
func run(c config) error { return runContext(context.Background(), c) }
func runContext(ctx context.Context, c config) error {
	if c.SandboxInternalRoot != "" && (c.ParentRegistry == "" || len(c.Parents) != 0) {
		return errors.New("sandbox requires a single verified share root")
	}
	// Check the sealed identities before SQLite opens any state file.  An
	// unavailable or replaced database must not be silently reinitialized.
	if c.SandboxInternalRoot != "" {
		root, err := openDirectory(c.ShareRoot.Path)
		if err != nil {
			return err
		}
		stage, err := openDirectory(c.Stage)
		if err != nil {
			root.Close()
			return err
		}
		valid, err := validatePrivateSandbox(c, root, stage)
		if err == nil && !valid {
			err = errors.New("private sandbox is not enabled")
		}
		if err == nil {
			err = verifyPrivateStateSeal(c, root, stage)
		}
		stage.Close()
		root.Close()
		if err != nil {
			return err
		}
	}
	l, e := ledger.Open(c.Ledger, c.Scope)
	if e != nil {
		return e
	}
	defer l.Close()
	stage, e := openDirectory(c.Stage)
	if e != nil {
		return e
	}
	defer stage.Close()
	parents := make(map[string]service.Parent, len(c.Parents))
	var ss unix.Stat_t
	if e = unix.Fstat(int(stage.Fd()), &ss); e != nil {
		return e
	}
	for id, entry := range c.Parents {
		if id == "" {
			return errors.New("empty parent identity")
		}
		f, err := openDirectory(entry.Path)
		if err != nil {
			return err
		}
		defer f.Close()
		var ps unix.Stat_t
		if err = unix.Fstat(int(f.Fd()), &ps); err != nil {
			return err
		}
		if uint64(ps.Dev) != entry.Device || uint64(ps.Ino) != entry.Inode {
			return errors.New("configured parent identity changed")
		}
		if ps.Dev == ss.Dev && ps.Ino == ss.Ino {
			return errors.New("stage overlaps authorized parent")
		}
		if c.WriteEnabled {
			if err = validateWriteLayout(stage, f); err != nil {
				return err
			}
		}
		pinned, configured := f, entry.Path
		parents[id] = service.Parent{ID: id, Directory: f, AllowWrite: true, Validate: func() error { return validateDirectory(configured, pinned) }}
	}
	var objects *ledger.ObjectCatalog
	var discovery *ledger.DirectoryDiscovery
	var resolver service.ParentResolver
	stateCheck := func() error { return nil }
	stateEpoch := ""
	if c.ParentRegistry != "" {
		root, err := openDirectory(c.ShareRoot.Path)
		if err != nil {
			return err
		}
		defer root.Close()
		var rs unix.Stat_t
		if err = unix.Fstat(int(root.Fd()), &rs); err != nil {
			return err
		}
		if uint64(rs.Dev) != c.ShareRoot.Device || uint64(rs.Ino) != c.ShareRoot.Inode {
			return errors.New("configured root identity changed")
		}
		if rs.Dev == ss.Dev && rs.Ino == ss.Ino {
			return errors.New("stage overlaps share root")
		}
		reserved, err := validatePrivateSandbox(c, root, stage)
		if err != nil {
			return err
		}
		if reserved {
			stateEpoch, stateCheck, err = boundPrivateStateCheck(c, root, stage)
			if err != nil {
				return err
			}
			if err = stateCheck(); err != nil {
				return err
			}
		}
		validateRootAndState := func() error {
			if err := validateDirectory(c.ShareRoot.Path, root); err != nil {
				return err
			}
			return stateCheck()
		}
		if c.WriteEnabled {
			if reserved {
				err = validateReservedWriteLayout(stage, root)
			} else {
				err = validateWriteLayout(stage, root)
			}
			if err != nil {
				return err
			}
		}
		registry, err := ledger.OpenParentRegistry(c.ParentRegistry, c.Scope, root)
		if err != nil {
			return err
		}
		defer registry.Close()
		resolver = service.RegistryResolver{Registry: registry, ValidateRoot: validateRootAndState}
		if c.ObjectCatalog != "" {
			objects, err = ledger.OpenObjectCatalog(c.ObjectCatalog, c.Scope, root, stage, c.MaxBytes, validateRootAndState, false)
			if err != nil {
				return err
			}
			defer objects.Close()
			if c.DirectoryDiscovery != "" {
				discovery, err = ledger.OpenDirectoryDiscovery(c.DirectoryDiscovery, objects, false)
				if err != nil {
					return err
				}
				defer discovery.Close()
				workerCtx, cancel := context.WithCancel(ctx)
				done := make(chan struct{})
				go func() { defer close(done); runDiscovery(workerCtx, discovery) }()
				defer func() { cancel(); <-done }()
			}
		}
	}
	cert, e := tls.LoadX509KeyPair(c.Certificate, c.Key)
	if e != nil {
		return e
	}
	ca, e := os.ReadFile(c.ClientCA)
	if e != nil {
		return e
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(ca) {
		return errors.New("invalid client CA")
	}
	rootHealth := func() error {
		if err := stateCheck(); err != nil {
			return err
		}
		if c.ParentRegistry != "" {
			f, err := openDirectory(c.ShareRoot.Path)
			if err != nil {
				return err
			}
			defer f.Close()
			var now unix.Stat_t
			if err = unix.Fstat(int(f.Fd()), &now); err != nil {
				return err
			}
			if uint64(now.Dev) != c.ShareRoot.Device || now.Ino != c.ShareRoot.Inode {
				return ledger.ErrUncertain
			}
		}
		for _, p := range parents {
			if err := p.Validate(); err != nil {
				return err
			}
		}
		return nil
	}
	h := &service.Handler{Discovery: discovery, Objects: objects, Ledger: l, Stage: stage, Parents: parents, Resolver: resolver, ClientCertificates: c.Clients, Readers: c.Readers, MaxBytes: c.MaxBytes, Slots: make(chan struct{}, c.Concurrency), ServiceID: c.ServiceID, ReadOnly: !c.WriteEnabled, ValidateRoot: rootHealth}
	guardedHandler := guardEpochHandler(stateEpoch, stateCheck, h)
	srv := &http.Server{Addr: c.Listen, Handler: guardedHandler, TLSConfig: &tls.Config{MinVersion: tls.VersionTLS12, ClientAuth: tls.RequireAndVerifyClientCert, ClientCAs: pool, Certificates: []tls.Certificate{cert}}, ReadHeaderTimeout: 10 * time.Second, ReadTimeout: 30 * time.Minute, IdleTimeout: 60 * time.Second, MaxHeaderBytes: 16384}
	done := make(chan error, 1)
	go func() { done <- srv.ListenAndServeTLS("", "") }()
	select {
	case err := <-done:
		return err
	case <-ctx.Done():
		shutdown, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		err := srv.Shutdown(shutdown)
		if err != nil {
			_ = srv.Close()
		}
		<-done
		return err
	}
}
func main() {
	if len(os.Args) == 3 && os.Args[1] == "--export-private-pairing" {
		data, err := exportPrivatePairingCommand(os.Args[2])
		if err != nil {
			log.Print("private pairing export failed: ", err)
			os.Exit(1)
		}
		if _, err = os.Stdout.Write(data); err != nil {
			log.Print("private pairing output failed: ", err)
			os.Exit(1)
		}
		return
	}
	if len(os.Args) == 3 && os.Args[1] == "--seal-private-state" {
		if err := sealPrivateStateCommand(os.Args[2]); err != nil {
			log.Print("state sealing failed: ", err)
			os.Exit(1)
		}
		return
	}
	if len(os.Args) == 4 && os.Args[1] == "--initialize-remote-root" {
		data, err := initializeRemoteRoot(os.Args[2], os.Args[3])
		if err != nil {
			log.Print("remote root initialization failed: ", err)
			os.Exit(1)
		}
		if _, err = os.Stdout.Write(append(data, '\n')); err != nil {
			os.Exit(1)
		}
		return
	}
	if len(os.Args) == 3 && os.Args[1] == "--initialize-discovery" {
		if err := initializeDiscovery(os.Args[2]); err != nil {
			log.Print("discovery initialization failed: ", err)
			os.Exit(1)
		}
		return
	}
	if len(os.Args) == 3 && (os.Args[1] == "--initialize-objects" || os.Args[1] == "--migrate-objects-v1") {
		if err := prepareObjectCatalog(os.Args[2], os.Args[1] == "--migrate-objects-v1"); err != nil {
			log.Print("object catalog initialization failed: ", err)
			os.Exit(1)
		}
		return
	}

	if len(os.Args) == 3 && os.Args[1] == "--initialize" {
		data, err := os.ReadFile(os.Args[2])
		var b bootstrap
		if err == nil {
			err = json.Unmarshal(data, &b)
		}
		if err == nil {
			err = initialize(b)
		}
		if err != nil {
			log.Print("initialization failed: ", err)
			os.Exit(1)
		}
		return
	}
	if len(os.Args) == 5 && os.Args[1] == "--prune-changes" {
		before, err := strconv.ParseInt(os.Args[4], 10, 64)
		if err != nil || before < 1 {
			log.Print("invalid prune boundary")
			os.Exit(2)
		}
		if err := pruneChanges(os.Args[2], os.Args[3], before); err != nil {
			log.Print("prune changes failed: ", err)
			os.Exit(1)
		}
		return
	}

	if len(os.Args) == 3 && os.Args[1] == "--stop" {
		if err := stopSupervisor(os.Args[2]); err != nil {
			log.Print("stop failed: ", err)
			os.Exit(1)
		}
		return
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	if len(os.Args) == 3 && (os.Args[1] == "--delete-reviewed-directory" || os.Args[1] == "--keep-reviewed-directory") {
		if err := reviewDirectoryDelete(ctx, os.Args[2], os.Args[1] == "--keep-reviewed-directory"); err != nil {
			log.Print("reviewed directory deletion stopped: ", err)
			os.Exit(1)
		}
		return
	}
	if len(os.Args) == 6 && os.Args[1] == "--issue-takeover" {
		if err := issueTakeover(ctx, os.Args[2], os.Args[3], os.Args[4], os.Args[5]); err != nil {
			log.Print("takeover stopped: ", err)
			os.Exit(1)
		}
		return
	}
	if len(os.Args) == 3 && os.Args[1] == "--supervise" {
		if err := supervise(ctx, os.Args[2]); err != nil {
			log.Print("supervisor stopped: ", err)
			os.Exit(1)
		}
		return
	}
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: bindrive-syncd CONFIG")
		os.Exit(2)
	}
	c, e := configFile(os.Args[1])
	if e == nil {
		var lock *os.File
		lock, e = processLock(os.Args[1] + ".server-lock")
		if e == nil {
			defer lock.Close()
			e = runContext(ctx, c)
		}
	}
	if e != nil {
		log.Print("service stopped: ", e)
		os.Exit(1)
	}
}

func pruneChanges(path, client string, before int64) error {
	lock, err := processLock(path + ".server-lock")
	if err != nil {
		return err
	}
	defer lock.Close()
	c, err := configFile(path)
	if err != nil {
		return err
	}
	if c.ObjectCatalog == "" {
		return errors.New("object catalog not configured")
	}
	root, err := openDirectory(c.ShareRoot.Path)
	if err != nil {
		return err
	}
	defer root.Close()
	stage, err := openDirectory(c.Stage)
	if err != nil {
		return err
	}
	defer stage.Close()
	catalog, err := ledger.OpenObjectCatalog(c.ObjectCatalog, c.Scope, root, stage, c.MaxBytes,
		func() error { return validateDirectory(c.ShareRoot.Path, root) }, false)
	if err != nil {
		return err
	}
	defer catalog.Close()
	floor, err := catalog.PruneChanges(context.Background(), client, before)
	if err != nil {
		return err
	}
	encoded, err := json.Marshal(map[string]any{"client": client, "floor": floor})
	if err != nil {
		return err
	}
	fmt.Println(string(encoded))
	return nil
}

func initializeObjectCatalog(path string) error { return prepareObjectCatalog(path, false) }
func prepareObjectCatalog(path string, migrate bool) error {
	lock, err := processLock(path + ".server-lock")
	if err != nil {
		return err
	}
	defer lock.Close()
	c, e := configFile(path)
	if e != nil {
		return e
	}
	if c.ObjectCatalog == "" || c.WriteEnabled {
		return errors.New("explicit object catalog path and disabled business writes required")
	}
	root, e := openDirectory(c.ShareRoot.Path)
	if e != nil {
		return e
	}
	defer root.Close()
	var stat unix.Stat_t
	if e = unix.Fstat(int(root.Fd()), &stat); e != nil {
		return e
	}
	if uint64(stat.Dev) != c.ShareRoot.Device || stat.Ino != c.ShareRoot.Inode {
		return ledger.ErrUncertain
	}
	stage, e := openDirectory(c.Stage)
	if e != nil {
		return e
	}
	defer stage.Close()
	catalog, e := ledger.OpenObjectCatalog(c.ObjectCatalog, c.Scope, root, stage, c.MaxBytes, func() error { return validateDirectory(c.ShareRoot.Path, root) }, !migrate)
	if e != nil {
		return e
	}
	defer catalog.Close()
	if migrate {
		return catalog.UpgradeV1(context.Background())
	}
	return nil
}
