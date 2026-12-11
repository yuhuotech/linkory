package httpapi

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"github.com/linkory/linkory-server/internal/auth"
	"github.com/linkory/linkory-server/internal/database"
	"github.com/linkory/linkory-server/internal/messaging"
)

type wsConn struct {
	t *testing.T
	c *websocket.Conn
}

func dial(t *testing.T, srv *httptest.Server, token string) *wsConn {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(srv.URL, "http")+"/api/v1/ws",
		&websocket.DialOptions{HTTPHeader: http.Header{"Authorization": {"Bearer " + token}}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.CloseNow() })
	return &wsConn{t, c}
}

func (w *wsConn) send(typ string, data any) {
	raw, _ := json.Marshal(data)
	b, _ := json.Marshal(map[string]any{"v": 1, "type": typ, "data": json.RawMessage(raw)})
	if err := w.c.Write(context.Background(), websocket.MessageText, b); err != nil {
		w.t.Fatal(err)
	}
}

// expect reads frames until one of the given type arrives (other frames are skipped).
func (w *wsConn) expect(typ string) map[string]any {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for {
		_, b, err := w.c.Read(ctx)
		if err != nil {
			w.t.Fatalf("waiting for %s: %v", typ, err)
		}
		var env struct {
			Type string
			Data map[string]any
		}
		json.Unmarshal(b, &env)
		if env.Type == typ {
			return env.Data
		}
	}
}

