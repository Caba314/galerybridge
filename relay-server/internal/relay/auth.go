package relay

import (
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"net/http"
	"regexp"
	"strings"
)

var validPixelIDRe = regexp.MustCompile(`^[a-zA-Z0-9_-]{4,64}$`)

// IsValidPixelID checks that a pixelId contains only safe URL/identifier characters.
func IsValidPixelID(id string) bool {
	return validPixelIDRe.MatchString(id)
}

// ComputeExpectedRelayToken derives the per-Pixel registration token:
// HMAC-SHA256(secret, "pixelvault-relay-v1:" + pixelId) as lowercase hex.
func ComputeExpectedRelayToken(secret, pixelID string) string {
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte("pixelvault-relay-v1:"))
	mac.Write([]byte(pixelID))
	return hex.EncodeToString(mac.Sum(nil))
}

// VerifyTunnelAuth validates a Pixel's tunnel registration request.
// If authSecret is empty (local dev mode), any valid pixelId is accepted.
// If authSecret is set, accepts either:
//   - exact shared secret match, or
//   - derived per-pixel HMAC-SHA256 token.
func VerifyTunnelAuth(authSecret, pixelID string, r *http.Request) bool {
	if authSecret == "" {
		return true
	}
	token := strings.TrimSpace(r.Header.Get("X-Relay-Token"))
	if token == "" {
		auth := strings.TrimSpace(r.Header.Get("Authorization"))
		if strings.HasPrefix(strings.ToLower(auth), "bearer ") {
			token = strings.TrimSpace(auth[7:])
		}
	}
	if token == "" {
		return false
	}
	if subtle.ConstantTimeCompare([]byte(token), []byte(authSecret)) == 1 {
		return true
	}
	expected := ComputeExpectedRelayToken(authSecret, pixelID)
	return subtle.ConstantTimeCompare([]byte(strings.ToLower(token)), []byte(expected)) == 1
}
