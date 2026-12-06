// Scribe's private transcription gateway. OpenAI credentials never leave this service.
package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"mime/multipart"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

const maxPCM = 16000 * 2 * 60
const model = "gpt-transcribe"

var uuidRE = regexp.MustCompile(`^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$`)
var languageRE = regexp.MustCompile(`^[a-z]{2,3}$`)

type config struct {
	APIKey             string `json:"openai_api_key"`
	Listen             string `json:"listen"`
	StatePath          string `json:"state_path"`
	DailySeconds       int    `json:"daily_seconds"`
	RegistrationListen string `json:"registration_listen,omitempty"`
	RegistrationLogin  string `json:"registration_login,omitempty"`
}
type device struct {
	ID      string `json:"id"`
	Created int64  `json:"created"`
}
type job struct {
	Device   string `json:"device"`
	Digest   string `json:"digest"`
	Language string `json:"language"`
	Status   string `json:"status"`
	Text     string `json:"text,omitempty"`
	Error    string `json:"error,omitempty"`
	Created  int64  `json:"created"`
	Attempts int    `json:"attempts"`
	RetryID  string `json:"retry_id,omitempty"`
}
type state struct {
	Devices map[string]device `json:"devices"`
	Invites map[string]int64  `json:"invites"`
	Jobs    map[string]job    `json:"jobs"`
	Usage   map[string]int    `json:"usage"`
}
type gateway struct {
	mu           sync.Mutex
	cfg          config
	data         state
	client       *http.Client
	upstream     string
	active       int
	pairWindow   time.Time
	pairAttempts int
}

func digest(s []byte) string { h := sha256.Sum256(s); return hex.EncodeToString(h[:]) }
func secret() string {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		panic("random source unavailable")
	}
	return hex.EncodeToString(b)
}
func newGateway(c config) (*gateway, error) {
	g := &gateway{cfg: c, client: &http.Client{Timeout: 100 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}, upstream: "https://api.openai.com/v1/audio/transcriptions"}
	g.data = state{Devices: map[string]device{}, Invites: map[string]int64{}, Jobs: map[string]job{}, Usage: map[string]int{}}
	b, e := os.ReadFile(c.StatePath)
	if e == nil {
		if e = json.Unmarshal(b, &g.data); e != nil {
			return nil, errors.New("invalid state file")
		}
	} else if !os.IsNotExist(e) {
		return nil, e
	}
	if g.data.Devices == nil || g.data.Invites == nil || g.data.Jobs == nil || g.data.Usage == nil {
		return nil, errors.New("incomplete state file")
	}
	for id, j := range g.data.Jobs {
		if j.Status == "processing" {
			j.Status = "failed"
			j.Error = "interrupted"
			g.data.Jobs[id] = j
		}
	}
	g.pruneLocked()
	return g, g.saveLocked()
}

