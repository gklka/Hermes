package libhermes

import (
	"context"
	"database/sql"
	"encoding/json"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	"github.com/rs/zerolog"
	"github.com/rs/zerolog/log"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
	"go.mau.fi/whatsmeow/proto/armadilloutil"
	"go.mau.fi/whatsmeow/proto/waArmadilloBackupCommon"
	"go.mau.fi/whatsmeow/proto/waArmadilloBackupMessage"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/proto/waMsgApplication"
	"google.golang.org/protobuf/proto"
)

func historyTestCore(t *testing.T) (*Core, map[string]int) {
	t.Helper()
	dir := t.TempDir()
	store, err := OpenStore(filepath.Join(dir, "app.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { store.db.Close() })
	events := map[string]int{}
	c := &Core{dataDir: dir, store: store, account: &apiAccount{ID: "100"}, log: zerolog.Nop(), output: func(data []byte) {
		var envelope struct {
			Event string `json:"event"`
		}
		if json.Unmarshal(data, &envelope) == nil {
			events[envelope.Event]++
		}
	}}
	store.EnsureThread("200", table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox)
	store.BumpThread("200", 2000, "keep preview", "200")
	store.SetThreadLastRead("200", 1000)
	store.Set(kvUnread+"200", "1500")
	return c, events
}

func backupText(t *testing.T, id, text string) *securehistory.DecryptedMessage {
	t.Helper()
	consumer := consumerMessage(&waConsumerApplication.ConsumerApplication_Content{Content: &waConsumerApplication.ConsumerApplication_Content_MessageText{MessageText: &waCommon.MessageText{Text: proto.String(text)}}})
	subprotocol, err := armadilloutil.Marshal(consumer, 1)
	if err != nil {
		t.Fatal(err)
	}
	application := &waMsgApplication.MessageApplication{Payload: &waMsgApplication.MessageApplication_Payload{Content: &waMsgApplication.MessageApplication_Payload_SubProtocol{SubProtocol: &waMsgApplication.MessageApplication_SubProtocolPayload{SubProtocol: &waMsgApplication.MessageApplication_SubProtocolPayload_ConsumerMessage{ConsumerMessage: subprotocol}}}}}
	data, err := proto.Marshal(application)
	if err != nil {
		t.Fatal(err)
	}
	message := &waArmadilloBackupMessage.BackupMessage{
		Metadata: &waArmadilloBackupCommon.Metadata{SenderID: proto.String("200"), MessageID: proto.String(id), TimestampMS: proto.Int64(500)},
		Payload:  &waArmadilloBackupMessage.BackupMessage_EncryptedTransportMessage{EncryptedTransportMessage: data},
	}
	return &securehistory.DecryptedMessage{ID: id, Message: &securehistory.DecryptedProtobuf{Message: message, TimestampMS: 500}}
}

func TestHistoryImportPreservesReadStateAndLiveChanges(t *testing.T) {
	c, emitted := historyTestCore(t)
	thread := c.store.GetThread("200")
	if err := c.importHistoryMessage(backupText(t, "old", "old body"), thread); err != nil {
		t.Fatal(err)
	}
	row := c.store.GetMessage("old")
	if row == nil || row.Text != "old body" {
		t.Fatal("backup text was not imported")
	}
	if got := c.store.GetThread("200"); got.LastRead != 1000 || got.LastActivity != 2000 || got.Snippet != "keep preview" || c.store.Get(kvUnread+"200") != "1500" {
		t.Fatal("history changed read state or preview")
	}
	if emitted["message"] != 0 || emitted["reaction"] != 0 || emitted["threadRead"] != 0 || emitted["historyMessage"] != 1 {
		t.Fatalf("unexpected event counts: %v", emitted)
	}
	c.store.UnsendMessage("old")
	if err := c.importHistoryMessage(backupText(t, "old", "old body"), thread); err != nil {
		t.Fatal(err)
	}
	if !c.store.GetMessage("old").IsUnsent {
		t.Fatal("backup resurrected an unsent message")
	}
}

func TestNativeHistoryKeysArePrivateAndAccountBound(t *testing.T) {
	c, _ := historyTestCore(t)
	state := &historyDeviceState{UserID: 100, Device: &securehistory.Device{ID: "device", BackupID: "backup"}}
	if err := c.saveHistoryDevice(state); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(c.historyPath())
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatal("backup keys are not owner-only")
	}
	if !c.historyStatus().Ready {
		t.Fatal("saved keys were not reused")
	}
	c.account.ID = "300"
	if c.historyStatus().Ready {
		t.Fatal("accepted another account's keys")
	}
}

func TestHistoryAndMediaUpdatesCannotOverwriteLiveEdits(t *testing.T) {
	c, _ := historyTestCore(t)
	message := &messageRow{ID: "media", ThreadID: "200", Text: "edited live", IsEdited: true, Attachments: []storedAttachment{{apiAttachment: apiAttachment{ID: "picture", Kind: kindImage}, WA: &waMediaInfo{DirectPath: "/old"}}}}
	if err := c.store.PutMessage(message); err != nil {
		t.Fatal(err)
	}
	if err := c.store.putMessage(&messageRow{ID: "media", ThreadID: "200", Text: "old backup"}, true); err != nil {
		t.Fatal(err)
	}
	c.store.SetAttachmentDirectPath("media", "picture", "/new")
	got := c.store.GetMessage("media")
	if got.Text != "edited live" || !got.IsEdited || got.attachment("picture").WA.DirectPath != "/new" {
		t.Fatal("history/media update overwrote a live edit")
	}
	c.store.UnsendMessage("media")
	c.store.SetAttachmentDirectPath("media", "picture", "/resurrected")
	if got = c.store.GetMessage("media"); !got.IsUnsent || len(got.Attachments) != 0 {
		t.Fatal("media update resurrected an unsent attachment")
	}
}

// Opt-in: use only the saved cookie session and backup device, open the real
// database read-only, and import into a temporary database. No PIN, enrollment,
// messaging socket, send, receipt, or original-database write is involved.
func TestNativeHistoryLive(t *testing.T) {
	dir := os.Getenv("HERMES_LIVE_TEST_DIR")
	if dir == "" {
		t.Skip("set HERMES_LIVE_TEST_DIR for live HTTP validation")
	}
	log.Logger = zerolog.Nop()
	u := &url.URL{Scheme: "file", Path: filepath.Join(dir, "app.db"), RawQuery: "mode=ro"}
	source, err := sql.Open("sqlite", u.String())
	if err != nil {
		t.Fatal(err)
	}
	defer source.Close()
	var raw, threadID string
	if err = source.QueryRow("SELECT value FROM kv WHERE key='cookies'").Scan(&raw); err != nil {
		t.Fatal(err)
	}
	if err = source.QueryRow("SELECT id FROM threads WHERE thread_type=15 AND folder='inbox' ORDER BY last_activity DESC LIMIT 1").Scan(&threadID); err != nil {
		t.Fatal(err)
	}
	var ck cookies.Cookies
	if err = json.Unmarshal([]byte(raw), &ck); err != nil {
		t.Fatal("invalid saved session")
	}
	ck.Platform = types.Facebook
	c, emitted := historyTestCore(t)
	c.account.ID = strconv.FormatInt(ck.GetUserID(), 10)
	c.store.EnsureThread(threadID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox)
	c.store.BumpThread(threadID, 2000, "keep preview", threadID)
	c.store.SetThreadLastRead(threadID, 1000)
	keys, err := os.ReadFile(filepath.Join(dir, "secure-history", "device.json"))
	if os.IsNotExist(err) {
		keys, err = os.ReadFile(filepath.Join(dir, "history-http", "device.json"))
	}
	if err != nil {
		t.Fatal("no native backup keys available")
	}
	if err = os.MkdirAll(filepath.Dir(c.historyPath()), 0700); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(c.historyPath(), keys, 0600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	cli := c.newClient(&ck)
	if _, _, err = cli.LoadMessagesPage(ctx); err != nil {
		t.Fatal(err)
	}
	c.cli, c.connCtx = cli, ctx
	if os.Getenv("HERMES_LIVE_CONTINUITY_ONLY") == "1" {
		testNativeHistoryContinuity(t, c, threadID, ctx)
		return
	}
	first, err := c.fetchSecureHistory(ctx, threadID, 0, 100)
	if err != nil {
		t.Fatal(err)
	}
	if first.Received <= 0 {
		t.Fatal("history request returned no records")
	}
	if first.HasMore {
		second, err := c.fetchSecureHistory(ctx, threadID, first.NextBefore, 100)
		if err != nil {
			t.Fatal(err)
		}
		cursor := c.store.Get(historyCursorKey + threadID)
		if _, err = c.fetchSecureHistory(ctx, threadID, 0, 100); err != nil {
			t.Fatal(err)
		}
		if c.store.Get(historyCursorKey+threadID) != cursor {
			t.Fatal("latest refresh reset older pagination")
		}
		t.Logf("HTTP pages: %d + %d records; latest refresh preserved cursor", first.Received, second.Received)
	}
	matches, texts := 0, 0
	for _, row := range c.store.AllMessages(threadID) {
		if row.Text == "" || row.IsSystem {
			continue
		}
		texts++
		var exists bool
		if err = source.QueryRow("SELECT EXISTS(SELECT 1 FROM messages WHERE id=? AND text=?)", row.ID, row.Text).Scan(&exists); err != nil {
			t.Fatal(err)
		}
		if exists {
			matches++
		}
	}
	if texts == 0 || matches != texts {
		t.Fatalf("text comparison: %d/%d matched stored history", matches, texts)
	}
	if emitted["message"] != 0 || emitted["reaction"] != 0 || emitted["threadRead"] != 0 {
		t.Fatal("historical imports emitted live notifications or receipts")
	}
	if row := c.store.GetThread(threadID); row.LastRead != 1000 || row.LastActivity != 2000 || row.Snippet != "keep preview" {
		t.Fatalf("history changed thread state: read=%d activity=%d previewMatch=%t", row.LastRead, row.LastActivity, row.Snippet == "keep preview")
	}
	t.Logf("Imported %d messages; %d/%d texts matched; read state and notifications preserved", c.store.MessageCount(threadID), matches, texts)
}

func testNativeHistoryContinuity(t *testing.T, full *Core, threadID string, ctx context.Context) {
	t.Helper()
	before := time.Now().UnixMilli()
	large, err := full.fetchSecureHistory(ctx, threadID, before, 200)
	if err != nil {
		t.Fatal(err)
	}
	paged, _ := historyTestCore(t)
	paged.account.ID = full.account.ID
	paged.store.EnsureThread(threadID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, folderInbox)
	state, err := full.readHistoryDevice()
	if err != nil {
		t.Fatal(err)
	}
	if err = paged.saveHistoryDevice(state); err != nil {
		t.Fatal(err)
	}
	paged.cli, paged.connCtx = full.cli, ctx
	// Reproduce Reload History with a previously populated paging range.
	if err = paged.store.recordHistoryRange(threadID, before, before-1000, false); err != nil {
		t.Fatal(err)
	}
	if err = paged.resyncThread(threadID); err != nil {
		t.Fatal(err)
	}
	cursor := before
	var visibleBefore int64
	visible := map[string]bool{}
	pages := 0
	for ; pages < 12; pages++ {
		page, err := paged.fetchSecureHistory(ctx, threadID, cursor, 50)
		if err != nil {
			t.Fatal(err)
		}
		t.Logf("page %d: before=%d next=%d received=%d", pages+1, cursor, page.NextBefore, page.Received)
		for {
			local := paged.listMessages(threadID, visibleBefore, 50, true)
			if len(local.Messages) == 0 {
				break
			}
			for _, message := range local.Messages {
				visible[message.ID] = true
			}
			visibleBefore = local.Messages[0].Timestamp
		}
		if !page.HasMore || page.NextBefore <= large.NextBefore {
			pages++
			break
		}
		cursor = page.NextBefore
	}
	missing := 0
	for _, row := range full.store.AllMessages(threadID) {
		if paged.store.GetMessage(row.ID) == nil || !visible[row.ID] {
			missing++
			t.Logf("missing timestamp=%d reference cursor=%d", row.Timestamp, large.NextBefore)
		}
	}
	if missing != 0 {
		t.Fatalf("split HTTP pages skipped %d messages present in the large reference page", missing)
	}
	t.Logf("HTTP continuity: %d reference messages all present across %d smaller pages", full.store.MessageCount(threadID), pages)
}
