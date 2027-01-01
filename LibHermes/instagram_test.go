package libhermes

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	"go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
)

// An Instagram account (messaging ID 100, Instagram ID 9100) with a 1:1 chat with Anna (200).
func instagramTestCore(t *testing.T) (*Core, map[string]int) {
	t.Helper()
	c, events := historyTestCore(t)
	if err := c.store.Wipe(); err != nil {
		t.Fatal(err)
	}
	c.account = &apiAccount{ID: "100", Name: "Me", Service: serviceInstagram, SessionUserID: "9100"}
	c.cookies = newCookies(map[string]string{"sessionid": "s", "csrftoken": "t", "ds_user_id": "9100"})
	c.pending = map[string]pendingSend{}
	c.storeInstagramInbox([]instagramChatNode{inboxNode(t, `{
		"id": "short-200", "thread_fbid": "short-200", "thread_id": "long-200", "thread_key": "200", "system_folder": "INBOX",
		"last_activity_timestamp_ms": "5000", "is_muted": false,
		"viewer": {"interop_messaging_user_fbid": "100", "id": "9100", "username": "me"},
		"users": [{"interop_messaging_user_fbid": "200", "id": "9200", "username": "anna", "full_name": "Anna"}],
		"slide_read_receipts": [{"participant_fbid": "100", "watermark_timestamp_ms": "4000"}],
		"slide_messages": {"edges": [{"node": {"id": "stub", "sender_fbid": "200", "timestamp_ms": "5000", "igd_snippet": "hello"}}]}
	}`)}, nil)
	clear(events)
	return c, events
}

func inboxNode(t *testing.T, thread string) instagramChatNode {
	t.Helper()
	var node instagramChatNode
	if err := json.Unmarshal([]byte(`{"node": {"id": "x", "as_ig_direct_thread": `+thread+`}}`), &node); err != nil {
		t.Fatal(err)
	}
	return node
}

func applyDelta(t *testing.T, c *Core, raw string) {
	t.Helper()
	var delta slidetypes.Delta
	if err := json.Unmarshal([]byte(raw), &delta); err != nil {
		t.Fatal(err)
	}
	if err := c.handleInstagramDelta(context.Background(), &delta); err != nil {
		t.Fatal(err)
	}
}

func parseInstagramMessage(t *testing.T, raw string) *slidetypes.Message {
	t.Helper()
	var m slidetypes.Message
	if err := json.Unmarshal([]byte(raw), &m); err != nil {
		t.Fatal(err)
	}
	return &m
}

func TestCookiesTellTheNetwork(t *testing.T) {
	for _, test := range []struct {
		values   map[string]string
		platform types.Platform
		userID   int64
	}{
		{map[string]string{"c_user": "1", "xs": "x", "datr": "d"}, types.Facebook, 1},
		{map[string]string{"sessionid": "s", "csrftoken": "t", "ds_user_id": "2"}, types.Instagram, 2},
	} {
		ck := newCookies(test.values)
		if ck.Platform != test.platform || ck.GetUserID() != test.userID || !ck.IsLoggedIn() || len(ck.GetMissingCookieNames()) > 0 {
			t.Errorf("cookies %v read as %v, user %d", test.values, ck.Platform, ck.GetUserID())
		}
	}
	// Saved cookies don't say which network they're for.
	c, _ := instagramTestCore(t)
	c.saveCookies()
	if ck := c.loadCookies(); ck == nil || ck.Platform != types.Instagram || ck.Get(cookies.IGCookieSessionID) != "s" {
		t.Fatal("saved Instagram cookies weren't loaded as Instagram's")
	}
}

func TestInstagramSessionHandoffGoesByTheCookieUser(t *testing.T) {
	c, _ := instagramTestCore(t)
	for user, valid := range map[string]bool{"9100": true, "100": false} {
		data, _ := json.Marshal(map[string]any{
			"userID": user, "createdAt": float64(time.Now().Unix()),
			"cookies": map[string]string{"sessionid": "fresh", "csrftoken": "t", "ds_user_id": user},
		})
		if err := os.WriteFile(filepath.Join(c.dataDir, "browser-session.json"), data, 0o600); err != nil {
			t.Fatal(err)
		}
		if ck, err := c.loadBrowserSession(); (err == nil && ck != nil) != valid {
			t.Errorf("session of %s: cookies %v, error %v", user, ck != nil, err)
		}
	}
}