// Persist the reservation before dispatching a paid request. A crash never silently replays it.
func (g *gateway) saveLocked() error {
	b, e := json.Marshal(g.data)
	if e != nil {
		return e
	}
	if e = os.MkdirAll(filepath.Dir(g.cfg.StatePath), 0700); e != nil {
		return e
	}
	f, e := os.CreateTemp(filepath.Dir(g.cfg.StatePath), ".state-*")
	if e != nil {
		return e
	}
	defer os.Remove(f.Name())
	if _, e = f.Write(b); e == nil {
		e = f.Sync()
	}
	closeErr := f.Close()
	if e != nil {
		return e
	}
	if closeErr != nil {
		return closeErr
	}
	if e = os.Rename(f.Name(), g.cfg.StatePath); e != nil {
		return e
	}
	d, e := os.Open(filepath.Dir(g.cfg.StatePath))
	if e != nil {
		return e
	}
	defer d.Close()
	return d.Sync()
}
func (g *gateway) pruneLocked() {
	now := time.Now().Unix()
	for k, v := range g.data.Invites {
		if v < now {
			delete(g.data.Invites, k)
		}
	}
	for k, j := range g.data.Jobs {
		if j.Created < now-86400 && j.Status != "processing" {
			j.Text = ""
			j.Status = "expired"
			g.data.Jobs[k] = j
		}
	}
	// Keep small idempotency tombstones; never submit an old recording twice after result expiry.
	for day := range g.data.Usage {
		if day < time.Now().UTC().AddDate(0, 0, -7).Format("2006-01-02") {
			delete(g.data.Usage, day)
		}
	}
}
func respond(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
func fail(w http.ResponseWriter, status int, code string) {
	respond(w, status, map[string]string{"error": code})
}
func (g *gateway) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.URL.Path == "/scribe/v1/health" && r.Method == "GET" {
		respond(w, 200, map[string]string{"status": "ok", "model": model})
		return
	}
	if r.URL.Path == "/scribe/v1/pair" && r.Method == "POST" {
		g.pair(w, r)
		return
	}
	auth := r.Header.Get("Authorization")
	if !strings.HasPrefix(auth, "Bearer ") || len(auth) != 71 {
		fail(w, 401, "unauthorized")
		return
	}
	g.mu.Lock()
	dev, ok := g.data.Devices[digest([]byte(strings.TrimPrefix(auth, "Bearer ")))]
	g.mu.Unlock()
	if !ok {
		fail(w, 401, "unauthorized")
		return
	}
	if r.URL.Path == "/scribe/v1/device" && r.Method == "DELETE" {
		g.mu.Lock()
		defer g.mu.Unlock()
		hash := digest([]byte(strings.TrimPrefix(auth, "Bearer ")))
		delete(g.data.Devices, hash)
		if g.saveLocked() != nil {
			g.data.Devices[hash] = dev
			fail(w, 503, "storage_unavailable")
			return
		}
		w.WriteHeader(http.StatusNoContent)
		return
	}
	if r.URL.Path == "/scribe/v1/transcriptions" && r.Method == "POST" {
		g.submit(w, r, dev.ID)
		return
	}
	if strings.HasPrefix(r.URL.Path, "/scribe/v1/transcriptions/") && r.Method == "GET" {
		id := strings.TrimPrefix(r.URL.Path, "/scribe/v1/transcriptions/")
		if !uuidRE.MatchString(id) {
			fail(w, 400, "invalid_recording")
			return
		}
		g.mu.Lock()
		defer g.mu.Unlock()
		g.pruneLocked()
		j, ok := g.data.Jobs[dev.ID+":"+strings.ToLower(id)]
		if !ok {
			fail(w, 404, "not_found")
			return
		}
		g.result(w, j)
		return
	}
	fail(w, 404, "not_found")
}
func (g *gateway) pair(w http.ResponseWriter, r *http.Request) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if time.Since(g.pairWindow) > time.Hour {
		g.pairWindow = time.Now()
		g.pairAttempts = 0
	}
	g.pairAttempts++
	if g.pairAttempts > 100 {
		fail(w, 429, "rate_limited")
		return
	}
	var v struct {
		Code string `json:"code"`
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 256)).Decode(&v) != nil || len(v.Code) != 64 {
		fail(w, 400, "invalid_invitation")
		return
	}
	key := digest([]byte(v.Code))
	expiry, ok := g.data.Invites[key]
	if !ok || expiry < time.Now().Unix() {
		fail(w, 401, "invalid_invitation")
		return
	}
	token := secret()
	tokenHash := digest([]byte(token))
	dev := device{ID: secret()[:16], Created: time.Now().Unix()}
	delete(g.data.Invites, key)
	g.data.Devices[tokenHash] = dev
	if g.saveLocked() != nil {
		delete(g.data.Devices, tokenHash)
		g.data.Invites[key] = expiry
		fail(w, 503, "storage_unavailable")
		return
	}
	respond(w, 200, map[string]string{"token": token, "device_id": dev.ID})
}

