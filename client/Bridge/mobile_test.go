package mobile

import (
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"
)

func TestPaths(t *testing.T) {
	c := &Client{root: "/share"}
	for _, p := range []string{"/share/a", "/share"} {
		if c.authorizedPath(p) != nil {
			t.Fatal(p)
		}
	}
	for _, p := range []string{"/share2/a", "/share/../secret", "/etc/passwd", "/share/a/../../b"} {
		if c.authorizedPath(p) == nil {
			t.Fatal(p)
		}
	}
}
func TestDownloadRejectsTruncation(t *testing.T) {
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("short")) }))
	defer s.Close()
	c := &Client{root: "/share", sid: "test", http: s.Client(), base: s.URL}
	p := t.TempDir() + "/f"
	if c.Download("/share/f", p, 100, nil) == nil {
		t.Fatal("accepted truncated file")
	}
	if _, err := os.Stat(p); !os.IsNotExist(err) {
		t.Fatal("published partial")
	}
}
func TestDownloadPublishesExactBytes(t *testing.T) {
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("hello")) }))
	defer s.Close()
	c := &Client{root: "/share", sid: "test", http: s.Client(), base: s.URL}
	p := t.TempDir() + "/f"
	if err := c.Download("/share/f", p, 5, nil); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(p)
	if string(b) != "hello" {
		t.Fatal(string(b))
	}
}
func TestHTTPSVerificationEnabled(t *testing.T) {
	c := NewClient(t.TempDir())
	if err := c.Configure("100.1.2.3:5001", "nas.example.com", "/share"); err != nil {
		t.Fatal(err)
	}
	tr := c.http.Transport.(*http.Transport)
	if tr.TLSClientConfig.InsecureSkipVerify {
		t.Fatal("TLS bypass")
	}
	req, _ := http.NewRequestWithContext(context.Background(), "GET", "https://evil.invalid", nil)
	if c.http.CheckRedirect(req, nil) == nil {
		t.Fatal("redirect accepted")
	}
}
func TestAPIError(t *testing.T) {
	if apiError([]byte(`{"success":false,"error":{"code":119}}`)) == nil {
		t.Fatal("session error ignored")
	}
	if !strings.Contains(CacheKey("a"), "ca978") {
		t.Fatal("key")
	}
}

func TestDirectPeerDial(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			conn.Close()
		}
	}()
	c := &Client{}
	if err := c.SetDirectPeer(listener.Addr().String()); err != nil {
		t.Fatal(err)
	}
	conn, err := c.dial(context.Background(), "tcp", "100.64.0.1:5001")
	if err != nil {
		t.Fatalf("direct dial: %v", err)
	}
	conn.Close()
	if !c.directOK {
		t.Fatal("direct path should stick after success")
	}
}

func TestDirectPeerSubnetAndFailedProbeCache(t *testing.T) {
	if !directPeerOnLocalSubnet("127.0.0.1:5001") {
		t.Fatal("loopback should be directly reachable")
	}
	if directPeerOnLocalSubnet("203.0.113.10:5001") {
		t.Fatal("unrelated subnet should skip LAN probe")
	}
	c := &Client{server: NewClient(t.TempDir()).server}
	if err := c.SetDirectPeer("127.0.0.1:1"); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_, _ = c.dial(ctx, "tcp", "100.64.0.1:5001")
	if !c.directRetryAt.After(time.Now()) {
		t.Fatal("failed LAN probe should be cached briefly")
	}
}

func TestBackgroundDirectProbeCanPromoteARoutedLAN(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		conn, err := listener.Accept()
		if err == nil {
			conn.Close()
		}
	}()
	c := &Client{}
	if err := c.SetDirectPeer(listener.Addr().String()); err != nil {
		t.Fatal(err)
	}
	c.probeDirectInBackground("tcp", listener.Addr().String())
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		c.mu.Lock()
		ok, pending := c.directOK, c.directProbeInFlight
		c.mu.Unlock()
		if ok && !pending {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("reachable routed LAN was not promoted")
}

func TestDirectPeerFallbackToTailnet(t *testing.T) {
	c := &Client{server: NewClient(t.TempDir()).server}
	if err := c.SetDirectPeer("127.0.0.1:1"); err != nil {
		t.Fatal(err)
	}
	// 直连失败、tsnet 未启动：dial 应返回错误且不黏住直连路径。
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if _, err := c.dial(ctx, "tcp", "100.64.0.1:5001"); err == nil {
		t.Fatal("expected dial failure")
	}
	if c.directOK {
		t.Fatal("failed probe must not stick")
	}
}

