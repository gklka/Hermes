package libhermes

import (
	"slices"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"google.golang.org/protobuf/proto"
)

func TestEncryptedEveryoneCommand(t *testing.T) {
	const text = "👋 @everyone meeting soon"
	want := []apiMention{{Offset: 3, Length: 9}}
	group := &threadRow{Type: table.ENCRYPTED_OVER_WA_GROUP}
	message, mentions := encryptedMessageText(text, want, group.supportsEveryoneMention())
	if len(message.GetCommands()) != 1 || !slices.Equal(mentions, want) {
		t.Fatalf("message commands = %v, echoed mentions = %v", message.GetCommands(), mentions)
	}
	command := message.GetCommands()[0]
	if command.GetCommandType() != waCommon.Command_EVERYONE || command.GetOffset() != 3 || command.GetLength() != 9 {
		t.Fatalf("unexpected command: %v", command)
	}
	wire, err := proto.Marshal(message)
	if err != nil {
		t.Fatal(err)
	}
	var decoded waCommon.MessageText
	if err := proto.Unmarshal(wire, &decoded); err != nil {
		t.Fatal(err)
	}
	row := &messageRow{}
	content := &waConsumerApplication.ConsumerApplication_Content{
		Content: &waConsumerApplication.ConsumerApplication_Content_MessageText{MessageText: &decoded},
	}
	if !fillConsumerContent(row, content) || row.Text != text || !slices.Equal(row.Mentions, want) {
		t.Fatalf("decoded text = %q, mentions = %v", row.Text, row.Mentions)
	}
}

func TestEncryptedEveryoneRejectsUnsupportedTags(t *testing.T) {
	const text = "👋 @everyone meeting soon"
	for _, test := range []struct {
		name   string
		thread threadRow
		tag    apiMention
	}{
		{"direct chat", threadRow{Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE}, apiMention{Offset: 3, Length: 9}},
		{"group request", threadRow{Type: table.ENCRYPTED_OVER_WA_GROUP, Folder: folderRequests}, apiMention{Offset: 3, Length: 9}},
		{"malformed range", threadRow{Type: table.ENCRYPTED_OVER_WA_GROUP}, apiMention{Offset: 2, Length: 9}},
		{"person tag", threadRow{Type: table.ENCRYPTED_OVER_WA_GROUP}, apiMention{Offset: 3, Length: 9, UserID: "123"}},
	} {
		t.Run(test.name, func(t *testing.T) {
			message, mentions := encryptedMessageText(text, []apiMention{test.tag}, test.thread.supportsEveryoneMention())
			if message.GetText() != text || len(message.GetCommands()) != 0 || len(mentions) != 0 {
				t.Fatalf("unsupported tag received commands %v and mentions %v", message.GetCommands(), mentions)
			}
		})
	}
}

func TestIncomingEveryoneCommandRejectsInvalidRanges(t *testing.T) {
	text := &waCommon.MessageText{
		Text: proto.String("🙂 @everyone"),
		Commands: []*waCommon.Command{
			nil,
			{CommandType: waCommon.Command_EVERYONE.Enum(), Offset: proto.Uint32(3), Length: proto.Uint32(9)},
			{CommandType: waCommon.Command_EVERYONE.Enum(), Offset: proto.Uint32(3), Length: proto.Uint32(0)},
			{CommandType: waCommon.Command_EVERYONE.Enum(), Offset: proto.Uint32(3), Length: proto.Uint32(10)},
			{CommandType: waCommon.Command_EVERYONE.Enum(), Offset: proto.Uint32(^uint32(0)), Length: proto.Uint32(9)},
		},
	}
	row := &messageRow{}
	setConsumerText(row, text)
	if want := []apiMention{{Offset: 3, Length: 9}}; !slices.Equal(row.Mentions, want) {
		t.Fatalf("decoded mentions = %+v; want %+v", row.Mentions, want)
	}
}