// This handler is served ONLY on a separate loopback listener behind private
// Tailscale Serve. The public compatibility proxy can reach the regular API,
// but cannot reach this listener. Serve strips supplied identity headers and
// injects the authenticated tailnet user's login.
func (g *gateway) serveRegistration(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == "/scribe/v1/health" && r.Method == "GET" {
		respond(w, 200, map[string]string{"status": "ok", "model": model})
		return
	}
	if r.URL.Path != "/scribe/v1/register" || r.Method != "POST" {
		fail(w, 404, "not_found")
		return
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	ip := net.ParseIP(host)
	identities := r.Header.Values("Tailscale-User-Login")
	if err != nil || ip == nil || !ip.IsLoopback() || g.cfg.RegistrationLogin == "" ||
		len(identities) != 1 || identities[0] != g.cfg.RegistrationLogin || r.Header.Get("Origin") != "" {
		fail(w, 403, "registration_denied")
		return
	}
	if strings.Split(r.Header.Get("Content-Type"), ";")[0] != "application/json" {
		fail(w, 415, "invalid_registration")
		return
	}
	var v struct {
		Token string `json:"token"`
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 256)).Decode(&v) != nil || len(v.Token) != 64 {
		fail(w, 400, "invalid_registration")
		return
	}
	if _, err := hex.DecodeString(v.Token); err != nil {
		fail(w, 400, "invalid_registration")
		return
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	hash := digest([]byte(v.Token))
	// The app persists its random token before registering. A lost response or
	// interrupted setup can retry without creating orphan device credentials.
	if dev, ok := g.data.Devices[hash]; ok {
		respond(w, 200, map[string]string{"token": v.Token, "device_id": dev.ID})
		return
	}
	if time.Since(g.pairWindow) > time.Hour {
		g.pairWindow = time.Now()
		g.pairAttempts = 0
	}
	g.pairAttempts++
	if g.pairAttempts > 100 || len(g.data.Devices) >= 64 {
		fail(w, 429, "registration_limit")
		return
	}
	dev := device{ID: secret()[:16], Created: time.Now().Unix()}
	g.data.Devices[hash] = dev
	if g.saveLocked() != nil {
		delete(g.data.Devices, hash)
		fail(w, 503, "storage_unavailable")
		return
	}
	respond(w, 200, map[string]string{"token": v.Token, "device_id": dev.ID})
}
func (g *gateway) result(w http.ResponseWriter, j job) {
	switch j.Status {
	case "completed":
		respond(w, 200, map[string]string{"status": "completed", "text": j.Text, "model": model})
	case "processing":
		respond(w, 202, map[string]string{"status": "processing"})
	case "expired":
		fail(w, 410, "result_expired")
	default:
		fail(w, 502, j.Error)
	}
}
func (g *gateway) submit(w http.ResponseWriter, r *http.Request, dev string) {
	id := strings.ToLower(r.Header.Get("X-Recording-ID"))
	language := r.Header.Get("X-Language")
	if !uuidRE.MatchString(id) || (language != "" && !languageRE.MatchString(language)) {
		fail(w, 400, "invalid_recording")
		return
	}
	if r.Header.Get("Content-Type") != "application/octet-stream" {
		fail(w, 415, "invalid_audio")
		return
	}
	pcm, e := io.ReadAll(http.MaxBytesReader(w, r.Body, maxPCM))
	if e != nil || len(pcm) < 3200 || len(pcm)%2 != 0 {
		fail(w, 400, "invalid_audio")
		return
	}
	key := dev + ":" + id
	hash := digest(pcm)
	now := time.Now()
	day := now.UTC().Format("2006-01-02")
	seconds := (len(pcm) + 31999) / 32000
	g.mu.Lock()
	defer g.mu.Unlock()
	g.pruneLocked()
	old, exists := g.data.Jobs[key]
	if exists {
		if old.Digest != hash || old.Language != language {
			fail(w, 409, "recording_conflict")
			return
		}
		if old.Status != "failed" || !uuidRE.MatchString(r.Header.Get("X-Retry-ID")) || old.RetryID == r.Header.Get("X-Retry-ID") {
			g.result(w, old)
			return
		}
		if old.Attempts >= 3 {
			fail(w, 429, "attempt_limit")
			return
		}
	}
	if g.active >= 2 {
		fail(w, 429, "busy")
		return
	}
	if g.data.Usage[day]+seconds > g.cfg.DailySeconds {
		fail(w, 429, "daily_limit")
		return
	}
	j := job{Device: dev, Digest: hash, Language: language, Status: "processing", Created: now.Unix(), Attempts: old.Attempts + 1, RetryID: r.Header.Get("X-Retry-ID")}
	g.data.Jobs[key] = j
	g.data.Usage[day] += seconds
	if g.saveLocked() != nil {
		if exists {
			g.data.Jobs[key] = old
		} else {
			delete(g.data.Jobs, key)
		}
		g.data.Usage[day] -= seconds
		fail(w, 503, "storage_unavailable")
		return
	}
	g.active++
	go g.transcribe(key, pcm, language)
	respond(w, 202, map[string]string{"status": "processing"})
}
func wave(pcm []byte) []byte {
	var b bytes.Buffer
	b.WriteString("RIFF")
	_ = binary.Write(&b, binary.LittleEndian, uint32(36+len(pcm)))
	b.WriteString("WAVEfmt ")
	for _, v := range []any{uint32(16), uint16(1), uint16(1), uint32(16000), uint32(32000), uint16(2), uint16(16)} {
		_ = binary.Write(&b, binary.LittleEndian, v)
	}
	b.WriteString("data")
	_ = binary.Write(&b, binary.LittleEndian, uint32(len(pcm)))
	b.Write(pcm)
	return b.Bytes()
}
func (g *gateway) transcribe(key string, pcm []byte, language string) {
	text, code := g.callProvider(pcm, language)
	g.mu.Lock()
	defer g.mu.Unlock()
	g.active--
	j := g.data.Jobs[key]
	j.Text = text
	j.Status = "completed"
	j.Error = code
	if code != "" {
		j.Status = "failed"
	}
	g.data.Jobs[key] = j
	if g.saveLocked() != nil {
		log.Print("transcription result persistence failed")
	}
	// No audio, transcript, token, or upstream response body is logged.
	log.Printf("transcription finished status=%s attempts=%d", j.Status, j.Attempts)
}
func (g *gateway) callProvider(pcm []byte, language string) (string, string) {
	var body bytes.Buffer
	m := multipart.NewWriter(&body)
	_ = m.WriteField("model", model)
	if language != "" {
		_ = m.WriteField("languages[]", language)
	}
	f, e := m.CreateFormFile("file", "dictation.wav")
	if e != nil {
		return "", "provider_error"
	}
	_, _ = f.Write(wave(pcm))
	_ = m.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Second)
	defer cancel()
	req, e := http.NewRequestWithContext(ctx, "POST", g.upstream, &body)
	if e != nil {
		return "", "provider_error"
	}
	req.Header.Set("Authorization", "Bearer "+g.cfg.APIKey)
	req.Header.Set("Content-Type", m.FormDataContentType())
	resp, e := g.client.Do(req)
	if e != nil {
		return "", "provider_connection"
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		if resp.StatusCode == 429 {
			return "", "provider_limit"
		}
		return "", "provider_error"
	}
	var v struct {
		Text string `json:"text"`
	}
	if json.NewDecoder(io.LimitReader(resp.Body, 128*1024)).Decode(&v) != nil {
		return "", "invalid_response"
	}
	return strings.TrimSpace(v.Text), ""
}
func main() {
	configPath := flag.String("config", "/etc/scribe-transcription/config.json", "configuration path")
	invite := flag.Bool("invite", false, "issue a one-use invitation; run while service is stopped")
	revoke := flag.String("revoke", "", "revoke a device ID; run while service is stopped")
	flag.Parse()
	b, e := os.ReadFile(*configPath)
	if e != nil {
		log.Fatal("could not read configuration")
	}
	var c config
	if json.Unmarshal(b, &c) != nil || c.APIKey == "" || c.StatePath == "" || c.DailySeconds < 60 {
		log.Fatal("invalid configuration")
	}
	if c.Listen == "" {
		c.Listen = "127.0.0.1:8094"
	}
	if c.RegistrationListen != "" || c.RegistrationLogin != "" {
		host, _, err := net.SplitHostPort(c.RegistrationListen)
		ip := net.ParseIP(host)
		if err != nil || ip == nil || !ip.IsLoopback() || c.RegistrationLogin == "" {
			log.Fatal("registration requires a loopback listener and an allowed Tailscale login")
		}
	}
	g, e := newGateway(c)
	if e != nil {
		log.Fatal("could not load persistent state")
	}
	if *invite {
		code := secret()
		g.data.Invites[digest([]byte(code))] = time.Now().Add(24 * time.Hour).Unix()
		if g.saveLocked() != nil {
			log.Fatal("could not save invitation")
		}
		fmt.Println(code)
		return
	}
	if *revoke != "" {
		for k, v := range g.data.Devices {
			if v.ID == *revoke {
				delete(g.data.Devices, k)
			}
		}
		if g.saveLocked() != nil {
			log.Fatal("could not revoke device")
		}
		return
	}
	srv := &http.Server{Addr: c.Listen, Handler: g, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 30 * time.Second, WriteTimeout: 15 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 8192}
	if c.RegistrationListen != "" {
		listener, err := net.Listen("tcp", c.RegistrationListen)
		if err != nil {
			log.Fatal("could not bind private registration listener")
		}
		registration := &http.Server{Handler: http.HandlerFunc(g.serveRegistration), ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, WriteTimeout: 10 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 8192}
		go func() { log.Fatal(registration.Serve(listener)) }()
	}
	go func() {
		for {
			time.Sleep(time.Minute)
			g.mu.Lock()
			g.pruneLocked()
			if g.saveLocked() != nil {
				log.Print("state cleanup failed")
			}
			g.mu.Unlock()
		}
	}()
	log.Print("Scribe transcription service ready")
	log.Fatal(srv.ListenAndServe())
}
