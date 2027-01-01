package libhermes

import (
	"context"
	"errors"
	"slices"
	"strconv"
	"time"

	"go.mau.fi/mautrix-meta/pkg/instameow"
	"go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

// MARK: - Instagram's chats

const (
	// Messages asked for at a time (the web app's page size).
	instagramPageSize = 20
	// The pause between pages nobody is waiting for, so Instagram doesn't limit the account.
	instagramPageDelay = 2 * time.Second
	// Older chats loaded per launch (about 5 a page); scrolling down the chat list loads more.
	maxInstagramChatPages = 40
	// Missed messages loaded for a chat, before giving up on joining them to the stored ones.
	maxInstagramCatchUpPages = 25
)

type instagramChatNode = slidetypes.Node[slidetypes.WrappedThreadInfo]

// storeInstagramInbox stores a page of the chat list and sends it to the app. Its messages are
// only stubs (enough for the preview), so it returns the chats whose stored messages miss newer ones.
func (c *Core) storeInstagramInbox(nodes []instagramChatNode, pinned []slidetypes.WrappedThreadInfo) (stale []string) {
	threads := make([]*slidetypes.ThreadInfo, 0, len(nodes)+len(pinned))
	for _, node := range nodes {
		threads = append(threads, node.Node.AsIGDirectThread)
	}
	for _, wrapped := range pinned {
		threads = append(threads, wrapped.AsIGDirectThread)
	}
	cs := newChangeSet()
	c.igStoreLock.Lock()
	for _, info := range threads {
		if info == nil {
			continue
		}
		newest, _ := c.store.NewestMessage(id64(info.ThreadKey))
		id := c.storeInstagramChat(info, cs)
		if id != "" && newest > 0 && info.LastActivityTimestampMS.UnixMilli() > newest && !slices.Contains(stale, id) {
			stale = append(stale, id)
		}
	}
	c.igStoreLock.Unlock()
	c.flush(cs)
	return stale
}

// storeInstagramUser stores a person and returns their messaging ID, or "" without one.
func (c *Core) storeInstagramUser(user *slidetypes.User) string {
	if user == nil || user.InteropMessagingUserFBID == 0 {
		return ""
	}
	id := id64(user.InteropMessagingUserFBID)
	c.store.UpsertInstagramContact(id, user.FullName, user.ProfilePicURL, user.Username, firstNonEmpty(user.ID, user.PK))
	return id
}

// storeInstagramChat stores a chat with its people, without its messages. Returns its ID.
func (c *Core) storeInstagramChat(info *slidetypes.ThreadInfo, cs *changeSet) string {
	if info == nil || info.ThreadKey == 0 {
		return ""
	}
	id, self := id64(info.ThreadKey), c.selfID()
	existing := c.store.GetThread(id)
	c.store.SetInstagramThread(id, info.ID, info.ThreadID)

	row := &threadRow{
		ID: id, Type: table.ONE_TO_ONE, Folder: firstNonEmpty(instagramFolder(info.SystemFolder), folderInbox),
		LastActivity: max(0, info.LastActivityTimestampMS.UnixMilli()),
	}
	if info.IsGroup || len(info.Users) > 1 {
		row.Type, row.Name, row.AvatarURL = table.GROUP_THREAD, info.ThreadTitle, info.ThreadImageURL
	}
	if info.IsMuted != nil {
		if *info.IsMuted {
			row.MuteUntil = -1
		}
	} else if existing != nil {
		row.MuteUntil = existing.MuteUntil
	}
	if latest := latestInstagramMessage(info.SlideMessages); latest != nil {
		row.Snippet, row.SnippetSenderID = instagramSnippet(latest), id64(latest.SenderFBID)
	}
	watermarks := map[string]int64{}
	for _, receipt := range info.SlideReadReceipts {
		watermarks[id64(receipt.ParticipantFBID)] = max(0, receipt.WatermarkTimestampMS.UnixMilli())
	}
	row.LastRead = watermarks[self]
	c.store.PutThread(row)
	if existing != nil && row.LastRead > existing.LastRead {
		c.applyRead(cs, id, row.LastRead)
	}
	if info.MarkedAsUnread && c.store.Get(kvUnread+id) == "" {
		c.store.Set(kvUnread+id, strconv.FormatInt(time.Now().UnixMilli(), 10))
	}

	nicknames := map[string]string{}
	for _, nickname := range info.Nicknames {
		nicknames[id64(nickname.EIMUID)] = nickname.Nickname
	}
	members := []string{self}
	c.storeInstagramUser(info.Viewer)
	for _, user := range info.Users {
		if userID := c.storeInstagramUser(user); userID != "" && userID != self {
			members = append(members, userID)
		}
	}
	for _, userID := range members {
		c.store.AddParticipant(id, userID, nicknames[userID], watermarks[userID])
	}
	if len(info.Users) > 0 {
		c.store.KeepParticipants(id, members)
	}
	cs.thread(id)
	return id
}

func latestInstagramMessage(page *slidetypes.SlideMessages) (latest *slidetypes.Message) {
	if page == nil {
		return nil
	}
	for _, edge := range page.Edges {
		if edge.Node != nil && (latest == nil || edge.Node.TimestampMS.After(latest.TimestampMS.Time)) {
			latest = edge.Node
		}
	}
	return latest
}

// ensureInstagramChat is the ID of the chat with the short Instagram ID. One that isn't stored is
// loaded from Instagram with its newest messages if `fetch`, else it's "".
func (c *Core) ensureInstagramChat(ctx context.Context, short string, fetch bool) (string, error) {
	if short == "" {
		return "", nil
	}
	if id := c.store.Get(kvIGShort + short); id != "" && c.store.GetThread(id) != nil {
		return id, nil
	}
	if !fetch {
		return "", nil
	}
	cli, err := c.requireInstagram()
	if err != nil {
		return "", err
	}
	resp, err := cli.GetThread(ctx, slidetypes.MakeGetThreadInfoRequest(short))
	if err != nil {
		return "", err
	} else if resp == nil || resp.ThreadInfo.AsIGDirectThread == nil {
		return "", nil
	}
	info := resp.ThreadInfo.AsIGDirectThread
	c.igStoreLock.Lock()
	defer c.igStoreLock.Unlock()
	cs := newChangeSet()
	id := c.storeInstagramChat(info, cs)
	if id == "" {
		return "", nil
	}
	// The short ID asked for might not be the one the chat came with.
	c.store.SetInstagramThread(id, short, "")
	c.storeInstagramPage(id, info.SlideMessages, cs)
	if info.SlideMessages != nil {
		c.store.SetThreadHasMoreBefore(id, info.SlideMessages.PageInfo.HasNextPage)
	}
	c.flushWithPending(cs)
	return id, nil
}

// instagramThread is the chat's Instagram IDs, asked for if they aren't known yet (a chat just
// started here). instameow.ErrThreadNotFound: there's no such chat on Instagram so far.
func (c *Core) instagramThread(ctx context.Context, cli *instameow.Client, threadID string) (instagramIDs, error) {
	ids := c.store.InstagramThread(threadID)
	if ids.Short != "" && ids.Long != "" {
		return ids, nil
	}
	key, err := strconv.ParseInt(threadID, 10, 64)
	if err != nil {
		return ids, err
	}
	fetched, err := cli.FetchThreadID(ctx, key)
	if err != nil {
		return ids, err
	}
	c.store.SetInstagramThread(threadID, fetched.ShortID, fetched.LongID)
	return instagramIDs{Short: fetched.ShortID, Long: fetched.LongID}, nil
}

// MARK: - Older chats

// backfillInstagramChats loads the chats after the inbox's first page: those with activity since
// the last launch (`since`), then, until the end was reached once, older ones.
func (c *Core) backfillInstagramChats(ctx context.Context, first slidetypes.PageInfo, since int64) {
	cursor, more := first.EndCursor, first.HasNextPage
	for since > 0 && more && cursor != "" {
		if !sleepContext(ctx, instagramPageDelay) {
			return
		}
		page, stale, err := c.fetchInstagramChatPage(ctx, cursor)
		if err != nil {
			c.log.Warn().Err(err).Msg("Loading the changed Instagram chats failed")
			return
		}
		c.catchUpInstagramChats(ctx, stale)
		cursor, more = page.PageInfo.EndCursor, page.PageInfo.HasNextPage
		if oldestInstagramActivity(page.Edges) < since {
			break
		}
	}

	if c.store.Get(kvIGCursor) == "" {
		c.saveInstagramCursor(first)
	}
	for pages := 0; pages < maxInstagramChatPages; pages++ {
		if c.store.Get(kvIGCursor) == igCursorEnd || !sleepContext(ctx, instagramPageDelay) {
			return
		}
		if err := c.loadMoreInstagramChats(ctx); err != nil {
			c.log.Warn().Err(err).Msg("Loading older Instagram chats failed")
			return
		}
	}
}

// loadMoreInstagramChats loads the chat list's next older page.
func (c *Core) loadMoreInstagramChats(ctx context.Context) error {
	c.threadPageMu.Lock()
	defer c.threadPageMu.Unlock()
	cursor := c.store.Get(kvIGCursor)
	if cursor == "" || cursor == igCursorEnd {
		return nil
	}
	page, stale, err := c.fetchInstagramChatPage(ctx, cursor)
	if err != nil {
		return err
	}
	c.saveInstagramCursor(page.PageInfo)
	c.catchUpInstagramChats(ctx, stale)
	return nil
}

func (c *Core) saveInstagramCursor(page slidetypes.PageInfo) {
	if page.HasNextPage && page.EndCursor != "" {
		c.store.Set(kvIGCursor, page.EndCursor)
	} else {
		c.store.Set(kvIGCursor, igCursorEnd)
	}
}

func (c *Core) fetchInstagramChatPage(ctx context.Context, cursor string) (page slidetypes.Edged[instagramChatNode], stale []string, err error) {
	return c.fetchInstagramFolderPage(ctx, cursor, "INBOX")
}

func (c *Core) fetchInstagramFolderPage(ctx context.Context, cursor, folder string) (page slidetypes.Edged[instagramChatNode], stale []string, err error) {
	cli, err := c.requireInstagram()
	if err != nil {
		return page, nil, err
	}
	resp, err := cli.PaginateMailbox(ctx, slidetypes.MakePaginateMailboxRequest(cli.GetOwnFBID(), cursor, folder, nil))
	// A page can come with an error about one of its chats.
	if resp == nil || resp.Mailbox == nil {
		return page, nil, errors.Join(err, errors.New("Instagram sent no chats"))
	}
	page = resp.Mailbox.ThreadsByFolder
	return page, c.storeInstagramInbox(page.Edges, nil), nil
}

// refreshInstagramChats loads the newest chats again (not right after connecting, which did).
func (c *Core) refreshInstagramChats(ctx context.Context) error {
	cli, err := c.requireInstagram()
	if err != nil {
		return err
	}
	c.mu.Lock()
	recent := time.Since(c.igMailboxAt) < time.Minute
	if !recent {
		c.igMailboxAt = time.Now()
	}
	c.mu.Unlock()
	if recent {
		return nil
	}
	resp, err := cli.GetMailbox(ctx)
	if err != nil {
		return err
	}
	mailbox := resp.GetMailbox()
	if mailbox == nil {
		return instameow.ErrMailboxMissing
	}
	c.catchUpInstagramChats(ctx, c.storeInstagramInbox(mailbox.ThreadsByFolder.Edges, mailbox.PinnedThreadsV2))
	return nil
}

func oldestInstagramActivity(nodes []instagramChatNode) int64 {
	var oldest int64
	for _, node := range nodes {
		if info := node.Node.AsIGDirectThread; info != nil {
			if ts := info.LastActivityTimestampMS.UnixMilli(); oldest == 0 || ts < oldest {
				oldest = ts
			}
		}
	}
	return oldest
}

// sleepContext waits, returning false if the context ended first.
func sleepContext(ctx context.Context, duration time.Duration) bool {
	select {
	case <-ctx.Done():
		return false
	case <-time.After(duration):
		return true
	}
}

// MARK: - Messages

// catchUpInstagramChats loads the messages the chats missed while Hermes wasn't running.
func (c *Core) catchUpInstagramChats(ctx context.Context, threadIDs []string) {
	for _, id := range threadIDs {
		if !sleepContext(ctx, time.Second) {
			return
		}
		if err := c.loadNewestInstagramMessages(ctx, id); err != nil {
			c.log.Warn().Err(err).Str("thread_id", id).Msg("Loading missed Instagram messages failed")
		}
	}
}

// loadNewestInstagramMessages loads the chat and its newest messages, back to the newest stored
// one. Too many missed ones to join them leave a gap, so the older ones are forgotten then
// (scrolling back loads them again).
func (c *Core) loadNewestInstagramMessages(ctx context.Context, threadID string) error {
	cli, err := c.requireInstagram()
	if err != nil {
		return err
	}
	ids, err := c.instagramThread(ctx, cli, threadID)
	if errors.Is(err, instameow.ErrThreadNotFound) {
		// A chat started here, without messages so far.
		c.store.SetThreadHasMoreBefore(threadID, false)
		return nil
	} else if err != nil {
		return err
	}
	newest, newestID := c.store.NewestMessage(threadID)
	resp, err := cli.GetThread(ctx, slidetypes.MakeGetThreadInfoRequest(ids.Short))
	if err != nil {
		return err
	}
	if resp == nil || resp.ThreadInfo.AsIGDirectThread == nil {
		return errors.New("Instagram didn't send the chat")
	}
	info := resp.ThreadInfo.AsIGDirectThread
	page := info.SlideMessages
	pages := []*slidetypes.SlideMessages{}
	joined := newestID == ""
	for page != nil {
		pages = append(pages, page)
		joined = joined || reachesInstagramMessage(page, newestID, newest)
		if joined || !page.PageInfo.HasNextPage || page.PageInfo.EndCursor == "" || len(pages) >= maxInstagramCatchUpPages {
			break
		}
		if !sleepContext(ctx, 500*time.Millisecond) {
			return ctx.Err()
		}
		if page, err = c.fetchInstagramMessages(ctx, cli, ids.Short, &page.PageInfo.EndCursor, nil); err != nil {
			// Nothing is stored, so the next try starts from the same newest message.
			return err
		}
	}

	c.igStoreLock.Lock()
	defer c.igStoreLock.Unlock()
	cs := newChangeSet()
	c.storeInstagramChat(info, cs)
	var oldest int64
	for _, page := range pages {
		c.storeInstagramPage(threadID, page, cs)
		for _, edge := range page.Edges {
			if edge.Node != nil && (oldest == 0 || edge.Node.TimestampMS.UnixMilli() < oldest) {
				oldest = edge.Node.TimestampMS.UnixMilli()
			}
		}
	}
	if len(pages) > 0 {
		last := pages[len(pages)-1]
		if newestID == "" {
			c.store.SetThreadHasMoreBefore(threadID, last.PageInfo.HasNextPage)
		} else if !joined && last.PageInfo.HasNextPage && oldest > 0 {
			c.store.DeleteMessagesBefore(threadID, oldest)
			c.store.SetThreadHasMoreBefore(threadID, true)
		}
	}
	c.flushWithPending(cs)
	return nil
}

// reachesInstagramMessage tells whether the page goes back to the message (or past its time, if
// it was deleted).
func reachesInstagramMessage(page *slidetypes.SlideMessages, id string, ts int64) bool {
	return slices.ContainsFunc(page.Edges, func(edge slidetypes.Node[*slidetypes.Message]) bool {
		return edge.Node != nil && (edge.Node.ID == id || edge.Node.TimestampMS.UnixMilli() < ts)
	})
}

// backfillInstagram loads a page of messages older than the oldest stored one.
func (c *Core) backfillInstagram(ctx context.Context, threadID string) error {
	_, oldestID := c.store.OldestMessage(threadID)
	if oldestID == "" {
		return c.loadNewestInstagramMessages(ctx, threadID)
	}
	cli, err := c.requireInstagram()
	if err != nil {
		return err
	}
	ids, err := c.instagramThread(ctx, cli, threadID)
	if err != nil {
		return err
	}
	page, err := c.fetchInstagramMessages(ctx, cli, ids.Short, nil, &oldestID)
	if err != nil {
		return err
	}
	c.igStoreLock.Lock()
	defer c.igStoreLock.Unlock()
	before := c.store.MessageCount(threadID)
	cs := newChangeSet()
	c.storeInstagramPage(threadID, page, cs)
	// A page that brought nothing new would be asked for again forever.
	added := c.store.MessageCount(threadID) > before
	c.store.SetThreadHasMoreBefore(threadID, page.PageInfo.HasNextPage && added)
	c.flushWithPending(cs)
	return nil
}

// fetchInstagramMessages asks for a page of messages, going back in time from a page's end
// (`after`) or from a message (`olderThan`).
func (c *Core) fetchInstagramMessages(ctx context.Context, cli *instameow.Client, short string, after, olderThan *string) (*slidetypes.SlideMessages, error) {
	resp, err := cli.PaginateMessages(ctx, &slidetypes.PaginateMessagesRequest{
		AfterCursor: after, OlderThanMessageID: olderThan, ThreadID: short,
		FirstN: instagramPageSize, InitialMessagePageCount: instagramPageSize,
	})
	if err != nil {
		return nil, err
	}
	if resp == nil || resp.ThreadInfo.AsIGDirectThread == nil || resp.ThreadInfo.AsIGDirectThread.Messages == nil {
		return nil, errors.New("Instagram sent no messages")
	}
	return resp.ThreadInfo.AsIGDirectThread.Messages, nil
}

// storeInstagramPage stores a page's messages as they are now, with all their reactions.
func (c *Core) storeInstagramPage(threadID string, page *slidetypes.SlideMessages, cs *changeSet) {
	if page == nil {
		return
	}
	for _, edge := range page.Edges {
		if row := c.storeInstagramMessage(threadID, edge.Node, cs); row != nil {
			c.store.ClearReactions(row.ID)
			c.storeInstagramReactions(edge.Node)
		}
	}
}

func (c *Core) storeInstagramReactions(m *slidetypes.Message) {
	for _, reaction := range m.Reactions {
		if reaction == nil {
			continue
		}
		sender := id64(reaction.SenderFBID)
		c.store.SetReaction(instagramMessageID(m), sender, reaction.Reaction, reaction.ReactionTimestampMS.UnixMilli())
		if reaction.LogMessageID != "" {
			c.store.SetInstagramReaction(reaction.LogMessageID, instagramMessageID(m), sender)
		}
	}
}

// storeNewInstagramMessage stores a message that just arrived, now its chat's latest.
func (c *Core) storeNewInstagramMessage(threadID string, m *slidetypes.Message, cs *changeSet) {
	row := c.storeInstagramMessage(threadID, m, cs)
	if row == nil {
		return
	}
	c.storeInstagramReactions(m)
	c.store.BumpThread(threadID, row.Timestamp, instagramSnippet(m), row.SenderID)
}

// removeInstagramMessage drops a message its sender took back: Instagram leaves no trace of it.
func (c *Core) removeInstagramMessage(threadID, messageID string) {
	latest, latestID := c.store.NewestMessage(threadID)
	c.store.DeleteMessage(messageID)
	c.store.SetPinned(threadID, messageID, false, 0)
	c.emitEvent("messageRemoved", apiMessageRemovedEvent{ThreadID: threadID, MessageID: messageID})
	if latestID == messageID {
		// The preview follows the latest message left.
		c.store.SetThreadLatest(threadID, latest, "", "")
	}
	c.emitThread(threadID)
}

func instagramMessageID(m *slidetypes.Message) string { return firstNonEmpty(m.ID, m.MessageID) }

// storeInstagramMessage stores a message (without its reactions), or returns nil if it isn't one to show.
func (c *Core) storeInstagramMessage(threadID string, m *slidetypes.Message, cs *changeSet) *messageRow {
	row := instagramMessageRow(threadID, m)
	if row == nil {
		return nil
	}
	if m.Sender != nil {
		c.storeInstagramUser(&m.Sender.UserDict)
	}
	if existing := c.store.GetMessage(row.ID); existing != nil {
		row.IsEdited = row.IsEdited || existing.IsEdited
		// Keep downloaded files, also the sent ones of a message stored when it was sent: its
		// attachments have other IDs then, but are in the same order.
		sameShape := len(existing.Attachments) == len(row.Attachments)
		for i := range row.Attachments {
			if old := existing.attachment(row.Attachments[i].ID); old != nil {
				row.Attachments[i].LocalPath = old.LocalPath
			} else if sameShape && existing.Attachments[i].Kind == row.Attachments[i].Kind {
				row.Attachments[i].LocalPath = existing.Attachments[i].LocalPath
			}
		}
	}
	if err := c.store.PutMessage(row); err != nil {
		c.log.Err(err).Str("message_id", row.ID).Msg("Couldn't store an Instagram message")
		return nil
	}
	if m.IsPinned && !slices.Contains(c.store.PinnedMessageIDs(threadID), row.ID) {
		c.store.SetPinned(threadID, row.ID, true, row.Timestamp)
		cs.thread(threadID)
	}
	cs.message(row.ID)
	return row
}

// refreshInstagramAttachment asks for the message again and returns its attachment with a fresh
// link: Instagram's expire after a while.
func (c *Core) refreshInstagramAttachment(ctx context.Context, m *messageRow, attachmentID string) (*storedAttachment, error) {
	cli, err := waitForConnection(ctx, c, c.requireInstagram)
	if err != nil {
		return nil, err
	}
	ids, err := c.instagramThread(ctx, cli, m.ThreadID)
	if err != nil {
		return nil, err
	}
	var page *slidetypes.SlideMessages
	if next := c.store.MessageAfter(m.ThreadID, m.Timestamp); next != "" {
		page, err = c.fetchInstagramMessages(ctx, cli, ids.Short, nil, &next)
	} else {
		var resp *slidetypes.ThreadInfoResponse
		resp, err = cli.GetThread(ctx, slidetypes.MakeGetThreadInfoRequest(ids.Short))
		if err == nil && resp != nil && resp.ThreadInfo.AsIGDirectThread != nil {
			page = resp.ThreadInfo.AsIGDirectThread.SlideMessages
		}
	}
	if err != nil {
		return nil, err
	}
	c.igStoreLock.Lock()
	defer c.igStoreLock.Unlock()
	cs := newChangeSet()
	c.storeInstagramPage(m.ThreadID, page, cs)
	c.flushWithPending(cs)
	fresh := c.store.GetMessage(m.ID)
	if fresh == nil {
		return nil, errors.New("the message is gone")
	}
	if attachment := fresh.attachment(attachmentID); attachment != nil && attachment.URL != "" {
		return attachment, nil
	}
	return nil, errors.New("the attachment is no longer available")
}
