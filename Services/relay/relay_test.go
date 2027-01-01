package main

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

const testToken = "test-only-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

var routeA, routeB = strings.Repeat("a", 64), strings.Repeat("b", 64)

type fixture struct {
	*relay
	url    string
	dialer websocket.Dialer
}

func setup(t *testing.T, r *relay) fixture {
	t.Helper()
	s := httptest.NewTLSServer(r)
	t.Cleanup(s.Close)
	return fixture{r, "wss" + strings.TrimPrefix(s.URL, "https") + "/v1/relay", websocket.Dialer{
		HandshakeTimeout: 3 * time.Second,
		TLSClientConfig:  s.Client().Transport.(*http.Transport).TLSClientConfig.Clone(),
	}}
}

func (f fixture) socket(t *testing.T) *websocket.Conn {
	t.Helper()
	c, _, err := f.dialer.Dial(f.url, http.Header{"Authorization": {"Bearer " + testToken}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	if err = c.SetReadDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	if err = c.SetWriteDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	return c
}

func (f fixture) open(t *testing.T, role, route string) *websocket.Conn {
	t.Helper()
	c := f.socket(t)
	if err := c.WriteJSON(map[string]any{"role": role, "route": route, "version": 1}); err != nil {
		t.Fatal(err)
	}
	return c
}

func receive(t *testing.T, c *websocket.Conn) control {
	t.Helper()
	kind, data, err := c.ReadMessage()
	if err != nil {
		t.Fatal(err)
	}
	var out control
	if kind != websocket.TextMessage || json.Unmarshal(data, &out) != nil || out.Version != 1 {
		t.Fatal("invalid control response")
	}
	return out
}

func expectError(t *testing.T, c *websocket.Conn, code string) {
	t.Helper()
	got := receive(t, c)
	if got != (control{Type: "error", Version: 1, Code: code}) {
		t.Fatalf("unexpected response %v", got)
	}
	expectClosed(t, c)
}

func expectClosed(t *testing.T, c *websocket.Conn) {
	t.Helper()
	_, _, err := c.ReadMessage()
	var netErr net.Error
	if err == nil || (errors.As(err, &netErr) && netErr.Timeout()) {
		t.Fatalf("expected disconnect, got %v", err)
	}
}

func (f fixture) register(t *testing.T, route string) *websocket.Conn {
	t.Helper()
	c := f.open(t, "host", route)
	if msg := receive(t, c); msg != (control{Type: "registered", Version: 1}) {
		t.Fatal(msg)
	}
	return c
}

func (f fixture) pair(t *testing.T, route string) (host, join *websocket.Conn, channel string) {
	t.Helper()
	host = f.register(t, route)
	join = f.open(t, "join", route)
	resp := receive(t, host)
	nonce, err := hex.DecodeString(resp.Channel)
	if resp.Type != "ready" || receive(t, join) != resp || len(nonce) != 16 || err != nil || resp.Channel != strings.ToLower(resp.Channel) {
		t.Fatal("endpoints did not receive the same fresh channel")
	}
	return host, join, resp.Channel
}

func (f fixture) waitEmpty(t *testing.T) {
	t.Helper()
	until := time.Now().Add(3 * time.Second)
	for {
		f.mu.Lock()
		empty := len(f.routes) == 0
		f.mu.Unlock()
		if empty && len(f.slots) == 0 {
			return
		}
		if time.Now().After(until) {
			t.Fatal("stale route or connection")
		}
		time.Sleep(2 * time.Millisecond)
	}
}

func TestAdmissionAndPlaintextPolicy(t *testing.T) {
	for _, addr := range []string{"127.0.0.1:8787", "[::1]:0"} {
		if !loopbackOnly(addr) {
			t.Fatal("expected loopback")
		}
	}
	for _, addr := range []string{":8787", "localhost:8787", "0.0.0.0:8000", "[::]:8787", "192.0.2.1:8787"} {
		if loopbackOnly(addr) {
			t.Fatal("expected TLS requirement")
		}
	}
	for _, token := range []string{"", strings.Repeat("a", 31), strings.Repeat("b", 129), testToken + "=", testToken + "\n"} {
		if tokenPattern.MatchString(token) {
			t.Fatal("accepted invalid token")
		}
	}
	f := setup(t, newRelay(testToken, 1))
	for _, test := range []struct {
		path    string
		headers http.Header
		status  int
	}{
		{"", nil, 401},
		{"", http.Header{"Authorization": {"Bearer invalid"}}, 401},
		{"", http.Header{"Authorization": {"Bearer " + testToken, "Bearer " + testToken}}, 401},
		{"?x=y", http.Header{"Authorization": {"Bearer " + testToken}}, 400},
		{"/", http.Header{"Authorization": {"Bearer " + testToken}}, 400},
		{"", http.Header{"Authorization": {"Bearer " + testToken}, "Origin": {"https://example.test"}}, 400},
	} {
		c, res, err := f.dialer.Dial(f.url+test.path, test.headers)
		if err == nil {
			c.Close()
			t.Fatal("unexpected upgrade")
		}
		if res == nil || res.StatusCode != test.status {
			t.Fatal("wrong rejection status")
		}
		res.Body.Close()
	}
	f.waitEmpty(t)
}

func TestStrictHello(t *testing.T) {
	f := setup(t, newRelay(testToken, 1))
	binary := f.socket(t)
	writeFrame(t, binary, []byte(`{"version":1,"role":"host","route":"`+routeA+`"}`))
	expectError(t, binary, "invalid")
	oversize := f.socket(t)
	if err := oversize.WriteMessage(websocket.TextMessage, bytes.Repeat([]byte{'x'}, 1025)); err != nil {
		t.Fatal(err)
	}
	expectClosed(t, oversize)
	for _, payload := range []string{
		"{}", "{", "[]",
		`{"version":1,"role":"host","route":"` + strings.ToUpper(routeA) + `"}`,
		`{"version":1,"role":"other","route":"` + routeA + `"}`,
		`{"version":1,"role":"host","route":"` + routeA + `","extra":0}`,
		`{"version":1,"role":"host","route":"` + routeA + `","role":"join"}`,
		`{"version":1,"role":"host","route":"` + routeA + `"} {}`,
		`{"version":1,"role":"host"}`,
	} {
		c := f.socket(t)
		if err := c.WriteMessage(websocket.TextMessage, []byte(payload)); err != nil {
			t.Fatal(err)
		}
		expectError(t, c, "invalid")
	}
	c := f.socket(t)
	if err := c.WriteJSON(map[string]any{"version": 2, "role": "host", "route": routeA}); err != nil {
		t.Fatal(err)
	}
	expectError(t, c, "version")
	expectError(t, f.open(t, "join", routeA), "offline")
	f.waitEmpty(t)
}

func writeFrame(t *testing.T, c *websocket.Conn, data []byte) {
	t.Helper()
	if err := c.WriteMessage(websocket.BinaryMessage, data); err != nil {
		t.Fatal(err)
	}
}

func readFrame(t *testing.T, c *websocket.Conn, want []byte) {
	t.Helper()
	kind, got, err := c.ReadMessage()
	if err != nil || kind != websocket.BinaryMessage || !bytes.Equal(got, want) {
		t.Fatalf("frame mismatch: got %d bytes, want %d, error %v", len(got), len(want), err)
	}
}

func TestIndependentOrderedChannelsAndFreshRegistration(t *testing.T) {
	f := setup(t, newRelay(testToken, 2))
	macA, phoneA, a := f.pair(t, routeA)
	macB, phoneB, b := f.pair(t, routeB)
	if a == b {
		t.Fatal("repeated channel ID")
	}
	expectError(t, f.open(t, "host", routeA), "busy")
	expectError(t, f.open(t, "join", routeB), "busy")
	small := bytes.Repeat([]byte{0xfe}, 33)
	large := bytes.Repeat([]byte{0x7f}, 1048608)
	writeFrame(t, phoneA, small)
	writeFrame(t, phoneA, large)
	writeFrame(t, macB, small)
	readFrame(t, phoneB, small)
	readFrame(t, macA, small)
	readFrame(t, macA, large)
	macA.Close()
	expectClosed(t, phoneA)
	writeFrame(t, phoneB, small)
	readFrame(t, macB, small)
	expectError(t, f.open(t, "join", routeA), "offline")
	next, client, channel := f.pair(t, routeA)
	if channel == a || channel == b {
		t.Fatal("reused channel")
	}
	writeFrame(t, next, large)
	readFrame(t, client, large)
	phoneB.Close()
	client.Close()
	expectClosed(t, macB)
	expectClosed(t, next)
	f.waitEmpty(t)
}

func TestInvalidFrameClosesOnlyItsRoom(t *testing.T) {
	f := setup(t, newRelay(testToken, 2))
	for _, test := range []struct{ kind, n int }{
		{websocket.BinaryMessage, 32},
		{websocket.BinaryMessage, 1048609},
		{websocket.TextMessage, 33},
	} {
		mac, phone, _ := f.pair(t, routeA)
		// An over-limit write may fail before the client finishes sending.
		_ = phone.WriteMessage(test.kind, bytes.Repeat([]byte{'x'}, test.n))
		expectClosed(t, mac)
		expectClosed(t, phone)
		f.waitEmpty(t)
	}
	host := f.register(t, routeB)
	writeFrame(t, host, bytes.Repeat([]byte{'z'}, 33))
	expectClosed(t, host)
	f.waitEmpty(t)
}

func TestCapacityAndIdleHostRelease(t *testing.T) {
	f := setup(t, newRelay(testToken, 1))
	host := f.register(t, routeA)
	expectError(t, f.open(t, "host", routeB), "capacity")
	host.Close()
	f.waitEmpty(t)
	host = f.register(t, routeB)
	host.Close()
	f.waitEmpty(t)
}

func TestPendingRegistrationsAreBounded(t *testing.T) {
	f := setup(t, newRelay(testToken, 1))
	// No hello yet, so none of these authenticated sockets owns a route.
	pending := make([]*websocket.Conn, cap(f.slots))
	for i := range pending {
		pending[i] = f.socket(t)
	}
	c, res, err := f.dialer.Dial(f.url, http.Header{"Authorization": {"Bearer " + testToken}})
	if err == nil {
		c.Close()
		t.Fatal("exceeded the connection cap")
	}
	if res == nil || res.StatusCode != http.StatusServiceUnavailable {
		t.Fatal("expected HTTP 503")
	}
	res.Body.Close()
	for _, conn := range pending {
		conn.Close()
	}
	f.waitEmpty(t)
	f.register(t, routeA).Close()
	f.waitEmpty(t)
}

func TestPingAndLostIdleHost(t *testing.T) {
	r := newRelay(testToken, 1)
	r.pingEvery = 25 * time.Millisecond
	r.pongWait = 300 * time.Millisecond
	f := setup(t, r)
	host := f.register(t, routeA)
	// ReadMessage processes pings and replies with pongs until the join.
	done := make(chan error, 1)
	go func() {
		_, _, err := host.ReadMessage()
		done <- err
	}()
	time.Sleep(2 * r.pongWait)
	phone := f.open(t, "join", routeA)
	if receive(t, phone).Type != "ready" {
		t.Fatal("lost responsive host")
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	phone.Close()
	f.waitEmpty(t)
	f.register(t, routeA)
	// No read loop on the new host. It cannot answer the pings.
	f.waitEmpty(t)
}

func TestConcurrentJoinIsExclusive(t *testing.T) {
	f := setup(t, newRelay(testToken, 1))
	host := f.register(t, routeA)
	clients := []*websocket.Conn{f.socket(t), f.socket(t)}
	start := make(chan struct{})
	done := make(chan error, 2)
	for _, c := range clients {
		go func() {
			<-start
			done <- c.WriteJSON(map[string]any{"role": "join", "route": routeA, "version": 1})
		}()
	}
	close(start)
	for range clients {
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
	ready := receive(t, host)
	if ready.Type != "ready" {
		t.Fatal(ready)
	}
	winners := 0
	for _, c := range clients {
		x := receive(t, c)
		switch {
		case x == ready:
			winners++
		case x.Code != "busy":
			t.Fatal("lost an admission decision")
		}
	}
	if winners != 1 {
		t.Fatal("expected one join")
	}
	host.Close()
	f.waitEmpty(t)
}
