package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	ehbpprotocol "github.com/tinfoilsh/encrypted-http-body-protocol/protocol"
	tinfoil "github.com/tinfoilsh/tinfoil-go"
	"github.com/tinfoilsh/tinfoil-go/verify"
	"github.com/tinfoilsh/tinfoil-go/verify/measurement"
)

const (
	tinfoilVerificationPath                = "/verification-document"
	tinfoilHealthzPath                     = "/healthz"
	tinfoilMaxReplayableBodySize           = 32 << 20 // 32 MiB
	tinfoilUnauthenticatedResponseErrType  = "tinfoil_proxy_unauthenticated_response"
	tinfoilShutdownTimeout                 = 5 * time.Second
)

type tinfoilProxyConfig struct {
	bind               string
	port               int
	transport          string
	host               string
	repo               string
	project            string
	configPath         string
	cacheSecret        string
	shutdownOnStdinEOF bool
}

type tinfoilVerificationSummary struct {
	Enclave           string `json:"enclave"`
	Repo              string `json:"repo,omitempty"`
	Project           string `json:"project,omitempty"`
	ReleaseTag        string `json:"release_tag,omitempty"`
	ReleaseDigest     string `json:"release_digest,omitempty"`
	Platform          string `json:"platform,omitempty"`
	TLSKeyFingerprint string `json:"tls_key_fingerprint,omitempty"`
	Transport         string `json:"transport"`
	VerifiedAt        string `json:"verified_at,omitempty"`
	ExpiresAt         string `json:"expires_at,omitempty"`
}

type tinfoilReadyMessage struct {
	Type         string                      `json:"type"`
	Listen       string                      `json:"listen"`
	BaseURL      string                      `json:"base_url"`
	Transport    string                      `json:"transport"`
	Verification *tinfoilVerificationSummary `json:"verification,omitempty"`
}

type tinfoilErrorMessage struct {
	Type  string `json:"type"`
	Error string `json:"error"`
}

type tinfoilUpstream struct {
	host         string
	transport    http.RoundTripper
	verification func() *tinfoilVerificationSummary
}

func runTinfoilProxy(args []string, stdout, stderr io.Writer) int {
	return runTinfoilProxyWithIO(args, os.Stdin, stdout, stderr, buildTinfoilUpstream)
}

func runTinfoilProxyWithIO(
	args []string,
	stdin io.Reader,
	stdout, stderr io.Writer,
	builder func(context.Context, tinfoilProxyConfig, []byte, tinfoil.Transport) (*tinfoilUpstream, error),
) int {
	cfg, err := parseTinfoilProxyArgs(args)
	if err != nil {
		emitTinfoilError(stdout, stderr, err)
		return 2
	}

	mode, transportName, err := resolveTinfoilTransportMode(cfg.transport)
	if err != nil {
		emitTinfoilError(stdout, stderr, err)
		return 2
	}

	configBytes, err := loadTinfoilEnclaveConfig(cfg)
	if err != nil {
		emitTinfoilError(stdout, stderr, err)
		return 2
	}

	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer cancel()

	if cfg.shutdownOnStdinEOF && stdin != nil {
		go func() {
			_, _ = io.Copy(io.Discard, stdin)
			cancel()
		}()
	}

	initial, err := builder(ctx, cfg, configBytes, mode)
	if err != nil {
		emitTinfoilError(stdout, stderr, fmt.Errorf("enclave verification failed: %w", err))
		return 1
	}

	listenAddr := net.JoinHostPort(cfg.bind, strconv.Itoa(cfg.port))
	listener, err := net.Listen("tcp", listenAddr)
	if err != nil {
		emitTinfoilError(stdout, stderr, fmt.Errorf("failed to listen on %s: %w", listenAddr, err))
		return 1
	}
	defer listener.Close()

	reloading := newReloadingTinfoilUpstream(initial, func(reloadCtx context.Context) (*tinfoilUpstream, error) {
		return builder(reloadCtx, cfg, configBytes, mode)
	})

	var draining atomic.Bool
	handler := newTinfoilProxyHandler(reloading, listener.Addr().String(), &draining)
	server := &http.Server{
		Handler:           handler,
		ReadHeaderTimeout: 30 * time.Second,
	}

	ready := tinfoilReadyMessage{
		Type:         "ready",
		Listen:       listener.Addr().String(),
		BaseURL:      "http://" + listener.Addr().String(),
		Transport:    transportName,
		Verification: reloading.verification(),
	}
	if err := writeTinfoilJSONLine(stdout, ready); err != nil {
		fmt.Fprintf(stderr, "brood tinfoil-proxy: failed to emit ready message: %v\n", err)
		return 1
	}

	errCh := make(chan error, 1)
	go func() {
		errCh <- server.Serve(listener)
	}()

	select {
	case <-ctx.Done():
		draining.Store(true)
		shutdownCtx, shutdownCancel := context.WithTimeout(context.Background(), tinfoilShutdownTimeout)
		defer shutdownCancel()
		_ = server.Shutdown(shutdownCtx)
		return 0
	case serveErr := <-errCh:
		if serveErr != nil && !errors.Is(serveErr, http.ErrServerClosed) {
			fmt.Fprintf(stderr, "brood tinfoil-proxy: server error: %v\n", serveErr)
			return 1
		}
		return 0
	}
}

