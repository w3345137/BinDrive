package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"time"

	"tailscale.com/net/netns"
	"tailscale.com/tsnet"
)

type runtimeState struct {
	ControlURL    string   `json:"control_url,omitempty"`
	ControlStatus string   `json:"control_status,omitempty"`
	ControlProxy  string   `json:"control_proxy,omitempty"`
	DataPath      string   `json:"data_path,omitempty"`
	PathCheckedAt string   `json:"path_checked_at,omitempty"`
	LatencyMS     float64  `json:"latency_ms,omitempty"`
	RelayRegion   string   `json:"relay_region,omitempty"`
	Schema        int      `json:"schema"`
	Status        string   `json:"status"`
	Listen        string   `json:"listen,omitempty"`
	Target        string   `json:"target"`
	SMBListen     string   `json:"smb_listen,omitempty"`
	SMBTarget     string   `json:"smb_target,omitempty"`
	SSHListen     string   `json:"ssh_listen,omitempty"`
	SSHTarget     string   `json:"ssh_target,omitempty"`
	SyncListen    string   `json:"sync_listen,omitempty"`
	SyncTarget    string   `json:"sync_target,omitempty"`
	SyncStatus    string   `json:"sync_status,omitempty"`
	SyncError     string   `json:"sync_error,omitempty"`
	AuthURL       string   `json:"auth_url,omitempty"`
	TailscaleIPs  []string `json:"tailscale_ips,omitempty"`
	BackendState  string   `json:"backend_state,omitempty"`
	TargetOnline  *bool    `json:"target_peer_online,omitempty"`
	Error         string   `json:"error,omitempty"`
	UpdatedAt     string   `json:"updated_at"`
}

type stateWriter struct {
	mu         sync.Mutex
	path       string
	current    runtimeState
	dialHealth dialBackoff
}

type targetResolver struct {
	path     string
	fallback string
}

func (r targetResolver) current() string {
	if r.path != "" {
		if data, err := os.ReadFile(r.path); err == nil {
			if target := strings.TrimSpace(string(data)); target != "" {
				return target
			}
		}
	}
	return r.fallback
}

func (r targetResolver) currentWithPort(port int) string {
	target, err := replaceTargetPort(r.current(), port)
	if err != nil {
		return ""
	}
	return target
}

func replaceTargetPort(target string, port int) (string, error) {
	if port < 1 || port > 65535 {
		return "", fmt.Errorf("invalid target port %d", port)
	}
	host, _, err := net.SplitHostPort(strings.TrimSpace(target))
	if err != nil {
		return "", fmt.Errorf("split target %q: %w", target, err)
	}
	return net.JoinHostPort(host, strconv.Itoa(port)), nil
}

func isFixedLoopbackListener(address string) bool {
	host, port, err := net.SplitHostPort(address)
	return err == nil && (host == "127.0.0.1" || host == "::1") && port != "0"
}

func (w *stateWriter) update(change func(*runtimeState)) {
	w.mu.Lock()
	defer w.mu.Unlock()
	change(&w.current)
	w.current.UpdatedAt = time.Now().UTC().Format(time.RFC3339Nano)
	data, err := json.MarshalIndent(w.current, "", "  ")
	if err != nil {
		return
	}
	temporary := w.path + ".tmp"
	if err := os.WriteFile(temporary, data, 0600); err != nil {
		return
	}
	_ = os.Rename(temporary, w.path)
}

var authURLPattern = regexp.MustCompile(`https://login\.tailscale\.com/a/[A-Za-z0-9_-]+`)

