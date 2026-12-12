package mobile

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"mime"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

const managedControl = "https://controlplane.tailscale.com"

// Each control plane owns a separate node state. A legacy login cannot join it.
func NewManagedClient(stateDir string) *Client {
	return &Client{server: &tsnet.Server{Dir: filepath.Join(stateDir, "headscale-v1"), Hostname: "bindrive-iphone", ControlURL: managedControl, Logf: func(string, ...any) {}, UserLogf: func(string, ...any) {}}}
}

type deviceIdentity struct {
	Certificate string
	PrivateKey  string
}

// The returned identity belongs in the phone's device-only Keychain.
func NewReaderIdentity() (string, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return "", err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return "", err
	}
	now := time.Now()
	cert := &x509.Certificate{SerialNumber: serial, Subject: pkix.Name{CommonName: "BinDrive iPhone reader"}, NotBefore: now.Add(-5 * time.Minute), NotAfter: now.AddDate(1, 0, 0), KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth}, BasicConstraintsValid: true}
	der, err := x509.CreateCertificate(rand.Reader, cert, cert, &key.PublicKey, key)
	if err != nil {
		return "", err
	}
	kb, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		return "", err
	}
	identity := deviceIdentity{string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})), string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: kb}))}
	b, err := json.Marshal(identity)
	return string(b), err
}

type readerProfile struct {
	Peer, ServerName, Certificate, Client, Scope, ServiceID, Epoch string
}
type SyncReader struct {
	client          *Client
	profile         readerProfile
	transport       *http.Client
	nudgeMu         sync.Mutex
	lastDirectNudge time.Time
	nudgeInFlight   bool
}

func (c *Client) NewSyncReader(profile, identity string) (*SyncReader, error) {
	var p readerProfile
	var id deviceIdentity
	if json.Unmarshal([]byte(profile), &p) != nil || json.Unmarshal([]byte(identity), &id) != nil || p.Scope == "" || p.Client == "" || p.ServiceID == "" || p.ServerName == "" || c.server.ControlURL != managedControl {
		return nil, failure("configuration", "同步服务配对不完整")
	}
	host, port, err := net.SplitHostPort(p.Peer)
	if err != nil || net.ParseIP(host) == nil || port != "9443" {
		return nil, failure("configuration", "同步服务地址无效")
	}
	anchor, _ := pem.Decode([]byte(p.Certificate))
	if anchor == nil {
		return nil, errors.New("缺少服务证书")
	}
	cert, err := x509.ParseCertificate(anchor.Bytes)
	if err != nil {
		return nil, err
	}
	root := x509.NewCertPool()
	root.AddCert(cert)
	pair, err := tls.X509KeyPair([]byte(id.Certificate), []byte(id.PrivateKey))
	if err != nil {
		return nil, err
	}
	pin := sha256.Sum256(cert.Raw)
	tr := &http.Transport{TLSClientConfig: &tls.Config{RootCAs: root, ServerName: p.ServerName, Certificates: []tls.Certificate{pair}, MinVersion: tls.VersionTLS12, VerifyConnection: func(cs tls.ConnectionState) error {
		if len(cs.PeerCertificates) == 0 || sha256.Sum256(cs.PeerCertificates[0].Raw) != pin {
			return failure("certificate", "服务证书不匹配")
		}
		return nil
	}},
		DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return c.dialTailnet(ctx, network, p.Peer)
		}, ForceAttemptHTTP2: true, MaxIdleConns: 8, MaxIdleConnsPerHost: 4, TLSHandshakeTimeout: 15 * time.Second, ResponseHeaderTimeout: 10 * time.Minute, IdleConnTimeout: 90 * time.Second}
	return &SyncReader{client: c, profile: p, transport: &http.Client{Transport: tr, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}, nil
}

