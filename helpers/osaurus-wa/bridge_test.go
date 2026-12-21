package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

// newCapturingBridge returns a bridge whose notifications land in a buffer,
// plus a reader that decodes them as {method, params} pairs.
func newCapturingBridge() (*bridge, func() []map[string]any) {
	var buf bytes.Buffer
	writer := &stdioWriter{out: bufio.NewWriter(&buf)}
	read := func() []map[string]any {
		writer.mu.Lock()
		defer writer.mu.Unlock()
		var lines []map[string]any
		for _, line := range strings.Split(strings.TrimSpace(buf.String()), "\n") {
			if line == "" {
				continue
			}
			var payload map[string]any
			if err := json.Unmarshal([]byte(line), &payload); err == nil {
				lines = append(lines, payload)
			}
		}
		return lines
	}
	return &bridge{writer: writer}, read
}

func notificationsNamed(lines []map[string]any, method string) []map[string]any {
	var matched []map[string]any
	for _, line := range lines {
		if line["method"] == method {
			params, _ := line["params"].(map[string]any)
			matched = append(matched, params)
		}
	}
	return matched
}

func waitFor(t *testing.T, condition func() bool) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for !condition() {
		if time.Now().After(deadline) {
			t.Fatal("condition not met within 2s")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// restoreWAVersion undoes SetWAVersion calls, which change process-wide state.
func restoreWAVersion(t *testing.T) {
	original := store.GetWAVersion()
	t.Cleanup(func() { store.SetWAVersion(original) })
}

func TestRotateQRCodesSwapsOnlyTheSecretField(t *testing.T) {
	codes := []string{
		"https://wa.me/settings/linked_devices#ref1,noise,identity,OLD,client",
		"https://wa.me/settings/linked_devices#ref2,noise,identity,OLD,client",
		// A field that merely contains the old secret must not change.
		"https://wa.me/settings/linked_devices#ref3,noiseOLD,identity,other,client",
	}
	original := append([]string(nil), codes...)
	got := rotateQRCodes(codes, "OLD", "NEW")
	want := []string{
		"https://wa.me/settings/linked_devices#ref1,noise,identity,NEW,client",
		"https://wa.me/settings/linked_devices#ref2,noise,identity,NEW,client",
		"https://wa.me/settings/linked_devices#ref3,noiseOLD,identity,other,client",
	}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("code %d = %q, want %q", i, got[i], want[i])
		}
		if codes[i] != original[i] {
			t.Errorf("input code %d was mutated to %q", i, codes[i])
		}
	}
	if same := rotateQRCodes(codes, "", "NEW"); same[0] != codes[0] {
		t.Errorf("empty old secret must not rewrite anything, got %q", same[0])
	}
}

// companion_reg_refresh: whatsmeow rotates the ADV secret mid-pairing; the
// bridge must immediately re-show the code on screen with the new secret
// and keep the not-yet-shown codes, rewritten too.
func TestRotateADVSecretReemitsPendingCodes(t *testing.T) {
	b, read := newCapturingBridge()
	b.loginActive = true
	defer b.finishLogin(nil)

	b.handleLoginEvent(&events.QR{Codes: []string{"ref1,n,i,OLD,c", "ref2,n,i,OLD,c"}})
	waitFor(t, func() bool { return len(notificationsNamed(read(), "qr")) == 1 })

	b.handleLoginEvent(&events.RotateADVSecret{OldSecret: "OLD", NewSecret: "NEW"})
	waitFor(t, func() bool { return len(notificationsNamed(read(), "qr")) == 2 })

	qrs := notificationsNamed(read(), "qr")
	if qrs[0]["code"] != "ref1,n,i,OLD,c" || qrs[1]["code"] != "ref1,n,i,NEW,c" {
		t.Fatalf("unexpected QR sequence: %v", qrs)
	}
	b.mu.Lock()
	pending := append([]string(nil), b.loginQRCodes...)
	b.mu.Unlock()
	if len(pending) != 2 || pending[1] != "ref2,n,i,NEW,c" {
		t.Fatalf("pending codes not rotated: %v", pending)
	}
}

