package libhermes

import (
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func TestHybridMappingRetainsRecentSidebarAndHistory(t *testing.T) {
	c, emitted := historyTestCore(t)
	c.store.PutThread(&threadRow{ID: "900", Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Name: "Current name", Snippet: "new preview", SnippetSenderID: "100", LastActivity: 5000, LastRead: 4000, Folder: folderInbox})
	c.store.PutMessage(&messageRow{ID: "mapped", ThreadID: "900", Text: "new preview", Timestamp: 5000})
	c.store.AddParticipant("900", "100", "nickname", 4500)
	c.store.AddParticipant("200", "100", "", 3000)
	c.store.Set(kvThemeID+"900", "123")
	cs := newChangeSet()
	c.mapThread(900, 200, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, cs)
	got := c.store.GetThread("200")
	if got.LastActivity != 5000 || got.Snippet != "new preview" || got.Name != "Current name" || got.FBKey != "900" || got.LastRead != 4000 {
		t.Fatal("hybrid mapping dropped current metadata")
	}
	if c.store.GetThread("900") != nil || c.store.GetMessage("mapped").ThreadID != "200" {
		t.Fatal("history was not moved to the canonical chat")
	}
	var read int64
	if err := c.store.db.QueryRow(`SELECT read_watermark FROM participants WHERE thread_id='200' AND user_id='100'`).Scan(&read); err != nil || read != 4500 {
		t.Fatal("participant state was lost")
	}
	if c.store.Get(kvUnread+"200") != "1500" || c.store.Get(kvThemeID+"200") != "123" {
		t.Fatal("thread settings were lost")
	}
	if emitted["threadRead"] != 0 || emitted["message"] != 0 {
		t.Fatal("mapping emitted a read receipt or live message")
	}
}

func TestOlderThreadSyncDoesNotRevertCurrentPreview(t *testing.T) {
	c, _ := historyTestCore(t)
	c.store.PutThread(&threadRow{ID: "200", Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE, Snippet: "stale", LastActivity: 100, Folder: folderInbox})
	if got := c.store.GetThread("200"); got.Snippet != "keep preview" || got.LastActivity != 2000 {
		t.Fatal("older sync overwrote the latest preview")
	}
	c.store.PutThread(&threadRow{ID: "900", Type: table.ONE_TO_ONE, Snippet: "even older", LastActivity: 50, Folder: folderE2EECutover})
	c.mapThread(900, 200, table.ENCRYPTED_OVER_WA_ONE_TO_ONE, newChangeSet())
	if got := c.store.GetThread("200"); got.Snippet != "keep preview" || got.LastActivity != 2000 || got.Folder != folderInbox || got.LastRead != 1000 {
		t.Fatal("old cutover metadata replaced the encrypted chat")
	}
}

func TestHybridInboxRowMakesRecentChatVisible(t *testing.T) {
	c, emitted := historyTestCore(t)
	tbl := &table.LSTable{LSVerifyHybridThreadExists: []*table.LSVerifyHybridThreadExists{{
		ThreadKey: 901, ThreadJID: 201, ThreadType: table.ENCRYPTED_OVER_WA_ONE_TO_ONE,
		LastActivityTimestampMS: 5000, LastReadWatermarkTimestampMS: 4500,
	}}}
	c.handleTable(tbl)
	got := c.store.GetThread("201")
	if got == nil || got.LastActivity != 5000 || got.LastRead != 4500 {
		t.Fatal("encrypted inbox watermarks were discarded")
	}
	found := false
	for _, thread := range c.store.ListThreads() {
		found = found || thread.ID == "201"
	}
	if !found {
		t.Fatal("recent encrypted chat is absent from the sidebar snapshot")
	}
	tbl.LSVerifyHybridThreadExists[0].LastActivityTimestampMS = 100
	tbl.LSVerifyHybridThreadExists[0].LastReadWatermarkTimestampMS = 50
	c.handleTable(tbl)
	if got = c.store.GetThread("201"); got.LastActivity != 5000 || got.LastRead != 4500 {
		t.Fatal("older inbox page moved chat watermarks backwards")
	}
	if emitted["threadRead"] != 0 || emitted["message"] != 0 {
		t.Fatal("inbox discovery emitted a receipt or live message")
	}
}
