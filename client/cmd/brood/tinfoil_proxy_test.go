package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	ehbpprotocol "github.com/tinfoilsh/encrypted-http-body-protocol/protocol"
	tinfoil "github.com/tinfoilsh/tinfoil-go"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) {
	return f(r)
}

func TestTinfoilProxyLocalOnlyGuardRejectsForeignHost(t *testing.T) {
	up := &tinfoilUpstream{
		host: "enclave.example",
		transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     http.Header{"Content-Type": {"application/json"}},
				Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
				Request:    r,
			}, nil
		}),
		verification: func() *tinfoilVerificationSummary {
			return &tinfoilVerificationSummary{Enclave: "enclave.example", Transport: "tls"}
		},
	}

	var draining atomic.Bool
	handler := newTinfoilProxyHandler(newReloadingTinfoilUpstream(up, nil), "127.0.0.1:43210", &draining)

	badReq := httptest.NewRequest(http.MethodGet, "http://evil.example/v1/models", nil)
	badReq.Host = "evil.example:43210"
	badRec := httptest.NewRecorder()
	handler.ServeHTTP(badRec, badReq)
	if badRec.Code != http.StatusForbidden {
		t.Fatalf("foreign Host status = %d, want 403", badRec.Code)
	}

	goodReq := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:43210/verification-document", nil)
	goodReq.Host = "127.0.0.1:43210"
	goodRec := httptest.NewRecorder()
	handler.ServeHTTP(goodRec, goodReq)
	if goodRec.Code != http.StatusOK {
		t.Fatalf("loopback Host status = %d, want 200", goodRec.Code)
	}
	var summary tinfoilVerificationSummary
	if err := json.Unmarshal(goodRec.Body.Bytes(), &summary); err != nil {
		t.Fatalf("decode verification summary: %v", err)
	}
	if summary.Enclave != "enclave.example" || summary.Transport != "tls" {
		t.Fatalf("unexpected verification summary: %+v", summary)
	}
}

func TestTinfoilProxyRejectsRedirectsAndStripsForwardedFor(t *testing.T) {
	var seenHost string
	var seenXFF []string
	up := &tinfoilUpstream{
		host: "router.tinfoil.sh",
		transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			seenHost = r.Host
			seenXFF = r.Header.Values("X-Forwarded-For")
			if r.URL.Path == "/v1/redirect" {
				return &http.Response{
					StatusCode: http.StatusTemporaryRedirect,
					Header:     http.Header{"Location": {"https://attacker.example/steal"}},
					Body:       io.NopCloser(strings.NewReader("")),
					Request:    r,
				}, nil
			}
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     http.Header{"Content-Type": {"application/json"}},
				Body:       io.NopCloser(strings.NewReader(`{"data":[]}`)),
				Request:    r,
			}, nil
		}),
		verification: func() *tinfoilVerificationSummary {
			return &tinfoilVerificationSummary{Enclave: "router.tinfoil.sh", Transport: "tls"}
		},
	}

	var draining atomic.Bool
	handler := newTinfoilProxyHandler(newReloadingTinfoilUpstream(up, nil), "127.0.0.1:43211", &draining)

	okReq := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:43211/v1/models", nil)
	okReq.Host = "127.0.0.1:43211"
	okReq.Header.Set("X-Forwarded-For", "1.2.3.4")
	okRec := httptest.NewRecorder()
	handler.ServeHTTP(okRec, okReq)
	if okRec.Code != http.StatusOK {
		t.Fatalf("proxied /v1/models status = %d, want 200", okRec.Code)
	}
	if seenHost != "router.tinfoil.sh" {
		t.Fatalf("upstream Host = %q, want router.tinfoil.sh", seenHost)
	}
	if len(seenXFF) != 0 {
		t.Fatalf("expected X-Forwarded-For to be stripped, got %v", seenXFF)
	}

	redirReq := httptest.NewRequest(http.MethodPost, "http://127.0.0.1:43211/v1/redirect", strings.NewReader(`{}`))
	redirReq.Host = "127.0.0.1:43211"
	redirRec := httptest.NewRecorder()
	handler.ServeHTTP(redirRec, redirReq)
	if redirRec.Code != http.StatusBadGateway {
		t.Fatalf("upstream 307 redirect status = %d, want 502", redirRec.Code)
	}
}