func TestInstagramInboxIsStored(t *testing.T) {
	c, _ := instagramTestCore(t)
	conv := c.store.Conversation(c.store.GetThread("200"), "100")
	if conv.Name != "Anna" || conv.IsGroup || conv.IsEncrypted || conv.Snippet != "hello" || conv.UnreadCount != 1 {
		t.Fatalf("unexpected chat: %+v", conv)
	}
	if ids := c.store.InstagramThread("200"); ids.Short != "short-200" || ids.Long != "long-200" {
		t.Fatalf("IDs: %+v", ids)
	}
	if c.instagramBrowserPath("200") != "/direct/t/short-200/" {
		t.Fatal(c.instagramBrowserPath("200"))
	}
	if c.store.ContactWithInstagramID("9200") != "200" || c.store.InstagramID("200") != "9200" {
		t.Fatal("people's IDs aren't mapped")
	}
	found := c.store.SearchContacts("ann", "100", 10)
	if len(found) != 1 || found[0].Username != "anna" {
		t.Fatalf("contacts: %+v", found)
	}
	// Its message is only a stub: not stored, and nothing to catch up with yet.
	if c.store.MessageCount("200") != 0 {
		t.Fatal("stored a stub message")
	}
}

func TestInstagramInboxFindsChatsWithMissedMessages(t *testing.T) {
	c, _ := instagramTestCore(t)
	_ = c.store.PutMessage(&messageRow{ID: "m1", ThreadID: "200", SenderID: "200", Timestamp: 5000, Text: "hello"})
	node := func(activity string) []instagramChatNode {
		return []instagramChatNode{inboxNode(t, `{"id": "short-200", "thread_id": "long-200", "thread_key": "200", "last_activity_timestamp_ms": "`+activity+`"}`)}
	}
	if stale := c.storeInstagramInbox(node("5000"), nil); len(stale) != 0 {
		t.Fatalf("up to date chat reported: %v", stale)
	}
	if stale := c.storeInstagramInbox(node("6000"), nil); len(stale) != 1 || stale[0] != "200" {
		t.Fatalf("chat with missed messages not reported: %v", stale)
	}
}

func TestInstagramLiveChanges(t *testing.T) {
	c, events := instagramTestCore(t)
	applyDelta(t, c, `{"__typename": "SlideUQPPNewMessage", "uq_seq_id": "1", "thread_fbid": "short-200", "message": {
		"id": "m1", "message_id": "m1", "sender_fbid": "200", "timestamp_ms": "6000", "text_body": "hi @me",
		"mentions": [{"offset": 3, "length": 3, "profile_range_type": "PROFILE", "user_fbid": "100"}],
		"content": {"__typename": "SlideMessageText", "text_body": "hi @me"}}}`)
	m := c.store.GetMessage("m1")
	if m == nil || m.Text != "hi @me" || m.ThreadID != "200" || len(m.Mentions) != 1 || m.Mentions[0].UserID != "100" {
		t.Fatalf("message: %+v", m)
	}
	if thread := c.store.GetThread("200"); thread.Snippet != "hi @me" || thread.LastActivity != 6000 {
		t.Fatalf("chat: %+v", thread)
	}
	if events["message"] != 1 || events["thread"] != 1 {
		t.Fatalf("events: %v", events)
	}

	applyDelta(t, c, `{"__typename": "SlideUQPPEditMessage", "uq_seq_id": "2", "thread_fbid": "short-200", "message_id": "m1", "text_body": "hi!"}`)
	if m = c.store.GetMessage("m1"); m.Text != "hi!" || !m.IsEdited || len(c.store.PreviousTexts("m1")) != 1 {
		t.Fatalf("edit: %+v", m)
	}

	// A reaction taken back may only name the reaction.
	applyDelta(t, c, `{"__typename": "SlideUQPPCreateReaction", "uq_seq_id": "3", "thread_fbid": "short-200", "message_id": "m1",
		"reaction": {"log_message_id": "r1", "reaction": "😂", "reaction_timestamp_ms": "6100", "sender_fbid": "200"}}`)
	if c.store.Reaction("m1", "200") != "😂" {
		t.Fatal("reaction not stored")
	}
	applyDelta(t, c, `{"__typename": "SlideUQPPDeleteReaction", "uq_seq_id": "4", "thread_fbid": "short-200", "message_id": "other",
		"reaction": {"log_message_id": "r1"}}`)
	if c.store.Reaction("m1", "200") != "" {
		t.Fatal("reaction not removed")
	}

	applyDelta(t, c, `{"__typename": "SlideUQPPMarkRead", "uq_seq_id": "5", "thread_fbid": "short-200", "read_timestamp_ms": "6000"}`)
	if c.store.Conversation(c.store.GetThread("200"), "100").UnreadCount != 0 {
		t.Fatal("still unread after being read elsewhere")
	}

	applyDelta(t, c, `{"__typename": "SlideUQPPDeleteMessage", "uq_seq_id": "6", "thread_fbid": "short-200", "message_id": "m1"}`)
	if c.store.GetMessage("m1") != nil || events["messageRemoved"] != 1 {
		t.Fatal("unsent message is still there")
	}

	applyDelta(t, c, `{"__typename": "SlideUQPPChangeMuteSettings", "uq_seq_id": "7", "thread_fbid": "short-200", "is_muted_now": true}`)
	if c.store.GetThread("200").MuteUntil != -1 {
		t.Fatal("not muted")
	}
	// Changes in chats that aren't stored are skipped, not errors.
	applyDelta(t, c, `{"__typename": "SlideUQPPMarkRead", "uq_seq_id": "8", "thread_fbid": "unknown", "read_timestamp_ms": "6000"}`)

	applyDelta(t, c, `{"__typename": "SlideUQPPDeleteThread", "uq_seq_id": "9", "thread_fbid": "short-200"}`)
	if c.store.GetThread("200") != nil {
		t.Fatal("deleted chat is still there")
	}
}

