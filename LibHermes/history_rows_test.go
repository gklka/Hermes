package libhermes

import (
	"os"
	"path/filepath"
	"testing"

	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

func fbConsumerMessage(content *waConsumerApplication.ConsumerApplication_Content) *events.FBMessage {
	return &events.FBMessage{Message: consumerMessage(content)}
}

// A reaction in an encrypted backup changes its target; it isn't a missing row (it used to stop
// the chat's history import with "history message could not be stored").
func TestStoresMessageRow(t *testing.T) {
	text := fbConsumerMessage(&waConsumerApplication.ConsumerApplication_Content{
		Content: &waConsumerApplication.ConsumerApplication_Content_MessageText{
			MessageText: &waCommon.MessageText{Text: proto.String("hi")},
		},
	})
	if !storesMessageRow(text) {
		t.Fatal("a text message should be stored as a row")
	}
	reaction := fbConsumerMessage(&waConsumerApplication.ConsumerApplication_Content{
		Content: &waConsumerApplication.ConsumerApplication_Content_ReactionMessage{
			ReactionMessage: &waConsumerApplication.ConsumerApplication_ReactionMessage{
				Key:  &waCommon.MessageKey{ID: proto.String("target")},
				Text: proto.String("👍"),
			},
		},
	})
	if storesMessageRow(reaction) {
		t.Fatal("a reaction should not be expected as a row")
	}
	if storesMessageRow(&events.FBMessage{}) {
		t.Fatal("an unknown application should not be expected as a row")
	}
}

// Hermes 1.1.2 read encrypted history from Messenger's web page. The backup's copy of such a
// message replaces it (and its saved picture goes); other stored messages are kept as they are.
func TestHistoryReplacesMessagesReadFromWebPage(t *testing.T) {
	dir := t.TempDir()
	store, err := OpenStore(filepath.Join(dir, "app.db"))
	if err != nil {
		t.Fatal(err)
	}
	const webID, nativeID = "7517717245200442839", "7517717305082602197"
	picture := filepath.Join(dir, webID+"-web0.jpg")
	if err := os.WriteFile(picture, []byte("jpg"), 0o600); err != nil {
		t.Fatal(err)
	}
	web := &messageRow{ID: webID, ThreadID: "1", SenderID: "1", Timestamp: 7517717245200442839 >> 22, Text: "from the page",
		Attachments: []storedAttachment{{apiAttachment: apiAttachment{ID: "web0", Kind: kindImage, LocalPath: picture}}}}
	delivered := &messageRow{ID: nativeID, ThreadID: "1", SenderID: "1", Timestamp: 1792363481779, Text: "delivered"}
	for _, m := range []*messageRow{web, delivered} {
		if err := store.PutMessage(m); err != nil {
			t.Fatal(err)
		}
	}
	reply := &apiReply{MessageID: nativeID, Text: "delivered"}
	for _, m := range []*messageRow{
		{ID: webID, ThreadID: "1", SenderID: "1", Timestamp: 1792363466636, Text: "from the backup", ReplyTo: reply},
		{ID: nativeID, ThreadID: "1", SenderID: "1", Timestamp: 1792363481779, Text: "backup copy"},
	} {
		if err := store.putMessage(m, true); err != nil {
			t.Fatal(err)
		}
	}
	if got := store.GetMessage(webID); got.Text != "from the backup" || got.ReplyTo == nil || len(got.Attachments) != 0 {
		t.Fatalf("the message read from the web page was not replaced: %+v", got)
	}
	if _, err := os.Stat(picture); !os.IsNotExist(err) {
		t.Fatal("the picture saved from the web page should be removed")
	}
	if got := store.GetMessage(nativeID); got.Text != "delivered" {
		t.Fatalf("a delivered message was overwritten by history: %q", got.Text)
	}
}
