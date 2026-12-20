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
	mu        sync.Mutex
	writeMu   sync.Mutex
	filePath  string
	records   map[string]*pixelQuotaRecord
	dirty     bool
	stopCh    chan struct{}
	doneCh    chan struct{}
	closeOnce sync.Once
}

func NewMonthlyQuotaStore(licensesFilePath string) *MonthlyQuotaStore {
	var filePath string
	if licensesFilePath != "" {
		filePath = filepath.Join(filepath.Dir(licensesFilePath), "monthly_quota.json")
	}
	s := &MonthlyQuotaStore{
		filePath: filePath,
		records:  make(map[string]*pixelQuotaRecord),
		stopCh:   make(chan struct{}),
		doneCh:   make(chan struct{}),
	}
	s.loadLocked()
	if s.filePath != "" {
		go s.flushLoop()
	} else {
		close(s.doneCh)
	}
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

func (s *MonthlyQuotaStore) flushLoop() {
	defer close(s.doneCh)
	ticker := time.NewTicker(20 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ticker.C:
			s.Flush()
		case <-s.stopCh:
			s.Flush()
			return
		}
	}
}

// Flush writes any pending quota updates to disk using a snapshot copy outside the store mutex.
func (s *MonthlyQuotaStore) Flush() {
	s.mu.Lock()
	if s.filePath == "" || !s.dirty {
		s.mu.Unlock()
		return
	}
	snapshot := make(map[string]pixelQuotaRecord, len(s.records))
	for k, rec := range s.records {
		if rec != nil {
			snapshot[k] = *rec
		}
	}
	s.dirty = false
	filePath := s.filePath
	s.mu.Unlock()

	s.writeMu.Lock()
	defer s.writeMu.Unlock()

	if err := os.MkdirAll(filepath.Dir(filePath), 0o700); err != nil {
		log.Printf("[quota] failed creating dir for %s: %v", filePath, err)
		s.markDirty()
		return
	}
	data, err := json.MarshalIndent(snapshot, "", "  ")
	if err != nil {
		log.Printf("[quota] failed marshaling %s: %v", filePath, err)
		s.markDirty()
		return
	}
	tmp := filePath + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		log.Printf("[quota] failed writing %s: %v", tmp, err)
		s.markDirty()
		return
	}
	if err := os.Rename(tmp, filePath); err != nil {
		log.Printf("[quota] failed renaming %s: %v", filePath, err)
		s.markDirty()
	}
}

func (s *MonthlyQuotaStore) markDirty() {
	s.mu.Lock()
	s.dirty = true
	s.mu.Unlock()
}

// Close stops the background flush loop and performs a final synchronous flush.
func (s *MonthlyQuotaStore) Close() {
	s.closeOnce.Do(func() {
		close(s.stopCh)
	})
	<-s.doneCh
}

func (s *MonthlyQuotaStore) getOrResetLocked(pixelID string) *pixelQuotaRecord {
	ym := currentUTCMonth()
	rec, ok := s.records[pixelID]
	if !ok || rec.Month != ym {
		rec = &pixelQuotaRecord{Month: ym, UsedBytes: 0}
		s.records[pixelID] = rec
		if ok {
			s.dirty = true
		}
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
	s.dirty = true
	return rec.UsedBytes
}