// RefreshTransport drops obsolete idle sockets on route changes and optionally
// rebinds magicsock + initiates background direct-path hole punching.
func (s *SyncReader) RefreshTransport(rebind bool) {
	if s == nil {
		return
	}
	if s.transport != nil {
		s.transport.CloseIdleConnections()
	}
	if rebind && s.client != nil {
		_ = s.client.RebindNetwork()
		go s.nudgeDirectPath()
	}
}

func (s *SyncReader) nudgeDirectPath() {
	if s == nil || s.client == nil || s.client.server == nil {
		return
	}
	host, _, err := net.SplitHostPort(s.profile.Peer)
	if err != nil {
		return
	}
	peerIP, err := netip.ParseAddr(host)
	if err != nil {
		return
	}
	s.nudgeMu.Lock()
	if s.nudgeInFlight || (!s.lastDirectNudge.IsZero() && time.Since(s.lastDirectNudge) < 12*time.Second) {
		s.nudgeMu.Unlock()
		return
	}
	s.nudgeInFlight = true
	s.lastDirectNudge = time.Now()
	s.nudgeMu.Unlock()
	defer func() {
		s.nudgeMu.Lock()
		s.nudgeInFlight = false
		s.nudgeMu.Unlock()
	}()

	lc, err := s.client.server.LocalClient()
	if err != nil {
		return
	}
	statusCtx, statusCancel := context.WithTimeout(context.Background(), 3*time.Second)
	st, err := lc.Status(statusCtx)
	statusCancel()
	if err != nil || st == nil {
		return
	}
	for _, peer := range st.Peer {
		if peer == nil {
			continue
		}
		matched := false
		for _, ip := range peer.TailscaleIPs {
			if ip == peerIP {
				matched = true
				break
			}
		}
		if !matched {
			continue
		}
		if peer.CurAddr != "" {
			s.client.record("path", "direct", "direct", 0, "")
			return
		}
		break
	}
	for attempt := 0; attempt < 2; attempt++ {
		if attempt > 0 {
			time.Sleep(1200 * time.Millisecond)
		}
		pingCtx, pingCancel := context.WithTimeout(context.Background(), 4*time.Second)
		res, pingErr := lc.Ping(pingCtx, peerIP, tailcfg.PingDisco)
		pingCancel()
		if pingErr != nil || res == nil || res.Err != "" {
			continue
		}
		if res.DERPRegionID != 0 {
			s.client.record("path", "relay", "derp", time.Duration(res.LatencySeconds*float64(time.Second)), "")
			continue
		}
		if res.Endpoint != "" && res.PeerRelay == "" {
			s.client.record("path", "direct-upgraded", "direct", time.Duration(res.LatencySeconds*float64(time.Second)), "")
			return
		}
	}
}
func (s *SyncReader) request(ctx context.Context, endpoint string, meta map[string]any, byterange string) (*http.Response, error) {
	method := "POST"
	if meta == nil {
		method = "GET"
	}
	req, err := http.NewRequestWithContext(ctx, method, (&url.URL{Scheme: "https", Host: s.profile.Peer, Path: endpoint}).String(), nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("X-Bindrive-Client", s.profile.Client)
	req.Header.Set("X-Bindrive-Scope", s.profile.Scope)
	if s.profile.Epoch != "" {
		req.Header.Set("X-Bindrive-Epoch", s.profile.Epoch)
	}
	if meta != nil {
		meta["client"] = s.profile.Client
		meta["scope"] = s.profile.Scope
		b, err := json.Marshal(meta)
		if err != nil {
			return nil, err
		}
		req.Header.Set("X-Bindrive-Request", base64.RawURLEncoding.EncodeToString(b))
	}
	if byterange != "" {
		req.Header.Set("Range", byterange)
		req.Header.Set("X-Bindrive-Read-Mode", "media-preview")
		req.Header.Set("X-Bindrive-Priority", "foreground")
	}
	res, err := s.transport.Do(req)
	if err != nil {
		return nil, requestFailure(err)
	}
	if res.Header.Get("X-Bindrive-Epoch") != s.profile.Epoch {
		res.Body.Close()
		return nil, failure("configuration", "同步服务状态身份不匹配")
	}
	if res.StatusCode != 200 && res.StatusCode != 206 {
		res.Body.Close()
		return nil, fmt.Errorf("同步服务返回 HTTP %d", res.StatusCode)
	}
	return res, nil
}
func (s *SyncReader) Health() error {
	ctx, stop := s.client.metadataContext(18 * time.Second)
	defer stop()
	res, err := s.request(ctx, "/v1/health", nil, "")
	if err != nil {
		return err
	}
	defer res.Body.Close()
	var h struct {
		ServiceID string `json:"service_id"`
		Scope     string
		Protocol  int
	}
	if json.NewDecoder(io.LimitReader(res.Body, 1<<16)).Decode(&h) != nil || h.Protocol != 1 || h.ServiceID != s.profile.ServiceID || h.Scope != s.profile.Scope {
		return failure("configuration", "同步服务身份不匹配")
	}
	go s.nudgeDirectPath()
	return nil
}
func (s *SyncReader) List(path, snapshot string, offset int) (string, error) {
	ctx, stop := s.client.metadataContext(45 * time.Second)
	defer stop()
	res, err := s.request(ctx, "/v2/reader-list", map[string]any{"path": path, "snapshot": snapshot, "offset": offset, "limit": 200}, "")
	if err != nil {
		return "", err
	}
	defer res.Body.Close()
	b, err := io.ReadAll(io.LimitReader(res.Body, 2<<20))
	return string(b), err
}

type readVersion struct {
	Object, Revision, SHA256 string
	Size                     int64
}

func readRef(raw string) (readVersion, error) {
	var v readVersion
	if json.Unmarshal([]byte(raw), &v) != nil || v.Object == "" || len(v.Revision) != 64 || len(v.SHA256) != 64 || v.Size < 0 {
		return v, failure("configuration", "文件尚无可读取的已确认版本")
	}
	return v, nil
}
func (s *SyncReader) content(ctx context.Context, v readVersion, byterange string) (*http.Response, error) {
	res, err := s.request(ctx, "/v2/content", map[string]any{"object": v.Object, "revision": v.Revision}, byterange)
	if err != nil {
		return nil, err
	}
	var proof struct {
		ID, Revision string
		Observation  struct {
			Size   int64
			SHA256 string
		}
	}
	b, err := base64.RawURLEncoding.DecodeString(res.Header.Get("X-Bindrive-Object"))
	if err != nil || json.Unmarshal(b, &proof) != nil || proof.ID != v.Object || proof.Revision != v.Revision || proof.Observation.Size != v.Size || proof.Observation.SHA256 != v.SHA256 {
		res.Body.Close()
		return nil, errors.New("文件版本核对失败")
	}
	return res, nil
}
func (s *SyncReader) Download(raw, destination string, progress Progress) error {
	v, err := readRef(raw)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	c := s.client
	c.mu.Lock()
	if c.activeCancel != nil {
		c.mu.Unlock()
		return errors.New("已有下载")
	}
	c.activeCancel = cancel
	c.mu.Unlock()
	defer func() { c.mu.Lock(); c.activeCancel = nil; c.mu.Unlock() }()
	res, err := s.content(ctx, v, "")
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != 200 || res.ContentLength != v.Size {
		return errors.New("文件长度核对失败")
	}
	if err = os.MkdirAll(filepath.Dir(destination), 0700); err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(destination), ".reader-*")
	if err != nil {
		return err
	}
	defer f.Close()
	defer os.Remove(f.Name())
	digest := sha256.New()
	out := io.MultiWriter(f, digest)
	buf := make([]byte, 128<<10)
	var total int64
	last := time.Now()
	body := withIdleTimeout(res.Body, 45*time.Second, cancel)
	defer body.Close()
	for {
		n, e := body.Read(buf)
		if n > 0 {
			if _, err = out.Write(buf[:n]); err != nil {
				return err
			}
			total += int64(n)
			if progress != nil && time.Since(last) > 150*time.Millisecond {
				progress.Update(total, v.Size)
				last = time.Now()
			}
		}
		if e == io.EOF {
			break
		}
		if e != nil {
			return e
		}
	}
	if total != v.Size || hex.EncodeToString(digest.Sum(nil)) != v.SHA256 {
		return errors.New("文件 SHA-256 核对失败")
	}
	if err = f.Close(); err != nil {
		return err
	}
	if err = os.Rename(f.Name(), destination); err == nil && progress != nil {
		progress.Update(total, v.Size)
	}
	return err
}