func main() {
	var controlURL string
	var stateDir string
	var runtimePath string
	var target string
	var targetPath string
	var listenAddress string
	var smbPort int
	var smbListenAddress string
	var sshPort int
	var sshListenAddress string
	var syncPort int
	var syncListenAddress string
	var parentPID int
	var proxyURL string
	flag.StringVar(&stateDir, "state-dir", "", "BinDrive-owned tsnet state directory")
	flag.StringVar(&runtimePath, "runtime", "", "atomic runtime JSON path")
	flag.StringVar(&target, "target", "", "fallback NAS tailnet host and port")
	flag.StringVar(&targetPath, "target-file", "", "BinDrive-owned dynamic target file")
	flag.StringVar(&listenAddress, "listen", "127.0.0.1:55446", "fixed loopback address for the File Station HTTPS listener")
	flag.IntVar(&smbPort, "smb-port", 0, "also expose the target host SMB port on a second loopback listener")
	flag.StringVar(&smbListenAddress, "smb-listen", "127.0.0.1:55445", "fixed loopback address for the SMB listener")
	flag.IntVar(&sshPort, "ssh-port", 0, "also expose the target host SSH port on a dedicated loopback listener")
	flag.StringVar(&sshListenAddress, "ssh-listen", "127.0.0.1:55422", "fixed loopback address for the SSH listener")
	flag.IntVar(&syncPort, "sync-port", 9443, "authenticated NAS sync service port (0 disables it)")
	flag.StringVar(&syncListenAddress, "sync-listen", "127.0.0.1:55447", "fixed loopback address for the NAS sync service")
	flag.IntVar(&parentPID, "parent-pid", 0, "exit when the BinDrive parent process exits")
	flag.StringVar(&controlURL, "control-url", "https://controlplane.tailscale.com", "HTTPS coordination server; each server has a separate identity")
	flag.StringVar(&proxyURL, "proxy", "", "explicit HTTP proxy URL for the control plane and DERP relay (e.g. http://127.0.0.1:7897); the WireGuard data plane always stays direct")
	flag.Parse()
	var controlErr error
	controlURL, controlErr = normalizeControlURL(controlURL)
	if controlErr != nil {
		log.Fatal(controlErr)
	}
	stateDir = identityDirectory(stateDir, controlURL)
	controlProxy, proxyErr := configureProxyEnvironment(proxyURL)
	if proxyErr != nil {
		log.Fatal(proxyErr)
	}

	if stateDir == "" || runtimePath == "" || (target == "" && targetPath == "") {
		log.Fatal("--state-dir, --runtime and either --target or --target-file are required")
	}
	if smbPort < 0 || smbPort > 65535 {
		log.Fatal("--smb-port must be between 1 and 65535, or 0 to disable")
	}
	if sshPort < 0 || sshPort > 65535 {
		log.Fatal("--ssh-port must be between 1 and 65535, or 0 to disable")
	}
	if syncPort < 0 || syncPort > 65535 {
		log.Fatal("--sync-port must be between 1 and 65535, or 0 to disable")
	}
	if !isFixedLoopbackListener(listenAddress) {
		log.Fatal("--listen must be a fixed loopback address with a non-zero port")
	}
	if smbPort > 0 {
		if !isFixedLoopbackListener(smbListenAddress) {
			log.Fatal("--smb-listen must be a fixed loopback address with a non-zero port")
		}
	}
	if sshPort > 0 {
		if !isFixedLoopbackListener(sshListenAddress) {
			log.Fatal("--ssh-listen must be a fixed loopback address with a non-zero port")
		}
		if sshListenAddress == listenAddress || sshListenAddress == smbListenAddress {
			log.Fatal("--ssh-listen must use its own loopback port")
		}
	}
	if syncPort > 0 {
		if !isFixedLoopbackListener(syncListenAddress) {
			log.Fatal("--sync-listen must be a fixed loopback address with a non-zero port")
		}
		if syncListenAddress == listenAddress || (smbPort > 0 && syncListenAddress == smbListenAddress) || (sshPort > 0 && syncListenAddress == sshListenAddress) {
			log.Fatal("--sync-listen must use its own loopback port")
		}
	}
	if err := os.MkdirAll(stateDir, 0700); err != nil {
		log.Fatal(err)
	}
	stateLock, err := acquireStateLock(stateDir, 10*time.Second)
	if err != nil {
		log.Fatal(err)
	}
	defer func() {
		_ = syscall.Flock(int(stateLock.Fd()), syscall.LOCK_UN)
		_ = stateLock.Close()
	}()
	if err := restoreReadyState(stateDir); err != nil {
		log.Printf("restore ready state: %v", err)
	}
	if err := os.MkdirAll(filepath.Dir(runtimePath), 0700); err != nil {
		log.Fatal(err)
	}

	resolver := targetResolver{path: targetPath, fallback: target}
	writer := &stateWriter{
		path: runtimePath,
		current: runtimeState{
			Schema:        5,
			ControlURL:    controlURL,
			ControlStatus: "connecting",
			ControlProxy:  controlProxy,
			DataPath:      "probing",
			Status:        "starting",
			Target:        resolver.current(),
			SMBTarget:     resolver.currentWithPort(smbPort),
			SSHTarget:     resolver.currentWithPort(sshPort),
			SyncTarget:    resolver.currentWithPort(syncPort),
		},
	}
	writer.update(func(*runtimeState) {})

	userLog := func(format string, args ...any) {
		message := fmt.Sprintf(format, args...)
		if authURL := authURLPattern.FindString(message); authURL != "" {
			writer.update(func(state *runtimeState) {
				state.Status = "authorization_required"
				state.AuthURL = authURL
				state.Error = ""
			})
		}
	}

	// Userspace data routing remains in tsnet. Control and DERP sockets use
	// the physical interface rather than silently depending on another VPN,
	// unless an explicit --proxy was provided for them.
	netns.SetDisableBindConnToInterface(func(string, ...any) {}, false)
	server := &tsnet.Server{
		Dir:        stateDir,
		ControlURL: controlURL,
		Hostname:   "bindrive-nas-client",
		UserLogf:   userLog,
		Logf:       func(string, ...any) {},
	}
	if err := server.Start(); err != nil {
		writer.update(func(state *runtimeState) {
			state.Status = "failed"
			state.Error = err.Error()
		})
		log.Fatal(err)
	}
	defer func() {
		writer.update(func(state *runtimeState) { state.Status = "stopping" })
		if err := server.Close(); err != nil {
			log.Printf("close embedded network: %v", err)
			return
		}
		if err := snapshotReadyState(stateDir); err != nil {
			log.Printf("save finalized embedded network identity: %v", err)
		}
	}()
	if client, err := server.LocalClient(); err == nil {
		if watcher, watchErr := client.WatchIPNBus(context.Background(), 0); watchErr == nil {
			go func() {
				defer watcher.Close()
				for {
					notification, err := watcher.Next()
					if err != nil {
						return
					}
					if notification.BrowseToURL != nil {
						writer.update(func(state *runtimeState) {
							state.Status = "authorization_required"
							state.AuthURL = *notification.BrowseToURL
							state.Error = ""
						})
					}
				}
			}()
		}
	}

	listener, err := net.Listen("tcp", listenAddress)
	if err != nil {
		log.Fatal(err)
	}
	defer listener.Close()
	var smbListener net.Listener
	if smbPort > 0 {
		smbListener, err = net.Listen("tcp", smbListenAddress)
		if err != nil {
			log.Fatal(err)
		}
		defer smbListener.Close()
	}
	var sshListener net.Listener
	if sshPort > 0 {
		sshListener, err = net.Listen("tcp", sshListenAddress)
		if err != nil {
			log.Fatal(err)
		}
		defer sshListener.Close()
	}
	var syncListener net.Listener
	if syncPort > 0 {
		syncListener, err = net.Listen("tcp", syncListenAddress)
		if err != nil {
			log.Fatal(err)
		}
		defer syncListener.Close()
	}
	writer.update(func(state *runtimeState) {
		state.Listen = listener.Addr().String()
		if smbListener != nil {
			state.SMBListen = smbListener.Addr().String()
			state.SMBTarget = resolver.currentWithPort(smbPort)
		}
		if sshListener != nil {
			state.SSHListen = sshListener.Addr().String()
			state.SSHTarget = resolver.currentWithPort(sshPort)
		}
		if syncListener != nil {
			state.SyncListen = syncListener.Addr().String()
			state.SyncTarget = resolver.currentWithPort(syncPort)
			state.SyncStatus = "listening"
		}
		if state.Status != "authorization_required" {
			state.Status = "connecting"
		}
	})

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if parentPID > 0 {
		go monitorParent(ctx, stop, parentPID)
	}
	// Start only initializes the embedded backend. A graceful prior shutdown
	// persists WantRunning=false, which leaves the next process in NoState until
	// Up is called explicitly. Bring the saved identity online on every launch;
	// UserLogf and the IPN watcher publish an authorization URL if the identity
	// really does need the user to sign in again.
	go bringUp(ctx, server, writer)
	go monitorStatus(ctx, server, writer, resolver, smbPort, sshPort, syncPort, stateDir)
	go func() {
		<-ctx.Done()
		_ = listener.Close()
		if smbListener != nil {
			_ = smbListener.Close()
		}
		if sshListener != nil {
			_ = sshListener.Close()
		}
		if syncListener != nil {
			_ = syncListener.Close()
		}
	}()

	go serveListener(ctx, server, listener, resolver.current, writer)
	if smbListener != nil {
		go serveListener(ctx, server, smbListener, func() string {
			return resolver.currentWithPort(smbPort)
		}, writer)
	}
	if sshListener != nil {
		go serveListener(ctx, server, sshListener, func() string {
			return resolver.currentWithPort(sshPort)
		}, writer)
	}
	if syncListener != nil {
		go serveSyncListener(ctx, server, syncListener, func() string { return resolver.currentWithPort(syncPort) }, writer)
	}
	<-ctx.Done()
}

