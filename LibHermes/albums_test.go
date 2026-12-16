package libhermes

import (
	"testing"

	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/proto/waMediaTransport"
	"go.mau.fi/whatsmeow/proto/waMsgApplication"
	waTypes "go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
	"time"
)

func albumPart(t *testing.T, id string, index uint32, ts int64) *events.FBMessage {
	t.Helper()
	transport, err := proto.Marshal(&waMediaTransport.ImageTransport{
		Integral: &waMediaTransport.ImageTransport_Integral{Transport: &waMediaTransport.WAMediaTransport{
			Integral: &waMediaTransport.WAMediaTransport_Integral{DirectPath: proto.String("/v/" + id)},
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	evt := fbConsumerMessage(&waConsumerApplication.ConsumerApplication_Content{
		Content: &waConsumerApplication.ConsumerApplication_Content_ImageMessage{
			ImageMessage: &waConsumerApplication.ConsumerApplication_ImageMessage{
				Image: &waCommon.SubProtocol{Payload: transport, Version: proto.Int32(1)},
			},
		},
	})
	chat := waTypes.NewJID("200", waTypes.MessengerServer)
	evt.Info.Chat = chat
	evt.Info.Sender = chat
	evt.Info.ID = id
	evt.Info.Timestamp = time.UnixMilli(ts)
	evt.FBApplication = &waMsgApplication.MessageApplication{Metadata: &waMsgApplication.MessageApplication_Metadata{
		GroupID: proto.String("g1"), GroupSize: proto.Uint32(3), GroupIndex: proto.Uint32(index),
	}}
	return evt
}

// An album's pictures, arriving as a message each (in any order), are stored as one message.
func TestEncryptedAlbumPartsJoin(t *testing.T) {
	c, _ := historyTestCore(t)
	c.storeFBMessageEvent(albumPart(t, "m1", 1, 3000), false)
	c.storeFBMessageEvent(albumPart(t, "m0", 0, 3001), false)
	c.storeFBMessageEvent(albumPart(t, "m2", 2, 3002), false)

	album := c.store.GetMessage("m1")
	if album == nil {
		t.Fatal("album not stored")
	}
	if c.store.GetMessage("m0") != nil || c.store.GetMessage("m2") != nil {
		t.Fatal("parts stored on their own")
	}
	var order []string
	for _, a := range album.Attachments {
		order = append(order, a.ID)
	}
	if len(order) != 3 || order[0] != "m0-0" || order[1] != "m1-0" || order[2] != "m2-0" {
		t.Fatalf("attachments = %v, want m0-0 m1-0 m2-0", order)
	}

	// The backup has them again: still one message.
	c.storeFBMessageEvent(albumPart(t, "m2", 2, 3002), true)
	if c.store.GetMessage("m2") != nil || len(c.store.GetMessage("m1").Attachments) != 3 {
		t.Fatal("a part from the backup was stored again")
	}
}

// Albums stored as a message per picture are joined once: pictures only, same sender, close
// together, nothing between.
func TestGroupSplitAlbums(t *testing.T) {
	c, _ := historyTestCore(t)
	put := func(id, sender string, ts int64, text, kind string) {
		row := &messageRow{ID: id, ThreadID: "200", SenderID: sender, Timestamp: ts, Text: text, WAChat: "200@msgr"}
		if kind != "" {
			row.Attachments = []storedAttachment{{apiAttachment: apiAttachment{ID: id + "-0", Kind: kind}}}
		}
		if err := c.store.PutMessage(row); err != nil {
			t.Fatal(err)
		}
	}
	put("a", "100", 10_000, "", kindImage)
	put("b", "100", 13_000, "", kindImage)
	put("c", "100", 16_000, "", kindVideo)
	put("d", "100", 30_000, "", kindImage) // too late
	put("e", "200", 31_000, "", kindImage) // someone else
	put("f", "200", 32_000, "hi", "")      // text between
	put("g", "200", 33_000, "", kindImage)
	put("h", "200", 34_000, "", kindFile) // not a picture

	c.store.Delete("migration.splitAlbums") // done when the empty store opened
	c.store.groupSplitAlbums()
	if got := len(c.store.GetMessage("a").Attachments); got != 3 {
		t.Fatalf("album has %d pictures, want 3", got)
	}
	for _, id := range []string{"b", "c"} {
		if c.store.GetMessage(id) != nil {
			t.Fatalf("%s still on its own", id)
		}
	}
	for _, id := range []string{"d", "e", "f", "g", "h"} {
		if m := c.store.GetMessage(id); m == nil || len(m.Attachments) > 1 {
			t.Fatalf("%s was changed", id)
		}
	}
}
