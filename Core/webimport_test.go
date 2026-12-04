package main

import (
	"context"
	"fmt"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func webImportTestStore(tb testing.TB) *Store {
	tb.Helper()
	store, err := OpenStore(filepath.Join(tb.TempDir(), "app.db"))
	if err != nil {
		tb.Fatal(err)
	}
	tb.Cleanup(func() { _ = store.db.Close() })
	return store
}

func TestParseAge(t *testing.T) {
	day := 24 * time.Hour
	cases := map[string]time.Duration{
		"6 órája": 6 * time.Hour, "6 ó.": 6 * time.Hour, "5 napja": 5 * day, "5 n.": 5 * day,
		"2 hete": 14 * day, "3 hónapja": 90 * day, "1 éve": 365 * day, "12 perce": 12 * time.Minute, "14 p.": 14 * time.Minute,
		"kb. egy órája": time.Hour, "egy hete": 7 * day, "about an hour ago": time.Hour, "a week ago": 7 * day,
		"a minute ago": time.Minute, "one day ago": day,
		"6h": 6 * time.Hour, "3d": 3 * day, "2w": 14 * day, "1y": 365 * day, "5 minutes ago": 5 * time.Minute,
		"most": 0,
	}
	for label, want := range cases {
		got, _, ok := parseAge(label)
		if !ok || got != want {
			t.Errorf("parseAge(%q) = %v, %v; want %v", label, got, ok, want)
		}
	}
	if _, _, ok := parseAge("tegnap"); ok {
		t.Errorf("parseAge(tegnap) should fail")
	}
}

func TestWebMessageID(t *testing.T) {
	id, ts, ok := webMessageID("100000000000001@msgr.7412462596916434567")
	// 2026-01-01 12:00:00 UTC
	if !ok || id != "7412462596916434567" || ts != 1767268800000 {
		t.Errorf("webMessageID = %q, %d, %v", id, ts, ok)
	}
}

func TestWebThreadIDPrefersVerifiedSidebarRoute(t *testing.T) {
	const threadID = "123"
	const other = "456"
	const nativeID = "789"
	const sidebarID = "101"
	for _, test := range []struct {
		name     string
		nativeID string
		keys     map[string]string
		want     string
	}{
		{"reciprocal sidebar mapping", nativeID, map[string]string{
			kvWebID + threadID: sidebarID, kvWebMap + sidebarID: threadID,
		}, sidebarID},
		{"unclaimed native key", nativeID, nil, nativeID},
		{"native key preferred over one-way sidebar", nativeID, map[string]string{
			kvWebID + threadID: sidebarID,
		}, nativeID},
		{"unclaimed one-way sidebar mapping", "", map[string]string{
			kvWebID + threadID: sidebarID,
		}, sidebarID},
		{"conflicting sidebar mapping", nativeID, map[string]string{
			kvWebID + threadID: sidebarID, kvWebMap + sidebarID: other,
		}, nativeID},
		{"native key belongs to another sidebar chat", nativeID, map[string]string{
			kvWebMap + nativeID: other,
		}, ""},
		{"native key belongs to another native chat", nativeID, map[string]string{
			kvThreadMap + nativeID: other,
		}, ""},
		{"one-way sidebar key belongs to another native chat", "", map[string]string{
			kvWebID + threadID: sidebarID, kvThreadMap + sidebarID: other,
		}, ""},
		{"fallback after native key conflict", nativeID, map[string]string{
			kvWebID + threadID: sidebarID, kvWebMap + nativeID: other,
		}, sidebarID},
	} {
		t.Run(test.name, func(t *testing.T) {
			store := webImportTestStore(t)
			store.PutThread(&threadRow{ID: threadID, FBKey: test.nativeID, Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox})
			for key, value := range test.keys {
				store.Set(key, value)
			}
			core := &Core{store: store}
			if got := core.webThreadID(threadID); got != test.want {
				t.Errorf("webThreadID = %q; want %q", got, test.want)
			}
		})
	}
}

func TestResolveVisibleWebThread(t *testing.T) {
	const threadID = "123"
	const nativeID = "789"
	const sidebarID = "101"
	for _, test := range []struct {
		name   string
		webID  string
		kind   table.ThreadType
		folder string
		keys   map[string]string
		want   string
	}{
		{"reciprocal sidebar route", sidebarID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox,
			map[string]string{kvWebMap + sidebarID: threadID, kvWebID + threadID: sidebarID}, threadID},
		{"reciprocal native route", nativeID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox,
			map[string]string{kvThreadMap + nativeID: threadID}, threadID},
		{"stale reverse sidebar mapping", sidebarID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox,
			map[string]string{kvWebMap + sidebarID: threadID, kvWebID + threadID: "102"}, ""},
		{"native alias superseded by sidebar", nativeID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox,
			map[string]string{kvThreadMap + nativeID: threadID, kvWebMap + sidebarID: threadID, kvWebID + threadID: sidebarID}, ""},
		{"native route conflicts with sidebar", nativeID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox,
			map[string]string{kvThreadMap + nativeID: threadID, kvWebMap + nativeID: "456"}, threadID},
		{"fallback key differs from native route", sidebarID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox,
			map[string]string{kvThreadMap + sidebarID: threadID}, ""},
		{"request", sidebarID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderRequests,
			map[string]string{kvWebMap + sidebarID: threadID, kvWebID + threadID: sidebarID}, ""},
		{"group", sidebarID, table.ENCRYPTED_OVER_WA_GROUP, folderInbox,
			map[string]string{kvWebMap + sidebarID: threadID, kvWebID + threadID: sidebarID}, ""},
		{"invalid web ID", "profile", table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox,
			map[string]string{kvWebMap + "profile": threadID, kvWebID + threadID: "profile"}, ""},
	} {
		t.Run(test.name, func(t *testing.T) {
			store := webImportTestStore(t)
			store.PutThread(&threadRow{ID: threadID, FBKey: nativeID, Type: test.kind, Folder: test.folder})
			for key, value := range test.keys {
				store.Set(key, value)
			}
			core := &Core{store: store}
			if got := core.resolveVisibleWebThread(test.webID); got != test.want {
				t.Errorf("resolveVisibleWebThread = %q; want %q", got, test.want)
			}
		})
	}
}

func TestVerifiedNativeRouteOverridesSidebarAvatarAlias(t *testing.T) {
	const nativeID, wrongID, route, wrongNativeRoute = "123", "456", "789", "987"
	const wrongPreview = "Preview from the corrected route"
	const avatar = "https://example.com/100_200_300_n.jpg"
	store := webImportTestStore(t)
	store.UpsertContact(nativeID, "Correct Contact", avatar)
	store.UpsertContact(wrongID, "Other Contact", avatar)
	store.PutThread(&threadRow{ID: nativeID, FBKey: route, Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox})
	store.PutThread(&threadRow{ID: wrongID, FBKey: wrongNativeRoute, Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox, Snippet: wrongPreview})
	store.Set(kvThreadMap+route, nativeID)
	store.Set(kvThreadMap+wrongNativeRoute, wrongID)
	store.Set(kvWebMap+route, wrongID)
	store.Set(kvWebID+wrongID, route)
	if err := store.PutMessage(&messageRow{ID: "existing", ThreadID: wrongID, SenderID: wrongID, Timestamp: 100, Text: "Existing message"}); err != nil {
		t.Fatal(err)
	}
	core := &Core{store: store, account: &apiAccount{ID: "321"}}
	if got := core.resolveVisibleWebThread(route); got != nativeID {
		t.Fatalf("resolveVisibleWebThread = %q; want %q", got, nativeID)
	}
	if core.webThreadID(nativeID) != route || core.webThreadID(wrongID) != wrongNativeRoute {
		t.Fatal("conflicting route was not restricted to its established native chat")
	}
	const first = "123@msgr.7412462596916434567"
	params := fmt.Sprintf(`{"threadID":%q,"webID":%q,"messages":[{"domID":%q,"text":"Visible message"}],"preserveReadState":true}`, wrongID, route, first)
	if _, err := core.dispatch(rpcRequest{Method: "web.importMessages", Params: []byte(params)}); err == nil {
		t.Fatal("visible import accepted the conflicting sidebar owner")
	}
	params = fmt.Sprintf(`{"threadID":%q,"webID":%q,"messages":[{"domID":%q,"text":"Visible message"}],"preserveReadState":true}`, nativeID, route, first)
	result, err := core.dispatch(rpcRequest{Method: "web.importMessages", Params: []byte(params)})
	if err != nil || result.(apiMessageImportResult).Imported != 1 || store.MessageCount(nativeID) != 1 || store.MessageCount(wrongID) != 1 {
		t.Fatalf("verified native import = %+v, %v", result, err)
	}
	// Refreshing the sidebar must bind the same verified thread despite a reused avatar
	// and a previously cached profile-link guess for the other contact.
	if result := core.importWebThreads([]webThreadRow{{WebID: route, UserID: wrongID, AvatarURL: avatar, Snippet: wrongPreview}}); result.Imported != 1 {
		t.Fatalf("sidebar refresh = %+v", result)
	}
	if store.Get(kvWebMap+route) != nativeID || store.Get(kvWebID+nativeID) != route || core.webThreadID(wrongID) != wrongNativeRoute {
		t.Fatal("sidebar refresh did not repair both lookup directions")
	}
	if wrong := store.GetThread(wrongID); wrong.Snippet != "Existing message" || wrong.SnippetSenderID != wrongID {
		t.Fatal("sidebar refresh did not restore the other chat's actual latest message preview")
	}
}

func TestVerifiedNativeSidebarPreviewClearsOnlyMatchingGuess(t *testing.T) {
	const nativeID, wrongID, route, wrongNativeRoute = "123", "456", "789", "987"
	for _, test := range []struct{ name, preview, sender, want string }{
		{"matching sidebar guess", "That    preview", "", ""},
		{"different preview", "Unrelated preview", "", "Unrelated preview"},
		{"native preview", "That preview", wrongID, "That preview"},
	} {
		t.Run(test.name, func(t *testing.T) {
			store := webImportTestStore(t)
			store.UpsertContact(nativeID, "Correct Contact", "")
			store.UpsertContact(wrongID, "Other Contact", "")
			store.PutThread(&threadRow{ID: nativeID, FBKey: route, Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox})
			store.PutThread(&threadRow{ID: wrongID, FBKey: wrongNativeRoute, Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox, Snippet: test.preview, SnippetSenderID: test.sender})
			store.Set(kvThreadMap+route, nativeID)
			store.Set(kvThreadMap+wrongNativeRoute, wrongID)
			store.Set(kvWebMap+route, wrongID)
			store.Set(kvWebID+wrongID, route)
			core := &Core{store: store, account: &apiAccount{ID: "321"}}
			core.importWebThreads([]webThreadRow{{WebID: route, Name: "Correct Contact", Snippet: "That preview", Age: "1m"}})
			if got := store.GetThread(wrongID).Snippet; got != test.want {
				t.Fatalf("old preview = %q; want %q", got, test.want)
			}
			if got := store.GetThread(nativeID).Snippet; got != "That preview" {
				t.Fatalf("verified preview = %q; want %q", got, "That preview")
			}
		})
	}
}

func TestWebSidebarAvatarFallbackRequiresUniqueContact(t *testing.T) {
	const avatar = "https://example.com/100_200_300_n.jpg"
	const distinct = "https://example.com/400_500_600_n.jpg"
	store := webImportTestStore(t)
	store.UpsertContact("123", "First Contact", avatar)
	store.UpsertContact("456", "Second Contact", avatar)
	store.UpsertContact("789", "Third Contact", distinct)
	if got := store.ContactByAvatarKey(avatarKey(avatar)); got != "" {
		t.Fatalf("ambiguous avatar returned contact %q", got)
	}
	if got := store.ContactByAvatarKey(avatarKey(distinct)); got != "789" {
		t.Fatalf("unique avatar returned contact %q", got)
	}
}

func TestVisibleWebImportRechecksRoute(t *testing.T) {
	const threadID = "123"
	const webID = "789"
	const updatedWebID = "101"
	store := webImportTestStore(t)
	store.EnsureThread(threadID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox)
	store.Set(kvWebMap+webID, threadID)
	store.Set(kvWebID+threadID, webID)
	core := &Core{store: store, account: &apiAccount{ID: "456"}}
	resolved, err := core.dispatch(rpcRequest{Method: "web.resolveThread", Params: []byte(`{"webID":"789"}`)})
	if err != nil || resolved.(map[string]string)["threadID"] != threadID {
		t.Fatalf("resolve route = %+v, %v", resolved, err)
	}
	store.Set(kvWebMap+updatedWebID, threadID)
	store.Set(kvWebID+threadID, updatedWebID)
	for _, test := range []struct {
		name  string
		webID string
	}{
		{"stale", webID},
		{"empty", ""},
	} {
		t.Run(test.name, func(t *testing.T) {
			params := fmt.Sprintf(`{"threadID":%q,"webID":%q,"messages":[{"domID":"123@msgr.%d","text":"Visible message"}]}`, threadID, test.webID, 100<<22)
			if _, err := core.dispatch(rpcRequest{Method: "web.importMessages", Params: []byte(params)}); err == nil {
				t.Fatal("visible import accepted an unverified route")
			}
			if count := store.MessageCount(threadID); count != 0 {
				t.Fatalf("unverified route wrote %d messages", count)
			}
		})
	}
	params := fmt.Sprintf(`{"threadID":%q,"webID":%q,"messages":[{"domID":"123@msgr.%d","text":"Visible message"}],"preserveReadState":true}`, threadID, updatedWebID, 100<<22)
	result, err := core.dispatch(rpcRequest{Method: "web.importMessages", Params: []byte(params)})
	if err != nil || result.(apiMessageImportResult).Imported != 1 || store.MessageCount(threadID) != 1 {
		t.Fatalf("verified route import = %+v, %v", result, err)
	}
}

func TestObservedVisibleRouteResolvesForImport(t *testing.T) {
	const threadID, nativeID, webID = "123", "789", "101"
	const first, second = "123@msgr.7412462596916434567", "123@msgr.7412462596916434568"
	store := webImportTestStore(t)
	store.PutThread(&threadRow{ID: threadID, FBKey: nativeID, Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox})
	store.Set(kvThreadMap+nativeID, threadID)
	core := &Core{store: store, account: &apiAccount{ID: "456"}}
	if got := core.resolveVisibleWebThread(webID); got != "" {
		t.Fatalf("unobserved route resolved to %s", got)
	}
	params := fmt.Sprintf(`{"webID":%q,"observedDOMIDs":[%q,%q]}`, webID, first, second)
	result, err := core.dispatch(rpcRequest{Method: "web.resolveThread", Params: []byte(params)})
	if err != nil || result.(map[string]string)["threadID"] != threadID {
		t.Fatalf("observed route = %+v, %v", result, err)
	}
	if store.Get(kvWebMap+webID) != threadID || store.Get(kvWebID+threadID) != webID || store.Get(kvThreadMap+nativeID) != threadID {
		t.Fatal("observed route did not preserve both directions and the native mapping")
	}
	params = fmt.Sprintf(`{"threadID":%q,"webID":%q,"messages":[{"domID":%q,"text":"Visible message"}],"preserveReadState":true}`, threadID, webID, first)
	result, err = core.dispatch(rpcRequest{Method: "web.importMessages", Params: []byte(params)})
	if err != nil || result.(apiMessageImportResult).Imported != 1 || store.MessageCount(threadID) != 1 {
		t.Fatalf("observed route import = %+v, %v", result, err)
	}
}

func TestObservedVisibleRouteRejectsAmbiguity(t *testing.T) {
	const threadID, webID = "123", "101"
	const first, second = "123@msgr.7412462596916434567", "123@msgr.7412462596916434568"
	valid := []string{first, second}
	for _, test := range []struct {
		name string
		ids  []string
	}{
		{"one row", []string{first}},
		{"duplicate rows", []string{first, first}},
		{"noncanonical message ID", []string{first, "123@msgr.07412462596916434567"}},
		{"mixed users", []string{first, "456@msgr.7412462596916434568"}},
		{"invalid user", []string{first, "abc@msgr.7412462596916434568"}},
		{"invalid timestamp", []string{first, "123@msgr.50"}},
		{"non-message row", []string{first, "123.7412462596916434568"}},
	} {
		t.Run(test.name, func(t *testing.T) {
			if threadID := visibleWebThreadEvidence(test.ids); threadID != "" {
				t.Fatalf("ambiguous evidence resolved to %q", threadID)
			}
		})
	}
	for _, test := range []struct {
		name    string
		webID   string
		account string
		thread  *threadRow
		keys    map[string]string
	}{
		{"invalid route", "0101", "456", &threadRow{Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox}, nil},
		{"unknown thread", webID, "456", nil, nil},
		{"own thread", webID, threadID, &threadRow{Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox}, nil},
		{"request", webID, "456", &threadRow{Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderRequests}, nil},
		{"group", webID, "456", &threadRow{Type: table.ENCRYPTED_OVER_WA_GROUP, Folder: folderInbox}, nil},
		{"existing owner", webID, "456", &threadRow{Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox}, map[string]string{kvWebMap + webID: "890"}},
		{"same owner stale alias", webID, "456", &threadRow{Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox}, map[string]string{kvWebMap + webID: threadID}},
		{"native alias", webID, "456", &threadRow{Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox}, map[string]string{kvThreadMap + webID: "890"}},
		{"other preferred route", webID, "456", &threadRow{Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox}, map[string]string{kvWebID + threadID: "890"}},
		{"one-sided preferred alias", webID, "456", &threadRow{Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Folder: folderInbox}, map[string]string{kvWebID + "890": webID}},
	} {
		t.Run(test.name, func(t *testing.T) {
			store := webImportTestStore(t)
			if test.thread != nil {
				test.thread.ID = threadID
				store.PutThread(test.thread)
			}
			for key, value := range test.keys {
				store.Set(key, value)
			}
			core := &Core{store: store, account: &apiAccount{ID: test.account}}
			resolved, err := core.bindObservedWebThread(context.Background(), test.webID, valid)
			if err != nil || resolved != "" {
				t.Fatalf("unsafe route binding = %q, %v", resolved, err)
			}
			for _, key := range []string{kvWebID + threadID, kvWebMap + test.webID} {
				if got := store.Get(key); got != test.keys[key] {
					t.Fatalf("unsafe route binding changed a mapping: %q", got)
				}
			}
		})
	}
}

func TestWebHistoryImportReadState(t *testing.T) {
	const threadID = "123"
	const importedTime = 200
	const liveTime = 300
	history := webMessage{DOMID: fmt.Sprintf("%s@msgr.%d", threadID, importedTime<<22), Text: "Cached message"}
	for _, test := range []struct {
		name         string
		preserve     bool
		markedUnread bool
		initialRead  int64
		wantRead     int64
	}{
		{"bulk preserves a known watermark", true, false, 100, 100},
		{"bulk initializes from imported history only", true, false, 0, importedTime},
		{"bulk preserves an explicit unread marker", true, true, 0, 0},
		{"ordinary import advances to imported history", false, false, 100, importedTime},
	} {
		t.Run(test.name, func(t *testing.T) {
			store := webImportTestStore(t)
			store.EnsureThread(threadID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox)
			store.SetThreadLastRead(threadID, test.initialRead)
			if test.markedUnread {
				store.Set(kvUnread+threadID, "1")
			}
			if err := store.PutMessage(&messageRow{
				ID: "live", ThreadID: threadID, SenderID: threadID, Timestamp: liveTime, Text: "Live message",
			}); err != nil {
				t.Fatal(err)
			}

			core := &Core{store: store, account: &apiAccount{ID: "456"}}
			if result, err := core.importWebMessages(threadID, []webMessage{history}, test.preserve); err != nil || result.Imported != 1 {
				t.Fatalf("import result = %+v, %v", result, err)
			}
			if got := store.GetThread(threadID).LastRead; got != test.wantRead {
				t.Errorf("last read = %d; want %d", got, test.wantRead)
			}
			if test.markedUnread && store.Get(kvUnread+threadID) != "1" {
				t.Error("explicit unread marker was lost")
			}
		})
	}
}

func TestWebHistoryImportReportsUncommittedWrite(t *testing.T) {
	const threadID = "123"
	const failTime = 200
	const goodTime = 100
	store := webImportTestStore(t)
	store.EnsureThread(threadID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox)
	trigger := fmt.Sprintf(`
		CREATE TRIGGER block_import BEFORE INSERT ON messages WHEN NEW.id='%d'
		BEGIN SELECT RAISE(ABORT, 'simulated import write failure'); END`, failTime<<22)
	if _, err := store.db.Exec(trigger); err != nil {
		t.Fatal(err)
	}
	messages := []webMessage{
		{DOMID: fmt.Sprintf("%s@msgr.%d", threadID, goodTime<<22), Text: "First stored message"},
		{DOMID: fmt.Sprintf("%s@msgr.%d", threadID, failTime<<22), Text: "Second stored message"},
	}
	core := &Core{store: store, account: &apiAccount{ID: "456"}}
	result, err := core.importWebMessages(threadID, messages, true)
	if err == nil || !strings.Contains(err.Error(), "simulated import write failure") || result.Imported != 1 {
		t.Fatalf("import returned %+v, %v; want one successful write and a write error", result, err)
	}
	if count := store.MessageCount(threadID); count != 1 {
		t.Fatalf("stored count = %d; want one", count)
	}
	if _, err := store.db.Exec("DROP TRIGGER block_import"); err != nil {
		t.Fatal(err)
	}
	result, err = core.importWebMessages(threadID, messages, true)
	if err != nil || result.Imported != 1 || store.MessageCount(threadID) != 2 {
		t.Errorf("retry didn't save the missing row without duplication: %+v, %v", result, err)
	}
}

func TestUnrestoredPlaceholder(t *testing.T) {
	for _, text := range []string{"Az üzenetet nem sikerült visszaállítani.", "Unable to restore this message"} {
		if !isUnrestoredPlaceholder(text) {
			t.Errorf("isUnrestoredPlaceholder(%q) = false", text)
		}
	}
	if isUnrestoredPlaceholder("Mikor indulunk holnap?") {
		t.Errorf("a normal message was treated as a placeholder")
	}
	// In a language the list doesn't know: a long text on several messages.
	placeholder := "Impossible de restaurer ce message."
	messages := []webMessage{{Text: placeholder}, {Text: "ok"}, {Text: placeholder}, {Text: "ok"}, {Text: "ok"}, {Text: placeholder}}
	repeated := repeatedTexts(messages)
	if !repeated[placeholder] || repeated["ok"] {
		t.Errorf("repeatedTexts = %v", repeated)
	}
}

func TestWithoutEmoji(t *testing.T) {
	// The same message read before (no emoji) and after emoji were collected.
	if withoutEmoji("See you tomorrow ") != withoutEmoji("See you tomorrow 😆") {
		t.Errorf("texts differing only by emoji should match")
	}
	if withoutEmoji("👍🏽") != "" || withoutEmoji("❤️") != "" {
		t.Errorf("emoji with modifiers should be dropped")
	}
	if withoutEmoji("ok") == withoutEmoji("okay") {
		t.Errorf("different texts should differ")
	}
}

func TestAvatarKey(t *testing.T) {
	url := "https://scontent.xx.fbcdn.net/v/t39.30808-1/123456789_1234567890123456_1234567890123456789_n.jpg?stp=cp6"
	if got := avatarKey(url); got != "123456789_1234567890123456_1234567890123456789" {
		t.Errorf("avatarKey = %q", got)
	}
}