func bringUp(ctx context.Context, server *tsnet.Server, writer *stateWriter) {
	status, err := server.Up(ctx)
	if err != nil {
		if ctx.Err() != nil {
			return
		}
		writer.update(func(state *runtimeState) {
			if state.Status != "authorization_required" {
				state.DataPath = "unreachable"
			}
			state.Error = err.Error()
		})
		return
	}
	ips := make([]string, 0, len(status.TailscaleIPs))
	for _, ip := range status.TailscaleIPs {
		ips = append(ips, ip.String())
	}
	writer.update(func(state *runtimeState) {
		state.TailscaleIPs = ips
		state.BackendState = status.BackendState
		if len(ips) > 0 && status.BackendState == "Running" && status.AuthURL == "" {
			state.Status = "ready"
			state.AuthURL = ""
			state.Error = ""
		}
	})
}

func monitorStatus(
	ctx context.Context,
	server *tsnet.Server,
	writer *stateWriter,
	resolver targetResolver,
	smbPort int,
	sshPort int,
	syncPort int,
	stateDir string,
) {
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	lastSnapshot := time.Time{}
	var probeTracker pathProbeTracker
	nextProbeAt := time.Time{}
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			// LocalClient returns the server's shared in-memory client (cached
			// in s.localClient); there is nothing to close per tick. Only the
			// IPN bus watcher owns resources, and it is closed where used.
			client, err := server.LocalClient()
			if err != nil {
				continue
			}
			statusCtx, statusCancel := context.WithTimeout(ctx, 3*time.Second)
			status, err := client.Status(statusCtx)
			statusCancel()
			if err != nil {
				continue
			}
			ips := make([]string, 0, len(status.TailscaleIPs))
			for _, ip := range status.TailscaleIPs {
				ips = append(ips, ip.String())
			}
			writer.update(func(state *runtimeState) {
				state.Target = resolver.current()
				state.SMBTarget = resolver.currentWithPort(smbPort)
				state.SSHTarget = resolver.currentWithPort(sshPort)
				state.SyncTarget = resolver.currentWithPort(syncPort)
				state.TailscaleIPs = ips
				state.BackendState = status.BackendState
				state.ControlStatus = "unavailable"
				if status.Self != nil && status.Self.Online {
					state.ControlStatus = "connected"
					state.TargetOnline = targetPeerOnline(status, resolver.current())
				} else {
					state.TargetOnline = nil
				}
				if status.BackendState != "Running" {
					state.Status = "connecting"
					state.DataPath = "probing"
				}
				if status.AuthURL != "" {
					state.Status = "authorization_required"
					state.AuthURL = status.AuthURL
					state.Error = ""
				}
				if len(ips) > 0 && status.BackendState == "Running" && status.AuthURL == "" {
					state.Status = "ready"
					state.AuthURL = ""
				}
			})
			now := time.Now()
			if status.BackendState == "Running" && (nextProbeAt.IsZero() || !now.Before(nextProbeAt)) {
				ip := targetPeerIP(status, resolver.current())
				var result *ipnstate.PingResult
				var probeErr error
				if ip.IsValid() {
					probeCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
					result, probeErr = client.Ping(probeCtx, ip, tailcfg.PingDisco)
					cancel()
				} else {
					probeErr = errors.New("NAS peer not found in current network")
				}
				outcome := probeTracker.observe(result, probeErr)
				nextProbeAt = time.Now().Add(outcome.nextInterval)
				writer.update(func(state *runtimeState) {
					state.DataPath = outcome.dataPath
					state.PathCheckedAt = time.Now().UTC().Format(time.RFC3339Nano)
					state.LatencyMS = outcome.latencyMS
					state.RelayRegion = outcome.relayRegion
					state.Error = outcome.errText
				})
			}

			if len(ips) > 0 && (lastSnapshot.IsZero() || time.Since(lastSnapshot) >= time.Minute) {
				if err := snapshotReadyState(stateDir); err != nil {
					writer.update(func(state *runtimeState) {
						state.Error = "save embedded network identity: " + err.Error()
					})
				} else {
					lastSnapshot = time.Now()
				}
			}
		}
	}
}