func parseTinfoilProxyArgs(args []string) (tinfoilProxyConfig, error) {
	cfg := tinfoilProxyConfig{
		bind:        "127.0.0.1",
		port:        0,
		transport:   strings.TrimSpace(os.Getenv("TINFOIL_TRANSPORT")),
		host:        strings.TrimSpace(os.Getenv("TINFOIL_ENCLAVE_HOST")),
		repo:        strings.TrimSpace(os.Getenv("TINFOIL_ENCLAVE_REPO")),
		project:     strings.TrimSpace(os.Getenv("TINFOIL_ENCLAVE_PROJECT")),
		configPath:  strings.TrimSpace(os.Getenv("TINFOIL_ENCLAVE_CONFIG")),
		cacheSecret: strings.TrimSpace(os.Getenv("TINFOIL_CACHE_SECRET")),
	}
	if cfg.transport == "" {
		cfg.transport = "tls"
	}

	fs := flag.NewFlagSet("__tinfoil_proxy", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	fs.StringVar(&cfg.bind, "bind", cfg.bind, "loopback address to bind")
	fs.IntVar(&cfg.port, "port", cfg.port, "port to listen on (0 for ephemeral)")
	fs.StringVar(&cfg.transport, "transport", cfg.transport, "transport mode: tls or ehbp")
	fs.StringVar(&cfg.host, "host", cfg.host, "pin a specific enclave hostname")
	fs.StringVar(&cfg.repo, "repo", cfg.repo, "pin a specific GitHub config repo")
	fs.StringVar(&cfg.project, "project", cfg.project, "pin a specific config registry project")
	fs.StringVar(&cfg.configPath, "config", cfg.configPath, "path to pinned JSON enclave config")
	fs.StringVar(&cfg.cacheSecret, "cache-secret", cfg.cacheSecret, "opaque secret scoping prompt caching")
	fs.BoolVar(&cfg.shutdownOnStdinEOF, "shutdown-on-stdin-eof", false, "shut down when stdin reaches EOF")

	if err := fs.Parse(args); err != nil {
		return tinfoilProxyConfig{}, err
	}
	if fs.NArg() > 0 {
		return tinfoilProxyConfig{}, fmt.Errorf("unexpected arguments: %v", fs.Args())
	}
	if cfg.port < 0 || cfg.port > 65535 {
		return tinfoilProxyConfig{}, fmt.Errorf("invalid port %d", cfg.port)
	}
	if !isLoopbackBind(cfg.bind) {
		return tinfoilProxyConfig{}, fmt.Errorf("refusing to bind non-loopback address %q", cfg.bind)
	}
	return cfg, nil
}

func isLoopbackBind(host string) bool {
	trimmed := strings.TrimSpace(strings.Trim(host, "[]"))
	if trimmed == "localhost" {
		return true
	}
	ip := net.ParseIP(trimmed)
	return ip != nil && ip.IsLoopback()
}

func resolveTinfoilTransportMode(value string) (tinfoil.Transport, string, error) {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "", "tls":
		return tinfoil.TLS{}, "tls", nil
	case "ehbp":
		return tinfoil.EHBP{}, "ehbp", nil
	default:
		return nil, "", fmt.Errorf("unsupported transport %q (expected tls or ehbp)", value)
	}
}

