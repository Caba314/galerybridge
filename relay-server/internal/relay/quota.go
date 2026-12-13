package relay

import (
	"encoding/json"
	"log"
	"os"
	"path/filepath"
	"sync"
	"time"
)

// MonthlyQuotaBytes is the default monthly transfer cap per receiver (45 GiB)
// enforced across both Free and Pro users on standard relay transfers.
// Users who need more monthly volume can connect directly via Tailscale.
const MonthlyQuotaBytes int64 = 45 * 1024 * 1024 * 1024

type pixelQuotaRecord struct {
	Month     string `json:"month"`
	UsedBytes int64  `json:"usedBytes"`
}

// MonthlyQuotaStore persists monthly per-receiver relay byte counters on disk.
type MonthlyQuotaStore struct {
	mu       sync.Mutex
	filePath string
	records  map[string]*pixelQuotaRecord
}

func NewMonthlyQuotaStore(licensesFilePath string) *MonthlyQuotaStore {
	var filePath string
	if licensesFilePath != "" {
		filePath = filepath.Join(filepath.Dir(licensesFilePath), "monthly_quota.json")
	}
	s := &MonthlyQuotaStore{
		filePath: filePath,
		records:  make(map[string]*pixelQuotaRecord),
	}
	s.loadLocked()
	return s
}

func currentUTCMonth() string {
	return time.Now().UTC().Format("2006-01")
}

func (s *MonthlyQuotaStore) loadLocked() {
	if s.filePath == "" {
		return
	}
	data, err := os.ReadFile(s.filePath)
	if err != nil {
		if !os.IsNotExist(err) {
			log.Printf("[quota] failed reading %s: %v", s.filePath, err)
		}
		return
	}
	var parsed map[string]*pixelQuotaRecord
	if err := json.Unmarshal(data, &parsed); err != nil {
		log.Printf("[quota] failed parsing %s: %v", s.filePath, err)
		return
	}
	if parsed != nil {
		s.records = parsed
	}
}

func (s *MonthlyQuotaStore) saveLocked() {
	if s.filePath == "" {
		return
	}
	data, err := json.MarshalIndent(s.records, "", "  ")
	if err != nil {
		return
	}
	tmp := s.filePath + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return
	}
	_ = os.Rename(tmp, s.filePath)
}

func (s *MonthlyQuotaStore) getOrResetLocked(pixelID string) *pixelQuotaRecord {
	ym := currentUTCMonth()
	rec, ok := s.records[pixelID]
	if !ok || rec.Month != ym {
		rec = &pixelQuotaRecord{Month: ym, UsedBytes: 0}
		s.records[pixelID] = rec
	}
	return rec
}

// Check returns whether adding incoming bytes stays within the 45 GB monthly cap.
func (s *MonthlyQuotaStore) Check(pixelID string, incoming int64) (allowed bool, used int64, limit int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	rec := s.getOrResetLocked(pixelID)
	if incoming < 0 {
		incoming = 0
	}
	if rec.UsedBytes >= MonthlyQuotaBytes || rec.UsedBytes+incoming > MonthlyQuotaBytes {
		return false, rec.UsedBytes, MonthlyQuotaBytes
	}
	return true, rec.UsedBytes, MonthlyQuotaBytes
}

// Add records relayed bytes for pixelID in the current UTC month.
func (s *MonthlyQuotaStore) Add(pixelID string, n int64) int64 {
	if n <= 0 {
		return 0
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	rec := s.getOrResetLocked(pixelID)
	rec.UsedBytes += n
	s.saveLocked()
	return rec.UsedBytes
}
