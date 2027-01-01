package relay

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

const (
	defaultMaxBodyBytes int64 = 36 * 1024 * 1024 // 32 MiB chunk + AES-GCM / JSON overhead
)

var copyBufPool = sync.Pool{
	New: func() any {
		buf := make([]byte, 64*1024)
		return &buf
	},
}

// Config controls Relay server limits and authentication.
type Config struct {
	AuthSecret          string
	LicensesFile        string
	StripeWebhookSecret string
	StripePortalURL     string
	MaxBodyBytes        int64
	MaxTunnels          int
	MaxStreamsPerPixel  int
	StreamTimeout       time.Duration
}

// Server is the zero-knowledge HTTP/WebSocket multiplexed relay server.
type Server struct {
	cfg       Config
	hub       *Hub
	licenses  *LicenseStore
	quota     *MonthlyQuotaStore
	startedAt time.Time
	mux       *http.ServeMux
}

func NewServer(cfg Config) *Server {
	if cfg.MaxBodyBytes <= 0 {
		cfg.MaxBodyBytes = defaultMaxBodyBytes
	}
	if cfg.StreamTimeout <= 0 {
		cfg.StreamTimeout = 10 * time.Minute
	}
	s := &Server{
		cfg:       cfg,
		hub:       NewHub(cfg.MaxTunnels, cfg.MaxStreamsPerPixel),
		licenses:  NewLicenseStore(cfg.LicensesFile),
		quota:     NewMonthlyQuotaStore(cfg.LicensesFile),
		startedAt: time.Now().UTC(),
		mux:       http.NewServeMux(),
	}
	s.mux.HandleFunc("/health", s.handleHealth)
	s.mux.HandleFunc("/v1/tunnel/register", s.handleTunnelRegister)
	s.mux.HandleFunc("/v1/license/status", s.handleLicenseStatus)
	s.mux.HandleFunc("/v1/admin/licenses", s.handleAdminLicenses)
	s.mux.HandleFunc("/v1/admin/licenses/", s.handleAdminLicenseByKey)
	s.mux.HandleFunc("/v1/webhook/stripe", s.handleStripeWebhook)
	s.mux.HandleFunc("/checkout/success", s.handleCheckoutSuccess)
	s.mux.HandleFunc("/billing/portal", s.handleBillingPortal)
	s.mux.HandleFunc("/r/", s.handleRelayProxy)
	return s
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Referrer-Policy", "no-referrer")
	s.mux.ServeHTTP(w, r)
}

func (s *Server) Hub() *Hub {
	return s.hub
}

func (s *Server) Shutdown() {
	s.hub.CloseAll()
	if s.quota != nil {
		s.quota.Close()
	}
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	stats := s.hub.Stats()
	writeJSON(w, http.StatusOK, map[string]any{
		"status":            "ok",
		"service":           "pixelvault-relay",
		"protocol":          1,
		"uptimeSec":         int64(time.Since(s.startedAt).Seconds()),
		"connectedTunnels":  stats.ConnectedTunnels,
		"activeStreams":     stats.ActiveStreams,
		"totalBytesRelayed": stats.TotalBytes,
	})
}

func extractRequestToken(r *http.Request) string {
	token := strings.TrimSpace(r.Header.Get("X-Relay-Token"))
	if token == "" {
		auth := strings.TrimSpace(r.Header.Get("Authorization"))
		if strings.HasPrefix(strings.ToLower(auth), "bearer ") {
			token = strings.TrimSpace(auth[7:])
		}
	}
	return token
}

func (s *Server) isAdminRequest(r *http.Request) bool {
	if s.cfg.AuthSecret == "" {
		return false
	}
	token := extractRequestToken(r)
	return token != "" && VerifyTunnelAuth(s.cfg.AuthSecret, "", r)
}

