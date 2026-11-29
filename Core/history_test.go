package main

import (
	"fmt"
	"path/filepath"
	"reflect"
	"testing"
)

func historyTestStore(tb testing.TB) *Store {
	tb.Helper()
	store, err := OpenStore(filepath.Join(tb.TempDir(), "app.db"))
	if err != nil {
		tb.Fatal(err)
	}
	tb.Cleanup(func() { store.db.Close() })
	return store
}

func TestHistoryMessageMetadata(t *testing.T) {
	store := historyTestStore(t)
	store.PutMessage(&messageRow{ID: "restored", ThreadID: "chat", SenderID: "me", Timestamp: 10})
	store.PutMessage(&messageRow{ID: "older-card", ThreadID: "chat", SenderID: "sender", Timestamp: 9,
		Attachments: []storedAttachment{{apiAttachment: apiAttachment{
			ID: "poll-old", Kind: kindPoll, Poll: &apiPoll{ID: "poll", Question: "A question"},
		}}},
	})
	store.PutMessage(&messageRow{ID: "other", ThreadID: "chat", SenderID: "sender", Timestamp: 11})
	store.Set(kvPollCard+"poll", "restored")
	store.Set(kvPollQ+"poll", "A question")
	store.Set(kvPollCard+"unrelated", "other")
	store.Set(kvWebID+"unrelated", "older-card")
	store.PutPollOption("poll", "yes", "Yes", 1, 1)
	store.SetReaction("restored", "sender", "❤", 11)
	store.SetPinned("chat", "restored", true, 1)

	core := Core{store: store, account: &apiAccount{ID: "me"}}
	page := core.listMessages("chat", 11, 2, true)
	if len(page.Messages) != 2 || !page.HasMore || page.Messages[0].ID != "older-card" || page.Messages[1].ID != "restored" {
		t.Fatalf("unexpected history page: %+v", page)
	}
	if attachments := page.Messages[0].Attachments; len(attachments) != 1 || attachments[0].Poll == nil || len(attachments[0].Poll.Options) != 0 {
		t.Fatalf("unexpected older poll card: %+v", attachments)
	}
	restored := page.Messages[1]
	if !restored.IsPinned || !restored.IsFromMe || len(restored.Reactions) != 1 || len(restored.Attachments) != 1 {
		t.Fatalf("restored card lost message metadata: %+v", restored)
	}
	poll := restored.Attachments[0].Poll
	if poll == nil || poll.Question != "A question" || len(poll.Options) != 1 || poll.Options[0].Text != "Yes" {
		t.Fatalf("restored card lost poll data: %+v", poll)
	}

	rows := store.messagesByID([]string{"restored", "older-card", "missing"})
	if len(rows) != 2 {
		t.Fatalf("expected two existing message rows, got %d", len(rows))
	}
	for _, got := range store.APIMessages(rows, "me") {
		want := store.APIMessages([]*messageRow{store.GetMessage(got.ID)}, "me")[0]
		if !reflect.DeepEqual(got, want) {
			t.Errorf("batched result = %+v; want %+v", got, want)
		}
	}
}

func BenchmarkLocalHistory(b *testing.B) {
	store := historyTestStore(b)
	// A long chat with 400 imported messages arriving together. Include metadata from other
	// threads, which should not affect page reads or the cost of emitting these messages.
	const insert = `WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n < ?)`
	for _, seed := range []struct {
		query string
		count int
	}{
		{`INSERT INTO messages(id, thread_id, sender_id, timestamp, text)
		  SELECT 'm'||n, 'chat', 'sender', n, 'Message '||n FROM seq`, 5000},
		{`INSERT INTO kv(key, value) SELECT 'webid:'||n, n FROM seq`, 20000},
		{`INSERT INTO kv(key, value) SELECT 'pollcard:'||n, 'other-chat-'||n FROM seq`, 500},
		{`INSERT INTO reactions(message_id, sender_id, emoji)
		  SELECT 'm'||(4*n), 'sender', '❤' FROM seq`, 1250},
	} {
		if _, err := store.db.Exec(insert+seed.query, seed.count); err != nil {
			b.Fatal(err)
		}
	}
	core := Core{store: store}
	b.Run("page_50", func(b *testing.B) {
		for b.Loop() {
			if page := core.listMessages("chat", 4000, 50, true); len(page.Messages) != 50 {
				b.Fatalf("got %d messages", len(page.Messages))
			}
		}
	})
	b.Run("emit_400", func(b *testing.B) {
		changes := newChangeSet()
		for i := 4000; i < 4400; i++ {
			changes.message(fmt.Sprintf("m%d", i))
		}
		for b.Loop() {
			core.flush(changes)
		}
	})
}