// The response and the socket both bring a sent message, in either order: it's there once, and
// its echo is replaced once.
func TestSentInstagramMessageReplacesItsEcho(t *testing.T) {
	for _, socketFirst := range []bool{false, true} {
		c, _ := instagramTestCore(t)
		replaced := 0
		c.output = func(data []byte) {
			var event struct {
				Event string     `json:"event"`
				Data  apiMessage `json:"data"`
			}
			if json.Unmarshal(data, &event) == nil && event.Event == "message" && event.Data.PendingID != "" {
				replaced++
			}
		}
		out := newOutgoing()
		c.addPending(out.otidStr, "200", out.pendingID)
		response := func() {
			sent := slidetypes.SentMessage{ID: "sent"}
			_ = json.Unmarshal([]byte(`{"id": "sent", "timestamp_ms": "7000"}`), &sent)
			c.storeSentInstagram("200", out, sent, &messageRow{Attachments: []storedAttachment{
				{apiAttachment: apiAttachment{ID: "image-0", Kind: kindImage, LocalPath: "/tmp/picture.jpg"}},
			}})
		}
		socket := func() {
			applyDelta(t, c, `{"__typename": "SlideUQPPNewMessage", "uq_seq_id": "1", "thread_fbid": "short-200", "message": {
				"id": "sent", "sender_fbid": "100", "timestamp_ms": "7000", "offline_threading_id": "`+out.otidStr+`",
				"content": {"__typename": "SlideMessageImageContent", "attachments": [{"attachment_fbid": "55", "attachment_cdn_url": "https://cdn/p.jpg"}]}}}`)
		}
		if socketFirst {
			socket()
			response()
		} else {
			response()
			socket()
		}
		m := c.store.GetMessage("sent")
		if m == nil || len(m.Attachments) != 1 || m.Attachments[0].ID != "55" || c.store.MessageCount("200") != 1 {
			t.Fatalf("socketFirst %v: %+v", socketFirst, m)
		}
		if !socketFirst && m.Attachments[0].LocalPath != "/tmp/picture.jpg" {
			t.Error("the sent file would be downloaded again")
		}
		if replaced != 1 || len(c.pending) != 0 {
			t.Errorf("socketFirst %v: echo replaced %d times, %d pending", socketFirst, replaced, len(c.pending))
		}
	}
}

