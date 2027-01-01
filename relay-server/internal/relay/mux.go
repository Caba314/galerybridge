package relay

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
)

// 5-byte binary frame protocol over WebSocket Binary messages:
//   [0]     frameType (uint8)
//   [1..4]  streamID  (uint32 big-endian)
//   [5..]   payload   (raw HTTP/1.1 bytes)
const (
	frameOpen byte = 1
	frameData byte = 2
	frameFin  byte = 3
	frameRst  byte = 4
)

const muxHeaderSize = 5

var (
	errSessionClosed = errors.New("mux_session_closed")
	errStreamClosed  = errors.New("mux_stream_closed")
)

// MuxSession multiplexes concurrent bidirectional byte streams over a single WebSocket connection.
// Identical 5-byte framing is implemented in Android's RelayTunnelClient.kt.
type MuxSession struct {
	ws           *websocket.Conn
	ctx          context.Context
	cancel       context.CancelFunc
	writeMu      sync.Mutex
	mu           sync.Mutex
	streams      map[uint32]*MuxStream
	nextID       atomic.Uint32
	lastActivity atomic.Int64
	closed       atomic.Bool
	closeCh      chan struct{}
	acceptCh     chan *MuxStream
	isServer     bool
}

func NewMuxClient(ws *websocket.Conn) *MuxSession {
	return newMuxSession(ws, false)
}

func NewMuxServer(ws *websocket.Conn) *MuxSession {
	return newMuxSession(ws, true)
}

func newMuxSession(ws *websocket.Conn, isServer bool) *MuxSession {
	ctx, cancel := context.WithCancel(context.Background())
	s := &MuxSession{
		ws:       ws,
		ctx:      ctx,
		cancel:   cancel,
		streams:  make(map[uint32]*MuxStream),
		closeCh:  make(chan struct{}),
		acceptCh: make(chan *MuxStream, 64),
		isServer: isServer,
	}
	s.lastActivity.Store(time.Now().UnixNano())
	go s.readLoop()
	go s.pingLoop()
	return s
}

func (s *MuxSession) IsClosed() bool {
	return s.closed.Load()
}

func (s *MuxSession) CloseChan() <-chan struct{} {
	return s.closeCh
}

func (s *MuxSession) Close() error {
	if !s.closed.CompareAndSwap(false, true) {
		return nil
	}
	s.cancel()
	close(s.closeCh)

	s.mu.Lock()
	for id, st := range s.streams {
		st.closeLocal(io.EOF)
		delete(s.streams, id)
	}
	s.mu.Unlock()

	return s.ws.Close(websocket.StatusNormalClosure, "closed")
}

// Open opens a new multiplexed stream (used by Relay to reach Pixel).
func (s *MuxSession) Open() (net.Conn, error) {
	if s.IsClosed() {
		return nil, errSessionClosed
	}
	id := s.nextID.Add(1)
	st := newMuxStream(s, id)

	s.mu.Lock()
	if s.IsClosed() {
		s.mu.Unlock()
		return nil, errSessionClosed
	}
	s.streams[id] = st
	s.mu.Unlock()

	if err := s.sendFrame(frameOpen, id, nil); err != nil {
		s.removeStream(id)
		return nil, err
	}
	return st, nil
}

// Accept waits for the next inbound stream (used by Pixel / mock Pixel).
func (s *MuxSession) Accept() (net.Conn, error) {
	select {
	case st := <-s.acceptCh:
		return st, nil
	case <-s.closeCh:
		return nil, errSessionClosed
	}
}

func (s *MuxSession) removeStream(id uint32) {
	s.mu.Lock()
	delete(s.streams, id)
	s.mu.Unlock()
}

func (s *MuxSession) sendFrame(ftype byte, streamID uint32, payload []byte) error {
	if s.IsClosed() {
		return errSessionClosed
	}
	frame := make([]byte, muxHeaderSize+len(payload))
	frame[0] = ftype
	binary.BigEndian.PutUint32(frame[1:5], streamID)
	copy(frame[5:], payload)

	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	ctx, cancel := context.WithTimeout(s.ctx, 90*time.Second)
	defer cancel()
	return s.ws.Write(ctx, websocket.MessageBinary, frame)
}

func (s *MuxSession) pingLoop() {
	ticker := time.NewTicker(30 * time.Second)
	defer ticker.Stop()
	missedPings := 0
	for {
		select {
		case <-ticker.C:
			// If we received traffic from the receiver recently, the tunnel is alive;
			// don't kill an active upload just because its TCP pipe is busy.
			lastNs := s.lastActivity.Load()
			if time.Since(time.Unix(0, lastNs)) < 25*time.Second {
				missedPings = 0
				continue
			}
			ctx, cancel := context.WithTimeout(s.ctx, 30*time.Second)
			err := s.ws.Ping(ctx)
			cancel()
			if err != nil {
				missedPings++
				if missedPings >= 2 {
					_ = s.Close()
					return
				}
			} else {
				missedPings = 0
				s.lastActivity.Store(time.Now().UnixNano())
			}
		case <-s.closeCh:
			return
		}
	}
}