// AVPlayer reads through a loopback token. Each bounded upstream range is bound
// to the selected revision and verified before any bytes are sent to the player.
func (s *SyncReader) StreamURL(raw, name string) (string, error) {
	v, err := readRef(raw)
	if err != nil {
		return "", err
	}
	// Prime one bounded range. Older NAS versions may prepare a full snapshot.
	// Do this before a media framework starts its short HTTP opening timeout.
	if v.Size == 0 {
		return "", errors.New("视频文件为空")
	}
	go s.nudgeDirectPath()
	ctx, cancel := s.client.metadataContext(min(10*time.Minute, 90*time.Second+time.Duration(v.Size/(8<<20))*time.Second))
	defer cancel()
	streamCtx, streamStop := context.WithCancel(context.Background())
	cache := newStreamCache(streamCtx, s, v)
	seed, err := cache.primeFirstBlock(ctx)
	if err != nil {
		streamStop()
		return "", err
	}
	if err := ctx.Err(); err != nil {
		streamStop()
		return "", err
	}
	c := s.client
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.streamStop != nil {
		c.streamStop()
		c.streamStop = nil
	}
	if c.stream != nil {
		c.stream.Close()
		c.stream = nil
	}
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		streamStop()
		return "", err
	}
	var nonce [24]byte
	if _, err = rand.Read(nonce[:]); err != nil {
		streamStop()
		l.Close()
		return "", err
	}
	path := "/" + hex.EncodeToString(nonce[:]) + "/" + filepath.Base(name)
	server := &http.Server{ReadHeaderTimeout: 8 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != path || (r.Method != "GET" && r.Method != "HEAD") {
			http.NotFound(w, r)
			return
		}
		// A metadata-only request must never sniff the remote file.
		typ := mime.TypeByExtension(filepath.Ext(name))
		if typ == "" {
			typ = "application/octet-stream"
		}
		w.Header().Set("Content-Type", typ)
		reader := &versionSeeker{s: s, ctx: r.Context(), v: v, cache: cache}
		if r.URL.Query().Get("linear") == "1" {
			// A seekable AVI demuxer reads idx1 at EOF before the first frame.
			// Offer sequential playback first and the range URL for explicit seeks.
			w.Header().Set("Accept-Ranges", "none")
			w.WriteHeader(http.StatusOK)
			if r.Method == http.MethodGet {
				if flusher, ok := w.(http.Flusher); ok {
					flusher.Flush()
				}
				_, _ = io.Copy(w, reader)
			}
			return
		}
		http.ServeContent(w, r, name, time.Time{}, reader)
	})}
	c.stream = l
	c.streamToken = path
	c.streamStop = func() { streamStop(); _ = server.Close() }
	go server.Serve(l)
	local := &url.URL{Scheme: "http", Host: l.Addr().String(), Path: path}
	if strings.EqualFold(filepath.Ext(name), ".avi") {
		if seconds := interleavedAVIDuration(seed); seconds > 0 {
			local.RawQuery = url.Values{"linear": {"1"}, "seconds": {strconv.FormatFloat(seconds, 'f', 3, 64)}}.Encode()
		}
	}
	return local.String(), nil
}