type contextDialer interface {
	Dial(context.Context, string, string) (net.Conn, error)
}

func serveListener(
	ctx context.Context,
	server contextDialer,
	listener net.Listener,
	target func() string,
	writer *stateWriter,
) {
	for {
		client, err := listener.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			continue
		}
		go bridge(ctx, server, client, target(), writer)
	}
}

const (
	stateFileName      = "tailscaled.state"
	readyStateFileName = "tailscaled.state.ready"
)

func restoreReadyState(stateDir string) error {
	activePath := filepath.Join(stateDir, stateFileName)
	if data, err := os.ReadFile(activePath); err == nil && len(data) > 0 && json.Valid(data) {
		return nil
	}
	readyPath := filepath.Join(stateDir, readyStateFileName)
	data, err := os.ReadFile(readyPath)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if len(data) == 0 {
		return errors.New("ready state is empty")
	}
	return atomicWritePrivate(activePath, data)
}

func snapshotReadyState(stateDir string) error {
	data, err := os.ReadFile(filepath.Join(stateDir, stateFileName))
	if err != nil {
		return err
	}
	if len(data) == 0 {
		return errors.New("active state is empty")
	}
	return atomicWritePrivate(filepath.Join(stateDir, readyStateFileName), data)
}

func atomicWritePrivate(path string, data []byte) error {
	temporary := path + ".tmp"
	if err := os.WriteFile(temporary, data, 0600); err != nil {
		return err
	}
	if err := os.Chmod(temporary, 0600); err != nil {
		_ = os.Remove(temporary)
		return err
	}
	if err := os.Rename(temporary, path); err != nil {
		_ = os.Remove(temporary)
		return err
	}
	return nil
}

