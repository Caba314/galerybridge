package relay

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
)

func TestLicenseLifecycleAndAuth(t *testing.T) {
	dir := t.TempDir()
	srv := NewServer(Config{
		AuthSecret:   "master-secret-123",
		LicensesFile: filepath.Join(dir, "licenses.json"),
	})
	defer srv.Shutdown()

	// 1. Unauthorized admin create rejected
	req := httptest.NewRequest(http.MethodPost, "/v1/admin/licenses", bytes.NewBufferString(`{"plan":"monthly"}`))
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 without admin token, got %d", rec.Code)
	}

	// 2. Admin creates monthly Pro license
	req = httptest.NewRequest(http.MethodPost, "/v1/admin/licenses", bytes.NewBufferString(`{"plan":"monthly","days":31,"note":"test@example.com"}`))
	req.Header.Set("Authorization", "Bearer master-secret-123")
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusCreated {
		t.Fatalf("expected 201 creating license, got %d: %s", rec.Code, rec.Body.String())
	}
	var created LicenseRecord
	if err := json.Unmarshal(rec.Body.Bytes(), &created); err != nil {
		t.Fatalf("decode created license: %v", err)
	}
	if !strings.HasPrefix(created.Key, "GB-") {
		t.Fatalf("expected GB- prefix, got %q", created.Key)
	}

	// 3. Public /v1/license/status validates created Pro key
	req = httptest.NewRequest(http.MethodGet, "/v1/license/status", nil)
	req.Header.Set("X-Relay-Token", created.Key)
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 validating Pro key, got %d: %s", rec.Code, rec.Body.String())
	}

	// 4. Revoke key and verify status returns 401
	req = httptest.NewRequest(http.MethodDelete, "/v1/admin/licenses/"+created.Key, nil)
	req.Header.Set("Authorization", "Bearer master-secret-123")
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 revoking key, got %d", rec.Code)
	}

	req = httptest.NewRequest(http.MethodGet, "/v1/license/status", nil)
	req.Header.Set("X-Relay-Token", created.Key)
	rec = httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for revoked key, got %d", rec.Code)
	}
}
