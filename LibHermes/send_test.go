package libhermes

import (
	"math"
	"slices"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

func TestFacebookSendMentions(t *testing.T) {
	const text = "🙂 @Everyone and @Alex"
	want := []apiMention{
		{Offset: 3, Length: 9},
		{Offset: 17, Length: 5, UserID: "456"},
	}
	supplied := append(slices.Clone(want), apiMention{Offset: 17, Length: 5, UserID: "invalid"})
	got, data := facebookSendMentions(text, supplied, &threadRow{Type: table.GROUP_THREAD}, 123)
	if !slices.Equal(got, want) {
		t.Fatalf("local mentions = %+v; want %+v", got, want)
	}
	wantData := socket.MentionData{
		MentionIDs: "123,456", MentionOffsets: "3,17", MentionLengths: "9,5", MentionTypes: "t,p",
	}
	if data == nil || *data != wantData {
		t.Fatalf("LightSpeed metadata = %+v; want %+v", data, wantData)
	}
	if echoed := parseMentions(data.MentionIDs, data.MentionOffsets, data.MentionLengths, data.MentionTypes); !slices.Equal(echoed, want) {
		t.Errorf("server echo mentions = %+v; want %+v", echoed, want)
	}
}

func TestFacebookSendMentionsRejectsInvalidEveryone(t *testing.T) {
	const text = "🙂@everyone"
	mention := apiMention{Offset: 2, Length: 9}
	for _, test := range []struct {
		name       string
		threadType table.ThreadType
		folder     string
		threadKey  int64
		tag        apiMention
	}{
		{"direct chat", table.ONE_TO_ONE, folderInbox, 123, mention},
		{"encrypted group on plain transport", table.ENCRYPTED_OVER_WA_GROUP, folderInbox, 123, mention},
		{"marketplace", table.MARKETPLACE, folderInbox, 123, mention},
		{"group request", table.GROUP_THREAD, folderRequests, 123, mention},
		{"spam group", table.GROUP_THREAD, folderFilteredRequests, 123, mention},
		{"missing destination", table.GROUP_THREAD, folderInbox, 0, mention},
		{"negative destination", table.GROUP_THREAD, folderInbox, -1, mention},
		{"negative offset", table.GROUP_THREAD, folderInbox, 123, apiMention{Offset: -1, Length: 9}},
		{"inside surrogate pair", table.GROUP_THREAD, folderInbox, 123, apiMention{Offset: 1, Length: 9}},
		{"too far", table.GROUP_THREAD, folderInbox, 123, apiMention{Offset: math.MaxInt, Length: 9}},
		{"wrong length", table.GROUP_THREAD, folderInbox, 123, apiMention{Offset: 2, Length: 8}},
	} {
		t.Run(test.name, func(t *testing.T) {
			thread := &threadRow{Type: test.threadType, Folder: test.folder}
			got, data := facebookSendMentions(text, []apiMention{test.tag}, thread, test.threadKey)
			if len(got) != 0 || data != nil {
				t.Errorf("invalid @everyone gave local mentions %+v and wire data %+v", got, data)
			}
		})
	}
}

func TestExtensionForVoiceMessages(t *testing.T) {
	for _, mimeType := range []string{"audio/opus", "audio/ogg", "audio/ogg; codecs=opus"} {
		if got := extensionFor(mimeType); got != ".ogg" {
			t.Errorf("extensionFor(%q) = %q, want .ogg", mimeType, got)
		}
	}
}