func monitorParent(ctx context.Context, stop context.CancelFunc, parentPID int) {
	ticker := time.NewTicker(250 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if err := syscall.Kill(parentPID, 0); err != nil {
				stop()
				return
			}
		}
	}
}

func acquireStateLock(stateDir string, timeout time.Duration) (*os.File, error) {
	lockPath := filepath.Join(stateDir, ".bindrive-tsnet.lock")
	lock, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, fmt.Errorf("open state lock: %w", err)
	}
	deadline := time.Now().Add(timeout)
	for {
		err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			return lock, nil
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) && !errors.Is(err, syscall.EAGAIN) {
			_ = lock.Close()
			return nil, fmt.Errorf("lock state directory: %w", err)
		}
		if time.Now().After(deadline) {
			_ = lock.Close()
			return nil, errors.New("timed out waiting for previous BinDrive connection to stop")
		}
		time.Sleep(100 * time.Millisecond)
	}
}

func bridge(
	ctx context.Context,
	server contextDialer,
	client net.Conn,
	target string,
	writer *stateWriter,
) {
	bridgeChannel(ctx, server, client, target, writer, false)
}

// This listener's failures do not close the healthy File Station/SMB/SSH gate.
// It reports TCP reachability only, never authenticated service readiness.
func serveSyncListener(ctx context.Context, server contextDialer, listener net.Listener, target func() string, writer *stateWriter) {
	for {
		client, err := listener.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			continue
		}
		go bridgeChannel(ctx, server, client, target(), writer, true)
	}
}