func TestPreviouslyWorkingLANDoesNotRemainPinnedAfterFailure(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	address := listener.Addr().String()
	c := &Client{server: NewClient(t.TempDir()).server}
	if err := c.SetDirectPeer(address); err != nil {
		t.Fatal(err)
	}
	connection, err := c.dial(context.Background(), "tcp", "100.64.0.1:5001")
	if err != nil {
		t.Fatal(err)
	}
	connection.Close()
	listener.Close()
	if !c.directOK {
		t.Fatal("LAN route did not stick")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_, _ = c.dial(ctx, "tcp", "100.64.0.1:5001")
	if c.directOK {
		t.Fatal("failed LAN route remained pinned")
	}
}

func TestSetDirectPeerValidation(t *testing.T) {
	c := &Client{}
	if err := c.SetDirectPeer("no-port"); err == nil {
		t.Fatal("accepted bad peer")
	}
	if err := c.SetDirectPeer(""); err != nil {
		t.Fatal(err)
	}
}

func TestStreamRequiresLogin(t *testing.T) {
	c := &Client{root: "/share"}
	if _, err := c.StreamURL("/share/a.mp4"); err == nil {
		t.Fatal("stream without login")
	}
	if _, err := c.StreamURL("/etc/passwd"); err == nil {
		t.Fatal("stream escaped root")
	}
}

func TestStreamURLFormatAndProxy(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Range") != "bytes=2-" {
			t.Errorf("range not forwarded: %q", r.Header.Get("Range"))
		}
		w.Header().Set("Content-Type", "application/octet-stream")
		w.WriteHeader(http.StatusPartialContent)
		w.Write([]byte("llo"))
	}))
	defer upstream.Close()
	c := &Client{root: "/share", sid: "test", http: upstream.Client(), base: upstream.URL}
	raw, err := c.StreamURL("/share/影片.mp4")
	if err != nil {
		t.Fatal(err)
	}
	defer c.stream.Close()
	if !strings.HasPrefix(raw, "http://127.0.0.1:") || !strings.Contains(raw, "/%E5%BD%B1%E7%89%87.mp4?path=") {
		t.Fatalf("unexpected stream URL: %s", raw)
	}
	req, _ := http.NewRequest("GET", raw, nil)
	req.Header.Set("Range", "bytes=2-")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusPartialContent {
		t.Fatalf("status %d", resp.StatusCode)
	}
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "video/mp4") {
		t.Fatalf("content type not derived from extension: %q", ct)
	}
	body := make([]byte, 3)
	if n, _ := io.ReadFull(resp.Body, body); n != 3 || string(body) != "llo" {
		t.Fatalf("body %q", body)
	}
}

func TestStreamRejectsUnknownToken(t *testing.T) {
	c := &Client{root: "/share", sid: "test", streamToken: "secret"}
	req := httptest.NewRequest("GET", "/wrong/a.mp4?path=/share/a.mp4", nil)
	rec := httptest.NewRecorder()
	c.serveStream(rec, req)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("token bypass: %d", rec.Code)
	}
}

func TestStreamHeadReturnsHeadersWithoutForwardingBody(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			t.Errorf("unexpected NAS method %s", r.Method)
		}
		w.Header().Set("Content-Length", "1048576")
		w.WriteHeader(http.StatusOK)
	}))
	defer upstream.Close()
	c := &Client{root: "/share", sid: "test", http: upstream.Client(), base: upstream.URL}
	raw, err := c.StreamURL("/share/movie.mkv")
	if err != nil {
		t.Fatal(err)
	}
	defer c.stream.Close()
	req, _ := http.NewRequest(http.MethodHead, raw, nil)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK || resp.Header.Get("Content-Length") != "1048576" {
		t.Fatalf("HEAD status=%d length=%s", resp.StatusCode, resp.Header.Get("Content-Length"))
	}
	body, _ := io.ReadAll(resp.Body)
	if len(body) != 0 {
		t.Fatal("HEAD returned a body")
	}
}

func TestFailedRefreshPreservesPreviousOfflineCopy(t *testing.T) {
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("short")) }))
	defer s.Close()
	c := &Client{root: "/share", sid: "test", http: s.Client(), base: s.URL}
	p := t.TempDir() + "/file"
	if err := os.WriteFile(p, []byte("previous version"), 0600); err != nil {
		t.Fatal(err)
	}
	if c.Download("/share/file", p, 100, nil) == nil {
		t.Fatal("accepted truncation")
	}
	b, err := os.ReadFile(p)
	if err != nil || string(b) != "previous version" {
		t.Fatal("lost offline copy", err)
	}
	if _, err := os.Stat(p + ".partial"); !os.IsNotExist(err) {
		t.Fatal("partial remained")
	}
}
