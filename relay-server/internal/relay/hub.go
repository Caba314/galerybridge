package relay

import (
	"errors"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

var (
	ErrPixelOffline   = errors.New("pixel_offline")
	ErrTooManyStreams = errors.New("too_many_streams")
	ErrHubCapacity    = errors.New("relay_capacity_reached")
)

// TunnelSession represents a single connected Pixel's multiplexed WebSocket session.
type TunnelSession struct {
	PixelID       string
	Session       *MuxSession
	ConnectedAt   time.Time
	activeStreams atomic.Int64
	bytesRelayed  atomic.Int64
}

func (t *TunnelSession) ActiveStreams() int64 {
	return t.activeStreams.Load()
}

func (t *TunnelSession) BytesRelayed() int64 {
	return t.bytesRelayed.Load()
}

// Hub manages all active Pixel tunnel sessions in memory (zero disk storage).
type Hub struct {
	mu                 sync.RWMutex
	tunnels            map[string]*TunnelSession
	maxTunnels         int
	maxStreamsPerPixel int64
	totalActiveStreams atomic.Int64
	totalBytesRelayed  atomic.Int64
}

func NewHub(maxTunnels int, maxStreamsPerPixel int) *Hub {
	if maxTunnels <= 0 {
		maxTunnels = 2000
	}
	if maxStreamsPerPixel <= 0 {
		maxStreamsPerPixel = 16
	}
	return &Hub{
		tunnels:            make(map[string]*TunnelSession),
		maxTunnels:         maxTunnels,
		maxStreamsPerPixel: int64(maxStreamsPerPixel),
	}
}

// Register stores a new MuxSession for pixelID, closing any previous stale session.
func (h *Hub) Register(pixelID string, session *MuxSession) (*TunnelSession, error) {
	ts := &TunnelSession{
		PixelID:     pixelID,
		Session:     session,
		ConnectedAt: time.Now().UTC(),
	}

	h.mu.Lock()
	existing, exists := h.tunnels[pixelID]
	if !exists && len(h.tunnels) >= h.maxTunnels {
		h.mu.Unlock()
		return nil, ErrHubCapacity
	}
	h.tunnels[pixelID] = ts
	h.mu.Unlock()

	if existing != nil && existing.Session != nil {
		_ = existing.Session.Close()
	}
	return ts, nil
}

// Unregister removes ts only if it is still the active session for pixelID.
func (h *Hub) Unregister(ts *TunnelSession) {
	if ts == nil {
		return
	}
	h.mu.Lock()
	if cur, ok := h.tunnels[ts.PixelID]; ok && cur == ts {
		delete(h.tunnels, ts.PixelID)
	}
	h.mu.Unlock()
	if ts.Session != nil {
		_ = ts.Session.Close()
	}
}

// OpenStream opens a multiplexed stream to the target Pixel and returns a release callback.
func (h *Hub) OpenStream(pixelID string) (net.Conn, func(bytesTransferred int64), error) {
	h.mu.RLock()
	ts, ok := h.tunnels[pixelID]
	h.mu.RUnlock()
	if !ok || ts == nil || ts.Session == nil || ts.Session.IsClosed() {
		return nil, nil, ErrPixelOffline
	}

	if ts.activeStreams.Add(1) > h.maxStreamsPerPixel {
		ts.activeStreams.Add(-1)
		return nil, nil, ErrTooManyStreams
	}
	h.totalActiveStreams.Add(1)

	stream, err := ts.Session.Open()
	if err != nil {
		ts.activeStreams.Add(-1)
		h.totalActiveStreams.Add(-1)
		if ts.Session.IsClosed() {
			h.Unregister(ts)
			return nil, nil, ErrPixelOffline
		}
		return nil, nil, err
	}

	var released atomic.Bool
	release := func(bytesTransferred int64) {
		if !released.CompareAndSwap(false, true) {
			return
		}
		_ = stream.Close()
		ts.activeStreams.Add(-1)
		h.totalActiveStreams.Add(-1)
		if bytesTransferred > 0 {
			ts.bytesRelayed.Add(bytesTransferred)
			h.totalBytesRelayed.Add(bytesTransferred)
		}
	}
	return stream, release, nil
}

type HubStats struct {
	ConnectedTunnels int   `json:"connectedTunnels"`
	ActiveStreams    int64 `json:"activeStreams"`
	TotalBytes       int64 `json:"totalBytesRelayed"`
}

func (h *Hub) Stats() HubStats {
	h.mu.RLock()
	count := len(h.tunnels)
	h.mu.RUnlock()
	return HubStats{
		ConnectedTunnels: count,
		ActiveStreams:    h.totalActiveStreams.Load(),
		TotalBytes:       h.totalBytesRelayed.Load(),
	}
}

// CloseAll closes all active Pixel sessions during graceful shutdown.
func (h *Hub) CloseAll() {
	h.mu.Lock()
	sessions := make([]*TunnelSession, 0, len(h.tunnels))
	for _, ts := range h.tunnels {
		sessions = append(sessions, ts)
	}
	h.tunnels = make(map[string]*TunnelSession)
	h.mu.Unlock()

	for _, ts := range sessions {
		if ts.Session != nil {
			_ = ts.Session.Close()
		}
	}
}
