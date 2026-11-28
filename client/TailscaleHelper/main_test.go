package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"tailscale.com/ipn/ipnstate"
)

func TestReplaceTargetPort(t *testing.T) {
	tests := []struct {
		name   string
		target string
		port   int
		want   string
	}{
		{name: "dns", target: "nas.example.ts.net:5001", port: 445, want: "nas.example.ts.net:445"},
		{name: "ipv4", target: "100.64.0.8:5001", port: 445, want: "100.64.0.8:445"},
		{name: "ipv6", target: "[fd7a:115c:a1e0::1]:5001", port: 445, want: "[fd7a:115c:a1e0::1]:445"},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			got, err := replaceTargetPort(test.target, test.port)
			if err != nil {
				t.Fatal(err)
			}
			if got != test.want {
				t.Fatalf("replaceTargetPort() = %q, want %q", got, test.want)
			}
		})
	}
}

func TestReplaceTargetPortRejectsInvalidInput(t *testing.T) {
	for _, test := range []struct {
		target string
		port   int
	}{
		{target: "missing-port", port: 445},
		{target: "nas.example.ts.net:5001", port: 0},
		{target: "nas.example.ts.net:5001", port: 65536},
	} {
		if _, err := replaceTargetPort(test.target, test.port); err == nil {
			t.Fatalf("replaceTargetPort(%q, %d) unexpectedly succeeded", test.target, test.port)
		}
	}
}

func TestFixedLoopbackListenerValidation(t *testing.T) {
	for _, address := range []string{"127.0.0.1:55446", "[::1]:55446"} {
		if !isFixedLoopbackListener(address) {
			t.Fatalf("expected fixed loopback listener %q", address)
		}
	}
	for _, address := range []string{"127.0.0.1:0", "0.0.0.0:55446", "localhost:55446", "bad"} {
		if isFixedLoopbackListener(address) {
			t.Fatalf("unexpected accepted listener %q", address)
		}
	}
}

