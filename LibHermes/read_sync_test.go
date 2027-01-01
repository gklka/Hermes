package libhermes

import (
	"slices"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func sequenceBump(database int64) *table.LSTable {
	return &table.LSTable{
		LSExecuteFirstBlockForSyncTransactionV4: []*table.LSExecuteFirstBlockForSyncTransactionV4{{DatabaseID: database}},
		LSUpsertSequenceId:                      []*table.LSUpsertSequenceID{{}},
		LSDisableSyncForSyncGroup:               []*table.LSDisableSyncForSyncGroup{{}},
	}
}

func TestIsSequenceBump(t *testing.T) {
	if !isSequenceBump(sequenceBump(1)) {
		t.Error("a bare bump of the regular mailbox wasn't recognized")
	}
	if isSequenceBump(sequenceBump(95)) {
		t.Error("the encrypted mailbox's bump was taken for the regular one's")
	}
	withContent := sequenceBump(1)
	withContent.LSUpdateReadReceipt = []*table.LSUpdateReadReceipt{{}}
	if isSequenceBump(withContent) {
		t.Error("a transaction with content was taken for a bare bump")
	}
	if isSequenceBump(&table.LSTable{}) {
		t.Error("an empty table was taken for a bump")
	}
}

func TestNextReadPage(t *testing.T) {
	unread := []int64{900, 500, 300}
	if next, more := nextReadPage(unread, 600); !more || next != 501 {
		t.Errorf("after 600: %d, %v", next, more)
	}
	if _, more := nextReadPage(unread, 300); more {
		t.Error("asked for another page though every unread chat was covered")
	}
}

// A chat read on another device, told only by its row in the chat list, isn't unread anymore.
func TestThreadRowReadElsewhere(t *testing.T) {
	c, emitted := historyTestCore(t)
	row := &table.LSDeleteThenInsertThread{
		ThreadKey: 300, ThreadType: table.GROUP_THREAD, ThreadName: "Group", FolderName: folderInbox,
		Snippet: "hi", SnippetSenderContactId: 400, LastActivityTimestampMs: 5000, LastReadWatermarkTimestampMs: 4000,
	}
	c.handleTable(&table.LSTable{LSDeleteThenInsertThread: []*table.LSDeleteThenInsertThread{row}})
	c.store.PutMessage(&messageRow{ID: "m", ThreadID: "300", SenderID: "400", Text: "hi", Timestamp: 5000})
	if got := c.unreadRegularChats(); !slices.Equal(got, []int64{5000}) {
		t.Fatalf("unread before = %v", got)
	}
	if emitted["threadRead"] != 0 {
		t.Fatal("a new chat was reported as read")
	}
	row.LastReadWatermarkTimestampMs = 5000
	c.handleTable(&table.LSTable{LSDeleteThenInsertThread: []*table.LSDeleteThenInsertThread{row}})
	if got := c.unreadRegularChats(); len(got) != 0 {
		t.Fatalf("unread after = %v", got)
	}
	if emitted["threadRead"] != 1 {
		t.Fatalf("threadRead events = %d, want 1", emitted["threadRead"])
	}
}