func bridgeChannel(ctx context.Context, server contextDialer, client net.Conn, target string, writer *stateWriter, syncChannel bool) {
	defer client.Close()
	if strings.TrimSpace(target) == "" {
		writer.update(func(state *runtimeState) {
			if syncChannel {
				state.SyncStatus = "target_required"
				state.SyncError = "NAS sync target is not configured"
				return
			}
			state.Status = "target_required"
			state.Error = "NAS tailnet target is not configured"
		})
		return
	}
	if delay := writer.dialHealth.remaining(target, time.Now()); delay > 0 {
		return // Caller retains its queued operation; never replay writes here.
	}
	dialCtx, dialCancel := context.WithTimeout(ctx, 10*time.Second)
	remote, err := server.Dial(dialCtx, "tcp", target)
	dialCancel()
	if ctx.Err() == nil {
		writer.dialHealth.record(target, err == nil, time.Now())
	}
	if err != nil {
		writer.update(func(state *runtimeState) {
			if syncChannel {
				state.SyncStatus = "unavailable"
				state.SyncError = "NAS sync TCP connection failed"
				return
			}
			if state.Status != "authorization_required" {
				state.DataPath = "unreachable"
			}
			state.Error = err.Error()
		})
		return
	}
	defer remote.Close()
	if syncChannel {
		writer.update(func(state *runtimeState) { state.SyncStatus = "tcp_connected"; state.SyncError = "" })
	}
	if err = relayConnections(ctx, client, remote); err != nil &&
		!errors.Is(err, net.ErrClosed) && !errors.Is(err, context.Canceled) {
		writer.update(func(state *runtimeState) {
			if syncChannel {
				state.SyncStatus = "disconnected"
				state.SyncError = "NAS sync TCP connection closed"
				return
			}
			state.Error = err.Error()
		})
	}
}

// relayConnections binds every active bridge to the helper lifecycle. Closing
// only the listeners leaves accepted SMB tunnels alive; when tsnet is replaced,
// DSM can then retain many half-open sessions for hours. Context cancellation
// now closes both ends immediately, while the first completed copy still tears
// down its peer direction during ordinary EOF or network failure.
func relayConnections(ctx context.Context, client, remote net.Conn) error {
	done := make(chan error, 2)
	go func() {
		_, err := io.Copy(remote, client)
		done <- err
	}()
	go func() {
		_, err := io.Copy(client, remote)
		done <- err
	}()
	select {
	case err := <-done:
		_ = client.Close()
		_ = remote.Close()
		return err
	case <-ctx.Done():
		_ = client.Close()
		_ = remote.Close()
		return ctx.Err()
	}
}

// configureProxyEnvironment strips inherited proxy variables so control and
// relay never silently depend on a foreign VPN or shell environment. An
// explicit --proxy is applied deliberately and reported in runtime state.
// It returns the proxy host:port for diagnostics, without any credentials.
func configureProxyEnvironment(proxyFlag string) (string, error) {
	for _, key := range []string{"HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"} {
		_ = os.Unsetenv(key)
	}
	if proxyFlag == "" {
		_ = os.Setenv("NO_PROXY", "*")
		_ = os.Setenv("no_proxy", "*")
		return "", nil
	}
	u, err := url.Parse(strings.TrimSpace(proxyFlag))
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") {
		return "", errors.New("--proxy must be an http(s)://host:port origin without credentials, path or query")
	}
	_ = os.Unsetenv("NO_PROXY")
	_ = os.Unsetenv("no_proxy")
	for _, key := range []string{"HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"} {
		_ = os.Setenv(key, u.String())
	}
	return u.Host, nil
}

func normalizeControlURL(raw string) (string, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") {
		return "", errors.New("control server must be an HTTPS origin without credentials, path or query")
	}
	u.Host = strings.ToLower(u.Host)
	u.Path = ""
	if u.Port() == "443" {
		u.Host = u.Hostname()
		if strings.Contains(u.Host, ":") {
			u.Host = "[" + u.Host + "]"
		}
	}
	return u.String(), nil
}
func identityDirectory(base, control string) string {
	if base == "" || control == "https://controlplane.tailscale.com" {
		return base
	}
	sum := sha256.Sum256([]byte(control))
	return filepath.Join(base, fmt.Sprintf("control-%x", sum[:16]))
}

// Nil means the target is not an identified peer (e.g. a routed LAN address).
// Never infer that an unknown or routed target is powered off.
func targetPeerOnline(status *ipnstate.Status, target string) *bool {
	if status == nil {
		return nil
	}
	host, _, err := net.SplitHostPort(target)
	if err != nil {
		return nil
	}
	address, _ := netip.ParseAddr(host)
	for _, peer := range status.Peer {
		if peer == nil {
			continue
		}
		matched := strings.EqualFold(strings.TrimSuffix(peer.DNSName, "."), strings.TrimSuffix(host, "."))
		if address.IsValid() {
			for _, candidate := range peer.TailscaleIPs {
				matched = matched || address.Unmap() == candidate.Unmap()
			}
		}
		if matched {
			online := peer.Online
			return &online
		}
	}
	return nil
}

