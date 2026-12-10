package libhermes

import (
	"context"
	"crypto/rand"
	"fmt"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

// MARK: - Contacts' active status (regular Messenger connection)

// reportAppState tells Messenger whether the app is in use (task 123, as the web app does
// when its tab is shown or hidden). Messenger seems to send contacts' active status
// (LSDeleteThenInsertContactPresence) only to a client in the foreground.
func (c *Core) reportAppState(ctx context.Context) {
	cli := c.client()
	if cli == nil {
		return
	}
	state := table.BACKGROUND
	if c.appActive.Load() {
		state = table.FOREGROUND
	}
	resp, err := cli.ExecuteTasks(ctx, &socket.ReportAppStateTask{AppState: state, RequestID: newRequestID()})
	if err != nil {
		c.log.Warn().Err(err).Int64("state", int64(state)).Msg("Reporting app state failed")
		return
	}
	c.log.Debug().Int64("state", int64(state)).Msg("Reported app state")
	if resp != nil {
		c.handleTable(resp)
	}
}

// setAppActive is the app becoming active or inactive.
func (c *Core) setAppActive(active bool) {
	if c.appActive.Swap(active) == active {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	c.reportAppState(ctx)
}

// handlePresenceTables turns contacts' active status into "presence" events. 1:1 thread IDs
// are the contact's user ID, as the app expects.
func (c *Core) handlePresenceTables(tbl *table.LSTable) {
	if len(tbl.LSTruncatePresenceDatabase) > 0 {
		c.log.Debug().Msg("Presence database truncated")
	}
	now := time.Now().UnixMilli()
	for _, p := range tbl.LSDeleteThenInsertContactPresence {
		// Not seen yet (the presence stream brings active status); logged raw to check it.
		c.log.Debug().Any("row", p).Msg("Contact presence")
		// 2 is "active now", as in the presence stream (presencestream.go).
		online := p.Status == 2 && (p.ExpirationTimestampMs == 0 || p.ExpirationTimestampMs > now)
		c.emitEvent("presence", apiPresenceEvent{
			UserID:   id64(p.ContactId),
			IsOnline: online,
			LastSeen: p.LastActiveTimestampMs,
		})
	}
}

// newRequestID is a random UUID (v4), the web app's request_id format.
func newRequestID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}