func TestMessaging(t *testing.T) {
	h := setup(t)
	srv := httptest.NewServer(h)
	defer srv.Close()
	for _, u := range []string{"alice", "bob"} {
		call(h, "POST", "/api/v1/auth/register", "", map[string]any{"username": u, "password": "password123"})
	}
	a := login(t, h, "alice", "mac")
	b := login(t, h, "alice", "win")
	x := login(t, h, "bob", "bobmac")
	aTok, bTok := a["access_token"].(string), b["access_token"].(string)
	aID, bID := a["device_id"].(string), b["device_id"].(string)

	wa := dial(t, srv, aTok)
	wa.expect("presence.snapshot")
	wb := dial(t, srv, bTok)
	if got := wa.expect("device.online")["device_id"]; got != bID {
		t.Fatalf("presence: %v", got)
	}

	// AT-04 + delivery semantics: ack(server_received) != delivered.
	cid := uuid.NewString()
	msg := map[string]any{"client_msg_id": cid, "to_device_id": bID, "type": "text", "content": "你好"}
	wa.send("message.send", msg)
	ack := wa.expect("message.ack")
	if ack["status"] != "server_received" || ack["client_msg_id"] != cid {
		t.Fatalf("ack: %v", ack)
	}
	rcv := wb.expect("message.receive")
	if rcv["content"] != "你好" || rcv["from_device_id"] != aID {
		t.Fatalf("receive: %v", rcv)
	}
	wb.send("message.delivered", map[string]any{"message_id": rcv["id"]})
	if d := wa.expect("message.delivered"); d["message_id"] != ack["message_id"] {
		t.Fatalf("delivered: %v", d)
	}

	// Idempotent retry: same client_msg_id yields the same message, no second row.
	wa.send("message.send", msg)
	if ack2 := wa.expect("message.ack"); ack2["message_id"] != ack["message_id"] || ack2["duplicate"] != true {
		t.Fatalf("retry ack: %v", ack2)
	}

	// Cross-account target is rejected without revealing it exists.
	wa.send("message.send", map[string]any{"client_msg_id": uuid.NewString(), "to_device_id": x["device_id"], "type": "text", "content": "hi"})
	if e := wa.expect("error"); e["code"] != "not_found" {
		t.Fatalf("cross-account: %v", e)
	}

	// AT-05 offline sync: B disconnects, A sends, B reconnects and gets it once.
	wb.c.Close(websocket.StatusNormalClosure, "")
	if got := wa.expect("device.offline")["device_id"]; got != bID {
		t.Fatalf("offline presence: %v", got)
	}
	wa.send("message.send", map[string]any{"client_msg_id": uuid.NewString(), "to_device_id": bID, "type": "clipboard", "content": "offline-text"})
	wa.expect("message.ack")
	wb2 := dial(t, srv, bTok)
	if m := wb2.expect("message.receive"); m["content"] != "offline-text" || m["type"] != "clipboard" {
		t.Fatalf("offline sync: %v", m)
	}

	// History (both directions) and conversations.
	code, hist := call(h, "GET", "/api/v1/messages?peer_device_id="+bID, aTok, nil)
	if code != 200 || len(hist["messages"].([]any)) != 2 {
		t.Fatalf("history: %d %v", code, hist)
	}
	if code, _ := call(h, "GET", "/api/v1/messages?peer_device_id="+x["device_id"].(string), aTok, nil); code != 404 {
		t.Fatalf("cross-account history: %d", code)
	}
	if _, cv := call(h, "GET", "/api/v1/conversations", aTok, nil); len(cv["conversations"].([]any)) != 1 {
		t.Fatalf("conversations: %v", cv)
	}

	// AT-11: removing a device drops its live connection.
	if code, _ := call(h, "DELETE", "/api/v1/devices/"+bID, aTok, nil); code != 204 {
		t.Fatal("remove", code)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	for {
		if _, _, err := wb2.c.Read(ctx); err != nil {
			if ctx.Err() != nil {
				t.Fatal("removed device still connected")
			}
			break
		}
	}
}

// Browsers cannot set headers on a WebSocket: the token rides in the subprotocol list instead.
func TestWebSocketTokenViaSubprotocol(t *testing.T) {
	h := setup(t)
	srv := httptest.NewServer(h)
	defer srv.Close()
	call(h, "POST", "/api/v1/auth/register", "", map[string]any{"username": "dana", "password": "password123"})
	out := login(t, h, "dana", "mac")
	url := "ws" + strings.TrimPrefix(srv.URL, "http") + "/api/v1/ws"
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	c, _, err := websocket.Dial(ctx, url, &websocket.DialOptions{Subprotocols: []string{"linkory.v1", "bearer." + out["access_token"].(string)}})
	if err != nil {
		t.Fatal(err)
	}
	defer c.CloseNow()
	if c.Subprotocol() != "linkory.v1" {
		t.Fatalf("negotiated %q", c.Subprotocol())
	}
	(&wsConn{t, c}).expect("presence.snapshot")

	if _, resp, err := websocket.Dial(ctx, url, &websocket.DialOptions{Subprotocols: []string{"linkory.v1", "bearer.not-a-token"}}); err == nil || resp == nil || resp.StatusCode != 401 {
		t.Fatalf("bad token must be refused with 401: %v", err)
	}
}

// A page from another origin may open the WebSocket only if its host is on the list.
func TestWebSocketOriginCheck(t *testing.T) {
	dsn := os.Getenv("LINKORY_TEST_DSN")
	if dsn == "" {
		t.Skip("LINKORY_TEST_DSN not set")
	}
	db, err := database.Open(dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	h := setup(t) // creates the schema
	call(h, "POST", "/api/v1/auth/register", "", map[string]any{"username": "frank", "password": "password123"})
	tok := login(t, h, "frank", "mac")["access_token"].(string)

	hub := messaging.NewHub(db, &messaging.Store{DB: db})
	srv := httptest.NewServer(NewRouter(db, auth.NewService(db, []byte("test-secret-test-secret-test-secret"), time.Minute, time.Hour), hub, time.Hour, 1<<20,
		Options{CORSOrigins: []string{"https://my.example.com"}, Context: t.Context()}))
	defer srv.Close()
	url := "ws" + strings.TrimPrefix(srv.URL, "http") + "/api/v1/ws"
	dial := func(origin string) error {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		c, _, err := websocket.Dial(ctx, url, &websocket.DialOptions{
			HTTPHeader:   http.Header{"Origin": {origin}},
			Subprotocols: []string{"linkory.v1", "bearer." + tok},
		})
		if err == nil {
			c.CloseNow()
		}
		return err
	}
	if err := dial("https://my.example.com"); err != nil {
		t.Fatalf("listed origin refused: %v", err)
	}
	if err := dial("https://evil.example.org"); err == nil {
		t.Fatal("unlisted origin must be refused")
	}
}

func TestMessageMaxBytesAndUUIDNormalization(t *testing.T) {
	h := setup(t)
	srv := httptest.NewServer(h)
	defer srv.Close()
	call(h, "POST", "/api/v1/auth/register", "", map[string]any{"username": "msg64k", "password": "password123"})
	a, b := login(t, h, "msg64k", "mac"), login(t, h, "msg64k", "win")
	wa := dial(t, srv, a["access_token"].(string))
	wa.expect("presence.snapshot")
	bid := b["device_id"].(string)

	// 1. Exact MaxContentBytes (65,536 bytes) must persist cleanly (not fail MySQL TEXT 65,535 limit).
	big := strings.Repeat("a", messaging.MaxContentBytes)
	wa.send("message.send", map[string]any{"client_msg_id": "11111111-1111-4111-8111-111111111111", "to_device_id": bid, "type": "text", "content": big})
	ack := wa.expect("message.ack")
	if ack["status"] != "server_received" {
		t.Fatalf("64KiB message ack: %v", ack)
	}

	// 2. Non-canonical UUID forms (urn:uuid: and compact hex) must normalize to canonical 36-char UUID and deduplicate.
	wa.send("message.send", map[string]any{"client_msg_id": "urn:uuid:22222222-2222-4222-8222-222222222222", "to_device_id": bid, "type": "text", "content": "hi"})
	ack1 := wa.expect("message.ack")
	if ack1["duplicate"] != false {
		t.Fatalf("first urn:uuid send: %v", ack1)
	}
	wa.send("message.send", map[string]any{"client_msg_id": "22222222222242228222222222222222", "to_device_id": bid, "type": "text", "content": "hi"})
	ack2 := wa.expect("message.ack")
	if ack2["duplicate"] != true || ack2["message_id"] != ack1["message_id"] {
		t.Fatalf("compact UUID did not deduplicate: %v vs %v", ack2, ack1)
	}
}

func TestConcurrentMessageIdempotencyAndConversationCreation(t *testing.T) {
	h := setup(t)
	srv := httptest.NewServer(h)
	defer srv.Close()
	db, err := database.Open(os.Getenv("LINKORY_TEST_DSN"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	call(h, "POST", "/api/v1/auth/register", "", map[string]any{"username": "conc-msg", "password": "password123"})
	a, b := login(t, h, "conc-msg", "Mac"), login(t, h, "conc-msg", "Win")
	aid, bid := a["device_id"].(string), b["device_id"].(string)
	wsA := dial(t, srv, a["access_token"].(string))
	wsB := dial(t, srv, b["access_token"].(string))
	wsA.expect("presence.snapshot")
	wsB.expect("presence.snapshot")

	// First messages sent concurrently in opposite directions must both create/resolve the same conversation cleanly.
	errCh := make(chan error, 2)
	go func() {
		wsA.send("message.send", map[string]any{"client_msg_id": "33333333-3333-4333-8333-333333333331", "to_device_id": bid, "type": "text", "content": "a->b"})
		errCh <- nil
	}()
	go func() {
		wsB.send("message.send", map[string]any{"client_msg_id": "33333333-3333-4333-8333-333333333332", "to_device_id": aid, "type": "text", "content": "b->a"})
		errCh <- nil
	}()
	<-errCh
	<-errCh
	_ = wsA.expect("message.ack")
	_ = wsB.expect("message.ack")

	// Concurrent direct Store.Save calls with the same client_msg_id must deduplicate under InnoDB REPEATABLE READ.
	var uid uint64
	if err := db.QueryRow(`SELECT user_id FROM devices WHERE id=?`, aid).Scan(&uid); err != nil {
		t.Fatal(err)
	}
	store := &messaging.Store{DB: db}
	const workers = 6
	start := make(chan struct{})
	resIDs := make(chan string, workers)
	errs := make(chan error, workers)
	for i := 0; i < workers; i++ {
		go func() {
			<-start
			m, _, err := store.Save(context.Background(), uid, aid, bid, "44444444-4444-4444-8444-444444444444", "text", "race")
			if err != nil {
				errs <- err
				return
			}
			resIDs <- m.ID
		}()
	}
	close(start)
	var firstID string
	for i := 0; i < workers; i++ {
		select {
		case err := <-errs:
			t.Fatalf("concurrent duplicate Save failed: %v", err)
		case id := <-resIDs:
			if firstID == "" {
				firstID = id
			} else if id != firstID {
				t.Fatalf("mismatched deduplicated message IDs: %s vs %s", id, firstID)
			}
		}
	}

	// Concurrent direct Store.Save calls with distinct client_msg_ids on the same conversation must
	// not hit InnoDB S->X lock-upgrade deadlocks (MySQL error 1213).
	startDistinct := make(chan struct{})
	distinctErrs := make(chan error, 8)
	for i := 0; i < 8; i++ {
		i := i
		go func() {
			<-startDistinct
			cid := uuid.NewString()
			_, _, err := store.Save(context.Background(), uid, aid, bid, cid, "text", fmt.Sprintf("burst-%d", i))
			distinctErrs <- err
		}()
	}
	close(startDistinct)
	for i := 0; i < 8; i++ {
		if err := <-distinctErrs; err != nil {
			t.Fatalf("concurrent distinct Save on same conversation failed: %v", err)
		}
	}

	// Same-device second session changing password must immediately disconnect the older session's WS.
	code, second := call(h, "POST", "/api/v1/auth/login", "", map[string]any{
		"username": "conc-msg",
		"password": "password123",
		"device":   map[string]any{"device_id": aid, "name": "Mac", "type": "macos", "public_key": "pk-mac"},
	})
	if code != 200 {
		t.Fatalf("same-device relogin: %d %v", code, second)
	}
	code, out := call(h, "POST", "/api/v1/auth/password", second["access_token"].(string), map[string]any{
		"old_password": "password123",
		"new_password": "newpassword456",
	})
	if code != 204 {
		t.Fatalf("change password: %d %v", code, out)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	for {
		_, _, err := wsA.c.Read(ctx)
		if err != nil {
			if ctx.Err() != nil {
				t.Fatal("older session WS on same device must be disconnected after password change")
			}
			break
		}
	}
}