func (s *MuxSession) readLoop() {
	defer s.Close()
	for {
		msgType, data, err := s.ws.Read(s.ctx)
		if err != nil {
			return
		}
		s.lastActivity.Store(time.Now().UnixNano())
		if msgType != websocket.MessageBinary || len(data) < muxHeaderSize {
			continue
		}
		ftype := data[0]
		streamID := binary.BigEndian.Uint32(data[1:5])
		payload := data[5:]

		switch ftype {
		case frameOpen:
			if !s.isServer {
				continue
			}
			st := newMuxStream(s, streamID)
			s.mu.Lock()
			s.streams[streamID] = st
			s.mu.Unlock()
			select {
			case s.acceptCh <- st:
			case <-s.closeCh:
				return
			}
		case frameData:
			s.mu.Lock()
			st := s.streams[streamID]
			s.mu.Unlock()
			if st != nil && len(payload) > 0 {
				st.pushData(payload)
			}
		case frameFin:
			s.mu.Lock()
			st := s.streams[streamID]
			s.mu.Unlock()
			if st != nil {
				st.closeRemote()
			}
		case frameRst:
			s.mu.Lock()
			st := s.streams[streamID]
			delete(s.streams, streamID)
			s.mu.Unlock()
			if st != nil {
				st.closeLocal(io.ErrUnexpectedEOF)
			}
		}
	}
}

// MuxStream implements net.Conn over a MuxSession.
type MuxStream struct {
	session       *MuxSession
	id            uint32
	pr            *io.PipeReader
	pw            *io.PipeWriter
	closedOut     atomic.Bool
	closedIn      atomic.Bool
	deadlineMu    sync.Mutex
	deadlineTimer *time.Timer
}

func newMuxStream(session *MuxSession, id uint32) *MuxStream {
	pr, pw := io.Pipe()
	return &MuxStream{
		session: session,
		id:      id,
		pr:      pr,
		pw:      pw,
	}
}

func (st *MuxStream) pushData(data []byte) {
	if st.closedIn.Load() {
		return
	}
	_, _ = st.pw.Write(data)
}

func (st *MuxStream) closeRemote() {
	if st.closedIn.CompareAndSwap(false, true) {
		_ = st.pw.Close()
	}
}

func (st *MuxStream) closeLocal(err error) {
	if st.closedIn.CompareAndSwap(false, true) {
		_ = st.pw.CloseWithError(err)
	}
	st.closedOut.Store(true)
	st.stopDeadlineTimer()
}

func (st *MuxStream) Read(p []byte) (int, error) {
	return st.pr.Read(p)
}

func (st *MuxStream) Write(p []byte) (int, error) {
	if st.closedOut.Load() {
		return 0, errStreamClosed
	}
	const maxFramePayload = 64 * 1024
	total := 0
	for total < len(p) {
		end := total + maxFramePayload
		if end > len(p) {
			end = len(p)
		}
		if err := st.session.sendFrame(frameData, st.id, p[total:end]); err != nil {
			return total, err
		}
		total = end
	}
	return total, nil
}

func (st *MuxStream) CloseWrite() error {
	if st.closedOut.CompareAndSwap(false, true) {
		return st.session.sendFrame(frameFin, st.id, nil)
	}
	return nil
}

func (st *MuxStream) Close() error {
	st.stopDeadlineTimer()
	_ = st.CloseWrite()
	st.closeRemote()
	st.stopDeadlineTimer()
	st.session.removeStream(st.id)
	return nil
}

func (st *MuxStream) LocalAddr() net.Addr  { return dummyAddr("relay-mux-local") }
func (st *MuxStream) RemoteAddr() net.Addr { return dummyAddr("relay-mux-remote") }

func (st *MuxStream) stopDeadlineTimer() {
	st.deadlineMu.Lock()
	if st.deadlineTimer != nil {
		st.deadlineTimer.Stop()
		st.deadlineTimer = nil
	}
	st.deadlineMu.Unlock()
}

func (st *MuxStream) SetDeadline(t time.Time) error {
	st.deadlineMu.Lock()
	if st.deadlineTimer != nil {
		st.deadlineTimer.Stop()
		st.deadlineTimer = nil
	}
	if !t.IsZero() {
		d := time.Until(t)
		if d <= 0 {
			st.deadlineMu.Unlock()
			st.closeLocal(context.DeadlineExceeded)
			return nil
		}
		if !st.closedIn.Load() {
			st.deadlineTimer = time.AfterFunc(d, func() {
				if !st.closedIn.Load() {
					st.closeLocal(context.DeadlineExceeded)
				}
			})
		}
	}
	st.deadlineMu.Unlock()
	return nil
}

func (st *MuxStream) SetReadDeadline(t time.Time) error  { return st.SetDeadline(t) }
func (st *MuxStream) SetWriteDeadline(t time.Time) error { return nil }

type dummyAddr string

func (d dummyAddr) Network() string { return "pixelvault-mux" }
func (d dummyAddr) String() string  { return string(d) }