func (s *Server) handleLicenseStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	token := extractRequestToken(r)
	if token == "" {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"valid": false, "error": "missing_token"})
		return
	}
	if s.cfg.AuthSecret != "" && VerifyTunnelAuth(s.cfg.AuthSecret, "", r) {
		writeJSON(w, http.StatusOK, map[string]any{
			"valid": true,
			"plan":  "master",
		})
		return
	}
	deviceID := strings.TrimSpace(r.Header.Get("X-Device-ID"))
	deviceType := strings.TrimSpace(r.Header.Get("X-Device-Type"))
	rec, errCode := s.licenses.ValidateAndBind(token, deviceID, deviceType, time.Now().UTC())
	if errCode == "" {
		devicesUsed := 0
		if rec.BoundDeviceID != "" {
			devicesUsed = 1
		}
		respPayload := map[string]any{
			"valid":       true,
			"active":      true,
			"plan":        rec.Plan,
			"isTrial":     rec.IsTrial,
			"devicesUsed": devicesUsed,
			"maxDevices":  1,
			"expiresAt":   rec.ExpiresAt.Format(time.RFC3339),
		}
		if email := rec.CustomerEmail(); email != "" {
			respPayload["email"] = email
		}
		writeJSON(w, http.StatusOK, respPayload)
		return
	}
	if errCode == "trial_already_used" || errCode == "license_already_in_use" || errCode == "device_limit_reached" || errCode == "device_category_limit_reached" {
		writeJSON(w, http.StatusForbidden, map[string]any{"valid": false, "active": false, "error": errCode})
		return
	}
	writeJSON(w, http.StatusUnauthorized, map[string]any{"valid": false, "active": false, "error": "invalid_or_expired"})
}