func TestInstagramMessageKinds(t *testing.T) {
	for name, test := range map[string]struct {
		content string
		text    string
		kind    string
		url     string
	}{
		"photo": {`{"__typename": "SlideMessageImageContent", "attachments": [{"attachment_fbid": "1", "attachment_cdn_url": "https://cdn/1"}]}`,
			"", kindImage, "https://cdn/1"},
		"album video": {`{"__typename": "SlideMessageMultiMediaContent", "ordered_photo_video_attachments": [{"attachment_type": 4, "attachment_cdn_url": "https://cdn/2"}]}`,
			"", kindVideo, "https://cdn/2"},
		"voice message": {`{"__typename": "SlideMessageAudiosContent", "audio_attachments": [{"attachment_cdn_url": "https://cdn/3"}]}`,
			"", kindAudio, "https://cdn/3"},
		"GIF": {`{"__typename": "SlideMessageAnimatedMediaContent", "animated_media": [{"attachment_webp_url": "https://cdn/4.webp", "attachment_mp4_url": "https://cdn/4.mp4"}]}`,
			"", kindGIF, "https://cdn/4.webp"},
		"shared post": {`{"__typename": "SlideMessageXMAContent", "xma_text_body": "look", "xma": {"header_title_text": "anna", "title_text": "Sunset",
			"target_url": "https://l.instagram.com/?u=https%3A%2F%2Fwww.instagram.com%2Fp%2Fabc%2F&e=x"}}`,
			"look", kindLink, "https://www.instagram.com/p/abc/"},
		"photo kept in the chat": {`{"__typename": "SlideMessageRavenImageContent", "view_mode": 2, "attachment": {"attachment_cdn_url": "https://cdn/5"}}`,
			"", kindImage, "https://cdn/5"},
		"view once photo": {`{"__typename": "SlideMessageRavenImageContent", "view_mode": 0, "attachment": {"attachment_cdn_url": "https://cdn/6"}}`,
			"Disappearing photo. Open Instagram to view it.", "", ""},
		"unknown": {`{"__typename": "SlideMessageSomethingNew"}`, "Open Instagram to see this message", "", ""},
	} {
		m := parseInstagramMessage(t, `{"id": "m", "sender_fbid": "200", "timestamp_ms": "1", "content": `+test.content+`}`)
		row := instagramMessageRow("200", m)
		if row == nil || row.Text != test.text {
			t.Errorf("%s: %+v", name, row)
			continue
		}
		if test.kind == "" {
			if len(row.Attachments) != 0 {
				t.Errorf("%s: unexpected attachment %+v", name, row.Attachments)
			}
		} else if len(row.Attachments) != 1 || row.Attachments[0].Kind != test.kind || row.Attachments[0].URL != test.url || row.Attachments[0].ID == "" {
			t.Errorf("%s: %+v", name, row.Attachments)
		}
	}
	notice := `{"id": "m", "sender_fbid": "200", "timestamp_ms": "1", "content": {"__typename": "SlideMessageAdminText", "is_reaction_action_log": %s, "text_fragments": [{"plaintext": "Anna "}, {"plaintext": "named the group"}]}}`
	for log, shown := range map[string]bool{"true": false, "false": true} {
		row := instagramMessageRow("200", parseInstagramMessage(t, fmt.Sprintf(notice, log)))
		if (row != nil) != shown || shown && (!row.IsSystem || row.Text != "Anna named the group") {
			t.Errorf("notice (reaction log %s): %+v", log, row)
		}
	}
}

func TestUnwrapInstagramLink(t *testing.T) {
	for raw, want := range map[string]string{
		"https://example.com/a":                                "https://example.com/a",
		"https://l.instagram.com/?u=https%3A%2F%2Fexample.com": "https://example.com",
		"https://l.instagram.com/?u=javascript%3Aalert(1)":     "",
		"instagram://user?username=anna":                       "",
		"file:///etc/passwd":                                   "",
	} {
		if got := unwrapInstagramLink(raw); got != want {
			t.Errorf("unwrapInstagramLink(%q) = %q, want %q", raw, got, want)
		}
	}
}

// Requests for Instagram never reach Messenger's code, which would fail as not connected.
func TestInstagramRequestsAreHandledWithoutMessenger(t *testing.T) {
	c, _ := instagramTestCore(t)
	result, err := c.dispatch(rpcRequest{Method: "history.status"}, time.Now())
	if status, ok := result.(apiHistoryStatus); err != nil || !ok || status.NeedsPIN || status.Ready {
		t.Fatalf("history.status: %+v, %v", result, err)
	}
	for _, method := range []string{"threads.refreshTheme", "threads.subscribePresence", "app.setActive", "threads.fetchExtras"} {
		if _, err := c.dispatch(rpcRequest{Method: method, Params: json.RawMessage(`{"threadID": "200"}`)}, time.Now()); err != nil {
			t.Errorf("%s: %v", method, err)
		}
	}
	if _, err := c.dispatch(rpcRequest{Method: "threads.open", Params: json.RawMessage(`{"userID": "300"}`)}, time.Now()); err != nil {
		t.Fatal(err)
	}
	if started := c.store.GetThread("300"); started == nil || started.Type.IsWhatsApp() {
		t.Fatalf("new chat: %+v", started)
	}
	// A chat only started here isn't activity to sync from.
	if c.store.LatestActivity() != 5000 {
		t.Fatal(c.store.LatestActivity())
	}
}
