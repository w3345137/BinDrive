package mobile

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptrace"
	"net/url"
	"strings"
	"sync"
	"time"
)

type connectionEvent struct {
	Time         string `json:"time"`
	Operation    string `json:"operation"`
	Phase        string `json:"phase"`
	Route        string `json:"route,omitempty"`
	Milliseconds int64  `json:"milliseconds"`
	Failure      string `json:"failure,omitempty"`
}

func (c *Client) record(operation, phase, route string, elapsed time.Duration, failure string) {
	c.diagMu.Lock()
	defer c.diagMu.Unlock()
	c.events = append(c.events, connectionEvent{time.Now().UTC().Format(time.RFC3339Nano), operation, phase, route, elapsed.Milliseconds(), failure})
	if len(c.events) > 200 {
		c.events = append([]connectionEvent(nil), c.events[len(c.events)-200:]...)
	}
}

// Diagnostics returns a bounded allowlist of stages, timings and error kinds.
// No URLs, peer addresses, NAS paths, account names, passwords or sessions.
func (c *Client) Diagnostics() string {
	c.diagMu.Lock()
	defer c.diagMu.Unlock()
	data, _ := json.Marshal(c.events)
	return string(data)
}

func failure(kind, message string) error { return fmt.Errorf("[bindrive:%s] %s", kind, message) }
func requestFailure(err error) error {
	if err == nil {
		return nil
	}
	if strings.Contains(err.Error(), "[bindrive:") {
		return err
	}
	if errors.Is(err, context.Canceled) {
		return failure("cancelled", "连接操作已取消")
	}
	var hostname x509.HostnameError
	var unknown x509.UnknownAuthorityError
	var invalid x509.CertificateInvalidError
	if errors.As(err, &hostname) || errors.As(err, &unknown) || errors.As(err, &invalid) {
		return failure("certificate", "NAS 证书验证失败，请检查证书域名和有效期")
	}
	var network net.Error
	if errors.Is(err, context.DeadlineExceeded) || errors.As(err, &network) || errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) || strings.Contains(err.Error(), "backend in state") {
		return failure("network", "网络请求未完成，请稍后重试")
	}
	// Opaque transport failures still merit a bounded retry; never include the
	// net/url error text, which may contain a private server name or token.
	return failure("network", "连接暂时不可用")
}
func failureKind(err error) string {
	if err == nil {
		return ""
	}
	text := err.Error()
	for _, kind := range []string{"network", "session", "authentication", "certificate", "configuration", "cancelled"} {
		if strings.Contains(text, "[bindrive:"+kind+"]") {
			return kind
		}
	}
	return "other"
}

func (c *Client) metadataContext(timeout time.Duration) (context.Context, context.CancelFunc) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	c.mu.Lock()
	c.requestID++
	id := c.requestID
	if c.requests == nil {
		c.requests = make(map[uint64]context.CancelFunc)
	}
	c.requests[id] = cancel
	c.mu.Unlock()
	return ctx, func() { cancel(); c.mu.Lock(); delete(c.requests, id); c.mu.Unlock() }
}

// CancelRequests cancels metadata/recovery without cancelling active playback.
// Download cancellation remains explicit through Cancel.
func (c *Client) CancelRequests() {
	c.mu.Lock()
	c.sessionGeneration++
	for _, cancel := range c.requests {
		cancel()
	}
	c.mu.Unlock()
}

// RefreshTransport drops obsolete idle sockets and LAN hints while retaining
// the NAS session. A route change must not force OTP authentication again when
// the existing session is still valid. Active stream response bodies survive.
func (c *Client) RefreshTransport() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.http != nil {
		if transport, ok := c.http.Transport.(*http.Transport); ok {
			old := c.http
			c.http = &http.Client{Transport: transport.Clone(), CheckRedirect: old.CheckRedirect}
			old.CloseIdleConnections()
		}
	}
	c.directOK = false
	c.directVerifiedOnSubnet = false
	c.directRetryAt = time.Time{}
	c.directProbeGeneration++
	c.directProbeInFlight = false
}

// CheckSession verifies NAS access with at most one directory entry, rather
// than treating Tailscale's control-plane state as data-plane readiness.
func (c *Client) CheckSession() error {
	c.mu.Lock()
	root := c.root
	c.mu.Unlock()
	values, err := c.parameters("SYNO.FileStation.List", "list")
	if err != nil {
		return err
	}
	values.Set("folder_path", root)
	values.Set("limit", "1")
	values.Set("offset", "0")
	ctx, cancel := c.metadataContext(8 * time.Second)
	defer cancel()
	resp, err := c.request(ctx, "entry.cgi", values)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return requestFailure(err)
	}
	err = apiError(data)
	c.record("probe", "result", "", 0, failureKind(err))
	return err
}