// EndStream releases the cache and in-flight reads only for the popped player.
func (s *SyncReader) EndStream(raw string) {
	u, err := url.Parse(raw)
	if err != nil {
		return
	}
	c := s.client
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.streamStop != nil && c.stream != nil && u.Host == c.stream.Addr().String() && u.Path == c.streamToken {
		c.streamStop()
		c.stream, c.streamStop, c.streamToken = nil, nil, ""
	}
}

// AVI MainAVIHeader is the first child of the standard hdrl LIST.
// Respect MUSTUSEINDEX and leave unrecognized layouts to the regular demuxer.
func interleavedAVIDuration(b []byte) float64 {
	if len(b) < 88 || string(b[:4]) != "RIFF" || string(b[8:16]) != "AVI LIST" ||
		string(b[20:28]) != "hdrlavih" || binary.LittleEndian.Uint32(b[28:32]) != 56 {
		return 0
	}
	flags := binary.LittleEndian.Uint32(b[44:48])
	if flags&0x100 == 0 || flags&0x20 != 0 {
		return 0
	}
	return float64(binary.LittleEndian.Uint32(b[32:36])) * float64(binary.LittleEndian.Uint32(b[48:52])) / 1e6
}

const (
	streamPrimeBytes    int64 = 64 << 10  // 64 KiB fast startup & container probe block
	streamWarmBytes     int64 = 256 << 10 // 192 KiB second ramp block (64..256 KiB)
	streamSteadyOffset  int64 = 512 << 10 // 256 KiB third ramp block (256..512 KiB)
	streamBlockBytes    int64 = 512 << 10 // 512 KiB steady-state verified block (< NAS 2 MiB limit)
	streamMaxCachedBlks int   = 48        // ~24 MiB verified LRU window shared across Range requests
	streamPrefetchAhead int   = 4         // up to 2 MiB sliding read-ahead window
	streamPrefetchConc  int   = 1         // reserve the second NAS slot for a foreground seek
)

