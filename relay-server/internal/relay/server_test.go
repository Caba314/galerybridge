package relay

import (
	"bufio"
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// startMockPixelTunnel connects a mock Pixel MuxServer to the relay and handles relayed HTTP requests.
func startMockPixelTunnel(
	t *testing.T,
	relayBaseURL string,
	pixelID string,
	relayToken string,
	handler http.Handler,
) func() {
	t.Helper()
	wsURL := strings.Replace(relayBaseURL, "http://", "ws://", 1) + "/v1/tunnel/register?pixelId=" + pixelID
	ctx, cancel := context.WithCancel(context.Background())

	headers := http.Header{}
	if relayToken != "" {
		headers.Set("X-Relay-Token", relayToken)
	}
	ws, _, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPHeader: headers})
	if err != nil {
		cancel()
		t.Fatalf("mock pixel websocket dial failed: %v", err)
	}
	ws.SetReadLimit(-1)

	session := NewMuxServer(ws)

	go func() {
		for {
			stream, err := session.Accept()
			if err != nil {
				return
			}
			go func() {
				defer stream.Close()
				req, err := http.ReadRequest(bufio.NewReader(stream))
				if err != nil {
					return
				}
				rec := httptest.NewRecorder()
				handler.ServeHTTP(rec, req)
				resp := rec.Result()
				_ = resp.Write(stream)
			}()
		}
	}()

	// Wait briefly for relay hub registration to complete.
	time.Sleep(50 * time.Millisecond)

	return func() {
		_ = session.Close()
		cancel()
	}
}

func TestRelayEndToEndEncryptedChunkUpload(t *testing.T) {
	const authSecret = "super-secret-relay-key"
	const pixelID = "pixel-test-01"

	srv := NewServer(Config{
		AuthSecret:         authSecret,
		MaxBodyBytes:       36 * 1024 * 1024,
		MaxTunnels:         100,
		MaxStreamsPerPixel: 8,
	})
	ts := httptest.NewServer(srv)
	defer ts.Close()
	defer srv.Shutdown()

	// Prepare a 256-bit E2EE key known ONLY to the iPhone and Pixel (never sent to Relay).
	e2eeKey := make([]byte, 32)
	if _, err := rand.Read(e2eeKey); err != nil {
		t.Fatal(err)
	}
	originalPhotoBytes := bytes.Repeat([]byte("PIXELVAULT-LOSSLESS-HEIC-DATA-"), 4096) // ~120 KB

	// Encrypt chunk with AES-256-GCM (12-byte nonce + ciphertext + 16-byte tag), AAD = "tx-99|0".
	block, err := aes.NewCipher(e2eeKey)
	if err != nil {
		t.Fatal(err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatal(err)
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		t.Fatal(err)
	}
	aad := []byte("tx-99|0")
	encryptedChunk := gcm.Seal(nonce, nonce, originalPhotoBytes, aad)

	// Mock Pixel handler verifies E2EE header, decrypts chunk with e2eeKey, and checks exact plaintext match.
	var pixelDecrypted []byte
	var sawRelayedHeader string
	pixelHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sawRelayedHeader = r.Header.Get("X-PixelVault-Relayed")
		if r.URL.Path != "/v1/transfers/tx-99/chunks/0" {
			t.Errorf("unexpected forwarded path: %s", r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
			return
		}
		if r.Header.Get("X-PixelVault-E2EE") != "1" {
			t.Errorf("missing X-PixelVault-E2EE header")
		}
		body, err := io.ReadAll(r.Body)
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		rxNonce := body[:gcm.NonceSize()]
		rxCiphertext := body[gcm.NonceSize():]
		plain, err := gcm.Open(nil, rxNonce, rxCiphertext, aad)
		if err != nil {
			t.Errorf("AES-256-GCM decryption failed on Pixel: %v", err)
			w.WriteHeader(http.StatusUnprocessableEntity)
			return
		}
		pixelDecrypted = plain
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"accepted":true,"chunkIndex":0}`))
	})

	derivedToken := ComputeExpectedRelayToken(authSecret, pixelID)
	stopPixel := startMockPixelTunnel(t, ts.URL, pixelID, derivedToken, pixelHandler)
	defer stopPixel()

	// Send encrypted chunk from "iPhone" through the Relay.
	req, err := http.NewRequest(
		http.MethodPut,
		ts.URL+"/r/"+pixelID+"/v1/transfers/tx-99/chunks/0",
		bytes.NewReader(encryptedChunk),
	)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer phone-token-123")
	req.Header.Set("Content-Type", "application/octet-stream")
	req.Header.Set("X-PixelVault-E2EE", "1")

	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("relayed PUT failed: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(resp.Body)
		t.Fatalf("expected 200 OK, got %d: %s", resp.StatusCode, string(body))
	}
	if sawRelayedHeader != "1" {
		t.Fatalf("expected X-PixelVault-Relayed=1, got %q", sawRelayedHeader)
	}
	if !bytes.Equal(pixelDecrypted, originalPhotoBytes) {
		t.Fatalf("decrypted photo bytes do not match original bit-for-bit")
	}

	// Verify /health reports 1 connected tunnel and relayed bytes.
	healthResp, err := http.Get(ts.URL + "/health")
	if err != nil {
		t.Fatal(err)
	}
	defer healthResp.Body.Close()
	var health map[string]any
	if err := json.NewDecoder(healthResp.Body).Decode(&health); err != nil {
		t.Fatal(err)
	}
	if int(health["connectedTunnels"].(float64)) != 1 {
		t.Fatalf("expected 1 connected tunnel, got %v", health["connectedTunnels"])
	}
}

func TestRelayOfflineAndAuthAndConcurrency(t *testing.T) {
	srv := NewServer(Config{
		AuthSecret:         "secret-123",
		MaxStreamsPerPixel: 4,
	})
	ts := httptest.NewServer(srv)
	defer ts.Close()
	defer srv.Shutdown()

	// 1. Offline Pixel returns 503 immediately.
	resp, err := http.Get(ts.URL + "/r/pixel-offline/v1/health")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 for offline pixel, got %d", resp.StatusCode)
	}

	// 2. Unauthorized tunnel registration returns 401.
	badResp, err := http.Get(ts.URL + "/v1/tunnel/register?pixelId=pixel-bad")
	if err != nil {
		t.Fatal(err)
	}
	badResp.Body.Close()
	if badResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthorized tunnel register, got %d", badResp.StatusCode)
	}

	// 3. Concurrent multiplexed requests over 1 Pixel tunnel.
	stopPixel := startMockPixelTunnel(
		t,
		ts.URL,
		"pixel-conc",
		"secret-123",
		http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"ok":true}`))
		}),
	)
	defer stopPixel()

	var wg sync.WaitGroup
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			r, err := http.Get(ts.URL + "/r/pixel-conc/v1/health")
			if err != nil {
				t.Errorf("concurrent GET failed: %v", err)
				return
			}
			defer r.Body.Close()
			if r.StatusCode != http.StatusOK {
				t.Errorf("expected 200, got %d", r.StatusCode)
			}
		}()
	}
	wg.Wait()
}
