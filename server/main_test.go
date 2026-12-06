package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const testID = "12345678-1234-1234-1234-123456789abc"

func fixture(t *testing.T) (*gateway, string) {
	t.Helper()
	g, e := newGateway(config{APIKey: "test-key", StatePath: filepath.Join(t.TempDir(), "state.json"), DailySeconds: 3600})
	if e != nil {
		t.Fatal(e)
	}
	token := strings.Repeat("a", 64)
	g.data.Devices[digest([]byte(token))] = device{ID: "device"}
	if e = g.saveLocked(); e != nil {
		t.Fatal(e)
	}
	return g, token
}
func request(g *gateway, token, method, path string, body []byte, headers map[string]string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, bytes.NewReader(body))
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	for k, v := range headers {
		r.Header.Set(k, v)
	}
	w := httptest.NewRecorder()
	g.ServeHTTP(w, r)
	return w
}
func submit(g *gateway, token string, pcm []byte, retry string) *httptest.ResponseRecorder {
	return request(g, token, "POST", "/scribe/v1/transcriptions", pcm, map[string]string{"Content-Type": "application/octet-stream", "X-Recording-ID": testID, "X-Language": "en", "X-Retry-ID": retry})
}
func wait(t *testing.T, g *gateway, token string, want int) *httptest.ResponseRecorder {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		w := request(g, token, "GET", "/scribe/v1/transcriptions/"+testID, nil, nil)
		if w.Code != 202 {
			if w.Code != want {
				t.Fatalf("status %d body %s", w.Code, w.Body)
			}
			return w
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("job timed out")
	return nil
}
func TestPairingIsOneUseAndExpires(t *testing.T) {
	g, _ := fixture(t)
	code := strings.Repeat("b", 64)
	g.data.Invites[digest([]byte(code))] = time.Now().Add(time.Minute).Unix()
	body, _ := json.Marshal(map[string]string{"code": code})
	w := request(g, "", "POST", "/scribe/v1/pair", body, nil)
	if w.Code != 200 {
		t.Fatal(w.Code)
	}
	var paired map[string]string
	_ = json.Unmarshal(w.Body.Bytes(), &paired)
	if len(paired["token"]) != 64 {
		t.Fatal("invalid token")
	}
	if request(g, "", "POST", "/scribe/v1/pair", body, nil).Code != 401 {
		t.Fatal("reused invitation")
	}
	g.data.Invites[digest([]byte(code))] = time.Now().Add(-time.Minute).Unix()
	if request(g, "", "POST", "/scribe/v1/pair", body, nil).Code != 401 {
		t.Fatal("expired invitation")
	}
}

func registrationRequest(g *gateway, token, login string) *httptest.ResponseRecorder {
	body, _ := json.Marshal(map[string]string{"token": token})
	r := httptest.NewRequest("POST", "/scribe/v1/register", bytes.NewReader(body))
	r.RemoteAddr = "127.0.0.1:12345"
	r.Header.Set("Tailscale-User-Login", login)
	r.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	g.serveRegistration(w, r)
	return w
}

func TestPrivateRegistrationIsDurableIdempotentAndRevocable(t *testing.T) {
	g, _ := fixture(t)
	g.cfg.RegistrationLogin = "owner@example.com"
	token := strings.Repeat("b", 64)
	first := registrationRequest(g, token, g.cfg.RegistrationLogin)
	if first.Code != 200 {
		t.Fatal(first.Code)
	}
	if len(g.data.Devices) != 2 {
		t.Fatal("device not registered")
	}
	if registrationRequest(g, token, g.cfg.RegistrationLogin).Body.String() != first.Body.String() {
		t.Fatal("retry changed the credential")
	}
	loaded, err := newGateway(g.cfg)
	if err != nil {
		t.Fatal(err)
	}
	if registrationRequest(loaded, token, g.cfg.RegistrationLogin).Body.String() != first.Body.String() || len(loaded.data.Devices) != 2 {
		t.Fatal("restart lost idempotent registration")
	}
	if request(loaded, token, "GET", "/scribe/v1/transcriptions/"+testID, nil, nil).Code != 404 {
		t.Fatal("registration did not authorize the regular API")
	}
	if request(loaded, token, "DELETE", "/scribe/v1/device", nil, nil).Code != 204 {
		t.Fatal("could not revoke registration")
	}
	if request(loaded, token, "GET", "/scribe/v1/transcriptions/"+testID, nil, nil).Code != 401 {
		t.Fatal("revoked credential still works")
	}
	if len(loaded.data.Jobs) != 0 || len(loaded.data.Usage) != 0 {
		t.Fatal("registration dispatched paid work")
	}
}

func TestRegistrationRejectsUntrustedRequestsAndPublicRoute(t *testing.T) {
	g, _ := fixture(t)
	g.cfg.RegistrationLogin = "owner@example.com"
	token := strings.Repeat("b", 64)
	for _, login := range []string{"", "guest@example.com"} {
		if registrationRequest(g, token, login).Code != 403 {
			t.Fatal("untrusted identity accepted")
		}
	}
	body, _ := json.Marshal(map[string]string{"token": token})
	for _, kind := range []string{"remote", "origin", "duplicate identity", "form", "preflight"} {
		r := httptest.NewRequest("POST", "/scribe/v1/register", bytes.NewReader(body))
		r.RemoteAddr = "127.0.0.1:12345"
		r.Header.Set("Tailscale-User-Login", g.cfg.RegistrationLogin)
		r.Header.Set("Content-Type", "application/json")
		switch kind {
		case "remote":
			r.RemoteAddr = "100.100.100.100:12345"
		case "origin":
			r.Header.Set("Origin", "https://untrusted.example")
		case "duplicate identity":
			r.Header.Add("Tailscale-User-Login", g.cfg.RegistrationLogin)
		case "form":
			r.Header.Set("Content-Type", "text/plain")
		case "preflight":
			r.Method = "OPTIONS"
		}
		w := httptest.NewRecorder()
		g.serveRegistration(w, r)
		if w.Code < 400 {
			t.Fatal("accepted", kind)
		}
	}
	for _, invalid := range []string{"", "short", strings.Repeat("z", 64), strings.Repeat("b", 400)} {
		if registrationRequest(g, invalid, g.cfg.RegistrationLogin).Code != 400 {
			t.Fatal("invalid token accepted")
		}
	}
	if request(g, "", "POST", "/scribe/v1/register", body, map[string]string{
		"Tailscale-User-Login": g.cfg.RegistrationLogin, "Content-Type": "application/json",
	}).Code != 401 {
		t.Fatal("main/public listener exposed registration")
	}
	if len(g.data.Devices) != 1 {
		t.Fatal("untrusted request created a credential")
	}
}

func TestRegistrationRollsBackStorageFailureAndEnforcesLimit(t *testing.T) {
	g, _ := fixture(t)
	g.cfg.RegistrationLogin = "owner@example.com"
	path := g.cfg.StatePath
	g.cfg.StatePath = filepath.Dir(path) // Renaming a file over a directory must fail.
	if registrationRequest(g, strings.Repeat("b", 64), g.cfg.RegistrationLogin).Code != 503 || len(g.data.Devices) != 1 {
		t.Fatal("failed persistence left a live credential")
	}
	g.cfg.StatePath = path
	g.pairWindow = time.Now()
	g.pairAttempts = 100
	if registrationRequest(g, strings.Repeat("b", 64), g.cfg.RegistrationLogin).Code != 429 {
		t.Fatal("registration rate limit ignored")
	}
	// Recovery of an already registered token is read-only and still succeeds.
	if registrationRequest(g, strings.Repeat("a", 64), g.cfg.RegistrationLogin).Code != 200 {
		t.Fatal("rate limit blocked idempotent recovery")
	}
}
func TestRejectsUnauthenticatedAndInvalidAudioBeforeProvider(t *testing.T) {
	g, token := fixture(t)
	for _, p := range [][]byte{nil, make([]byte, 3199), make([]byte, maxPCM+2)} {
		if submit(g, token, p, "").Code != 400 {
			t.Fatal("accepted invalid audio")
		}
	}
	if submit(g, "", make([]byte, 3200), "").Code != 401 {
		t.Fatal("missing auth accepted")
	}
	if len(g.data.Jobs) != 0 {
		t.Fatal("invalid request charged")
	}
}
func TestOneProviderCallAndPersistentRecovery(t *testing.T) {
	g, token := fixture(t)
	var calls atomic.Int32
	gate := make(chan struct{})
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.Header.Get("Authorization") != "Bearer test-key" {
			t.Error("missing provider auth")
		}
		if e := r.ParseMultipartForm(3 << 20); e != nil {
			t.Error(e)
		}
		if r.FormValue("model") != model || r.FormValue("languages[]") != "en" || r.FormValue("language") != "" {
			t.Error("wrong model/language contract")
		}
		f, _, e := r.FormFile("file")
		if e != nil {
			t.Error(e)
			return
		}
		defer f.Close()
		audio, _ := io.ReadAll(f)
		if string(audio[:4]) != "RIFF" || binary.LittleEndian.Uint32(audio[24:28]) != 16000 || len(audio) != 32044 {
			t.Error("invalid WAV")
		}
		<-gate
		_, _ = io.WriteString(w, `{"text":"Known transcript"}`)
	}))
	defer up.Close()
	g.upstream = up.URL
	pcm := make([]byte, 32000)
	if submit(g, token, pcm, "").Code != 202 {
		t.Fatal("not accepted")
	}
	if submit(g, token, pcm, "").Code != 202 {
		t.Fatal("duplicate not pending")
	}
	close(gate)
	w := wait(t, g, token, 200)
	if !strings.Contains(w.Body.String(), "Known transcript") {
		t.Fatal("text missing")
	}
	if calls.Load() != 1 {
		t.Fatal("duplicate paid request")
	}
	if submit(g, token, pcm, "87654321-1234-1234-1234-123456789abc").Code != 200 {
		t.Fatal("completed retry not cached")
	}
	g2, e := newGateway(g.cfg)
	if e != nil {
		t.Fatal(e)
	}
	if submit(g2, token, pcm, "").Code != 200 {
		t.Fatal("lost result across restart")
	}
	pcm[0] = 1
	if submit(g, token, pcm, "").Code != 409 {
		t.Fatal("same ID different audio accepted")
	}
}
func TestFailedRequestRequiresDistinctExplicitRetry(t *testing.T) {
	g, token := fixture(t)
	var calls atomic.Int32
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.WriteHeader(500)
		_, _ = io.WriteString(w, "sensitive upstream body")
	}))
	defer up.Close()
	g.upstream = up.URL
	pcm := make([]byte, 32000)
	submit(g, token, pcm, "")
	w := wait(t, g, token, 502)
	if strings.Contains(w.Body.String(), "sensitive") {
		t.Fatal("provider body leaked")
	}
	submit(g, token, pcm, "")
	if calls.Load() != 1 {
		t.Fatal("automatic retry")
	}
	retry := "87654321-1234-1234-1234-123456789abc"
	if submit(g, token, pcm, retry).Code != 202 {
		t.Fatal("explicit retry rejected")
	}
	wait(t, g, token, 502)
	if submit(g, token, pcm, retry).Code != 502 {
		t.Fatal("replayed retry accepted")
	}
	if calls.Load() != 2 {
		t.Fatal("retry charged twice")
	}
}
func TestBudgetReservationAndCrashRecovery(t *testing.T) {
	g, token := fixture(t)
	g.data.Usage[time.Now().UTC().Format("2006-01-02")] = g.cfg.DailySeconds
	if submit(g, token, make([]byte, 32000), "").Code != 429 {
		t.Fatal("budget bypass")
	}
	g.data.Jobs["device:"+testID] = job{Device: "device", Digest: digest(make([]byte, 32000)), Language: "en", Status: "processing", Created: time.Now().Unix(), Attempts: 1}
	if e := g.saveLocked(); e != nil {
		t.Fatal(e)
	}
	g2, e := newGateway(g.cfg)
	if e != nil {
		t.Fatal(e)
	}
	w := request(g2, token, "GET", "/scribe/v1/transcriptions/"+testID, nil, nil)
	if w.Code != 502 || !strings.Contains(w.Body.String(), "interrupted") {
		t.Fatal("crash should require explicit retry")
	}
}
func TestExpiryAndDeviceIsolation(t *testing.T) {
	g, token := fixture(t)
	g.data.Jobs["device:"+testID] = job{Device: "device", Digest: digest(make([]byte, 32000)), Language: "en", Status: "completed", Text: "private", Created: time.Now().Add(-25 * time.Hour).Unix()}
	if submit(g, token, make([]byte, 32000), "").Code != 410 {
		t.Fatal("expired recording resubmitted")
	}
	if g.data.Jobs["device:"+testID].Text != "" {
		t.Fatal("expired transcript retained")
	}
	other := strings.Repeat("c", 64)
	g.data.Devices[digest([]byte(other))] = device{ID: "other"}
	if request(g, other, "GET", "/scribe/v1/transcriptions/"+testID, nil, nil).Code != 404 {
		t.Fatal("cross-device access")
	}
}

func TestDisconnectRevokesOnlyThatDevice(t *testing.T) {
	g, token := fixture(t)
	if request(g, token, "DELETE", "/scribe/v1/device", nil, nil).Code != 204 {
		t.Fatal("disconnect failed")
	}
	if submit(g, token, make([]byte, 32000), "").Code != 401 {
		t.Fatal("revoked token still valid")
	}
	g2, e := newGateway(g.cfg)
	if e != nil {
		t.Fatal(e)
	}
	if submit(g2, token, make([]byte, 32000), "").Code != 401 {
		t.Fatal("revocation not durable")
	}
}