// Once the phone has scanned and a passkey exchange is running, a secret
// rotation must not put a QR code back on screen.
func TestRotateADVSecretIgnoredDuringPasskeyExchange(t *testing.T) {
	b, read := newCapturingBridge()
	b.loginActive = true
	b.passkeyDance = true
	defer b.finishLogin(nil)

	b.loginQRCodes = []string{"ref1,n,i,OLD,c"}
	b.handleLoginEvent(&events.RotateADVSecret{OldSecret: "OLD", NewSecret: "NEW"})
	time.Sleep(50 * time.Millisecond)
	if qrs := notificationsNamed(read(), "qr"); len(qrs) != 0 {
		t.Fatalf("expected no QR during passkey exchange, got %v", qrs)
	}
}

func TestRefreshWAVersionAppliesNewerVersionOnce(t *testing.T) {
	restoreWAVersion(t)
	current := store.GetWAVersion()
	newer := store.WAVersionContainer{current[0], current[1], current[2] + 1}
	calls := 0
	b := &bridge{fetchLatestVersion: func(context.Context) (*store.WAVersionContainer, error) {
		calls++
		return &newer, nil
	}}

	if !b.refreshWAVersion() {
		t.Fatal("expected the newer version to be applied")
	}
	if store.GetWAVersion() != newer {
		t.Fatalf("version = %s, want %s", store.GetWAVersion(), newer)
	}
	if b.refreshWAVersion() {
		t.Fatal("a second refresh in the same bridge must not apply again")
	}
	if calls != 1 {
		t.Fatalf("fetch called %d times, want 1", calls)
	}
}

func TestRefreshWAVersionRefusesStaleOrFailedFetch(t *testing.T) {
	restoreWAVersion(t)
	current := store.GetWAVersion()
	older := store.WAVersionContainer{current[0], current[1], current[2] - 1}
	cases := map[string]func(context.Context) (*store.WAVersionContainer, error){
		"same version": func(context.Context) (*store.WAVersionContainer, error) {
			return &current, nil
		},
		"older version": func(context.Context) (*store.WAVersionContainer, error) {
			return &older, nil
		},
		"fetch error": func(context.Context) (*store.WAVersionContainer, error) {
			return nil, errors.New("offline")
		},
	}
	for name, fetch := range cases {
		b := &bridge{fetchLatestVersion: fetch}
		if b.refreshWAVersion() {
			t.Errorf("%s: refresh must not apply", name)
		}
		if store.GetWAVersion() != current {
			t.Errorf("%s: version changed to %s", name, store.GetWAVersion())
		}
	}
}

// When the version cannot be refreshed, a pairing session must end with the
// outdated error, a watch stream must get a client_outdated error, and later
// RPCs must fail fast instead of waiting out the 15s login timeout.
func TestClientOutdatedWithoutNewerVersionReportsOutdated(t *testing.T) {
	restoreWAVersion(t)
	b, read := newCapturingBridge()
	b.fetchLatestVersion = func(context.Context) (*store.WAVersionContainer, error) {
		return nil, errors.New("offline")
	}
	b.loginActive = true
	b.watching = true

	b.recoverClientOutdated()

	lines := read()
	logins := notificationsNamed(lines, "login")
	if len(logins) != 1 || logins[0]["status"] != "error" || logins[0]["detail"] != clientOutdatedDetail {
		t.Fatalf("expected one outdated login error, got %v", logins)
	}
	watchErrors := notificationsNamed(lines, "error")
	if len(watchErrors) != 1 || watchErrors[0]["reason"] != "client_outdated" {
		t.Fatalf("expected one client_outdated watch error, got %v", watchErrors)
	}
	if !b.isOutdated() {
		t.Fatal("expected the bridge to remember the rejection")
	}
}

func TestEnsureConnectedFailsFastWhenOutdated(t *testing.T) {
	b, err := newBridge(t.TempDir())
	if err != nil {
		t.Fatalf("newBridge: %v", err)
	}
	defer b.close()
	linked := types.NewJID("15551234567", types.DefaultUserServer)
	b.client.Store.ID = &linked
	b.outdated = true

	start := time.Now()
	rpcErr := b.ensureConnected()
	if rpcErr == nil || rpcErr.Message != clientOutdatedDetail {
		t.Fatalf("expected the outdated error, got %+v", rpcErr)
	}
	if elapsed := time.Since(start); elapsed > time.Second {
		t.Fatalf("expected an immediate refusal, took %v", elapsed)
	}
}

