// Package mobile provides an in-process, app-only Tailscale NAS client.
package mobile

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"tailscale.com/tsnet"
)

type Client struct {
	mu                     sync.Mutex
	diagMu                 sync.Mutex
	events                 []connectionEvent
	requests               map[uint64]context.CancelFunc
	requestID              uint64
	sessionGeneration      uint64
	lastNetworkRepair      time.Time
	lastRebind             time.Time
	server                 *tsnet.Server
	http                   *http.Client
	sid                    string
	root                   string
	account                string
	base                   string
	activeCancel           context.CancelFunc
	stream                 net.Listener
	streamStop             context.CancelFunc
	streamToken            string
	directPeer             string
	directOK               bool
	directRetryAt          time.Time
	directVerifiedOnSubnet bool
	directProbeInFlight    bool
	directProbeGeneration  uint64
}

// NewClient does not import desktop node credentials: each phone gets its own identity.
func NewClient(stateDir string) *Client {
	return &Client{server: &tsnet.Server{Dir: stateDir, Hostname: "bindrive-ios", Logf: func(string, ...any) {}, UserLogf: func(string, ...any) {}}}
}

func (c *Client) Start() error { return c.server.Start() }

// SetAuthKey lets a fresh node join the tailnet without interactive browser
// login (the pairing QR carries it). Must be called before Start.
func (c *Client) SetAuthKey(key string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.server.AuthKey = key
}
func (c *Client) Status() (string, error) {
	lc, err := c.server.LocalClient()
	if err != nil {
		return "", err
	}
	ctx, cancel := c.metadataContext(5 * time.Second)
	defer cancel()
	st, err := lc.Status(ctx)
	if err != nil {
		return "", err
	}
	b, err := json.Marshal(map[string]any{"state": st.BackendState, "authURL": st.AuthURL})
	return string(b), err
}
func (c *Client) Close() error {
	c.Cancel()
	c.CancelRequests()
	c.mu.Lock()
	if c.http != nil {
		c.http.CloseIdleConnections()
	}
	if c.streamStop != nil {
		c.streamStop()
		c.streamStop = nil
	}
	if c.stream != nil {
		c.stream.Close()
		c.stream = nil
		c.streamToken = ""
	}
	c.sid = ""
	c.directProbeGeneration++
	c.directProbeInFlight = false
	c.mu.Unlock()
	if c.server == nil {
		return nil
	}
	return c.server.Close()
}
func (c *Client) Cancel() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.activeCancel != nil {
		c.activeCancel()
	}
}

// Configure keeps certificate verification enabled; peer is the tailnet IP or MagicDNS name.
func (c *Client) Configure(peer, serverName, root string) error {
	host, port, err := net.SplitHostPort(peer)
	if err != nil || host == "" || port == "" {
		return failure("configuration", "NAS 地址需要包含端口，例如 100.x.x.x:5001")
	}
	if serverName == "" || strings.ContainsAny(serverName, "/: ") {
		return failure("configuration", "请填写 NAS HTTPS 证书域名")
	}
	if root == "/" || !strings.HasPrefix(root, "/") || strings.Contains(root, "..") {
		return failure("configuration", "请指定共享目录，例如 /share")
	}
	tr := &http.Transport{TLSClientConfig: &tls.Config{ServerName: serverName, MinVersion: tls.VersionTLS12},
		DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
			dialCtx, cancel := boundedDialContext(ctx)
			defer cancel()
			return c.dial(dialCtx, network, peer)
		},
		MaxIdleConns: 4, IdleConnTimeout: 30 * time.Second, TLSHandshakeTimeout: 8 * time.Second, ResponseHeaderTimeout: 12 * time.Second}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.http != nil {
		c.http.CloseIdleConnections()
	}
	c.http = &http.Client{Transport: tr, CheckRedirect: func(*http.Request, []*http.Request) error {
		return failure("configuration", "拒绝跳转到其他服务器")
	}}
	c.base = "https://" + net.JoinHostPort(serverName, port)
	c.root = strings.TrimRight(root, "/")
	c.sid = ""
	c.sessionGeneration++
	return nil
}