func (c *Client) tracedContext(ctx context.Context, values url.Values) context.Context {
	operation := "request"
	switch values.Get("api") {
	case "SYNO.API.Auth":
		operation = "login"
	case "SYNO.FileStation.List":
		operation = "list"
	case "SYNO.FileStation.Download":
		operation = "download"
	}
	started := time.Now()
	c.record(operation, "start", "", 0, "")
	ctx = context.WithValue(ctx, dialRequestContextKey{}, ctx)
	return httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{
		GotConn: func(info httptrace.GotConnInfo) {
			phase := "connection-new"
			if info.Reused {
				phase = "connection-reused"
			}
			c.record(operation, phase, "", time.Since(started), "")
		},
		TLSHandshakeStart: func() { c.record(operation, "tls-start", "", time.Since(started), "") },
		TLSHandshakeDone: func(_ tls.ConnectionState, err error) {
			c.record(operation, "tls-end", "", time.Since(started), failureKind(requestFailure(err)))
		},
		GotFirstResponseByte: func() { c.record(operation, "first-byte", "", time.Since(started), "") },
	})
}

// A stalled body must eventually release the operation queue and the old
// session. Reset only after progress; healthy long downloads have no total cap.
type idleReadCloser struct {
	io.ReadCloser
	timer  *time.Timer
	idle   time.Duration
	mu     sync.Mutex
	closed bool
}

func withIdleTimeout(body io.ReadCloser, idle time.Duration, cancel context.CancelFunc) *idleReadCloser {
	return &idleReadCloser{ReadCloser: body, timer: time.AfterFunc(idle, cancel), idle: idle}
}
func (r *idleReadCloser) Read(p []byte) (int, error) {
	n, err := r.ReadCloser.Read(p)
	r.mu.Lock()
	if n > 0 && !r.closed {
		r.timer.Reset(r.idle)
	}
	r.mu.Unlock()
	return n, err
}
func (r *idleReadCloser) Close() error {
	r.mu.Lock()
	r.closed = true
	r.timer.Stop()
	r.mu.Unlock()
	return r.ReadCloser.Close()
}

// net/http deliberately detaches dial cancellation from the request to permit
// connection reuse. Our app must stop obsolete tailnet dials when recovering.
type dialRequestContextKey struct{}

func boundedDialContext(ctx context.Context) (context.Context, context.CancelFunc) {
	bounded, cancel := context.WithTimeout(ctx, 8*time.Second)
	stop := func() bool { return false }
	if request, ok := ctx.Value(dialRequestContextKey{}).(context.Context); ok {
		stop = context.AfterFunc(request, cancel)
		if request.Err() != nil {
			cancel()
		}
	}
	return bounded, func() { stop(); cancel() }
}

// RepairNetwork refreshes stale UDP/NAT bindings and checks existing relay
// connections without restarting the node or losing its identity/NAS session.
// Called only after a confirmed transport failure; never on every NWPath event.
func (c *Client) RepairNetwork() error {
	c.mu.Lock()
	if !c.lastNetworkRepair.IsZero() && time.Since(c.lastNetworkRepair) < 30*time.Second {
		c.mu.Unlock()
		return nil
	}
	c.lastNetworkRepair = time.Now()
	c.mu.Unlock()
	started := time.Now()
	ctx, cancel := c.metadataContext(3 * time.Second)
	defer cancel()
	lc, err := c.server.LocalClient()
	if err == nil {
		err = lc.DebugAction(ctx, "rebind")
	}
	c.record("network", "rebind", "", time.Since(started), failureKind(requestFailure(err)))
	return requestFailure(err)
}

// RebindNetwork refreshes UDP/STUN sockets immediately after iOS foreground
// transitions or physical interface changes so suspended sockets do not strand
// media traffic on DERP relay.
func (c *Client) RebindNetwork() error {
	if c == nil || c.server == nil {
		return nil
	}
	c.mu.Lock()
	if !c.lastRebind.IsZero() && time.Since(c.lastRebind) < 1500*time.Millisecond {
		c.mu.Unlock()
		return nil
	}
	c.lastRebind = time.Now()
	c.mu.Unlock()
	started := time.Now()
	ctx, cancel := c.metadataContext(3 * time.Second)
	defer cancel()
	lc, err := c.server.LocalClient()
	if err == nil {
		err = lc.DebugAction(ctx, "rebind")
	}
	c.record("network", "rebind-immediate", "", time.Since(started), failureKind(requestFailure(err)))
	return requestFailure(err)
}