func loadTinfoilEnclaveConfig(cfg tinfoilProxyConfig) ([]byte, error) {
	hasPin := cfg.repo != "" || cfg.project != ""
	hasConfig := cfg.configPath != ""
	if hasConfig {
		if cfg.host == "" {
			return nil, errors.New("--config requires --host")
		}
		if hasPin {
			return nil, errors.New("--config cannot be combined with --repo or --project")
		}
		data, err := os.ReadFile(cfg.configPath)
		if err != nil {
			return nil, fmt.Errorf("read enclave config %q: %w", cfg.configPath, err)
		}
		if len(bytes.TrimSpace(data)) == 0 {
			return nil, fmt.Errorf("enclave config %q is empty", cfg.configPath)
		}
		return data, nil
	}
	if cfg.host != "" && !hasPin {
		return nil, errors.New("--host requires --repo, --project, or --config")
	}
	if cfg.host == "" && hasPin {
		return nil, errors.New("--repo or --project requires --host")
	}
	return nil, nil
}

func tinfoilEnclaveTrust(cfg tinfoilProxyConfig, configBytes []byte) tinfoil.Trust {
	if configBytes != nil {
		return tinfoil.EmbeddedConfig{Bytes: configBytes}
	}
	switch {
	case cfg.repo != "" && cfg.project != "":
		return tinfoil.EitherPin{Repo: cfg.repo, Project: cfg.project}
	case cfg.project != "":
		return tinfoil.ProjectPin{Project: cfg.project}
	default:
		return tinfoil.RepoPin{Repo: cfg.repo}
	}
}

func buildTinfoilUpstream(
	ctx context.Context,
	cfg tinfoilProxyConfig,
	configBytes []byte,
	mode tinfoil.Transport,
) (*tinfoilUpstream, error) {
	_, transportName, _ := resolveTinfoilTransportMode(cfg.transport)

	if cfg.host != "" {
		trust := tinfoilEnclaveTrust(cfg, configBytes)
		client, err := tinfoil.NewEnclaveHTTPClient(ctx, cfg.host, trust, &tinfoil.EnclaveOptions{
			Transport: mode,
		})
		if err != nil {
			return nil, err
		}
		rt := client.Transport
		if cfg.cacheSecret != "" {
			rt = tinfoil.NewCacheSecretTransport(rt, cfg.cacheSecret)
		}
		host := client.Enclave()
		return &tinfoilUpstream{
			host:      host,
			transport: wrapTinfoilUpstreamTransport(rt, mode),
			verification: func() *tinfoilVerificationSummary {
				return newTinfoilVerificationSummary(host, transportName, client.CurrentVerification())
			},
		}, nil
	}

	client, err := tinfoil.NewRouterHTTPClient(ctx, &tinfoil.RouterOptions{
		Transport:       mode,
		UserCacheSecret: cfg.cacheSecret,
	})
	if err != nil {
		return nil, err
	}
	host := client.Enclave()
	return &tinfoilUpstream{
		host:      host,
		transport: wrapTinfoilUpstreamTransport(client.Transport, mode),
		verification: func() *tinfoilVerificationSummary {
			return newTinfoilVerificationSummary(host, transportName, client.CurrentVerification())
		},
	}, nil
}

func wrapTinfoilUpstreamTransport(rt http.RoundTripper, mode tinfoil.Transport) http.RoundTripper {
	if _, isEHBP := mode.(tinfoil.EHBP); isEHBP {
		return &tinfoilSealedResponseGuard{transport: rt}
	}
	return rt
}

func newTinfoilVerificationSummary(enclave, transportName string, report *verify.VerificationReport) *tinfoilVerificationSummary {
	if report == nil || report.VerifiedFacts == nil {
		return nil
	}
	facts := report.VerifiedFacts
	fingerprint, _ := facts.TLSPublicKeyFP()
	config, _ := facts.Config()
	return &tinfoilVerificationSummary{
		Enclave:           enclave,
		Repo:              facts.ConfigRepo(),
		Project:           config.Name,
		ReleaseTag:        facts.CodeTag(),
		ReleaseDigest:     facts.CodeDigest(),
		Platform:          tinfoilPlatformName(facts.EnclaveMeasurement()),
		TLSKeyFingerprint: fingerprint,
		Transport:         transportName,
		VerifiedAt:        report.Metadata.VerifiedAt.UTC().Format(time.RFC3339Nano),
		ExpiresAt:         facts.FreshnessExpiresAt().UTC().Format(time.RFC3339Nano),
	}
}

func tinfoilPlatformName(measured measurement.Measurement) string {
	switch measured.(type) {
	case measurement.SEVSNP:
		return "sev-snp"
	case measurement.TDX:
		return "tdx"
	default:
		return ""
	}
}