// After a logout or remote unlink, whatsmeow marks the device Deleted and
// swaps its stores for failing stubs, so Connect refuses with
// ErrDeviceDeleted and the phone could never re-pair through the same
// long-lived helper process. resetClientForPairing must hand the bridge a
// fresh, usable device + client.
func TestResetClientForPairingReplacesDeletedDevice(t *testing.T) {
	b, err := newBridge(t.TempDir())
	if err != nil {
		t.Fatalf("newBridge: %v", err)
	}
	defer b.close()

	// Simulate what whatsmeow's Device.Delete does on unlink (the real call
	// needs a linked JID, which a unit test doesn't have).
	b.client.Store.Deleted = true

	old := b.client
	b.resetClientForPairing()
	if b.client == old {
		t.Fatal("expected a new client after reset")
	}
	if b.client.Store.Deleted {
		t.Fatal("expected the replacement device to be usable")
	}
	if b.client.Store.ID != nil {
		t.Fatal("expected the replacement device to be unlinked")
	}
}

// The passkey response RPC must reject malformed input up front (-32602)
// before anything reaches the wire: missing param, non-JSON payload, and
// assertions missing required WebAuthn fields.
func TestHandlePasskeyResponseValidation(t *testing.T) {
	b := &bridge{}
	cases := map[string]string{
		"missing params":       ``,
		"missing response":     `{}`,
		"payload not json":     `{"response_json":"not json"}`,
		"incomplete assertion": `{"response_json":"{\"id\":\"\",\"rawId\":\"\",\"response\":{}}"}`,
	}
	for name, params := range cases {
		var raw json.RawMessage
		if params != "" {
			raw = json.RawMessage(params)
		}
		result, rpcErr := b.handlePasskeyResponse(raw)
		if result != nil || rpcErr == nil || rpcErr.Code != -32602 {
			t.Errorf("%s: expected -32602 refusal, got result=%v err=%+v", name, result, rpcErr)
		}
	}
}

// Helper-written media paths must never traverse or hide: no separators,
// no leading dots, bounded length.
func TestSanitizeFileName(t *testing.T) {
	cases := map[string]string{
		"photo.jpg": "photo.jpg",
		// Separators are replaced and leading dots stripped, so the result
		// can never traverse out of the media directory.
		"../../etc/passwd":   "_.._etc_passwd",
		".hidden":            "hidden",
		"weird name (1).png": "weird_name__1_.png",
		"a/b\\c:d.pdf":       "a_b_c_d.pdf",
	}
	for input, want := range cases {
		if got := sanitizeFileName(input); got != want {
			t.Errorf("sanitizeFileName(%q) = %q, want %q", input, got, want)
		}
	}

	long := strings.Repeat("x", 200) + ".jpg"
	sanitized := sanitizeFileName(long)
	if len(sanitized) != 120 {
		t.Errorf("long name should truncate to 120 chars, got %d", len(sanitized))
	}
	if !strings.HasSuffix(sanitized, ".jpg") {
		t.Errorf("truncation must keep the tail (extension), got %q", sanitized)
	}
}

func TestExtensionForMime(t *testing.T) {
	cases := []struct {
		mimetype  string
		mediaType string
		want      string
	}{
		{"image/jpeg", "image", ".jpg"},
		{"image/jpeg; codecs=whatever", "image", ".jpg"},
		{"video/mp4", "video", ".mp4"},
		{"audio/ogg", "audio", ".ogg"},
		{"application/pdf", "document", ".pdf"},
		// Unknown MIME falls back by media class.
		{"application/x-unknown-thing", "image", ".jpg"},
	}
	for _, c := range cases {
		if got := extensionForMime(c.mimetype, c.mediaType); got != c.want {
			t.Errorf("extensionForMime(%q, %q) = %q, want %q", c.mimetype, c.mediaType, got, c.want)
		}
	}
}
