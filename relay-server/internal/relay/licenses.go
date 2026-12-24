package relay

import (
	"crypto/rand"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const licenseAlphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789" // avoids 0/O/1/I confusion

// LicenseRecord represents a single GaleryBridge Pro Relay license.
type LicenseRecord struct {
	Key            string            `json:"key"`
	Plan           string            `json:"plan"` // "monthly", "yearly", "founder"
	Email          string            `json:"email,omitempty"`
	Note           string            `json:"note,omitempty"`
	SessionID      string            `json:"sessionId,omitempty"`
	SubscriptionID string            `json:"subscriptionId,omitempty"`
	IsTrial        bool              `json:"isTrial,omitempty"`
	BoundDeviceID  string            `json:"boundDeviceId,omitempty"` // legacy single-device field
	BoundDevices   map[string]string `json:"boundDevices,omitempty"`  // deviceId -> category ("iphone", "tablet", "android_phone", "receiver")
	CreatedAt      time.Time         `json:"createdAt"`
	ExpiresAt      time.Time         `json:"expiresAt"`
	Active         bool              `json:"active"`
}

// LicenseStore manages Pro Relay licenses with atomic JSON file persistence.
type LicenseStore struct {
	mu            sync.RWMutex
	filePath      string
	trialFilePath string
	items         map[string]LicenseRecord
	trialDevices  map[string]string // deviceId -> first trial license key
}

// NewLicenseStore loads existing licenses from filePath (if present) or starts empty.
func NewLicenseStore(filePath string) *LicenseStore {
	cleanPath := strings.TrimSpace(filePath)
	trialPath := ""
	if cleanPath != "" {
		trialPath = filepath.Join(filepath.Dir(cleanPath), "trial_devices.json")
	}
	s := &LicenseStore{
		filePath:      cleanPath,
		trialFilePath: trialPath,
		items:         make(map[string]LicenseRecord),
		trialDevices:  make(map[string]string),
	}
	if s.filePath != "" {
		s.load()
	}
	return s
}

func (s *LicenseStore) load() {
	if raw, err := os.ReadFile(s.filePath); err == nil {
		var list []LicenseRecord
		if err := json.Unmarshal(raw, &list); err == nil {
			s.mu.Lock()
			for _, rec := range list {
				k := normalizeLicenseKey(rec.Key)
				if k != "" {
					rec.Key = k
					s.items[k] = rec
				}
			}
			s.mu.Unlock()
		}
	}
	if s.trialFilePath != "" {
		if raw, err := os.ReadFile(s.trialFilePath); err == nil {
			var m map[string]string
			if err := json.Unmarshal(raw, &m); err == nil && m != nil {
				s.mu.Lock()
				for dev, key := range m {
					d := strings.TrimSpace(dev)
					if d != "" {
						s.trialDevices[d] = normalizeLicenseKey(key)
					}
				}
				s.mu.Unlock()
			}
		}
	}
}

func (s *LicenseStore) persistLocked() error {
	if s.filePath == "" {
		return nil
	}
	dir := filepath.Dir(s.filePath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	list := make([]LicenseRecord, 0, len(s.items))
	for _, rec := range s.items {
		list = append(list, rec)
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].CreatedAt.Before(list[j].CreatedAt)
	})
	raw, err := json.MarshalIndent(list, "", "  ")
	if err != nil {
		return err
	}
	tmp := s.filePath + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return err
	}
	if err := os.Rename(tmp, s.filePath); err != nil {
		return err
	}
	if s.trialFilePath != "" {
		if tRaw, err := json.MarshalIndent(s.trialDevices, "", "  "); err == nil {
			tTmp := s.trialFilePath + ".tmp"
			if os.WriteFile(tTmp, tRaw, 0o600) == nil {
				_ = os.Rename(tTmp, s.trialFilePath)
			}
		}
	}
	return nil
}

func normalizeLicenseKey(raw string) string {
	return strings.ToUpper(strings.TrimSpace(raw))
}

func generateLicenseKey() (string, error) {
	buf := make([]byte, 12)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	chars := make([]byte, 12)
	for i, b := range buf {
		chars[i] = licenseAlphabet[int(b)%len(licenseAlphabet)]
	}
	return fmt.Sprintf("GB-%s-%s-%s", string(chars[0:4]), string(chars[4:8]), string(chars[8:12])), nil
}