// tinfoilSealedResponseGuard withholds non-sealed responses to sealed EHBP
// requests so an intermediary cannot forge plaintext error payloads.
type tinfoilSealedResponseGuard struct {
	transport http.RoundTripper
}

func (g *tinfoilSealedResponseGuard) RoundTrip(req *http.Request) (*http.Response, error) {
	sealed := req.Body != nil && req.Body != http.NoBody
	resp, err := g.transport.RoundTrip(req)
	if err != nil || !sealed || resp.Header.Get(ehbpprotocol.ResponseNonceHeader) != "" {
		return resp, err
	}
	resp.Body.Close()
	return tinfoilUnauthenticatedResponse(req, resp.StatusCode), nil
}

func tinfoilUnauthenticatedResponse(req *http.Request, status int) *http.Response {
	var payload struct {
		Error struct {
			Message string `json:"message"`
			Type    string `json:"type"`
		} `json:"error"`
	}
	payload.Error.Message = fmt.Sprintf(
		"an intermediary answered with status %d before the request reached the verified enclave; its response was withheld",
		status,
	)
	payload.Error.Type = tinfoilUnauthenticatedResponseErrType
	body, _ := json.Marshal(payload)
	return &http.Response{
		Status:     strconv.Itoa(status) + " " + http.StatusText(status),
		StatusCode: status,
		Proto:      "HTTP/1.1",
		ProtoMajor: 1,
		ProtoMinor: 1,
		Header: http.Header{
			"Content-Type":   {"application/json"},
			"Content-Length": {strconv.Itoa(len(body))},
		},
		Body:          io.NopCloser(bytes.NewReader(body)),
		ContentLength: int64(len(body)),
		Request:       req,
	}
}

// tinfoilReplayableBodyTransport buffers request bodies up to
// tinfoilMaxReplayableBodySize so upstream retries after key rotation or
// router reselection can replay the body.
type tinfoilReplayableBodyTransport struct {
	transport http.RoundTripper
}

func (t *tinfoilReplayableBodyTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.Body == nil || req.Body == http.NoBody || req.GetBody != nil ||
		req.ContentLength <= 0 || req.ContentLength > tinfoilMaxReplayableBodySize {
		return t.transport.RoundTrip(req)
	}
	body, err := io.ReadAll(req.Body)
	req.Body.Close()
	if err != nil {
		return nil, err
	}
	out := req.Clone(req.Context())
	out.Body = io.NopCloser(bytes.NewReader(body))
	out.GetBody = func() (io.ReadCloser, error) {
		return io.NopCloser(bytes.NewReader(body)), nil
	}
	return t.transport.RoundTrip(out)
}

type reloadingTinfoilUpstream struct {
	mu      sync.RWMutex
	current *tinfoilUpstream

	reloadMu  sync.Mutex
	reloading bool
	reloadCh  chan struct{}
	reloadErr error
	build     func(context.Context) (*tinfoilUpstream, error)
}

func newReloadingTinfoilUpstream(
	initial *tinfoilUpstream,
	build func(context.Context) (*tinfoilUpstream, error),
) *reloadingTinfoilUpstream {
	return &reloadingTinfoilUpstream{
		current: initial,
		build:   build,
	}
}

func (r *reloadingTinfoilUpstream) get() *tinfoilUpstream {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.current
}

func (r *reloadingTinfoilUpstream) verification() *tinfoilVerificationSummary {
	u := r.get()
	if u == nil || u.verification == nil {
		return nil
	}
	return u.verification()
}

func (r *reloadingTinfoilUpstream) RoundTrip(req *http.Request) (*http.Response, error) {
	u := r.get()
	resp, err := u.transport.RoundTrip(req)
	if err == nil || req.Context().Err() != nil || r.build == nil {
		return resp, err
	}

	// On transport failure, re-verify / re-discover a healthy router enclave.
	next, reloadErr := r.reload(req.Context(), u)
	if reloadErr != nil {
		return nil, err
	}

	retryReq, ok := replayableTinfoilRequest(req, next.host)
	if !ok {
		return nil, err
	}
	return next.transport.RoundTrip(retryReq)
}

