package mobile

import (
	"context"
	"crypto/x509"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"
)

func TestCancelRequestsInterruptsAndDoesNotPoisonNextRequest(t *testing.T) {
	entered := make(chan struct{}, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("ready") == "1" {
			io.WriteString(w, `{"success":true,"data":{"sid":"new-session"}}`)
			return
		}
		io.Copy(io.Discard, r.Body)
		entered <- struct{}{}
		<-r.Context().Done()
	}))
	defer server.Close()
	c := &Client{root: "/share", http: server.Client(), base: server.URL}
	result := make(chan error, 1)
	go func() { result <- c.Login("private-account", "private-password", "") }()
	<-entered
	c.CancelRequests()
	select {
	case err := <-result:
		if failureKind(err) != "cancelled" {
			t.Fatalf("got %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("login not cancelled")
	}
	c.mu.Lock()
	sid := c.sid
	pending := len(c.requests)
	c.mu.Unlock()
	if sid != "" || pending != 0 {
		t.Fatal("cancelled login published session or leaked request")
	}
	next := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"success":true,"data":{"sid":"ok"}}`)
	}))
	defer next.Close()
	c.base = next.URL
	c.http = next.Client()
	if err := c.Login("a", "b", ""); err != nil {
		t.Fatal(err)
	}
	if c.sid != "ok" {
		t.Fatal("later login failed")
	}
}

func TestSessionProbeAndPermanentFailures(t *testing.T) {
	body := `{"success":true,"data":{"files":[]}}`
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		r.ParseForm()
		if r.Form.Get("limit") != "1" || r.Form.Get("folder_path") != "/share" {
			t.Error("probe was not minimal")
		}
		io.WriteString(w, body)
	}))
	defer server.Close()
	c := &Client{root: "/share", sid: "secret-session", base: server.URL, http: server.Client()}
	if err := c.CheckSession(); err != nil {
		t.Fatal(err)
	}
	body = `{"success":false,"error":{"code":106}}`
	if failureKind(c.CheckSession()) != "session" {
		t.Fatal("expired session not identified")
	}
	body = `{"success":false,"error":{"code":105}}`
	if failureKind(c.CheckSession()) != "configuration" {
		t.Fatal("permission denied must not repeatedly log in")
	}
	diag := c.Diagnostics()
	for _, secret := range []string{"/share", "secret-session", server.URL, "folder_path"} {
		if strings.Contains(diag, secret) {
			t.Fatalf("private data leaked: %s", secret)
		}
	}
}

func TestOTPAndPasswordErrorsStopAutomaticLogin(t *testing.T) {
	for _, code := range []string{"400", "401", "403", "404", "406"} {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			io.WriteString(w, `{"success":false,"error":{"code":`+code+`}}`)
		}))
		c := &Client{http: server.Client(), base: server.URL}
		err := c.Login("user", "password", "")
		server.Close()
		if failureKind(err) != "authentication" {
			t.Fatalf("%s: %v", code, err)
		}
	}
	if failureKind(requestFailure(x509.HostnameError{Certificate: &x509.Certificate{}, Host: "private.example"})) != "certificate" {
		t.Fatal("certificate should never retry as network")
	}
}

func TestIdleReadTimeoutCancelsButProgressResetsDeadline(t *testing.T) {
	reader, writer := io.Pipe()
	ctx, cancel := context.WithCancelCause(context.Background())
	body := withIdleTimeout(reader, time.Second, func() { cancel(context.DeadlineExceeded); reader.CloseWithError(context.DeadlineExceeded) })
	defer body.Close()
	go func() {
		for i := 0; i < 4; i++ {
			time.Sleep(350 * time.Millisecond)
			if _, err := writer.Write([]byte("x")); err != nil {
				return
			}
		}
	}()
	buffer := make([]byte, 1)
	for i := 0; i < 4; i++ {
		if _, err := body.Read(buffer); err != nil {
			t.Fatalf("healthy progress was cancelled: %v", err)
		}
	}
	if ctx.Err() != nil {
		t.Fatal("healthy download expired")
	}
	if _, err := body.Read(buffer); err == nil {
		t.Fatal("stalled body did not time out")
	}
	if failureKind(requestFailure(context.Cause(ctx))) != "network" {
		t.Fatal("idle timeout mistaken for user cancellation")
	}
	writer.Close()
}

func TestCancelledDownloadPreservesPreviousFile(t *testing.T) {
	ready := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.Copy(io.Discard, r.Body)
		w.Header().Set("Content-Type", "application/octet-stream")
		w.WriteHeader(200)
		w.(http.Flusher).Flush()
		close(ready)
		<-r.Context().Done()
	}))
	defer server.Close()
	c := &Client{root: "/share", sid: "test", http: server.Client(), base: server.URL}
	destination := t.TempDir() + "/file"
	os.WriteFile(destination, []byte("previous"), 0600)
	result := make(chan error, 1)
	go func() { result <- c.Download("/share/file", destination, 100, nil) }()
	<-ready
	c.Cancel()
	select {
	case err := <-result:
		if failureKind(err) != "cancelled" {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		t.Fatal("download cancellation stuck")
	}
	data, _ := os.ReadFile(destination)
	if string(data) != "previous" {
		t.Fatal("previous cache replaced")
	}
	if _, err := os.Stat(destination + ".partial"); !os.IsNotExist(err) {
		t.Fatal("partial file left behind")
	}
}

func TestDiagnosticRingBoundedAndNoSecrets(t *testing.T) {
	c := &Client{}
	for i := 0; i < 400; i++ {
		c.record("login", "start", "tailnet", time.Millisecond, "")
	}
	if len(c.events) != 200 {
		t.Fatal("unbounded diagnostics")
	}
}

func TestRefreshTransportRetainsValidNASSessionAndTLSVerification(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		r.ParseForm()
		if r.Form.Get("api") != "SYNO.FileStation.List" || r.Form.Get("_sid") != "existing-session" {
			t.Error("route refresh unnecessarily reauthenticated")
		}
		io.WriteString(w, `{"success":true,"data":{"files":[]}}`)
	}))
	defer server.Close()
	c := &Client{http: server.Client(), base: server.URL, root: "/share", sid: "existing-session", directOK: true}
	old := c.http.Transport
	c.RefreshTransport()
	if c.http.Transport == old || c.sid != "existing-session" || c.directOK {
		t.Fatal("transport/session refresh contract violated")
	}
	if err := c.CheckSession(); err != nil {
		t.Fatal(err)
	}
	verified := NewClient(t.TempDir())
	if err := verified.Configure("100.64.0.1:5001", "nas.example", "/share"); err != nil {
		t.Fatal(err)
	}
	verified.RefreshTransport()
	if verified.http.Transport.(*http.Transport).TLSClientConfig.InsecureSkipVerify {
		t.Fatal("refresh bypassed TLS")
	}
}

func TestRefreshTransportDoesNotCancelExistingStreamBody(t *testing.T) {
	release := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, "first")
		w.(http.Flusher).Flush()
		<-release
		io.WriteString(w, "second")
	}))
	defer server.Close()
	c := &Client{http: server.Client()}
	response, err := c.http.Get(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	c.RefreshTransport()
	close(release)
	data, err := io.ReadAll(response.Body)
	if err != nil || string(data) != "firstsecond" {
		t.Fatalf("active stream interrupted: %s %v", data, err)
	}
}

func TestRequestCancellationStopsDetachedTransportDial(t *testing.T) {
	entered := make(chan struct{})
	stopped := make(chan struct{})
	c := &Client{}
	transport := &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		if ctx.Done() == nil {
			t.Error("transport should supply its own cancel context")
		}
		bound, cancel := boundedDialContext(ctx)
		defer cancel()
		close(entered)
		<-bound.Done()
		close(stopped)
		return nil, bound.Err()
	}}
	defer transport.CloseIdleConnections()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req, _ := http.NewRequestWithContext(c.tracedContext(ctx, url.Values{}), "GET", "http://example.invalid", nil)
	result := make(chan error, 1)
	go func() { _, err := (&http.Client{Transport: transport}).Do(req); result <- err }()
	select {
	case <-entered:
	case <-time.After(time.Second):
		t.Fatal("dial not started")
	}
	cancel()
	select {
	case <-stopped:
	case <-time.After(time.Second):
		t.Fatal("orphan dial survived request cancellation")
	}
	<-result
}

func TestDetachedDialKeepsOriginalDeadline(t *testing.T) {
	c := &Client{}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	detached := context.WithoutCancel(c.tracedContext(ctx, url.Values{}))
	bound, done := boundedDialContext(detached)
	defer done()
	select {
	case <-bound.Done():
	case <-time.After(time.Second):
		t.Fatal("original deadline lost")
	}
}

func TestUntracedDialHasIndependentDeadline(t *testing.T) {
	ctx, cancel := boundedDialContext(context.Background())
	defer cancel()
	deadline, ok := ctx.Deadline()
	if !ok || time.Until(deadline) > 8*time.Second {
		t.Fatal("dial is not bounded")
	}
}
