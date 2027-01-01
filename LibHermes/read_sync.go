package libhermes

import (
	"context"
	"sync"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

// Reads on other devices. Since Meta's "open write" (2026-12-22), some changes in regular
// (unencrypted) chats only come as a mailbox sequence bump: a transaction that says something
// changed, not what. messagix fetches a snapshot after one, but only passes on the chats with new
// activity, so a chat that was only read elsewhere stayed unread here until the next reconnect.
// While a regular chat is unread, a bump fetches the chat list's rows, which have the read marks.

const (
	readSyncDelay       = 3 * time.Second
	readSyncMinInterval = 15 * time.Second
	readSyncMaxPages    = 4 // about 5 chats each
	newestActivity      = int64(9999999999999)
)

// readSync is when the read marks were last fetched, and whether a fetch is scheduled.
type readSync struct {
	sync.Mutex
	scheduled bool
	last      time.Time
}

// isSequenceBump reports whether the table only says that the mailbox changed.
func isSequenceBump(tbl *table.LSTable) bool {
	if len(tbl.LSUpsertSequenceId) == 0 {
		return false
	}
	blocks := tbl.GetLSExecuteFirstBlockForSyncTransactionV4()
	if len(blocks) != 1 || blocks[0].DatabaseID != syncGroupMain {
		return false
	}
	for _, field := range tbl.NonNilFields() {
		switch field {
		case "LSExecuteFirstBlockForSyncTransaction", "LSExecuteFirstBlockForSyncTransactionV4",
			"LSExecuteFinallyBlockForSyncTransaction", "LSUpsertSequenceId", "LSDisableSyncForSyncGroup":
		default:
			return false
		}
	}
	return true
}

// scheduleReadSync fetches the read marks in a moment, if a chat is still unread then. Bumps
// until then share the fetch.
func (c *Core) scheduleReadSync() {
	c.readSync.Lock()
	defer c.readSync.Unlock()
	if c.readSync.scheduled {
		return
	}
	c.readSync.scheduled = true
	delay := max(readSyncDelay, readSyncMinInterval-time.Since(c.readSync.last))
	time.AfterFunc(delay, func() {
		c.readSync.Lock()
		c.readSync.scheduled = false
		unread := c.unreadRegularChats()
		if len(unread) > 0 {
			c.readSync.last = time.Now()
		}
		c.readSync.Unlock()
		if len(unread) == 0 {
			return
		}
		if err := c.fetchReadMarks(context.Background(), unread); err != nil {
			c.log.Warn().Err(err).Msg("Couldn't fetch the read marks")
		}
	})
}

// unreadRegularChats is the last activity of each unread, unencrypted chat in the list, newest
// first.
func (c *Core) unreadRegularChats() []int64 {
	self := c.selfID()
	var unread []int64
	for _, t := range c.store.ListThreads() {
		if t.Type.IsWhatsApp() || t.IsRequest() {
			continue
		}
		if t.LastActivity <= t.LastRead && c.store.Get(kvUnread+t.ID) == "" {
			continue
		}
		if c.store.Conversation(t, self).UnreadCount > 0 {
			unread = append(unread, t.LastActivity)
		}
	}
	return unread
}

// nextReadPage is where the next page of the chat list has to start to have the newest unread
// chat older than the pages so far (they go back to `oldest`); false if they have them all.
func nextReadPage(unread []int64, oldest int64) (int64, bool) {
	for _, activity := range unread {
		if activity < oldest {
			return activity + 1, true
		}
	}
	return 0, false
}

// fetchReadMarks fetches the pages of the regular chat list that have these chats (by their last
// activity, newest first). The rows mostly come as a socket event, which stores them (putThread).
func (c *Core) fetchReadMarks(ctx context.Context, unread []int64) error {
	cli, err := c.requireClient()
	if err != nil {
		return err
	}
	c.threadPageMu.Lock()
	defer c.threadPageMu.Unlock()
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	if err := cli.WaitForInitialThreadRange(ctx, syncGroupMain); err != nil {
		return err
	}
	position := cli.GetSyncGroupKeyStore(syncGroupMain)
	if position == nil {
		return nil
	}
	// The pages move the position loading older chats goes on from: put it back.
	before := *position
	defer func() { *position = before }()

	reference := newestActivity
	pages := 0
	for more := true; more && pages < readSyncMaxPages; pages++ {
		generation := cli.ThreadRangeGeneration(syncGroupMain)
		tbl, err := cli.ExecuteTasks(ctx, &socket.FetchThreadsTask{
			ReferenceActivityTimestamp: reference,
			Cursor:                     cli.GetCursor(syncGroupMain),
			SyncGroup:                  int(syncGroupMain),
		})
		if err != nil {
			return err
		}
		if tbl != nil {
			c.handleTable(tbl)
			cli.PostHandlePublishResponse(tbl)
		}
		if err := cli.WaitForThreadRange(ctx, syncGroupMain, generation); err != nil {
			return err
		}
		if !position.HasMoreBefore {
			pages++
			break
		}
		reference, more = nextReadPage(unread, position.MinLastActivityTimestampMs)
	}
	c.log.Debug().Int("unread_before", len(unread)).Int("unread", len(c.unreadRegularChats())).Int("pages", pages).
		Msg("Fetched the read marks")
	return nil
}