// Create generates and persists a new active Pro license.
func (s *LicenseStore) Create(plan string, days int, note string) (LicenseRecord, error) {
	if days <= 0 {
		switch strings.ToLower(strings.TrimSpace(plan)) {
		case "yearly", "founder":
			days = 365
		default:
			days = 31
		}
	}
	cleanPlan := strings.ToLower(strings.TrimSpace(plan))
	if cleanPlan == "" {
		cleanPlan = "monthly"
	}

	key, err := generateLicenseKey()
	if err != nil {
		return LicenseRecord{}, err
	}
	now := time.Now().UTC()
	rec := LicenseRecord{
		Key:       key,
		Plan:      cleanPlan,
		Note:      strings.TrimSpace(note),
		CreatedAt: now,
		ExpiresAt: now.Add(time.Duration(days) * 24 * time.Hour),
		Active:    true,
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	s.items[key] = rec
	if err := s.persistLocked(); err != nil {
		delete(s.items, key)
		return LicenseRecord{}, err
	}
	return rec, nil
}

// Validate checks whether token matches an active, non-expired Pro license.
func (s *LicenseStore) Validate(token string, now time.Time) (LicenseRecord, bool) {
	if s == nil {
		return LicenseRecord{}, false
	}
	k := normalizeLicenseKey(token)
	if !strings.HasPrefix(k, "GB-") {
		return LicenseRecord{}, false
	}
	s.mu.RLock()
	rec, ok := s.items[k]
	s.mu.RUnlock()
	if !ok || !rec.Active {
		return LicenseRecord{}, false
	}
	if !rec.ExpiresAt.IsZero() && now.After(rec.ExpiresAt) {
		return LicenseRecord{}, false
	}
	return rec, true
}

// CustomerEmail returns the Stripe customer email associated with this license, if any.
func (r LicenseRecord) CustomerEmail() string {
	if e := strings.TrimSpace(r.Email); e != "" && strings.Contains(e, "@") {
		return e
	}
	if n := strings.TrimSpace(r.Note); n != "" && strings.Contains(n, "@") && !strings.ContainsAny(n, " \t\r\n") {
		return n
	}
	return ""
}

// Get looks up a license record by its normalized key.
func (s *LicenseStore) Get(key string) (LicenseRecord, bool) {
	if s == nil {
		return LicenseRecord{}, false
	}
	k := normalizeLicenseKey(key)
	s.mu.RLock()
	defer s.mu.RUnlock()
	rec, ok := s.items[k]
	return rec, ok
}

// Revoke disables an existing Pro license key.
func (s *LicenseStore) Revoke(key string) bool {
	if s == nil {
		return false
	}
	k := normalizeLicenseKey(key)
	s.mu.Lock()
	defer s.mu.Unlock()
	rec, ok := s.items[k]
	if !ok {
		return false
	}
	rec.Active = false
	s.items[k] = rec
	_ = s.persistLocked()
	return true
}

// List returns all license records sorted by creation time descending.
func (s *LicenseStore) List() []LicenseRecord {
	if s == nil {
		return nil
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]LicenseRecord, 0, len(s.items))
	for _, rec := range s.items {
		out = append(out, rec)
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].CreatedAt.After(out[j].CreatedAt)
	})
	return out
}

// ValidateAndBind validates a Pro license key and enforces:
// 1. Strictly 1 receiver device per license (BoundDeviceID). All senders paired to that receiver inherit Pro automatically.
// 2. Strictly 1 free trial per receiver device forever (trialDevices), while always allowing paid licenses.
func (s *LicenseStore) ValidateAndBind(token string, deviceID string, _ string, now time.Time) (LicenseRecord, string) {
	if s == nil {
		return LicenseRecord{}, "invalid_or_expired"
	}
	k := normalizeLicenseKey(token)
	if !strings.HasPrefix(k, "GB-") {
		return LicenseRecord{}, "invalid_or_expired"
	}
	dev := strings.TrimSpace(deviceID)

	s.mu.Lock()
	defer s.mu.Unlock()

	rec, ok := s.items[k]
	if !ok || !rec.Active {
		return LicenseRecord{}, "invalid_or_expired"
	}
	if !rec.ExpiresAt.IsZero() && now.After(rec.ExpiresAt) {
		return LicenseRecord{}, "invalid_or_expired"
	}

	if dev != "" && rec.Plan != "founder" {
		// Enforce strictly 1 receiver device per license.
		if rec.BoundDeviceID != "" && rec.BoundDeviceID != dev {
			return LicenseRecord{}, "license_already_in_use"
		}
		changed := false
		// Enforce 1 free trial per receiver forever.
		if rec.IsTrial {
			if prevKey, used := s.trialDevices[dev]; used && prevKey != "" && prevKey != rec.Key {
				return LicenseRecord{}, "trial_already_used"
			}
			if s.trialDevices[dev] != rec.Key {
				s.trialDevices[dev] = rec.Key
				changed = true
			}
		}
		if rec.BoundDeviceID == "" {
			rec.BoundDeviceID = dev
			s.items[k] = rec
			changed = true
		}
		if changed {
			_ = s.persistLocked()
		}
	}
	return rec, ""
}

