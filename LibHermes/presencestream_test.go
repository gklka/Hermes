package libhermes

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func TestPresenceThrift(t *testing.T) {
	// The web app's init payload starts 2c 18 c4 01 and ends 00 00 for a 196-byte body.
	body := bytes.Repeat([]byte("x"), 196)
	got := xrsRequestBody(body)
	if !bytes.HasPrefix(got, []byte{0x2c, 0x18, 0xc4, 0x01}) || !bytes.HasSuffix(got, []byte{'x', 0, 0}) {
		t.Fatalf("request body framing: % x", got[:6])
	}

	// A stream ack from the server holds no binaries.
	if bins := thriftBinaries([]byte{0x5c, 0x29, 0x1c, 0x15, 0x02, 0x00, 0x15, 0x00, 0x00, 0x00}); len(bins) != 0 {
		t.Fatalf("ack: %q", bins)
	}

	// A presence publish: {5: {2: [ {4: {1: json}} ]}}.
	json := []byte(`{"publishType":2,"presenceUpdates":[{"userId":"1","presenceStatus":2,"lastActiveTimeSeconds":5}]}`)
	frame := []byte{0x5c, 0x29, 0x1c, 0x4c, 0x18}
	frame = binary.AppendUvarint(frame, uint64(len(json)))
	frame = append(frame, json...)
	frame = append(frame, 0x00, 0x00, 0x00, 0x00)
	bins := thriftBinaries(frame)
	if len(bins) != 1 || !bytes.Equal(bins[0], json) {
		t.Fatalf("publish: %q", bins)
	}
}
