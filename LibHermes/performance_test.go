package libhermes

import (
	"fmt"
	"path/filepath"
	"testing"
)

func TestBatchMessageMetadata(t *testing.T) {
	store, err := OpenStore(filepath.Join(t.TempDir(), "hermes.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.db.Close() })

	store.PutMessage(&messageRow{ID: "ordinary", ThreadID: "thread", SenderID: "sender", Timestamp: 1})
	store.PutMessage(&messageRow{ID: "card", ThreadID: "thread", SenderID: "sender", Timestamp: 2})
	store.Set(kvPollCard+"poll", "card")
	store.Set(kvPollQ+"poll", "A test poll?")
	store.Set(kvPollCard+"unrelated", "unrelated-card")

	rows := store.messagesByID([]string{"ordinary", "missing", "card"})
	if len(rows) != 2 {
		t.Fatalf("got %d stored messages, want 2", len(rows))
	}
	for _, message := range store.APIMessages(rows, "sender") {
		switch message.ID {
		case "ordinary":
			if len(message.Attachments) != 0 {
				t.Fatalf("ordinary message received unrelated metadata: %+v", message.Attachments)
			}
		case "card":
			if len(message.Attachments) != 1 || message.Attachments[0].Poll == nil ||
				message.Attachments[0].Poll.ID != "poll" || message.Attachments[0].Poll.Question != "A test poll?" {
				t.Fatalf("restored poll card lost its metadata: %+v", message.Attachments)
			}
		default:
			t.Fatalf("unexpected row %q", message.ID)
		}
	}

	ids := make([]string, 501)
	for i := range ids {
		ids[i] = fmt.Sprintf("other-%d", i)
	}
	ids[0], ids[500] = "unrelated-card", "card"
	mappings := store.pollCardMessages(ids)
	if len(mappings) != 2 || mappings["card"] != "poll" || mappings["unrelated-card"] != "unrelated" {
		t.Fatalf("poll mapping did not survive chunk boundaries: %v", mappings)
	}
}
