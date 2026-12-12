package relay

import (
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"html"
	"io"
	"log"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// verifyStripeSignature verifies Stripe's "Stripe-Signature: t=...,v1=..." HMAC-SHA256 header.
func verifyStripeSignature(payload []byte, sigHeader, secret string, now time.Time) bool {
	if secret == "" || sigHeader == "" {
		return false
	}
	var timestamp string
	var v1Sigs []string
	for _, part := range strings.Split(sigHeader, ",") {
		kv := strings.SplitN(strings.TrimSpace(part), "=", 2)
		if len(kv) != 2 {
			continue
		}
		switch kv[0] {
		case "t":
			timestamp = kv[1]
		case "v1":
			v1Sigs = append(v1Sigs, kv[1])
		}
	}
	if timestamp == "" || len(v1Sigs) == 0 {
		return false
	}
	tsInt, err := strconv.ParseInt(timestamp, 10, 64)
	if err != nil {
		return false
	}
	age := now.Unix() - tsInt
	if age < -300 || age > 300 {
		return false
	}
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(timestamp))
	mac.Write([]byte("."))
	mac.Write(payload)
	expected := hex.EncodeToString(mac.Sum(nil))
	for _, sig := range v1Sigs {
		if subtle.ConstantTimeCompare([]byte(strings.ToLower(sig)), []byte(expected)) == 1 {
			return true
		}
	}
	return false
}

type stripeEvent struct {
	Type string `json:"type"`
	Data struct {
		Object json.RawMessage `json:"object"`
	} `json:"data"`
}

func (s *Server) handleStripeWebhook(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	if s.cfg.StripeWebhookSecret == "" {
		writeJSONError(w, http.StatusServiceUnavailable, "stripe_webhook_not_configured")
		return
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, 1*1024*1024))
	if err != nil {
		writeJSONError(w, http.StatusBadRequest, "read_failed")
		return
	}
	if !verifyStripeSignature(body, r.Header.Get("Stripe-Signature"), s.cfg.StripeWebhookSecret, time.Now().UTC()) {
		writeJSONError(w, http.StatusUnauthorized, "invalid_signature")
		return
	}

	var evt stripeEvent
	if err := json.Unmarshal(body, &evt); err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid_json")
		return
	}

	switch evt.Type {
	case "checkout.session.completed":
		var session struct {
			ID              string `json:"id"`
			Subscription    string `json:"subscription"`
			AmountTotal     int64  `json:"amount_total"`
			PaymentStatus   string `json:"payment_status"`
			CustomerEmail   string `json:"customer_email"`
			CustomerDetails struct {
				Email string `json:"email"`
			} `json:"customer_details"`
		}
		if err := json.Unmarshal(evt.Data.Object, &session); err != nil {
			writeJSONError(w, http.StatusBadRequest, "invalid_session")
			return
		}
		if session.PaymentStatus != "" && session.PaymentStatus != "paid" && session.PaymentStatus != "no_payment_required" {
			writeJSON(w, http.StatusOK, map[string]any{"ignored": "unpaid"})
			return
		}
		email := session.CustomerDetails.Email
		if email == "" {
			email = session.CustomerEmail
		}
		// Yearly plan is $14.99 (1499 cents) or ~$299 MXN (29900 cents); Monthly is $1.49 (149 cents) or ~$29 MXN (2900 cents).
		plan := "monthly"
		days := 31
		if session.AmountTotal >= 1000 && session.AmountTotal != 2900 {
			// >= $10 USD or >= $100 MXN (excluding $29.00 MXN monthly = 2900)
			if session.AmountTotal >= 10000 || (session.AmountTotal >= 1000 && session.AmountTotal < 2500) {
				plan = "yearly"
				days = 365
			}
		}
		isTrial := session.PaymentStatus == "no_payment_required" || session.AmountTotal == 0
		rec, err := s.licenses.CreateOrGetForSession(session.ID, session.Subscription, plan, days, email, isTrial)
		if err != nil {
			log.Printf("[stripe] failed creating license for session=%s err=%v", session.ID, err)
			writeJSONError(w, http.StatusInternalServerError, "license_create_failed")
			return
		}
		log.Printf("[stripe] issued license key=%s plan=%s trial=%v session=%s email=%s", rec.Key, rec.Plan, rec.IsTrial, session.ID, email)
		writeJSON(w, http.StatusOK, map[string]any{"received": true, "key": rec.Key, "plan": rec.Plan, "isTrial": rec.IsTrial})

	case "invoice.paid":
		var inv struct {
			Subscription  string `json:"subscription"`
			AmountPaid    int64  `json:"amount_paid"`
			BillingReason string `json:"billing_reason"`
		}
		if err := json.Unmarshal(evt.Data.Object, &inv); err == nil && inv.Subscription != "" {
			if inv.AmountPaid > 0 {
				if s.licenses.MarkPaidBySubscription(inv.Subscription) {
					log.Printf("[stripe] converted trial to paid subscription=%s", inv.Subscription)
				}
			}
			// Skip initial creation invoice (already covered by checkout.session.completed)
			if inv.BillingReason == "subscription_cycle" {
				days := 31
				if inv.AmountPaid >= 10000 || (inv.AmountPaid >= 1000 && inv.AmountPaid < 2500) {
					days = 365
				}
				if s.licenses.ExtendBySubscription(inv.Subscription, days) {
					log.Printf("[stripe] extended subscription=%s days=%d", inv.Subscription, days)
				}
			}
		}
		writeJSON(w, http.StatusOK, map[string]any{"received": true})

	case "customer.subscription.deleted":
		var sub struct {
			ID string `json:"id"`
		}
		if err := json.Unmarshal(evt.Data.Object, &sub); err == nil && sub.ID != "" {
			if s.licenses.RevokeBySubscription(sub.ID) {
				log.Printf("[stripe] revoked license for cancelled subscription=%s", sub.ID)
			}
		}
		writeJSON(w, http.StatusOK, map[string]any{"received": true})

	default:
		writeJSON(w, http.StatusOK, map[string]any{"received": true, "ignored": evt.Type})
	}
}