// CreateOrGetForSession idempotently issues a Pro license for a Stripe Checkout session.
func (s *LicenseStore) CreateOrGetForSession(sessionID, subscriptionID, plan string, days int, note string, isTrial bool) (LicenseRecord, error) {
	sid := strings.TrimSpace(sessionID)
	subID := strings.TrimSpace(subscriptionID)
	if sid != "" {
		if existing, ok := s.FindBySession(sid); ok {
			return existing, nil
		}
	}
	if days <= 0 {
		switch strings.ToLower(strings.TrimSpace(plan)) {
		case "yearly", "founder":
			days = 365
		default:
			days = 31
		}
	}
	cleanPlan := strings.ToLower(strings.TrimSpace(plan))
	if cleanPlan == "" {
		cleanPlan = "monthly"
	}

	key, err := generateLicenseKey()
	if err != nil {
		return LicenseRecord{}, err
	}
	now := time.Now().UTC()
	cleanNote := strings.TrimSpace(note)
	emailField := ""
	if strings.Contains(cleanNote, "@") && !strings.ContainsAny(cleanNote, " \t\r\n") {
		emailField = cleanNote
	}
	rec := LicenseRecord{
		Key:            key,
		Plan:           cleanPlan,
		Email:          emailField,
		Note:           cleanNote,
		SessionID:      sid,
		SubscriptionID: subID,
		IsTrial:        isTrial,
		CreatedAt:      now,
		ExpiresAt:      now.Add(time.Duration(days) * 24 * time.Hour),
		Active:         true,
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if sid != "" {
		for _, existing := range s.items {
			if existing.SessionID == sid {
				return existing, nil
			}
		}
	}
	s.items[key] = rec
	if err := s.persistLocked(); err != nil {
		delete(s.items, key)
		return LicenseRecord{}, err
	}
	return rec, nil
}

// MarkPaidBySubscription clears IsTrial when a Stripe subscription completes its first paid invoice.
func (s *LicenseStore) MarkPaidBySubscription(subscriptionID string) bool {
	subID := strings.TrimSpace(subscriptionID)
	if s == nil || subID == "" {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for k, rec := range s.items {
		if rec.SubscriptionID == subID && rec.IsTrial {
			rec.IsTrial = false
			s.items[k] = rec
			_ = s.persistLocked()
			return true
		}
	}
	return false
}

// FindBySession looks up a license issued for a Stripe Checkout session ID.
func (s *LicenseStore) FindBySession(sessionID string) (LicenseRecord, bool) {
	sid := strings.TrimSpace(sessionID)
	if s == nil || sid == "" {
		return LicenseRecord{}, false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, rec := range s.items {
		if rec.SessionID == sid {
			return rec, true
		}
	}
	return LicenseRecord{}, false
}

// ExtendBySubscription extends a Pro license when a Stripe renewal invoice is paid.
func (s *LicenseStore) ExtendBySubscription(subscriptionID string, days int) bool {
	subID := strings.TrimSpace(subscriptionID)
	if s == nil || subID == "" || days <= 0 {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for k, rec := range s.items {
		if rec.SubscriptionID == subID {
			base := time.Now().UTC()
			if rec.ExpiresAt.After(base) {
				base = rec.ExpiresAt
			}
			rec.ExpiresAt = base.Add(time.Duration(days) * 24 * time.Hour)
			rec.Active = true
			s.items[k] = rec
			_ = s.persistLocked()
			return true
		}
	}
	return false
}

// RevokeBySubscription deactivates a Pro license when a Stripe subscription is cancelled.
func (s *LicenseStore) RevokeBySubscription(subscriptionID string) bool {
	subID := strings.TrimSpace(subscriptionID)
	if s == nil || subID == "" {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for k, rec := range s.items {
		if rec.SubscriptionID == subID {
			rec.Active = false
			s.items[k] = rec
			_ = s.persistLocked()
			return true
		}
	}
	return false
}