func streamBlockIndex(offset int64) int {
	switch {
	case offset < streamPrimeBytes:
		return 0
	case offset < streamWarmBytes:
		return 1
	case offset < streamSteadyOffset:
		return 2
	default:
		return int(offset/streamBlockBytes) + 2
	}
}

func streamBlockBounds(idx int, totalSize int64) (int64, int64) {
	var start, end int64
	switch idx {
	case 0:
		start, end = 0, streamPrimeBytes
	case 1:
		start, end = streamPrimeBytes, streamWarmBytes
	case 2:
		start, end = streamWarmBytes, streamSteadyOffset
	default:
		start = int64(idx-2) * streamBlockBytes
		end = start + streamBlockBytes
	}
	if end > totalSize {
		end = totalSize
	}
	return start, end
}

func streamBlockCount(totalSize int64) int {
	if totalSize <= 0 {
		return 0
	}
	return streamBlockIndex(totalSize-1) + 1
}

type inflightBlock struct {
	done chan struct{}
	data []byte
	err  error
}

// streamCache shares verified immutable blocks across multiple AVPlayer/VLC
// HTTP Range requests and pipelines sequential read-ahead on a stream-scoped
// context so transient sub-range cancellations do not tear down NAS TLS sockets.
type streamCache struct {
	s           *SyncReader
	v           readVersion
	ctx         context.Context
	prefetchSem chan struct{}

	mu       sync.Mutex
	blocks   map[int][]byte
	order    []int
	inflight map[int]*inflightBlock
}

func newStreamCache(ctx context.Context, s *SyncReader, v readVersion) *streamCache {
	return &streamCache{
		s:           s,
		v:           v,
		ctx:         ctx,
		prefetchSem: make(chan struct{}, streamPrefetchConc),
		blocks:      make(map[int][]byte),
		inflight:    make(map[int]*inflightBlock),
	}
}

func (c *streamCache) primeFirstBlock(ctx context.Context) ([]byte, error) {
	start, end := streamBlockBounds(0, c.v.Size)
	b, err := c.s.fetchVerifiedRange(ctx, c.v, start, end)
	if err != nil {
		return nil, err
	}
	c.mu.Lock()
	c.storeBlockLocked(0, b)
	c.mu.Unlock()
	return b, nil
}