func TestRuntimeStatePublishesIndependentSMBListener(t *testing.T) {
	state := runtimeState{
		Schema:     3,
		Status:     "ready",
		Listen:     "127.0.0.1:41001",
		Target:     "nas.example.ts.net:5001",
		SMBListen:  "127.0.0.1:41002",
		SMBTarget:  "nas.example.ts.net:445",
		SSHListen:  "127.0.0.1:41003",
		SSHTarget:  "nas.example.ts.net:22",
		SyncListen: "127.0.0.1:41004",
		SyncTarget: "nas.example.ts.net:23475",
		UpdatedAt:  "2026-08-23T00:00:00Z",
	}
	data, err := json.Marshal(state)
	if err != nil {
		t.Fatal(err)
	}
	var decoded map[string]any
	if err := json.Unmarshal(data, &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded["smb_listen"] != state.SMBListen || decoded["smb_target"] != state.SMBTarget {
		t.Fatalf("SMB runtime fields missing: %s", data)
	}
	if decoded["ssh_listen"] != state.SSHListen || decoded["ssh_target"] != state.SSHTarget {
		t.Fatalf("SSH runtime fields missing: %s", data)
	}
	if decoded["sync_listen"] != state.SyncListen || decoded["sync_target"] != state.SyncTarget {
		t.Fatalf("sync runtime fields missing: %s", data)
	}
}

type fakeSyncDialer struct {
	target chan string
	remote net.Conn
}

type unavailableSyncDialer struct{}

func (unavailableSyncDialer) Dial(context.Context, string, string) (net.Conn, error) {
	return nil, errors.New("fixture sync service unavailable")
}

func TestSyncOutageDoesNotPoisonOtherChannels(t *testing.T) {
	writer := &stateWriter{path: filepath.Join(t.TempDir(), "runtime.json"), current: runtimeState{Status: "ready", DataPath: "direct_ipv4"}}
	local, peer := net.Pipe()
	defer peer.Close()
	bridgeChannel(context.Background(), unavailableSyncDialer{}, local, "100.64.0.8:9443", writer, true)
	writer.mu.Lock()
	defer writer.mu.Unlock()
	if writer.current.Status != "ready" || writer.current.DataPath != "direct_ipv4" || writer.current.Error != "" {
		t.Fatal("sync failure poisoned shared health")
	}
	if writer.current.SyncStatus != "unavailable" || writer.current.SyncError == "" {
		t.Fatal("missing sync failure")
	}
}

func (d fakeSyncDialer) Dial(_ context.Context, network, target string) (net.Conn, error) {
	if network != "tcp" {
		return nil, errors.New("wrong network")
	}
	d.target <- target
	return d.remote, nil
}

func TestSyncListenerUsesTargetPortAndClosesActiveRelay(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	remote, peer := net.Pipe()
	defer peer.Close()
	destinations := make(chan string, 1)
	writer := &stateWriter{path: filepath.Join(t.TempDir(), "runtime.json")}
	resolver := targetResolver{fallback: "100.64.0.8:5001"}
	go serveSyncListener(ctx, fakeSyncDialer{target: destinations, remote: remote}, listener, func() string { return resolver.currentWithPort(23475) }, writer)
	client, err := net.Dial("tcp", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	select {
	case got := <-destinations:
		if got != "100.64.0.8:23475" {
			t.Fatalf("wrong target %s", got)
		}
	case <-time.After(time.Second):
		t.Fatal("no dial")
	}
	go func() { _, _ = client.Write([]byte("data")) }()
	buf := make([]byte, 4)
	if _, err = peer.Read(buf); err != nil || string(buf) != "data" {
		t.Fatal("relay failed")
	}
	cancel()
	_ = peer.SetReadDeadline(time.Now().Add(time.Second))
	if _, err = peer.Read(buf); err == nil {
		t.Fatal("active relay left open after shutdown")
	}
}

func TestReadyStateRoundTrip(t *testing.T) {
	dir := t.TempDir()
	active := filepath.Join(dir, stateFileName)
	ready := filepath.Join(dir, readyStateFileName)

	if err := os.WriteFile(active, []byte(`{"state":"known-good"}`), 0600); err != nil {
		t.Fatal(err)
	}
	if err := snapshotReadyState(dir); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(active, []byte("damaged"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := restoreReadyState(dir); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(active)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != `{"state":"known-good"}` {
		t.Fatalf("restored state = %q", got)
	}
	info, err := os.Stat(ready)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0600 {
		t.Fatalf("ready mode = %o", info.Mode().Perm())
	}
}

func TestRestorePreservesValidActiveState(t *testing.T) {
	dir := t.TempDir()
	active := filepath.Join(dir, stateFileName)
	ready := filepath.Join(dir, readyStateFileName)
	if err := os.WriteFile(active, []byte(`{"state":"newer"}`), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(ready, []byte(`{"state":"older"}`), 0600); err != nil {
		t.Fatal(err)
	}
	if err := restoreReadyState(dir); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(active)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != `{"state":"newer"}` {
		t.Fatalf("active state = %q", got)
	}
}

func TestRestoreWithoutSnapshotIsNoOp(t *testing.T) {
	if err := restoreReadyState(t.TempDir()); err != nil {
		t.Fatal(err)
	}
}

func TestRelayConnectionsClosesBothEndsOnCancellation(t *testing.T) {
	localClient, relayClient := net.Pipe()
	relayRemote, remoteServer := net.Pipe()
	defer localClient.Close()
	defer remoteServer.Close()
	ctx, cancel := context.WithCancel(context.Background())
	result := make(chan error, 1)
	go func() {
		result <- relayConnections(ctx, relayClient, relayRemote)
	}()
	cancel()
	select {
	case err := <-result:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("relay returned %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("relay did not close after cancellation")
	}
}

func TestConfigureProxyEnvironment(t *testing.T) {
	keys := []string{"HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy", "NO_PROXY", "no_proxy"}
	saved := map[string]*string{}
	for _, key := range keys {
		if value, ok := os.LookupEnv(key); ok {
			v := value
			saved[key] = &v
		} else {
			saved[key] = nil
		}
	}
	t.Cleanup(func() {
		for _, key := range keys {
			if value := saved[key]; value != nil {
				_ = os.Setenv(key, *value)
			} else {
				_ = os.Unsetenv(key)
			}
		}
	})

	for _, key := range keys {
		_ = os.Setenv(key, "inherited-junk")
	}
	label, err := configureProxyEnvironment("")
	if err != nil {
		t.Fatal(err)
	}
	if label != "" {
		t.Fatalf("direct mode label = %q, want empty", label)
	}
	if got := os.Getenv("NO_PROXY"); got != "*" {
		t.Fatalf("direct mode NO_PROXY = %q, want *", got)
	}
	if got := os.Getenv("HTTPS_PROXY"); got != "" {
		t.Fatalf("direct mode HTTPS_PROXY = %q, want empty", got)
	}

	label, err = configureProxyEnvironment("http://127.0.0.1:7897")
	if err != nil {
		t.Fatal(err)
	}
	if label != "127.0.0.1:7897" {
		t.Fatalf("proxy label = %q, want 127.0.0.1:7897", label)
	}
	if got := os.Getenv("HTTPS_PROXY"); got != "http://127.0.0.1:7897" {
		t.Fatalf("HTTPS_PROXY = %q", got)
	}
	if got := os.Getenv("NO_PROXY"); got != "" {
		t.Fatalf("proxy mode NO_PROXY = %q, want empty", got)
	}

	for _, bad := range []string{"127.0.0.1:7897", "ftp://127.0.0.1:7897", "http://user:secret@127.0.0.1:7897", "http://"} {
		if _, err := configureProxyEnvironment(bad); err == nil {
			t.Fatalf("configureProxyEnvironment(%q) unexpectedly succeeded", bad)
		}
	}
}

func TestPathProbeTrackerHysteresis(t *testing.T) {
	var tracker pathProbeTracker
	good := &ipnstate.PingResult{Endpoint: "203.0.113.10:41641", LatencySeconds: 0.055}

	// Initial failure with no prior healthy path reports unreachable immediately.
	out := tracker.observe(nil, errors.New("timeout"))
	if out.dataPath != "unreachable" || out.nextInterval != probeRetryInterval {
		t.Fatalf("initial failure = %+v", out)
	}

	// Healthy ping establishes baseline path and normal 20s cadence.
	out = tracker.observe(good, nil)
	if out.dataPath != "direct_ipv4" || out.nextInterval != probeNormalInterval || out.errText != "" {
		t.Fatalf("healthy probe = %+v", out)
	}

	// First two transient timeouts retain last healthy path and schedule fast retry.
	for i := 1; i <= 2; i++ {
		out = tracker.observe(nil, errors.New("timeout"))
		if out.dataPath != "direct_ipv4" || out.nextInterval != probeRetryInterval || out.errText != "" {
			t.Fatalf("transient miss %d flipped prematurely: %+v", i, out)
		}
	}

	// Third consecutive failure confirms genuine outage and flips to unreachable.
	out = tracker.observe(nil, errors.New("timeout"))
	if out.dataPath != "unreachable" || out.nextInterval != probeRetryInterval || out.errText == "" {
		t.Fatalf("3rd failure should flip unreachable: %+v", out)
	}

	// Recovery resets failure counter so a subsequent single miss is again absorbed.
	out = tracker.observe(good, nil)
	if out.dataPath != "direct_ipv4" || out.nextInterval != probeNormalInterval {
		t.Fatalf("recovery probe = %+v", out)
	}
	out = tracker.observe(nil, errors.New("timeout"))
	if out.dataPath != "direct_ipv4" {
		t.Fatalf("single miss after recovery should be absorbed: %+v", out)
	}
}