func (s *Server) handleAdminLicenses(w http.ResponseWriter, r *http.Request) {
	if !s.isAdminRequest(r) {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized")
		return
	}
	switch r.Method {
	case http.MethodGet:
		writeJSON(w, http.StatusOK, map[string]any{"licenses": s.licenses.List()})
	case http.MethodPost:
		var req struct {
			Plan string `json:"plan"`
			Days int    `json:"days"`
			Note string `json:"note"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 16*1024)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeJSONError(w, http.StatusBadRequest, "invalid_json")
			return
		}
		rec, err := s.licenses.Create(req.Plan, req.Days, req.Note)
		if err != nil {
			writeJSONError(w, http.StatusInternalServerError, "create_failed")
			return
		}
		writeJSON(w, http.StatusCreated, rec)
	default:
		writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed")
	}
}

func (s *Server) handleAdminLicenseByKey(w http.ResponseWriter, r *http.Request) {
	if !s.isAdminRequest(r) {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized")
		return
	}
	if r.Method != http.MethodDelete {
		writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	key := strings.TrimPrefix(r.URL.Path, "/v1/admin/licenses/")
	if key == "" {
		writeJSONError(w, http.StatusBadRequest, "missing_key")
		return
	}
	if !s.licenses.Revoke(key) {
		writeJSONError(w, http.StatusNotFound, "not_found")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"revoked": normalizeLicenseKey(key)})
}

func (s *Server) handleTunnelRegister(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	pixelID := strings.TrimSpace(r.URL.Query().Get("pixelId"))
	if !IsValidPixelID(pixelID) {
		writeJSONError(w, http.StatusBadRequest, "invalid_pixel_id")
		return
	}
	authorized := VerifyTunnelAuth(s.cfg.AuthSecret, pixelID, r)
	if !authorized {
		deviceID := strings.TrimSpace(r.Header.Get("X-Device-ID"))
		if deviceID == "" {
			deviceID = pixelID
		}
		_, errCode := s.licenses.ValidateAndBind(extractRequestToken(r), deviceID, "receiver", time.Now().UTC())
		if errCode == "trial_already_used" || errCode == "license_already_in_use" || errCode == "device_limit_reached" || errCode == "device_category_limit_reached" {
			writeJSONError(w, http.StatusForbidden, errCode)
			return
		}
		authorized = (errCode == "")
	}
	if !authorized {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized")
		return
	}

	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		CompressionMode: websocket.CompressionDisabled, // payloads are already E2EE ciphertext
	})
	if err != nil {
		log.Printf("[relay] websocket accept failed pixelId=%s err=%v", pixelID, err)
		return
	}
	ws.SetReadLimit(-1)

	session := NewMuxClient(ws)
	ts, err := s.hub.Register(pixelID, session)
	if err != nil {
		_ = session.Close()
		_ = ws.Close(websocket.StatusTryAgainLater, err.Error())
		log.Printf("[relay] hub register rejected pixelId=%s err=%v", pixelID, err)
		return
	}
	defer s.hub.Unregister(ts)

	log.Printf("[relay] tunnel connected pixelId=%s", pixelID)
	<-session.CloseChan()
	log.Printf("[relay] tunnel disconnected pixelId=%s bytesRelayed=%d", pixelID, ts.BytesRelayed())
}

// handleRelayProxy forwards /r/{pixelId}/v1/{rest...} directly to the target Pixel over Yamux.
// Pure in-memory streaming: zero disk writes, zero decryption, zero inspection of auth or media.
func (s *Server) handleRelayProxy(w http.ResponseWriter, r *http.Request) {
	// Path format: /r/{pixelId}/v1/{...}
	trimmed := strings.TrimPrefix(r.URL.Path, "/r/")
	slashIdx := strings.IndexByte(trimmed, '/')
	if slashIdx <= 0 {
		writeJSONError(w, http.StatusBadRequest, "invalid_relay_path")
		return
	}
	pixelID := trimmed[:slashIdx]
	targetPath := trimmed[slashIdx:]
	if !IsValidPixelID(pixelID) {
		writeJSONError(w, http.StatusBadRequest, "invalid_pixel_id")
		return
	}
	if !strings.HasPrefix(targetPath, "/v1/") {
		writeJSONError(w, http.StatusForbidden, "invalid_target_path")
		return
	}
	if r.ContentLength > s.cfg.MaxBodyBytes {
		writeJSONError(w, http.StatusRequestEntityTooLarge, "payload_too_large")
		return
	}

	isChunkUpload := r.Method == http.MethodPut &&
		strings.HasPrefix(targetPath, "/v1/transfers/") &&
		strings.Contains(targetPath, "/chunks/")

	if isChunkUpload && strings.TrimSpace(r.Header.Get("X-PixelVault-E2EE")) != "1" {
		writeJSONError(w, http.StatusBadRequest, "e2ee_required_for_relay")
		return
	}

	stream, release, err := s.hub.OpenStream(pixelID)
	if err != nil {
		switch {
		case errors.Is(err, ErrPixelOffline):
			writeJSONError(w, http.StatusServiceUnavailable, "pixel_offline")
		case errors.Is(err, ErrTooManyStreams):
			writeJSONError(w, http.StatusTooManyRequests, "too_many_streams")
		default:
			writeJSONError(w, http.StatusBadGateway, "tunnel_stream_error")
		}
		return
	}

	if isChunkUpload {
		incoming := r.ContentLength
		if incoming < 0 {
			incoming = 0
		}
		if allowed, used, limit := s.quota.Check(pixelID, incoming); !allowed {
			release(0)
			writeJSON(w, http.StatusTooManyRequests, map[string]any{
				"error":      "monthly_quota_exceeded",
				"usedBytes":  used,
				"limitBytes": limit,
				"message":    "Límite mensual de 45 GB alcanzado. Conecta por Tailscale para expandir el límite mensual.",
			})
			return
		}
	}

	var bytesRelayed int64
	var uploadedChunkBytes int64
	defer func() {
		release(bytesRelayed)
		if isChunkUpload && uploadedChunkBytes > 0 {
			s.quota.Add(pixelID, uploadedChunkBytes)
		}
	}()

	_ = stream.SetDeadline(time.Now().Add(s.cfg.StreamTimeout))
	rc := http.NewResponseController(w)
	_ = rc.SetReadDeadline(time.Now().Add(s.cfg.StreamTimeout))

	// Cancel the stream if the HTTP client disconnects mid-upload.
	done := make(chan struct{})
	go func() {
		select {
		case <-r.Context().Done():
			_ = stream.SetDeadline(time.Now())
		case <-done:
		}
	}()
	defer close(done)

	// Build outbound HTTP/1.1 request to send over the Yamux stream to the Pixel.
	limitedBody := http.MaxBytesReader(w, r.Body, s.cfg.MaxBodyBytes)
	cr := &countingReader{r: limitedBody}
	outReq := r.Clone(r.Context())
	outReq.URL = &url.URL{
		Path:     targetPath,
		RawQuery: r.URL.RawQuery,
	}
	outReq.RequestURI = ""
	outReq.Host = "pixelvault.local"
	outReq.Header = r.Header.Clone()
	// Strip hop-by-hop headers and force single-request stream semantics.
	stripHopByHopHeaders(outReq.Header)
	outReq.Header.Set("Connection", "close")
	outReq.Header.Set("X-PixelVault-Relayed", "1")
	outReq.Body = cr
	outReq.Close = true

	writeErr := outReq.Write(stream)
	if cr.n > 0 {
		bytesRelayed += cr.n
		if isChunkUpload {
			uploadedChunkBytes = cr.n
		}
	}
	if writeErr != nil {
		var maxErr *http.MaxBytesError
		if errors.As(writeErr, &maxErr) {
			writeJSONError(w, http.StatusRequestEntityTooLarge, "payload_too_large")
			return
		}
		writeJSONError(w, http.StatusBadGateway, "upstream_write_failed")
		return
	}

	resp, err := http.ReadResponse(bufio.NewReaderSize(stream, 32*1024), outReq)
	if err != nil {
		writeJSONError(w, http.StatusBadGateway, "upstream_read_failed")
		return
	}
	defer resp.Body.Close()

	dstHeaders := w.Header()
	for k, vals := range resp.Header {
		if isHopByHopHeader(k) {
			continue
		}
		for _, v := range vals {
			dstHeaders.Add(k, v)
		}
	}
	w.WriteHeader(resp.StatusCode)

	bufPtr := copyBufPool.Get().(*[]byte)
	defer copyBufPool.Put(bufPtr)
	n, _ := io.CopyBuffer(w, resp.Body, *bufPtr)
	bytesRelayed += n
}

type countingReader struct {
	r io.ReadCloser
	n int64
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += int64(n)
	return n, err
}

func (c *countingReader) Close() error {
	return c.r.Close()
}

func stripHopByHopHeaders(h http.Header) {
	for _, name := range []string{
		"Connection",
		"Keep-Alive",
		"Proxy-Authenticate",
		"Proxy-Authorization",
		"Te",
		"Trailers",
		"Transfer-Encoding",
		"Upgrade",
	} {
		h.Del(name)
	}
}

func isHopByHopHeader(name string) bool {
	switch strings.ToLower(name) {
	case "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
		"te", "trailers", "transfer-encoding", "upgrade":
		return true
	default:
		return false
	}
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeJSONError(w http.ResponseWriter, status int, code string) {
	writeJSON(w, status, map[string]string{"error": code})
}

func (s *Server) handleBillingPortal(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	if portalURL := strings.TrimSpace(s.cfg.StripePortalURL); portalURL != "" {
		email := strings.TrimSpace(r.URL.Query().Get("email"))
		if email == "" {
			if key := strings.TrimSpace(r.URL.Query().Get("key")); key != "" {
				if rec, ok := s.licenses.Get(key); ok {
					email = rec.CustomerEmail()
				}
			}
		}
		target := portalURL
		if email != "" && strings.Contains(email, "@") {
			sep := "?"
			if strings.Contains(target, "?") {
				sep = "&"
			}
			target = target + sep + "prefilled_email=" + url.QueryEscape(email)
		}
		http.Redirect(w, r, target, http.StatusFound)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = io.WriteString(w, `<!DOCTYPE html>
<html lang="es">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>GaleryBridge · Suscripción</title>
  <style>
    body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; background: #0b0f17; color: #f8fafc; display: flex; min-height: 100vh; align-items: center; justify-content: center; padding: 24px; }
    .card { max-width: 480px; width: 100%; background: #111827; border: 1px solid #1f2937; border-radius: 20px; padding: 28px; box-sizing: border-box; }
    h1 { font-size: 1.35rem; margin: 0 0 12px; }
    p { color: #94a3b8; line-height: 1.55; font-size: 0.95rem; margin: 0 0 14px; }
    a.btn { display: inline-block; margin-top: 8px; padding: 12px 18px; border-radius: 999px; background: #38bdf8; color: #082f49; font-weight: 700; text-decoration: none; }
  </style>
</head>
<body>
  <div class="card">
    <h1>Gestionar suscripción · GaleryBridge Pro</h1>
    <p>Para actualizar tu método de pago, descargar facturas o cancelar tu suscripción, abre el enlace de gestión incluido en tu correo de confirmación de Stripe.</p>
    <p>To update your payment method, download invoices, or cancel your subscription, open the billing management link in your Stripe receipt email.</p>
    <a class="btn" href="https://caba314.github.io/galerybridge/#planes">Volver a GaleryBridge</a>
  </div>
</body>
</html>`)
}

