package libhermes

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/dgw"
)

// MARK: - Contacts' active status (the web app's presence stream)

// Messenger's web app gets contacts' active status ("Active 5m ago") on its own gateway
// socket, /ws/streamcontroller, in a stream with the method PresenceUnifiedJSON. messagix
// doesn't open it, so the core does, with what the web app sends (read from its socket).
const (
	presenceSocketURL = "wss://gateway.facebook.com/ws/streamcontroller"
	// The web app's gateway app ID (x-dgw-appid), the same for every account.
	webDGWAppID = "2220391788200892"
)

// presenceUpdate is one contact in a presence publish.
type presenceUpdate struct {
	UserID                string `json:"userId"`
	PresenceStatus        int    `json:"presenceStatus"` // 2 = active now, 0 = not
	LastActiveTimeSeconds int64  `json:"lastActiveTimeSeconds"`
}

type presencePublish struct {
	PublishType     int              `json:"publishType"`
	PresenceUpdates []presenceUpdate `json:"presenceUpdates"`
}

// runPresenceStream keeps the presence socket open while cli is connected (until ctx ends),
// reconnecting after errors.
func (c *Core) runPresenceStream(ctx context.Context, cli *messagix.Client) {
	userID := c.selfID()
	if userID == "" || userID == "0" {
		c.log.Warn().Msg("Presence stream: no user ID")
		return
	}
	dialer := cli.GetHTTP().GetWebsocketDialer()
	if dialer == nil {
		return
	}
	log := c.log.With().Str("socket", "presence").Logger()
	sock := dgw.NewSocket(dgw.SocketOptions{
		GetCookies:     func() string { return cli.GetCookies().String() },
		Origin:         "https://www.facebook.com",
		WSURL:          presenceSocketURL,
		DialOpts:       *dialer,
		Log:            log,
		Facebook:       true,
		AppStreamGroup: "group1",
		AppID:          webDGWAppID,
		UserID:         userID,
	})
	sock.OnConnect = func(ctx context.Context, sock *dgw.Socket, _ func(error)) error {
		return c.openPresenceStream(ctx, sock)
	}
	delay := 2 * time.Second
	for ctx.Err() == nil {
		started := time.Now()
		err := sock.Connect(ctx)
		if ctx.Err() != nil {
			break
		}
		if time.Since(started) > time.Minute {
			delay = 2 * time.Second
		}
		log.Debug().Err(err).Dur("retry_in", delay).Msg("Presence socket closed")
		select {
		case <-ctx.Done():
		case <-time.After(delay):
		}
		delay = min(delay*2, 2*time.Minute)
	}
	sock.Disconnect()
}

func (c *Core) openPresenceStream(ctx context.Context, sock *dgw.Socket) error {
	params, err := json.Marshal(map[string]string{
		"x-dgw-app-XRSS-method":       "PresenceUnifiedJSON",
		"x-dgw-app-xrs-body":          "true",
		"x-dgw-app-XRS-Accept-Ack":    "RSAck",
		"x-dgw-app-XRSS-http_referer": "https://www.facebook.com/messages/",
	})
	if err != nil {
		return err
	}
	// Also reports you as available, as the web app does.
	body, err := json.Marshal(map[string]any{
		"appFamily":   1,
		"pollingMode": 1,
		"appId":       webDGWAppID,
		"presenceReportingRequest": map[string]any{
			"capabilities": "10",
			"mutationId":   newRequestID(),
			"availability": 2,
		},
		"publishEncoding": 2,
	})
	if err != nil {
		return err
	}
	_, err = sock.EstablishStream(ctx, dgw.StreamInit{
		Parameters:   params,
		InitPayload:  xrsRequestBody(body),
		LogName:      "presence",
		FrameHandler: c.handlePresenceFrame,
	})
	if err != nil {
		return fmt.Errorf("presence stream: %w", err)
	}
	c.log.Debug().Msg("Presence stream open")
	return nil
}