func (c *streamCache) getBlock(callerCtx context.Context, idx int, prefetch bool) ([]byte, error) {
	c.mu.Lock()
	if data, ok := c.blocks[idx]; ok {
		c.touchBlockLocked(idx)
		sequential := idx == 0 || c.hasBlockLocked(idx-1)
		c.mu.Unlock()
		if prefetch {
			c.schedulePrefetch(idx, sequential)
		}
		return data, nil
	}
	sequential := idx == 0 || c.hasBlockLocked(idx-1)
	flight, ok := c.inflight[idx]
	if !ok {
		flight = &inflightBlock{done: make(chan struct{})}
		c.inflight[idx] = flight
		go c.loadBlock(idx, flight, false)
	}
	c.mu.Unlock()
	if prefetch {
		c.schedulePrefetch(idx, sequential)
	}
	select {
	case <-flight.done:
		return flight.data, flight.err
	case <-callerCtx.Done():
		return nil, callerCtx.Err()
	case <-c.ctx.Done():
		return nil, c.ctx.Err()
	}
}

func (c *streamCache) schedulePrefetch(idx int, sequential bool) {
	total := streamBlockCount(c.v.Size)
	ahead := 1
	if idx == 0 {
		ahead = 2
	} else if sequential {
		ahead = streamPrefetchAhead
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.ctx.Err() != nil {
		return
	}
	for step := 1; step <= ahead; step++ {
		target := idx + step
		if target >= total {
			break
		}
		if _, cached := c.blocks[target]; cached {
			continue
		}
		if _, active := c.inflight[target]; active {
			continue
		}
		select {
		case c.prefetchSem <- struct{}{}:
		default:
			return
		}
		flight := &inflightBlock{done: make(chan struct{})}
		c.inflight[target] = flight
		go c.loadBlock(target, flight, true)
	}
}

func isTransientStreamError(err error) bool {
	if err == nil {
		return false
	}
	if failureKind(err) == "network" {
		return true
	}
	msg := err.Error()
	return strings.HasPrefix(msg, "同步服务返回 HTTP 5") ||
		msg == "同步服务返回 HTTP 408" ||
		msg == "同步服务返回 HTTP 429"
}

func (c *streamCache) loadBlock(idx int, flight *inflightBlock, isPrefetch bool) {
	if isPrefetch {
		defer func() { <-c.prefetchSem }()
	}
	if c.ctx.Err() != nil {
		c.finishFlight(idx, flight, nil, c.ctx.Err())
		return
	}
	start, end := streamBlockBounds(idx, c.v.Size)
	var data []byte
	var err error
	for attempt := 0; attempt < 2; attempt++ {
		data, err = c.s.fetchVerifiedRange(c.ctx, c.v, start, end)
		if err == nil || c.ctx.Err() != nil || !isTransientStreamError(err) {
			break
		}
		select {
		case <-time.After(150 * time.Millisecond):
		case <-c.ctx.Done():
		}
	}
	c.finishFlight(idx, flight, data, err)
}

func (c *streamCache) finishFlight(idx int, flight *inflightBlock, data []byte, err error) {
	c.mu.Lock()
	delete(c.inflight, idx)
	if err == nil {
		c.storeBlockLocked(idx, data)
	}
	flight.data, flight.err = data, err
	close(flight.done)
	c.mu.Unlock()
}

func (c *streamCache) hasBlockLocked(idx int) bool {
	_, ok := c.blocks[idx]
	return ok
}

func (c *streamCache) touchBlockLocked(idx int) {
	for i, existing := range c.order {
		if existing == idx {
			c.order = append(c.order[:i], c.order[i+1:]...)
			break
		}
	}
	c.order = append(c.order, idx)
}

func (c *streamCache) storeBlockLocked(idx int, data []byte) {
	if _, exists := c.blocks[idx]; !exists {
		for len(c.blocks) >= streamMaxCachedBlks && len(c.order) > 0 {
			evictPos := 0
			// Keep block 0 resident when possible for zero-cost container re-probes.
			if c.order[0] == 0 && len(c.order) > 1 {
				evictPos = 1
			}
			victim := c.order[evictPos]
			c.order = append(c.order[:evictPos], c.order[evictPos+1:]...)
			delete(c.blocks, victim)
		}
	}
	c.blocks[idx] = data
	c.touchBlockLocked(idx)
}

func (s *SyncReader) fetchVerifiedRange(ctx context.Context, v readVersion, start, end int64) ([]byte, error) {
	if start < 0 || end <= start || end > v.Size {
		return nil, errors.New("invalid range")
	}
	span := fmt.Sprintf("bytes=%d-%d", start, end-1)
	requestCtx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	expire := func() { cancel(context.DeadlineExceeded) }
	const idle = 45 * time.Second
	headerTimer := time.AfterFunc(idle, expire)
	res, err := s.content(requestCtx, v, span)
	headerTimer.Stop()
	if err != nil {
		if cause := context.Cause(requestCtx); cause != nil {
			return nil, requestFailure(cause)
		}
		return nil, err
	}
	expectedLen := end - start
	body := withIdleTimeout(res.Body, idle, expire)
	b, err := io.ReadAll(io.LimitReader(body, expectedLen+1))
	body.Close()
	if cause := context.Cause(requestCtx); cause != nil {
		return nil, requestFailure(cause)
	}
	if err != nil {
		return nil, requestFailure(err)
	}
	sum := sha256.Sum256(b)
	if res.StatusCode != 206 || int64(len(b)) != expectedLen || res.Header.Get("Content-Range") != "bytes "+strings.TrimPrefix(span, "bytes=")+"/"+strconv.FormatInt(v.Size, 10) || res.Header.Get("X-Bindrive-Chunk-SHA256") != hex.EncodeToString(sum[:]) {
		return nil, errors.New("文件分段校验失败")
	}
	return b, nil
}

type versionSeeker struct {
	s        *SyncReader
	ctx      context.Context
	v        readVersion
	cache    *streamCache
	at, base int64
	buf      []byte
}

func (r *versionSeeker) Seek(n int64, whence int) (int64, error) {
	switch whence {
	case io.SeekStart:
	case io.SeekCurrent:
		n += r.at
	case io.SeekEnd:
		n += r.v.Size
	default:
		return 0, errors.New("invalid seek")
	}
	if n < 0 {
		return 0, errors.New("invalid offset")
	}
	r.at = n
	return n, nil
}
func (r *versionSeeker) Read(p []byte) (int, error) {
	if r.at >= r.v.Size {
		return 0, io.EOF
	}
	if r.cache != nil {
		idx := streamBlockIndex(r.at)
		start, _ := streamBlockBounds(idx, r.v.Size)
		block, err := r.cache.getBlock(r.ctx, idx, len(p) > 2)
		if err != nil {
			return 0, err
		}
		offset := r.at - start
		if offset < 0 || offset >= int64(len(block)) {
			return 0, errors.New("invalid cached block offset")
		}
		n := copy(p, block[offset:])
		r.at += int64(n)
		return n, nil
	}
	if r.buf == nil || r.at < r.base || r.at >= r.base+int64(len(r.buf)) {
		if err := r.fill(); err != nil {
			return 0, err
		}
	}
	n := copy(p, r.buf[r.at-r.base:])
	r.at += int64(n)
	return n, nil
}

func (r *versionSeeker) fill() error {
	// Probe headers and seek targets cheaply. Once reads are sequential,
	// amortize cellular round trips over larger, still bounded ranges.
	length := int64(64 << 10)
	if len(r.buf) > 0 && r.at == r.base+int64(len(r.buf)) {
		length = min(int64(1<<20), int64(len(r.buf))*4)
	}
	end := min(r.at+length, r.v.Size)
	b, err := r.s.fetchVerifiedRange(r.ctx, r.v, r.at, end)
	if err != nil {
		return err
	}
	r.base, r.buf = r.at, b
	return nil
}