func targetPeerIP(status *ipnstate.Status, target string) netip.Addr {
	host, _, err := net.SplitHostPort(target)
	if err != nil {
		return netip.Addr{}
	}
	if ip, err := netip.ParseAddr(host); err == nil {
		return ip
	}
	for _, peer := range status.Peer {
		if strings.EqualFold(strings.TrimSuffix(peer.DNSName, "."), strings.TrimSuffix(host, ".")) && len(peer.TailscaleIPs) > 0 {
			return peer.TailscaleIPs[0]
		}
	}
	return netip.Addr{}
}
func pingPath(p *ipnstate.PingResult, err error) string {
	if err != nil || p == nil || p.Err != "" {
		return "unreachable"
	}
	if p.PeerRelay != "" {
		return "peer_relay"
	}
	if p.Endpoint != "" {
		host, _, e := net.SplitHostPort(p.Endpoint)
		ip, e2 := netip.ParseAddr(host)
		if e == nil && e2 == nil {
			if ip.Is6() && !ip.Is4In6() {
				return "direct_ipv6"
			}
			return "direct_ipv4"
		}
	}
	if p.DERPRegionID != 0 {
		return "derp"
	}
	return "unknown"
}

const (
	probeNormalInterval   = 20 * time.Second
	probeRetryInterval    = 5 * time.Second
	probeFailureThreshold = 3
)

type probeOutcome struct {
	dataPath     string
	latencyMS    float64
	relayRegion  string
	errText      string
	nextInterval time.Duration
}

// pathProbeTracker absorbs isolated Disco ping timeouts over jittery WAN links
// instead of flipping a live tunnel to "unreachable" for 20s on a single miss.
// A genuine outage still flips to "unreachable" after 3 consecutive misses.
type pathProbeTracker struct {
	consecutiveFailures int
	lastGoodPath        string
	lastGoodLatencyMS   float64
	lastGoodRelayRegion string
}

func (t *pathProbeTracker) observe(result *ipnstate.PingResult, err error) probeOutcome {
	path := pingPath(result, err)
	if path != "unreachable" {
		t.consecutiveFailures = 0
		t.lastGoodPath = path
		t.lastGoodLatencyMS = 0
		t.lastGoodRelayRegion = ""
		if result != nil {
			t.lastGoodLatencyMS = result.LatencySeconds * 1000
			t.lastGoodRelayRegion = result.DERPRegionCode
		}
		return probeOutcome{
			dataPath:     path,
			latencyMS:    t.lastGoodLatencyMS,
			relayRegion:  t.lastGoodRelayRegion,
			errText:      "",
			nextInterval: probeNormalInterval,
		}
	}
	t.consecutiveFailures++
	if t.lastGoodPath != "" && t.consecutiveFailures < probeFailureThreshold {
		return probeOutcome{
			dataPath:     t.lastGoodPath,
			latencyMS:    t.lastGoodLatencyMS,
			relayRegion:  t.lastGoodRelayRegion,
			errText:      "",
			nextInterval: probeRetryInterval,
		}
	}
	return probeOutcome{
		dataPath:     "unreachable",
		latencyMS:    0,
		relayRegion:  "",
		errText:      "NAS reachability probe failed; queued transfers can retry",
		nextInterval: probeRetryInterval,
	}
}

type dialFailure struct {
	count int
	until time.Time
}
type dialBackoff struct {
	mu       sync.Mutex
	failures map[string]dialFailure
}

func (b *dialBackoff) remaining(target string, now time.Time) time.Duration {
	b.mu.Lock()
	defer b.mu.Unlock()
	d := b.failures[target].until.Sub(now)
	if d < 0 {
		return 0
	}
	return d
}
func (b *dialBackoff) record(target string, success bool, now time.Time) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.failures == nil {
		b.failures = make(map[string]dialFailure)
	}
	if success {
		delete(b.failures, target)
		return
	}
	f := b.failures[target]
	f.count++
	if f.count > 5 {
		f.count = 5
	}
	f.until = now.Add(time.Duration(1<<f.count) * time.Second)
	// The helper exposes three targets; expire old target history on reconfiguration.
	if len(b.failures) >= 12 {
		for k, v := range b.failures {
			if now.After(v.until) {
				delete(b.failures, k)
			}
		}
	}
	b.failures[target] = f
}
