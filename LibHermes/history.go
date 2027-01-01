package libhermes

import (
	"context"
	"strconv"
	"strings"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

// MARK: - A chat's message history

// listMessages returns a page of stored messages older than `before` (0: the newest). When the
// store runs out, older history is fetched from Messenger in the background; it arrives as
// message events. `noServer`: not now (an encrypted chat whose newer history the web app is
// still reading; its server history is only its unencrypted past, older than all that).
func (c *Core) listMessages(threadID string, before int64, limit int, noServer bool) apiMessagesPage {
	if limit <= 0 {
		limit = 50
	}
	canBackfill := c.canFetchOlder(threadID)
	var after int64
	if t := c.store.GetThread(threadID); t != nil && t.Type.IsWhatsApp() && c.historyStatus().Ready && c.store.Get(historyEndKey+threadID) == "" {
		after, _ = strconv.ParseInt(c.store.Get(historyCursorKey+threadID), 10, 64)
		if c.store.Get(historyHeadKey+threadID) == "" {
			// Legacy cached islands must be reconnected from the latest archive page.
			after = time.Now().UnixMilli()
		}
	}
	rows := c.store.listMessagesInRange(threadID, before, after, limit)
	if len(rows) < limit && canBackfill && !noServer {
		refTs, refID := before, ""
		if len(rows) > 0 {
			refTs, refID = rows[0].Timestamp, rows[0].ID
		}
		if refTs <= 0 {
			refTs = time.Now().UnixMilli()
		}
		go c.backfill(threadID, refTs, refID)
	}
	c.loadMissingPictures(rows)
	return c.messagesPage(rows, len(rows) >= limit || canBackfill)
}

// loadMissingPictures downloads what the page's encrypted messages show but don't have yet: a
// link card's picture, a video's thumbnail. Messages restored from the encrypted backup skip them
// (that would be thousands of downloads at once), so they load here, when a chat shows them; the
// message is updated once each arrives. Each is tried once per launch, one at a time.
func (c *Core) loadMissingPictures(rows []*messageRow) {
	var loads []func()
	for _, row := range rows {
		for _, attachment := range row.Attachments {
			if attachment.PreviewURL != "" {
				continue
			}
			var load func(messageID, attachmentID string)
			switch {
			case attachment.Kind == kindLink && attachment.WA != nil:
				load = c.loadLinkPicture
			case attachment.Kind == kindVideo && attachment.ThumbnailWA != nil:
				load = c.loadVideoThumbnail
			default:
				continue
			}
			if _, tried := c.pictureLoads.LoadOrStore(row.ID+"/"+attachment.ID, struct{}{}); !tried {
				messageID, attachmentID := row.ID, attachment.ID
				loads = append(loads, func() { load(messageID, attachmentID) })
			}
		}
	}
	if len(loads) == 0 {
		return
	}
	go func() {
		for _, load := range loads {
			load()
		}
	}()
}

func (c *Core) messagesPage(rows []*messageRow, hasMore bool) apiMessagesPage {
	return apiMessagesPage{Messages: c.store.APIMessages(rows, c.selfID()), HasMore: hasMore}
}

// mediaMessages returns the chat's stored messages with pictures or videos, oldest first (for
// stepping through the chat's media in the viewer).
func (c *Core) mediaMessages(threadID string) apiMessagesPage {
	var rows []*messageRow
	for _, m := range c.store.AllMessages(threadID) {
		if m.IsUnsent {
			continue
		}
		for _, a := range m.Attachments {
			if a.Kind == kindImage || a.Kind == kindGIF || a.Kind == kindVideo {
				rows = append(rows, m)
				break
			}
		}
	}
	return c.messagesPage(rows, false)
}

// pinnedMessagesList returns a chat's pinned messages, newest pin first.
func (c *Core) pinnedMessagesList(threadID string) apiMessagesPage {
	var rows []*messageRow
	for _, id := range c.store.PinnedMessageIDs(threadID) {
		if m := c.store.GetMessage(id); m != nil {
			rows = append(rows, m)
		}
	}
	return c.messagesPage(rows, false)
}

// canFetchOlder tells whether Messenger has history before the oldest stored message
// (end-to-end encrypted chats have none on the server, except an encrypted chat's
// unencrypted past: see historyThreadKey).
func (c *Core) canFetchOlder(threadID string) bool {
	t := c.store.GetThread(threadID)
	if t != nil && t.Type.IsWhatsApp() {
		c.store.prepareHistoryCoverage(threadID)
		return c.historyStatus().Ready && c.store.Get(historyEndKey+threadID) == "" || t.HasMoreBefore && t.Type == table.ENCRYPTED_OVER_WA_ONE_TO_ONE && c.store.Get(historyEndKey+threadID) != ""
	}
	return t != nil && t.HasMoreBefore &&
		(!t.Type.IsWhatsApp() || t.Type == table.ENCRYPTED_OVER_WA_ONE_TO_ONE || t.FBKey != "")
}

// historyThreadKey is the Facebook thread holding the chat's history on the server. For an
// encrypted 1:1 chat that's the plain 1:1 chat with them (its key is their user ID): its
// unencrypted past, and messages sent without encryption. Its own Facebook key has none.
func (c *Core) historyThreadKey(threadID string) int64 {
	if t := c.store.GetThread(threadID); t != nil && t.Type == table.ENCRYPTED_OVER_WA_ONE_TO_ONE {
		if key, err := strconv.ParseInt(threadID, 10, 64); err == nil {
			return key
		}
	}
	return c.fbThreadKey(threadID)
}

// fetchOlder loads one page of history before the oldest stored message from Messenger
// (synchronously, for search), and returns how many messages it added. A fetch already
// running for the chat (from scrolling back) is waited for, then this one goes on from there.
func (c *Core) fetchOlder(threadID string) apiFetchOlderResult {
	before := c.store.MessageCount(threadID)
	for wait := 0; c.canFetchOlder(threadID) && wait < 150; wait++ {
		refTs, refID := c.store.OldestMessage(threadID)
		if c.backfill(threadID, refTs, refID) {
			break
		}
		time.Sleep(200 * time.Millisecond)
	}
	fetched := c.store.MessageCount(threadID) - before
	return apiFetchOlderResult{Fetched: fetched, HasMore: c.canFetchOlder(threadID)}
}

// waitForStoredMessages tells whether the chat gets more than `count` stored messages within
// `timeout` (a page arriving as a socket event after its request returned).
func (c *Core) waitForStoredMessages(ctx context.Context, threadID string, count int, timeout time.Duration) bool {
	deadline := time.Now().Add(timeout)
	for {
		if c.store.MessageCount(threadID) > count {
			return true
		}
		if time.Now().After(deadline) {
			return false
		}
		select {
		case <-ctx.Done():
			return false
		case <-time.After(200 * time.Millisecond):
		}
	}
}

// reportHistoryActivity covers direct backfills as well as requests started by
// scrolling. Queued secure-history imports already report their own activity.
func (c *Core) reportHistoryActivity(threadID string) func(error) {
	before := c.store.MessageCount(threadID)
	c.emitEvent("historyActivity", apiHistoryActivity{ThreadID: threadID, Running: true})
	return func(err error) {
		activity := apiHistoryActivity{ThreadID: threadID, Count: max(0, c.store.MessageCount(threadID)-before)}
		if err != nil {
			activity.Error = err.Error()
		}
		c.emitEvent("historyActivity", activity)
	}
}

// backfill asks the server for messages older than the reference. Results arrive as tables
// (in the direct response and/or as a later socket event) and are emitted as message events.
// Returns false without asking if a backfill of the chat is already running.
func (c *Core) backfill(threadID string, refTs int64, refID string) bool {
	if _, running := c.backfillRunning.LoadOrStore(threadID, struct{}{}); running {
		return false
	}
	defer c.backfillRunning.Delete(threadID)

	if c.isInstagram() {
		if _, err := c.requireInstagram(); err != nil {
			return true
		}
		finishActivity := c.reportHistoryActivity(threadID)
		ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
		defer cancel()
		err := c.backfillInstagram(ctx, threadID)
		if err != nil {
			c.log.Warn().Err(err).Str("thread_id", threadID).Msg("Instagram history request failed")
		}
		finishActivity(err)
		return true
	}
	cli := c.client()
	if cli == nil {
		return true
	}
	finishActivity := c.reportHistoryActivity(threadID)
	var activityError error
	defer func() { finishActivity(activityError) }()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if t := c.store.GetThread(threadID); t != nil && t.Type.IsWhatsApp() && c.store.Get(historyEndKey+threadID) == "" {
		c.store.prepareHistoryCoverage(threadID)
		before, _ := strconv.ParseInt(c.store.Get(historyCursorKey+threadID), 10, 64)
		if _, err := c.fetchSecureHistory(ctx, threadID, before, 100); err != nil {
			activityError = err
			c.log.Warn().Err(err).Str("thread_id", threadID).Msg("Native encrypted history fetch failed")
		}
		return true
	}
	// Only Facebook message IDs can be the reference (not encrypted ones).
	if !strings.HasPrefix(refID, "mid.") {
		refID = ""
	}
	storedBefore := c.store.MessageCount(threadID)
	resp, err := cli.ExecuteTasks(ctx, &socket.FetchMessagesTask{
		ThreadKey:            c.historyThreadKey(threadID),
		Direction:            0,
		ReferenceTimestampMs: refTs,
		ReferenceMessageId:   refID,
		SyncGroup:            syncGroupMain,
		Cursor:               cli.GetCursor(syncGroupMain),
	})
	if err != nil {
		activityError = err
		c.log.Warn().Err(err).Str("thread_id", threadID).Msg("Backfill request failed")
		return true
	}
	if resp != nil {
		c.handleTable(resp)
		// An encrypted chat's Facebook thread may have no history at all: the server answers
		// with nothing (not even a range), so it would be asked again forever. But the page
		// often arrives a moment later as a socket event instead, so only a chat that stays
		// empty has none (marking it right away stopped the unencrypted past after a page).
		if t := c.store.GetThread(threadID); t != nil && t.Type.IsWhatsApp() {
			if upserts, inserts := resp.WrapMessages(); len(upserts) == 0 && len(inserts) == 0 &&
				!c.waitForStoredMessages(ctx, threadID, storedBefore, 5*time.Second) {
				c.store.SetThreadHasMoreBefore(threadID, false)
			}
		}
	}
	return true
}