// handlePresenceFrame emits a "presence" event per contact in a presence publish. Other
// frames (the stream's acks) are skipped.
func (c *Core) handlePresenceFrame(_ context.Context, payload []byte) error {
	for _, value := range thriftBinaries(payload) {
		if !bytes.HasPrefix(value, []byte("{")) || !bytes.Contains(value, []byte(`"presenceUpdates"`)) {
			continue
		}
		var publish presencePublish
		if err := json.Unmarshal(value, &publish); err != nil {
			c.log.Warn().Err(err).Msg("Presence publish not understood")
			continue
		}
		c.log.Debug().Int("type", publish.PublishType).Int("contacts", len(publish.PresenceUpdates)).Msg("Presence publish")
		for _, u := range publish.PresenceUpdates {
			if u.UserID == "" {
				continue
			}
			c.emitEvent("presence", apiPresenceEvent{
				UserID:   u.UserID,
				IsOnline: u.PresenceStatus == 2,
				LastSeen: u.LastActiveTimeSeconds * 1000,
			})
		}
	}
	return nil
}

// xrsRequestBody wraps a JSON body as the web app does for an "xrs-body" stream: a Thrift
// compact struct {2: {1: body}}.
func xrsRequestBody(body []byte) []byte {
	b := []byte{0x2c, 0x18}
	b = binary.AppendUvarint(b, uint64(len(body)))
	b = append(b, body...)
	return append(b, 0x00, 0x00)
}

// thriftBinaries returns every binary (string) value in a Thrift compact-protocol struct,
// at any depth. What it can't read is skipped.
func thriftBinaries(b []byte) [][]byte {
	r := thriftReader{b: b}
	r.readStruct(0)
	return r.binaries
}

type thriftReader struct {
	b        []byte
	binaries [][]byte
}

var errThrift = errors.New("thrift: malformed")

func (r *thriftReader) byte() (byte, error) {
	if len(r.b) == 0 {
		return 0, errThrift
	}
	v := r.b[0]
	r.b = r.b[1:]
	return v, nil
}

func (r *thriftReader) uvarint() (uint64, error) {
	v, n := binary.Uvarint(r.b)
	if n <= 0 {
		return 0, errThrift
	}
	r.b = r.b[n:]
	return v, nil
}

func (r *thriftReader) readStruct(depth int) error {
	if depth > 32 {
		return errThrift
	}
	for {
		h, err := r.byte()
		if err != nil {
			return err
		}
		if h == 0 {
			return nil
		}
		if h>>4 == 0 { // long-form field ID
			if _, err := r.uvarint(); err != nil {
				return err
			}
		}
		if err := r.readValue(h&0x0f, depth); err != nil {
			return err
		}
	}
}

func (r *thriftReader) readValue(typ byte, depth int) error {
	switch typ {
	case 1, 2: // bool in a field header
		return nil
	case 3:
		_, err := r.byte()
		return err
	case 4, 5, 6:
		_, err := r.uvarint()
		return err
	case 7:
		if len(r.b) < 8 {
			return errThrift
		}
		r.b = r.b[8:]
		return nil
	case 8:
		n, err := r.uvarint()
		if err != nil || uint64(len(r.b)) < n {
			return errThrift
		}
		r.binaries = append(r.binaries, r.b[:n])
		r.b = r.b[n:]
		return nil
	case 9, 10:
		h, err := r.byte()
		if err != nil {
			return err
		}
		size := uint64(h >> 4)
		if size == 15 {
			if size, err = r.uvarint(); err != nil {
				return err
			}
		}
		for i := uint64(0); i < size; i++ {
			if err := r.readElement(h&0x0f, depth); err != nil {
				return err
			}
		}
		return nil
	case 11:
		size, err := r.uvarint()
		if err != nil || size == 0 {
			return err
		}
		kv, err := r.byte()
		if err != nil {
			return err
		}
		for i := uint64(0); i < size; i++ {
			if err := r.readElement(kv>>4, depth); err != nil {
				return err
			}
			if err := r.readElement(kv&0x0f, depth); err != nil {
				return err
			}
		}
		return nil
	case 12:
		return r.readStruct(depth + 1)
	}
	return errThrift
}

// readElement reads a list, set or map element (bools take a byte there).
func (r *thriftReader) readElement(typ byte, depth int) error {
	if typ == 1 || typ == 2 {
		_, err := r.byte()
		return err
	}
	return r.readValue(typ, depth)
}