func (r *reloadingTinfoilUpstream) reload(ctx context.Context, failed *tinfoilUpstream) (*tinfoilUpstream, error) {
	r.reloadMu.Lock()
	if cur := r.get(); cur != failed {
		r.reloadMu.Unlock()
		return cur, nil
	}
	if r.reloading {
		ch := r.reloadCh
		r.reloadMu.Unlock()
		select {
		case <-ch:
			r.reloadMu.Lock()
			err := r.reloadErr
			r.reloadMu.Unlock()
			return r.get(), err
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}

	r.reloading = true
	ch := make(chan struct{})
	r.reloadCh = ch
	r.reloadMu.Unlock()

	next, err := r.build(ctx)

	r.reloadMu.Lock()
	if err == nil && next != nil {
		r.mu.Lock()
		r.current = next
		r.mu.Unlock()
	}
	r.reloadErr = err
	r.reloading = false
	close(ch)
	r.reloadMu.Unlock()

	return next, err
}

func replayableTinfoilRequest(req *http.Request, host string) (*http.Request, bool) {
	hasBody := req.Body != nil && req.Body != http.NoBody
	if hasBody && req.GetBody == nil {
		return nil, false
	}
	out := req.Clone(req.Context())
	out.URL.Host = host
	out.Host = host
	if hasBody {
		body, err := req.GetBody()
		if err != nil {
			return nil, false
		}
		out.Body = body
	}
	return out, true
}

func newTinfoilProxyHandler(reloading *reloadingTinfoilUpstream, listenAddr string, draining *atomic.Bool) http.Handler {
	proxy := &httputil.ReverseProxy{
		FlushInterval: -1,
		Director: func(req *http.Request) {
			req.URL.Scheme = "https"
			host := reloading.get().host
			req.URL.Host = host
			req.Host = host
			if _, ok := req.Header["User-Agent"]; !ok {
				req.Header.Set("User-Agent", "")
			}
			// Never leak local client address or forward untrusted X-Forwarded-For.
			req.Header["X-Forwarded-For"] = nil
		},
		Transport: &tinfoilReplayableBodyTransport{transport: reloading},
		ModifyResponse: func(resp *http.Response) error {
			// Reject 3xx redirects so a local client cannot be redirected off
			// the verified enclave path.
			if resp.StatusCode >= http.StatusMultipleChoices && resp.StatusCode < http.StatusBadRequest {
				return fmt.Errorf("upstream redirects are not allowed (status %d)", resp.StatusCode)
			}
			return nil
		},
	}

	mux := http.NewServeMux()
	mux.HandleFunc(tinfoilVerificationPath, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		summary := reloading.verification()
		if summary == nil {
			http.Error(w, "enclave not verified", http.StatusServiceUnavailable)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(summary)
	})
	mux.HandleFunc(tinfoilHealthzPath, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		summary := reloading.verification()
		if (draining != nil && draining.Load()) || summary == nil {
			http.Error(w, "not ready", http.StatusServiceUnavailable)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]string{
			"status":  "ok",
			"enclave": summary.Enclave,
		})
	})
	mux.Handle("/", proxy)

	return tinfoilLocalOnlyGuard(listenAddr, mux)
}

func tinfoilLocalOnlyGuard(listenAddr string, next http.Handler) http.Handler {
	allowed := tinfoilAllowedHosts(listenAddr)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host := strings.ToLower(strings.TrimSpace(r.Host))
		if _, ok := allowed[host]; !ok {
			http.Error(w, "forbidden host", http.StatusForbidden)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func tinfoilAllowedHosts(listenAddr string) map[string]struct{} {
	allowed := make(map[string]struct{})
	host, port, err := net.SplitHostPort(listenAddr)
	if err != nil {
		return allowed
	}
	candidates := []string{"127.0.0.1", "localhost", "::1"}
	if host != "" {
		candidates = append(candidates, strings.Trim(host, "[]"))
	}
	for _, h := range candidates {
		lower := strings.ToLower(h)
		allowed[strings.ToLower(net.JoinHostPort(lower, port))] = struct{}{}
		if strings.Contains(lower, ":") {
			allowed["["+lower+"]"] = struct{}{}
		} else {
			allowed[lower] = struct{}{}
		}
	}
	return allowed
}

func writeTinfoilJSONLine(w io.Writer, v any) error {
	if w == nil {
		return nil
	}
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintf(w, "%s\n", data)
	return err
}

func emitTinfoilError(stdout, stderr io.Writer, err error) {
	if stderr != nil {
		fmt.Fprintf(stderr, "brood tinfoil-proxy: %v\n", err)
	}
	_ = writeTinfoilJSONLine(stdout, tinfoilErrorMessage{
		Type:  "error",
		Error: err.Error(),
	})
}