func TestTinfoilSealedResponseGuardWithholdsUnauthenticatedErrors(t *testing.T) {
	guard := &tinfoilSealedResponseGuard{
		transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			switch r.URL.Path {
			case "/forged":
				return &http.Response{
					StatusCode: http.StatusForbidden,
					Header:     http.Header{"Content-Type": {"text/plain"}},
					Body:       io.NopCloser(strings.NewReader("forged proxy error")),
					Request:    r,
				}, nil
			case "/sealed":
				return &http.Response{
					StatusCode: http.StatusOK,
					Header: http.Header{
						"Content-Type":                   {"application/json"},
						ehbpprotocol.ResponseNonceHeader: {"nonce-123"},
					},
					Body:    io.NopCloser(strings.NewReader(`{"ok":true}`)),
					Request: r,
				}, nil
			default:
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     http.Header{"Content-Type": {"application/json"}},
					Body:       io.NopCloser(strings.NewReader(`{"models":[]}`)),
					Request:    r,
				}, nil
			}
		}),
	}

	// Sealed POST receiving unsealed response must be withheld.
	forgedReq, _ := http.NewRequest(http.MethodPost, "https://router.tinfoil.sh/forged", strings.NewReader(`{"model":"kimi-k3-1-pro"}`))
	forgedResp, err := guard.RoundTrip(forgedReq)
	if err != nil {
		t.Fatalf("forged RoundTrip error: %v", err)
	}
	forgedBody, _ := io.ReadAll(forgedResp.Body)
	forgedResp.Body.Close()
	if forgedResp.StatusCode != http.StatusForbidden {
		t.Fatalf("forged status = %d, want 403", forgedResp.StatusCode)
	}
	if strings.Contains(string(forgedBody), "forged proxy error") {
		t.Fatalf("unauthenticated intermediary body leaked: %s", forgedBody)
	}
	if !strings.Contains(string(forgedBody), tinfoilUnauthenticatedResponseErrType) {
		t.Fatalf("expected withheld error payload, got: %s", forgedBody)
	}

	// Sealed POST with EHBP response nonce passes through untouched.
	sealedReq, _ := http.NewRequest(http.MethodPost, "https://router.tinfoil.sh/sealed", strings.NewReader(`{}`))
	sealedResp, err := guard.RoundTrip(sealedReq)
	if err != nil {
		t.Fatalf("sealed RoundTrip error: %v", err)
	}
	sealedBody, _ := io.ReadAll(sealedResp.Body)
	sealedResp.Body.Close()
	if string(sealedBody) != `{"ok":true}` {
		t.Fatalf("sealed body = %q, want {\"ok\":true}", sealedBody)
	}

	// Bodyless GET passes through untouched.
	getReq, _ := http.NewRequest(http.MethodGet, "https://router.tinfoil.sh/v1/models", nil)
	getResp, err := guard.RoundTrip(getReq)
	if err != nil {
		t.Fatalf("GET RoundTrip error: %v", err)
	}
	getBody, _ := io.ReadAll(getResp.Body)
	getResp.Body.Close()
	if string(getBody) != `{"models":[]}` {
		t.Fatalf("GET body = %q, want {\"models\":[]}", getBody)
	}
}

func TestTinfoilProxyReloadsUpstreamAndReplaysBodyOnFailure(t *testing.T) {
	var firstCalls atomic.Int32
	var secondBody string

	initial := &tinfoilUpstream{
		host: "router-old.tinfoil.sh",
		transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			firstCalls.Add(1)
			return nil, errors.New("tls pin mismatch after rotation")
		}),
		verification: func() *tinfoilVerificationSummary {
			return &tinfoilVerificationSummary{Enclave: "router-old.tinfoil.sh", Transport: "tls"}
		},
	}

	replacement := &tinfoilUpstream{
		host: "router-new.tinfoil.sh",
		transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			data, _ := io.ReadAll(r.Body)
			secondBody = string(data)
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     http.Header{"Content-Type": {"application/json"}},
				Body:       io.NopCloser(strings.NewReader(`{"reloaded":true}`)),
				Request:    r,
			}, nil
		}),
		verification: func() *tinfoilVerificationSummary {
			return &tinfoilVerificationSummary{Enclave: "router-new.tinfoil.sh", Transport: "tls"}
		},
	}

	var buildCalls atomic.Int32
	reloading := newReloadingTinfoilUpstream(initial, func(ctx context.Context) (*tinfoilUpstream, error) {
		buildCalls.Add(1)
		return replacement, nil
	})

	var draining atomic.Bool
	handler := newTinfoilProxyHandler(reloading, "127.0.0.1:43212", &draining)

	payload := `{"model":"kimi-k3-1-pro","messages":[{"role":"user","content":"hi"}]}`
	req := httptest.NewRequest(http.MethodPost, "http://127.0.0.1:43212/v1/chat/completions", strings.NewReader(payload))
	req.Host = "127.0.0.1:43212"
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("status after upstream reload = %d, want 200", rec.Code)
	}
	if firstCalls.Load() != 1 || buildCalls.Load() != 1 {
		t.Fatalf("expected 1 failed attempt and 1 reload, got %d / %d", firstCalls.Load(), buildCalls.Load())
	}
	if secondBody != payload {
		t.Fatalf("replayed body = %q, want %q", secondBody, payload)
	}
	if got := reloading.verification().Enclave; got != "router-new.tinfoil.sh" {
		t.Fatalf("active enclave after reload = %q, want router-new.tinfoil.sh", got)
	}
}