func (s *Server) handleCheckoutSuccess(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	sessionID := strings.TrimSpace(r.URL.Query().Get("session_id"))
	isEs := strings.HasPrefix(strings.ToLower(strings.TrimSpace(r.Header.Get("Accept-Language"))), "es")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")

	rec, found := s.licenses.FindBySession(sessionID)
	if !found {
		refreshMeta := ""
		if sessionID != "" {
			refreshMeta = `<meta http-equiv="refresh" content="2">`
		}
		lang := "en"
		title := "Activating GaleryBridge Pro..."
		h1 := "Confirming your payment..."
		body := "We are generating your <strong>GaleryBridge Pro</strong> license. This page will refresh automatically in a few seconds."
		if isEs {
			lang = "es"
			title = "Activando GaleryBridge Pro..."
			h1 = "Confirmando tu pago..."
			body = "Estamos generando tu licencia <strong>GaleryBridge Pro</strong>. Esta página se actualizará automáticamente en unos segundos."
		}
		fmt.Fprintf(w, `<!DOCTYPE html>
<html lang="%s"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">%s
<title>%s</title>
<style>
body{background:#000;color:#f5f5f7;font-family:-apple-system,BlinkMacSystemFont,sans-serif;display:flex;min-height:100vh;align-items:center;justify-content:center;padding:24px;margin:0}
.card{max-width:440px;width:100%%;background:rgba(255,255,255,.04);border:1px solid rgba(255,255,255,.12);border-radius:20px;padding:32px;text-align:center}
h1{font-size:1.35rem;margin:0 0 10px}p{color:#9a9aa3;font-size:.95rem;line-height:1.5;margin:0}
</style></head><body><div class="card">
<h1>%s</h1>
<p>%s</p>
</div></body></html>`, lang, refreshMeta, title, h1, body)
		return
	}

	safeKey := html.EscapeString(rec.Key)
	safeExp := html.EscapeString(rec.ExpiresAt.Format("2006-01-02"))
	lang := "en"
	planLabel := "Pro Monthly"
	if rec.Plan == "yearly" || rec.Plan == "founder" {
		planLabel = "Pro Yearly"
	}
	pageTitle := "Your GaleryBridge Pro License"
	pillText := fmt.Sprintf("✓ %s active until %s", planLabel, safeExp)
	h1 := "Thank you for supporting GaleryBridge!"
	sub := "Save this Pro license key:"
	copyBtn := "Copy key"
	copiedBtn := "Key copied!"
	step1 := "Open <strong>GaleryBridge</strong> on your Android receiver device."
	step2 := "Go to <strong>Settings → Plan &amp; License</strong>."
	step3 := "Paste your key and tap <strong>Activate Pro License</strong>."
	back := "Back to GaleryBridge"
	if isEs {
		lang = "es"
		planLabel = "Pro Mensual"
		if rec.Plan == "yearly" || rec.Plan == "founder" {
			planLabel = "Pro Anual"
		}
		pageTitle = "Tu licencia GaleryBridge Pro"
		pillText = fmt.Sprintf("✓ %s activo hasta %s", planLabel, safeExp)
		h1 = "¡Gracias por apoyar GaleryBridge!"
		sub = "Guarda este código de licencia Pro:"
		copyBtn = "Copiar código"
		copiedBtn = "¡Código copiado!"
		step1 = "Abre <strong>GaleryBridge</strong> en tu dispositivo receptor Android."
		step2 = "Entra a <strong>Configuración → Plan y licencia</strong>."
		step3 = "Pega tu código y pulsa <strong>Activar licencia Pro</strong>."
		back = "Volver a GaleryBridge"
	}

	fmt.Fprintf(w, `<!DOCTYPE html>
<html lang="%s"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>%s</title>
<style>
body{background:#000;color:#f5f5f7;font-family:-apple-system,BlinkMacSystemFont,sans-serif;display:flex;min-height:100vh;align-items:center;justify-content:center;padding:24px;margin:0}
.card{max-width:480px;width:100%%;background:rgba(255,255,255,.04);border:1px solid rgba(52,211,153,.35);border-radius:22px;padding:32px;text-align:center}
.pill{display:inline-block;padding:5px 12px;border-radius:999px;background:rgba(52,211,153,.14);color:#34d399;font-size:.82rem;font-weight:600;margin-bottom:16px}
h1{font-size:1.55rem;margin:0 0 10px;letter-spacing:-.02em}
p{color:#9a9aa3;font-size:.93rem;line-height:1.55;margin:0 0 18px}
.keybox{background:#0a0a0c;border:1px solid rgba(255,255,255,.18);border-radius:14px;padding:16px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:1.35rem;font-weight:700;letter-spacing:.06em;color:#fff;margin-bottom:14px;user-select:all}
button{width:100%%;padding:13px;border-radius:14px;border:none;background:#fff;color:#000;font-weight:700;font-size:.95rem;cursor:pointer;margin-bottom:18px}
button:active{transform:scale(.98)}
ol{text-align:left;color:#9a9aa3;font-size:.88rem;padding-left:20px;margin:0 0 18px}
li{margin-bottom:6px}strong{color:#f5f5f7}
a{color:#38bdf8;text-decoration:none;font-size:.88rem}
</style></head><body><div class="card">
<div class="pill">%s</div>
<h1>%s</h1>
<p>%s</p>
<div class="keybox" id="k">%s</div>
<button onclick="navigator.clipboard.writeText(document.getElementById('k').innerText);this.innerText='%s'">%s</button>
<ol>
  <li>%s</li>
  <li>%s</li>
  <li>%s</li>
</ol>
<a href="https://caba314.github.io/galerybridge/">%s</a>
</div></body></html>`, lang, pageTitle, pillText, h1, sub, safeKey, copiedBtn, copyBtn, step1, step2, step3, back)
}
