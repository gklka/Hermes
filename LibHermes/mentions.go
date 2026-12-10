package libhermes

import (
	"unicode/utf16"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"google.golang.org/protobuf/proto"
)

func (t *threadRow) supportsEveryoneMention() bool {
	return !t.IsRequest() && (t.Type == table.GROUP_THREAD || t.Type == table.ENCRYPTED_OVER_WA_GROUP)
}

// Messenger carries encrypted @everyone mentions in the text's command list.
func encryptedMessageText(text string, mentions []apiMention, supportsEveryone bool) (*waCommon.MessageText, []apiMention) {
	message := &waCommon.MessageText{Text: proto.String(text)}
	if !supportsEveryone || len(mentions) == 0 {
		return message, nil
	}
	units := utf16.Encode([]rune(text))
	for _, mention := range mentions {
		if isEveryoneMention(mention, units) {
			message.Commands = []*waCommon.Command{{
				CommandType: waCommon.Command_EVERYONE.Enum(),
				Offset:      proto.Uint32(uint32(mention.Offset)),
				Length:      proto.Uint32(uint32(mention.Length)),
			}}
			return message, []apiMention{mention}
		}
	}
	return message, nil
}

func setConsumerText(row *messageRow, message *waCommon.MessageText) {
	row.Text = message.GetText()
	commands := message.GetCommands()
	if len(commands) == 0 {
		return
	}
	length := len(utf16.Encode([]rune(row.Text)))
	for _, command := range commands {
		offset, size := int(command.GetOffset()), int(command.GetLength())
		if command.GetCommandType() == waCommon.Command_EVERYONE && size > 0 && offset <= length-size {
			row.Mentions = append(row.Mentions, apiMention{Offset: offset, Length: size})
		}
	}
}