func TestTinfoilProxyValidationAndFailClosedLifecycle(t *testing.T) {
	// Reject non-loopback bind addresses.
	var out, errBuf bytes.Buffer
	code := runTinfoilProxyWithIO(
		[]string{"--bind", "0.0.0.0", "--port", "0"},
		strings.NewReader(""),
		&out, &errBuf,
		nil,
	)
	if code != 2 {
		t.Fatalf("non-loopback bind exit code = %d, want 2", code)
	}

	// Reject --host without --repo/--project/--config.
	out.Reset()
	errBuf.Reset()
	code = runTinfoilProxyWithIO(
		[]string{"--host", "enclave.example"},
		strings.NewReader(""),
		&out, &errBuf,
		nil,
	)
	if code != 2 {
		t.Fatalf("unpinned --host exit code = %d, want 2", code)
	}

	// Fail closed when enclave verification errors.
	out.Reset()
	errBuf.Reset()
	code = runTinfoilProxyWithIO(
		[]string{"--bind", "127.0.0.1", "--port", "0"},
		strings.NewReader(""),
		&out, &errBuf,
		func(ctx context.Context, cfg tinfoilProxyConfig, configBytes []byte, mode tinfoil.Transport) (*tinfoilUpstream, error) {
			return nil, errors.New("sigstore bundle invalid")
		},
	)
	if code != 1 {
		t.Fatalf("failed verification exit code = %d, want 1", code)
	}
	var errMsg tinfoilErrorMessage
	if err := json.Unmarshal(bytes.TrimSpace(out.Bytes()), &errMsg); err != nil {
		t.Fatalf("expected JSON error line on stdout, got %q (%v)", out.String(), err)
	}
	if errMsg.Type != "error" || !strings.Contains(errMsg.Error, "sigstore bundle invalid") {
		t.Fatalf("unexpected error payload: %+v", errMsg)
	}

	// Clean ready handshake + HTTP serve + shutdown on stdin EOF.
	stdinR, stdinW := io.Pipe()
	stdoutR, stdoutW := io.Pipe()
	var stderr bytes.Buffer

	done := make(chan int, 1)
	go func() {
		done <- runTinfoilProxyWithIO(
			[]string{"--bind", "127.0.0.1", "--port", "0", "--shutdown-on-stdin-eof"},
			stdinR,
			stdoutW, &stderr,
			func(ctx context.Context, cfg tinfoilProxyConfig, configBytes []byte, mode tinfoil.Transport) (*tinfoilUpstream, error) {
				return &tinfoilUpstream{
					host: "verified.tinfoil.sh",
					transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
						return &http.Response{
							StatusCode: http.StatusOK,
							Header:     http.Header{"Content-Type": {"application/json"}},
							Body:       io.NopCloser(strings.NewReader(`{"data":[{"id":"kimi-k3-1-pro"}]}`)),
							Request:    r,
						}, nil
					}),
					verification: func() *tinfoilVerificationSummary {
						return &tinfoilVerificationSummary{
							Enclave:    "verified.tinfoil.sh",
							Platform:   "sev-snp",
							ReleaseTag: "v0.0.180",
							Transport:  "tls",
						}
					},
				}, nil
			},
		)
	}()

	line, err := bufio.NewReader(stdoutR).ReadString('\n')
	if err != nil {
		t.Fatalf("read ready line: %v", err)
	}
	var ready tinfoilReadyMessage
	if err := json.Unmarshal([]byte(line), &ready); err != nil {
		t.Fatalf("decode ready line %q: %v", line, err)
	}
	if ready.Type != "ready" || ready.BaseURL == "" || ready.Verification == nil || ready.Verification.Platform != "sev-snp" {
		t.Fatalf("unexpected ready payload: %+v", ready)
	}

	resp, err := http.Get(ready.BaseURL + "/v1/models")
	if err != nil {
		t.Fatalf("GET /v1/models through proxy: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !strings.Contains(string(body), "kimi-k3-1-pro") {
		t.Fatalf("unexpected /v1/models response (%d): %s", resp.StatusCode, body)
	}

	_ = stdinW.Close()
	select {
	case exitCode := <-done:
		if exitCode != 0 {
			t.Fatalf("proxy exit code after stdin EOF = %d, want 0 (stderr=%s)", exitCode, stderr.String())
		}
	case <-time.After(5 * time.Second):
		t.Fatal("proxy did not exit after stdin EOF")
	}
}
