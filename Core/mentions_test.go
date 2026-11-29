package main

import (
	"slices"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/proto/waCommon"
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
	setConsumerText(row, &decoded)
	if row.Text != text || !slices.Equal(row.Mentions, want) {
		t.Fatalf("decoded text = %q, mentions = %v", row.Text, row.Mentions)
	}

	for _, thread := range []*threadRow{
		{Type: table.ENCRYPTED_OVER_WA_ONE_TO_ONE},
		{Type: table.ENCRYPTED_OVER_WA_GROUP, Folder: folderRequests},
	} {
		message, mentions := encryptedMessageText(text, want, thread.supportsEveryoneMention())
		if len(message.GetCommands()) != 0 || len(mentions) != 0 {
			t.Fatalf("ineligible thread received commands %v and mentions %v", message.GetCommands(), mentions)
		}
	}
	message, mentions = encryptedMessageText(text, []apiMention{{Offset: 2, Length: 9}}, true)
	if len(message.GetCommands()) != 0 || len(mentions) != 0 {
		t.Fatalf("malformed tag received commands %v and mentions %v", message.GetCommands(), mentions)
	}
}