// SetDirectPeer registers a LAN address (host:port) reachable without Tailscale.
// When set, dialing tries it first with a short probe timeout; success sticks,
// failure falls back to the Tailnet path. Phones on the home Wi-Fi never need
// Tailscale; cellular still does.
func (c *Client) SetDirectPeer(peer string) error {
	if peer == "" {
		c.mu.Lock()
		c.directPeer, c.directOK, c.directRetryAt = "", false, time.Time{}
		c.directVerifiedOnSubnet, c.directProbeInFlight = false, false
		c.directProbeGeneration++
		c.mu.Unlock()
		return nil
	}
	host, port, err := net.SplitHostPort(peer)
	if err != nil || host == "" || port == "" {
		return errors.New("局域网地址需要包含端口，例如 192.168.1.10:5001")
	}
	c.mu.Lock()
	c.directPeer, c.directOK, c.directRetryAt = peer, false, time.Time{}
	c.directVerifiedOnSubnet, c.directProbeInFlight = false, false
	c.directProbeGeneration++
	c.mu.Unlock()
	return nil
}

func (c *Client) dial(ctx context.Context, network, peer string) (net.Conn, error) {
	c.mu.Lock()
	directPeer, directOK, directRetryAt := c.directPeer, c.directOK, c.directRetryAt
	verifiedOnSubnet := c.directVerifiedOnSubnet
	c.mu.Unlock()
	onSubnet := directPeer != "" && directPeerOnLocalSubnet(directPeer)
	// Leaving the home subnet invalidates a route proved there. Cross-subnet
	// LAN routes are still discovered in the background, without delaying media.
	if directOK && verifiedOnSubnet && !onSubnet {
		c.mu.Lock()
		c.directOK = false
		c.directVerifiedOnSubnet = false
		c.mu.Unlock()
		directOK = false
	}
	if directPeer != "" && directOK {
		probe, cancel := context.WithTimeout(ctx, 2*time.Second)
		conn, err := new(net.Dialer).DialContext(probe, network, directPeer)
		cancel()
		if err == nil {
			c.record("dial", "connected", "lan", 0, "")
			return conn, nil
		}
		// A phone can leave the home Wi-Fi while the app stays alive. Do not
		// keep a previously successful LAN route pinned after it fails.
		c.mu.Lock()
		c.directOK = false
		c.directVerifiedOnSubnet = false
		c.directRetryAt = time.Now().Add(30 * time.Second)
		c.mu.Unlock()
		return c.dialTailnet(ctx, network, peer)
	}
	if directPeer != "" && !onSubnet {
		c.probeDirectInBackground(network, directPeer)
		return c.dialTailnet(ctx, network, peer)
	}
	if directPeer != "" && !time.Now().Before(directRetryAt) {
		probe, cancel := context.WithTimeout(ctx, 2*time.Second)
		conn, err := new(net.Dialer).DialContext(probe, network, directPeer)
		cancel()
		if err == nil {
			c.mu.Lock()
			c.directOK = true
			c.directVerifiedOnSubnet = true
			c.directRetryAt = time.Time{}
			c.mu.Unlock()
			c.record("dial", "connected", "lan", 0, "")
			return conn, nil
		}
		c.mu.Lock()
		c.directRetryAt = time.Now().Add(30 * time.Second)
		c.mu.Unlock()
	}
	return c.dialTailnet(ctx, network, peer)
}

func (c *Client) probeDirectInBackground(network, peer string) {
	c.mu.Lock()
	if c.directPeer != peer || c.directProbeInFlight || time.Now().Before(c.directRetryAt) {
		c.mu.Unlock()
		return
	}
	c.directProbeInFlight = true
	c.directRetryAt = time.Now().Add(30 * time.Second)
	generation := c.directProbeGeneration
	c.mu.Unlock()
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		conn, err := new(net.Dialer).DialContext(ctx, network, peer)
		if conn != nil {
			conn.Close()
		}
		c.mu.Lock()
		defer c.mu.Unlock()
		if c.directProbeGeneration != generation || c.directPeer != peer {
			return
		}
		c.directProbeInFlight = false
		if err == nil {
			c.directOK = true
			c.directVerifiedOnSubnet = false
			c.directRetryAt = time.Time{}
		}
	}()
}

