package main

import (
	"net/netip"
	"path/filepath"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/types/key"
	"testing"
	"time"
)

func TestTargetPeerOnlineIsScopedToExactNASAndDoesNotGuessForRoutedAddresses(t *testing.T) {
	peer := &ipnstate.PeerStatus{DNSName: "nas.example.ts.net.", TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.8")}, Online: false}
	status := &ipnstate.Status{Peer: map[key.NodePublic]*ipnstate.PeerStatus{key.NodePublic{}: peer}}
	for _, target := range []string{"100.64.0.8:5001", "NAS.EXAMPLE.TS.NET:5001", "[::ffff:100.64.0.8]:5001"} {
		got := targetPeerOnline(status, target)
		if got == nil || *got {
			t.Fatalf("expected identified offline peer for %s", target)
		}
	}
	for _, target := range []string{"192.168.1.8:5001", "100.64.0.99:5001", "unknown.example.ts.net:5001", "invalid"} {
		if targetPeerOnline(status, target) != nil {
			t.Fatalf("must not infer power state for an unmatched/routed target: %s", target)
		}
	}
	old := targetPeerOnline(status, "100.64.0.8:5001")
	peer.Online = true
	current := targetPeerOnline(status, "100.64.0.8:5001")
	if current == nil || !*current || *old {
		t.Fatal("peer online value must be a snapshot, not a mutable peer pointer")
	}
}

func TestPingPathUsesFreshProbeNotPeerCache(t *testing.T) {
	cases := []struct {
		p    *ipnstate.PingResult
		want string
	}{
		{nil, "unreachable"}, {&ipnstate.PingResult{Err: "timeout", Endpoint: "[2001:db8::1]:1"}, "unreachable"},
		{&ipnstate.PingResult{Endpoint: "[2001:db8::1]:1"}, "direct_ipv6"},
		{&ipnstate.PingResult{Endpoint: "1.2.3.4:1", DERPRegionID: 20}, "direct_ipv4"},
		{&ipnstate.PingResult{PeerRelay: "relay", DERPRegionID: 20}, "peer_relay"},
		{&ipnstate.PingResult{DERPRegionID: 20}, "derp"},
	}
	for _, c := range cases {
		if got := pingPath(c.p, nil); got != c.want {
			t.Fatalf("got %q want %q", got, c.want)
		}
	}
}
func TestControlIdentityIsolation(t *testing.T) {
	a, e := normalizeControlURL("https://CONTROLPLANE.tailscale.com:443/")
	if e != nil {
		t.Fatal(e)
	}
	if identityDirectory("/tmp/state", a) != "/tmp/state" {
		t.Fatal("existing identity changed")
	}
	b, e := normalizeControlURL("https://control.example.com")
	if e != nil {
		t.Fatal(e)
	}
	if filepath.Dir(identityDirectory("/tmp/state", b)) != "/tmp/state" || identityDirectory("/tmp/state", a) == identityDirectory("/tmp/state", b) {
		t.Fatal("identity collision")
	}
	for _, raw := range []string{"http://control.example.com", "https://u:p@control.example.com", "https://control.example.com/path", "https://control.example.com?q=1"} {
		if _, e := normalizeControlURL(raw); e == nil {
			t.Fatal(raw)
		}
	}
}
func TestDialBackoffIsPerServiceAndRecovers(t *testing.T) {
	var b dialBackoff
	now := time.Now()
	b.record("nas:445", false, now)
	if b.remaining("nas:445", now) <= 0 || b.remaining("nas:5001", now) != 0 {
		t.Fatal("backoff leaked across services")
	}
	if b.remaining("nas:445", now.Add(time.Minute)) != 0 {
		t.Fatal("retry never resumes")
	}
	for i := 0; i < 100; i++ {
		b.record("nas:445", false, now)
	}
	if b.remaining("nas:445", now) > 32*time.Second {
		t.Fatal("unbounded backoff")
	}
	b.record("nas:445", true, now)
	if b.remaining("nas:445", now) != 0 {
		t.Fatal("success did not reset")
	}
}
