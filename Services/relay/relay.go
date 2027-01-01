package main

import (
	"bytes"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"regexp"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/gorilla/websocket"
)

const (
	protocolVersion = 1
	minFrame        = 33
	maxFrame        = (1 << 20) + 4 + 28 // LAN body, length prefix and endpoint wrapping.
	helloTimeout    = 5 * time.Second
	writeTimeout    = 8 * time.Second
)

var routePattern = regexp.MustCompile(`^[0-9a-f]{64}$`)

type relay struct {
	bearer              []byte
	slots               chan struct{}
	pingEvery, pongWait time.Duration
	maxRoutes           int

	mu     sync.Mutex
	routes map[string]*room
}

// The registry lock never spans network I/O. Each room serializes its own
// registration and ready messages before the two forwarding loops take over.
type room struct {
	mu         sync.Mutex
	host, join *websocket.Conn
	closed     bool
}

func newRelay(token string, limit int) *relay {
	return &relay{
		bearer:    []byte("Bearer " + token),
		slots:     make(chan struct{}, 2*limit+16),
		pingEvery: 20 * time.Second,
		pongWait:  60 * time.Second,
		maxRoutes: limit,
		routes:    make(map[string]*room),
	}
}

type hello struct {
	version     int
	role, route string
}

// The first message has exactly three distinct fields. Do not echo invalid
// values back to callers or write them to server logs.
func parseHello(data []byte) (hello, string) {
	var h hello
	d := json.NewDecoder(bytes.NewReader(data))
	start, err := d.Token()
	if !utf8.Valid(data) || err != nil || start != json.Delim('{') {
		return h, "invalid"
	}
	fields := map[string]any{"version": &h.version, "role": &h.role, "route": &h.route}
	for d.More() {
		token, err := d.Token()
		key, ok := token.(string)
		if !ok || err != nil || fields[key] == nil || d.Decode(fields[key]) != nil {
			return h, "invalid"
		}
		delete(fields, key)
	}
	end, err := d.Token()
	if err != nil || end != json.Delim('}') || len(fields) > 0 || d.Decode(new(any)) != io.EOF {
		return h, "invalid"
	}
	if h.version != protocolVersion {
		return h, "version"
	}
	if (h.role != "host" && h.role != "join") || !routePattern.MatchString(h.route) {
		return h, "invalid"
	}
	return h, ""
}

type control struct {
	Type    string `json:"type"`
	Version int    `json:"version"`
	Channel string `json:"channel,omitempty"`
	Code    string `json:"code,omitempty"`
}

func send(c *websocket.Conn, msg control) error {
	msg.Version = protocolVersion
	if err := c.SetWriteDeadline(time.Now().Add(writeTimeout)); err != nil {
		return err
	}
	return c.WriteJSON(msg)
}

func (s *relay) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	if req.Method != http.MethodGet || req.URL.EscapedPath() != "/v1/relay" ||
		req.URL.RawQuery != "" || req.URL.ForceQuery || len(req.Header.Values("Origin")) != 0 {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	auth := req.Header.Values("Authorization")
	if len(auth) != 1 || subtle.ConstantTimeCompare([]byte(auth[0]), s.bearer) != 1 {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	select {
	case s.slots <- struct{}{}:
		defer func() { <-s.slots }()
	default:
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	up := websocket.Upgrader{HandshakeTimeout: helloTimeout}
	c, err := up.Upgrade(w, req, nil)
	if err != nil {
		return
	}
	defer c.Close()
	c.SetReadLimit(1024)
	if c.SetReadDeadline(time.Now().Add(helloTimeout)) != nil {
		return
	}
	typ, data, err := c.ReadMessage()
	if err != nil {
		return
	}
	h, code := parseHello(data)
	if typ != websocket.TextMessage {
		code = "invalid"
	}
	if code != "" {
		send(c, control{Type: "error", Code: code})
		return
	}
	c.SetReadLimit(maxFrame)
	if c.SetReadDeadline(time.Now().Add(s.pongWait)) != nil {
		return
	}
	c.SetPongHandler(func(string) error {
		return c.SetReadDeadline(time.Now().Add(s.pongWait))
	})
	r, code := s.attach(h, c)
	if code != "" {
		send(c, control{Type: "error", Code: code})
		return
	}
	if r == nil {
		return
	}
	defer s.release(h.route, r)

	done := make(chan struct{})
	defer close(done)
	go s.keepAlive(c, done)
	r.forward(c)
}

func (s *relay) attach(h hello, c *websocket.Conn) (*room, string) {
	s.mu.Lock()
	r := s.routes[h.route]
	if h.role == "host" {
		if r != nil {
			s.mu.Unlock()
			return nil, "busy"
		}
		if len(s.routes) >= s.maxRoutes {
			s.mu.Unlock()
			return nil, "capacity"
		}
		r = &room{host: c}
		r.mu.Lock()
		s.routes[h.route] = r
		s.mu.Unlock()
		err := send(c, control{Type: "registered"})
		r.mu.Unlock()
		if err != nil {
			s.release(h.route, r)
			return nil, ""
		}
		return r, ""
	}
	s.mu.Unlock()
	if r == nil {
		return nil, "offline"
	}

	r.mu.Lock()
	if r.closed {
		r.mu.Unlock()
		return nil, "offline"
	}
	if r.join != nil {
		r.mu.Unlock()
		return nil, "busy"
	}
	r.join = c
	var nonce [16]byte
	_, err := rand.Read(nonce[:])
	ready := control{Type: "ready", Channel: hex.EncodeToString(nonce[:])}
	if err == nil {
		err = send(r.host, ready)
	}
	if err == nil {
		err = send(c, ready)
	}
	r.mu.Unlock()
	if err != nil {
		s.release(h.route, r)
		return nil, ""
	}
	return r, ""
}

func (s *relay) release(route string, r *room) {
	r.mu.Lock()
	if r.closed {
		r.mu.Unlock()
		return
	}
	r.closed = true
	r.mu.Unlock()
	s.mu.Lock()
	if s.routes[route] == r {
		delete(s.routes, route)
	}
	s.mu.Unlock()
	r.host.Close()
	if r.join != nil {
		r.join.Close()
	}
}

// One reader per connection, which is also the sole data writer for its
// counterpart. Backpressure stops reading the next message. A stalled write
// aborts both sockets; there is no application queue to drain or replay.
func (r *room) forward(src *websocket.Conn) {
	for {
		typ, reader, err := src.NextReader()
		if err != nil || typ != websocket.BinaryMessage {
			return
		}
		r.mu.Lock()
		dst := r.join
		if src == r.join {
			dst = r.host
		}
		r.mu.Unlock()
		if dst == nil {
			return
		}
		data, err := io.ReadAll(reader)
		if err != nil || len(data) < minFrame || len(data) > maxFrame {
			return
		}
		if dst.SetWriteDeadline(time.Now().Add(writeTimeout)) != nil ||
			dst.WriteMessage(websocket.BinaryMessage, data) != nil {
			return
		}
	}
}

// Gorilla permits concurrent control writes. The read loop stays active even
// on an idle, unpaired host so that disconnects and pongs are always observed.
func (s *relay) keepAlive(c *websocket.Conn, done <-chan struct{}) {
	ticker := time.NewTicker(s.pingEvery)
	defer ticker.Stop()
	for {
		select {
		case <-done:
			return
		case <-ticker.C:
			if c.WriteControl(websocket.PingMessage, nil, time.Now().Add(writeTimeout)) != nil {
				c.Close()
				return
			}
		}
	}
}