func directPeerOnLocalSubnet(peer string) bool {
	host, _, err := net.SplitHostPort(peer)
	if err != nil {
		return true
	}
	ip := net.ParseIP(host)
	if ip == nil {
		return true
	} // Hostnames still get a bounded probe.
	interfaces, err := net.Interfaces()
	if err != nil {
		return true
	} // Don't disable LAN when the OS cannot enumerate it.
	for _, iface := range interfaces {
		if iface.Flags&net.FlagUp == 0 {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, addr := range addrs {
			if subnet, ok := addr.(*net.IPNet); ok && subnet.Contains(ip) {
				return true
			}
		}
	}
	return false
}
func (c *Client) request(ctx context.Context, endpoint string, values url.Values) (*http.Response, error) {
	c.mu.Lock()
	client, base := c.http, c.base
	c.mu.Unlock()
	if client == nil {
		return nil, failure("configuration", "请先配置 NAS")
	}
	ctx = c.tracedContext(ctx, values)
	req, err := http.NewRequestWithContext(ctx, "POST", base+"/webapi/"+endpoint, strings.NewReader(values.Encode()))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			err = context.Cause(ctx)
		}
		classified := requestFailure(err)
		c.record("request", "failed", "", 0, failureKind(classified))
		return nil, classified
	}
	if resp.StatusCode != 200 {
		resp.Body.Close()
		kind := "configuration"
		if resp.StatusCode == 401 || resp.StatusCode == 403 {
			kind = "authentication"
		}
		if resp.StatusCode == 408 || resp.StatusCode == 429 || resp.StatusCode >= 500 {
			kind = "network"
		}
		return nil, failure(kind, fmt.Sprintf("NAS HTTP %d", resp.StatusCode))
	}
	return resp, nil
}
func apiError(b []byte) error {
	var r struct {
		Success bool `json:"success"`
		Error   struct {
			Code int `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal(b, &r); err != nil {
		return errors.New("NAS 返回无法识别的响应")
	}
	if !r.Success {
		if r.Error.Code == 106 || r.Error.Code == 107 || r.Error.Code == 119 {
			return failure("session", "NAS 会话已失效，请重新连接")
		}
		if r.Error.Code == 105 {
			return failure("configuration", "NAS 账号没有此操作的权限")
		}
		return fmt.Errorf("NAS 请求失败，错误码 %d", r.Error.Code)
	}
	return nil
}
func (c *Client) Login(account, password, otp string) error {
	ctx, cancel := c.metadataContext(16 * time.Second)
	defer cancel()
	c.mu.Lock()
	generation := c.sessionGeneration
	c.mu.Unlock()
	v := url.Values{"api": {"SYNO.API.Auth"}, "version": {"3"}, "method": {"login"}, "account": {account}, "passwd": {password}, "session": {"FileStation"}, "format": {"sid"}}
	if otp != "" {
		v.Set("otp_code", otp)
	}
	resp, err := c.request(ctx, "auth.cgi", v)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		return requestFailure(err)
	}
	if err = apiError(b); err != nil {
		var auth struct {
			Error struct {
				Code int `json:"code"`
			} `json:"error"`
		}
		_ = json.Unmarshal(b, &auth)
		if auth.Error.Code >= 400 && auth.Error.Code <= 499 {
			return failure("authentication", fmt.Sprintf("NAS 需要重新认证，错误码 %d", auth.Error.Code))
		}
		return err
	}
	var r struct {
		Data struct {
			SID string `json:"sid"`
		} `json:"data"`
	}
	if err = json.Unmarshal(b, &r); err != nil {
		return err
	}
	if r.Data.SID == "" {
		return errors.New("NAS 未返回会话")
	}
	c.mu.Lock()
	if generation != c.sessionGeneration || ctx.Err() != nil {
		c.mu.Unlock()
		return failure("cancelled", "网络已变化，忽略旧登录结果")
	}
	c.sid = r.Data.SID
	c.account = account
	c.mu.Unlock()
	return nil
}
func (c *Client) authorizedPath(path string) error {
	c.mu.Lock()
	root := c.root
	c.mu.Unlock()
	if strings.Contains(path, "\x00") || filepath.Clean(path) != path || !(path == root || strings.HasPrefix(path, root+"/")) {
		return errors.New("路径不在已配置的共享目录内")
	}
	return nil
}
func (c *Client) parameters(api, method string) (url.Values, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.sid == "" {
		return nil, failure("session", "请先登录 NAS")
	}
	return url.Values{"api": {api}, "version": {"2"}, "method": {method}, "_sid": {c.sid}}, nil
}
func (c *Client) List(path string, offset int) (string, error) {
	if err := c.authorizedPath(path); err != nil {
		return "", err
	}
	v, err := c.parameters("SYNO.FileStation.List", "list")
	if err != nil {
		return "", err
	}
	v.Set("folder_path", path)
	v.Set("offset", fmt.Sprint(offset))
	v.Set("limit", "200")
	v.Set("additional", `["size","time"]`)
	v.Set("sort_by", "name")
	v.Set("sort_direction", "asc")
	ctx, cancel := c.metadataContext(25 * time.Second)
	defer cancel()
	resp, err := c.request(ctx, "entry.cgi", v)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return "", requestFailure(err)
	}
	if err = apiError(b); err != nil {
		return "", err
	}
	return string(b), nil
}

// Progress callbacks report bytes, never file content or credentials.
type Progress interface{ Update(completed, total int64) }

func (c *Client) Download(path, destination string, expected int64, progress Progress) error {
	if err := c.authorizedPath(path); err != nil {
		return err
	}
	v, err := c.parameters("SYNO.FileStation.Download", "download")
	if err != nil {
		return err
	}
	paths, _ := json.Marshal([]string{path})
	v.Set("path", string(paths))
	v.Set("mode", "download")
	ctx, cancelCause := context.WithCancelCause(context.Background())
	cancel := func() { cancelCause(context.Canceled) }
	timeout := func() { cancelCause(context.DeadlineExceeded) }
	defer cancel()
	c.mu.Lock()
	if c.activeCancel != nil {
		c.mu.Unlock()
		return errors.New("已有文件正在下载")
	}
	c.activeCancel = cancel
	c.mu.Unlock()
	defer func() { c.mu.Lock(); c.activeCancel = nil; c.mu.Unlock() }()
	establishment := time.AfterFunc(25*time.Second, timeout)
	resp, err := c.request(ctx, "entry.cgi", v)
	establishment.Stop()
	if err != nil {
		return err
	}
	resp.Body = withIdleTimeout(resp.Body, 30*time.Second, timeout)
	defer resp.Body.Close()
	if strings.Contains(resp.Header.Get("Content-Type"), "application/json") && !strings.HasSuffix(strings.ToLower(path), ".json") {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
		if e := apiError(b); e != nil {
			return e
		}
		return errors.New("NAS 未返回文件")
	}
	if err = os.MkdirAll(filepath.Dir(destination), 0700); err != nil {
		return err
	}
	temp := destination + ".partial"
	f, err := os.OpenFile(temp, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer func() { f.Close(); os.Remove(temp) }()
	buf := make([]byte, 128*1024)
	var n int64
	last := time.Now()
	for {
		count, readErr := resp.Body.Read(buf)
		if count > 0 {
			written, e := f.Write(buf[:count])
			n += int64(written)
			if e != nil {
				return e
			}
			if progress != nil && time.Since(last) > 150*time.Millisecond {
				progress.Update(n, expected)
				last = time.Now()
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			if ctx.Err() != nil {
				readErr = context.Cause(ctx)
			}
			return requestFailure(readErr)
		}
	}
	if expected >= 0 && n != expected {
		return fmt.Errorf("文件大小不一致：收到 %d，预期 %d", n, expected)
	}
	if err = f.Close(); err != nil {
		return err
	}
	if err = os.Rename(temp, destination); err != nil {
		return err
	}
	if progress != nil {
		progress.Update(n, expected)
	}
	return nil
}

// StreamURL starts a loopback HTTP server (once) and returns a URL that AVPlayer
// can stream and seek without downloading the whole file. The random token in the
// path keeps other apps on the device from using the proxy.
func (c *Client) StreamURL(path string) (string, error) {
	if err := c.authorizedPath(path); err != nil {
		return "", err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.sid == "" {
		return "", errors.New("请先登录 NAS")
	}
	if c.stream == nil {
		listener, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			return "", err
		}
		token := make([]byte, 16)
		if _, err := rand.Read(token); err != nil {
			listener.Close()
			return "", err
		}
		c.streamToken = hex.EncodeToString(token)
		c.stream = listener
		server := &http.Server{Handler: http.HandlerFunc(c.serveStream), ReadHeaderTimeout: 10 * time.Second}
		go func() { _ = server.Serve(listener) }()
	}
	name := filepath.Base(path)
	return fmt.Sprintf("http://127.0.0.1:%d/%s/%s?path=%s",
		c.stream.Addr().(*net.TCPAddr).Port, c.streamToken, url.PathEscape(name), url.QueryEscape(path)), nil
}

func (c *Client) serveStream(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	parts := strings.Split(strings.Trim(r.URL.Path, "/"), "/")
	c.mu.Lock()
	token, sid, base, client := c.streamToken, c.sid, c.base, c.http
	c.mu.Unlock()
	if len(parts) != 2 || parts[0] != token || token == "" {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	if sid == "" || client == nil {
		http.Error(w, "not logged in", http.StatusUnauthorized)
		return
	}
	path := r.URL.Query().Get("path")
	if err := c.authorizedPath(path); err != nil {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	paths, _ := json.Marshal([]string{path})
	v := url.Values{"api": {"SYNO.FileStation.Download"}, "version": {"2"}, "method": {"download"},
		"_sid": {sid}, "path": {string(paths)}, "mode": {"download"}}
	req, err := http.NewRequestWithContext(r.Context(), "GET", base+"/webapi/entry.cgi?"+v.Encode(), nil)
	if err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	if rangeHeader := r.Header.Get("Range"); rangeHeader != "" {
		req.Header.Set("Range", rangeHeader)
	}
	resp, err := client.Do(req)
	if err != nil {
		http.Error(w, "upstream unavailable", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent && resp.StatusCode != http.StatusRequestedRangeNotSatisfiable {
		http.Error(w, "NAS 暂时无法提供此文件", http.StatusBadGateway)
		return
	}
	contentType := resp.Header.Get("Content-Type")
	if strings.Contains(contentType, "application/json") {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.WriteHeader(http.StatusBadGateway)
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
		if e := apiError(b); e != nil {
			_, _ = w.Write([]byte(e.Error()))
		}
		return
	}
	if contentType == "" || contentType == "application/octet-stream" {
		if detected := mime.TypeByExtension(strings.ToLower(filepath.Ext(path))); detected != "" {
			contentType = detected
		}
	}
	if contentType != "" {
		w.Header().Set("Content-Type", contentType)
	}
	for _, header := range []string{"Content-Length", "Content-Range", "Accept-Ranges"} {
		if value := resp.Header.Get(header); value != "" {
			w.Header().Set(header, value)
		}
	}
	w.Header().Set("Accept-Ranges", "bytes")
	w.WriteHeader(resp.StatusCode)
	if r.Method == http.MethodHead || resp.StatusCode == http.StatusRequestedRangeNotSatisfiable {
		return
	}
	_, _ = io.Copy(w, resp.Body)
}

func CacheKey(path string) string { h := sha256.Sum256([]byte(path)); return hex.EncodeToString(h[:]) }

func (c *Client) dialTailnet(ctx context.Context, network, peer string) (net.Conn, error) {
	started := time.Now()
	conn, err := c.server.Dial(ctx, network, peer)
	kind := ""
	if err != nil {
		kind = failureKind(requestFailure(err))
	}
	c.record("dial", "tailnet", "tailnet", time.Since(started), kind)
	return conn, err
}
