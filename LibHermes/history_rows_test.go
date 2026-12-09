package libhermes

import (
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
