package libhermes

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"time"

	"go.mau.fi/util/jsontime"
	"go.mau.fi/util/variationselector"

	"go.mau.fi/mautrix-meta/pkg/instameow"
	"go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/methods"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
)

// MARK: - Requests for an Instagram account

// dispatchInstagram runs the requests that talk to Instagram. `handled` is false for the ones
// that only use the store, which are the same for every account (dispatch).
func (c *Core) dispatchInstagram(ctx context.Context, method string, p requestParams) (result any, handled bool, err error) {
	switch method {
	case "threads.refresh":
		err = c.refreshInstagramChats(ctx)
	case "threads.loadMore":
		err = c.loadMoreInstagramChats(ctx)
	case "threads.open":
		result, err = c.openInstagramChat(p.UserID)
	case "threads.createGroup":
		result, err = c.createInstagramGroup(ctx, p.UserIDs)
	case "threads.markRead":
		err = c.markInstagramRead(ctx, p.ThreadID)
	case "threads.setUnread":
		if p.Enabled {
			return nil, false, nil
		}
		err = c.markInstagramRead(ctx, p.ThreadID)
	case "threads.typing":
		err = c.sendInstagramTyping(ctx, p.ThreadID, p.IsTyping)
	case "threads.mute":
		err = c.muteInstagramChat(ctx, p.ThreadID, p.Enabled)
	case "threads.delete":
		err = c.deleteInstagramChat(ctx, p.ThreadID)
	case "threads.leave":
		err = c.leaveInstagramGroup(ctx, p.ThreadID)
	case "threads.rename":
		err = c.renameInstagramGroup(ctx, p.ThreadID, p.Text)
	case "threads.addParticipants":
		err = c.addInstagramMembers(ctx, p.ThreadID, p.UserIDs)
	case "threads.browserPath":
		result = map[string]string{"path": c.instagramBrowserPath(p.ThreadID)}
	case "requests.load":
		err = c.loadInstagramRequests(ctx, p.RequestList, p.More)
	case "requests.accept":
		err = c.acceptInstagramRequest(ctx, p.ThreadID)
	case "users.block":
		err = c.blockInstagramUser(ctx, p.UserID)
	case "contacts.searchPeople":
		result, err = c.searchInstagram(ctx, p.Text)
	case "messages.react":
		err = c.reactOnInstagram(ctx, p.ThreadID, p.MessageID, p.Emoji)
	case "messages.unsend":
		err = c.unsendOnInstagram(ctx, p.ThreadID, p.MessageID)
	case "messages.edit":
		err = c.editOnInstagram(ctx, p.ThreadID, p.MessageID, p.Text)
	case "messages.setPinned":
		err = c.pinOnInstagram(ctx, p.ThreadID, p.MessageID, p.Pinned)
	case "history.status", "history.restore":
		// No end-to-end encrypted backup to unlock.
		result = apiHistoryStatus{}
	case "threads.refreshTheme", "threads.refreshThemeAssets", "threads.fetchExtras", "threads.subscribePresence", "app.setActive":
		// Messenger's themes, polls and active status.
	case "polls.create", "polls.vote", "threads.marketplaceListing", "history.fetch", "history.older":
		err = errors.New("not available on Instagram")
	default:
		return nil, false, nil
	}
	return result, true, err
}

// instagramChat is the connection, waited for, and the chat's Instagram IDs.
func (c *Core) instagramChat(ctx context.Context, threadID string) (*instameow.Client, instagramIDs, error) {
	if _, err := c.thread(threadID); err != nil {
		return nil, instagramIDs{}, err
	}
	cli, err := c.instagramForSending(ctx)
	if err != nil {
		return nil, instagramIDs{}, err
	}
	ids, err := c.instagramThread(ctx, cli, threadID)
	return cli, ids, err
}

// instagramFieldException is the code of an error Instagram's servers return at random, for
// requests that work a moment later.
const instagramFieldException = 1675030

func retryInstagram[T any](ctx context.Context, request func() (T, error)) (T, error) {
	resp, err := request()
	for attempt := 1; attempt <= 2; attempt++ {
		var gqlErr *types.GraphQLError
		if !errors.As(err, &gqlErr) || gqlErr.Code != instagramFieldException ||
			!sleepContext(ctx, time.Duration(attempt)*2*time.Second) {
			break
		}
		resp, err = request()
	}
	return resp, err
}

func instagramOTID() string { return id64(methods.GenerateEpochID()) }

// MARK: - Sending messages

// prepareInstagramText shows a text message as pending and returns what sends it.
func (c *Core) prepareInstagramText(t *threadRow, text, replyTo string, mentions []apiMention) sendFunc {
	out := newOutgoing()
	reply := c.replyPreview(replyTo)
	threadKey, _ := strconv.ParseInt(t.ID, 10, 64)
	mentions, _ = facebookSendMentions(text, mentions, t, threadKey)
	c.emitEcho(t.ID, out, text, mentions, reply, nil)

	attribution := "igd_web_chat_tab:in_thread"
	req := &slidetypes.SendTextRequest{
		OfflineThreadingID: out.otidStr,
		Text:               slidetypes.SensitiveString{Value: text},
		SendAttribution:    &attribution,
	}
	if replyTo != "" {
		req.ReplyToMessageID = &replyTo
	}
	for _, m := range mentions {
		if m.UserID == "" {
			req.Commands = append(req.Commands, slidetypes.InputCommand{
				Offset: m.Offset, Length: m.Length, Type: "EVERYONE", UserOrThreadFBID: threadKey,
			})
			continue
		}
		userID, _ := strconv.ParseInt(m.UserID, 10, 64)
		req.Mentions = append(req.Mentions, slidetypes.InputMention{Offset: m.Offset, Length: m.Length, FBID: userID})
		req.MentionedUserIDs = append(req.MentionedUserIDs, m.UserID)
	}
	return func(ctx context.Context) error {
		cli, err := c.instagramForSending(ctx)
		if err != nil {
			return c.failPending(t.ID, out.pendingID, err)
		}
		ids, err := c.instagramThread(ctx, cli, t.ID)
		switch {
		case err == nil:
			req.IGThreadIGID = &ids.Short
		case errors.Is(err, instameow.ErrThreadNotFound) && t.Type.IsOneToOne():
			// The first message to someone starts the chat.
			igID, err := c.instagramUserID(ctx, cli, t.ID)
			if err != nil {
				return c.failPending(t.ID, out.pendingID, err)
			}
			req.RecipientIGIDs = []string{igID}
		default:
			return c.failPending(t.ID, out.pendingID, err)
		}
		c.addPending(out.otidStr, t.ID, out.pendingID)
		resp, err := cli.SendMessage(ctx, req)
		if err != nil {
			c.resolvePending(out.otidStr, "", err.Error())
			return err
		}
		c.storeSentInstagram(t.ID, out, resp.GetMessage(), &messageRow{Text: text, ReplyTo: reply, Mentions: mentions})
		return nil
	}
}

// prepareInstagramMedia shows files as pending messages and returns what sends them. Instagram's
// web API sends one file per message, so several are several messages.
func (c *Core) prepareInstagramMedia(t *threadRow, files []*mediaFile) sendFunc {
	outs := make([]outgoing, len(files))
	for i, f := range files {
		outs[i] = newOutgoing()
		c.emitEcho(t.ID, outs[i], "", nil, nil, []apiAttachment{f.attachment(outs[i].pendingID + "-0")})
	}
	return func(ctx context.Context) error {
		var failed error
		for i, f := range files {
			if err := c.sendInstagramFile(ctx, t, outs[i], f); err != nil && failed == nil {
				failed = err
			}
		}
		return failed
	}
}

func (c *Core) sendInstagramFile(ctx context.Context, t *threadRow, out outgoing, f *mediaFile) error {
	fail := func(err error) error { return c.failPending(t.ID, out.pendingID, err) }
	cli, ids, err := c.instagramChat(ctx, t.ID)
	if errors.Is(err, instameow.ErrThreadNotFound) {
		return fail(errors.New("send a text message first to start the chat"))
	} else if err != nil {
		return fail(err)
	}
	attachmentID, err := uploadToInstagram(ctx, cli, t.ID, f)
	if errors.Is(err, types.ErrPleaseReloadPage) {
		// The page the session was loaded with is outdated.
		if reloaded, reloadErr := cli.ReloadIndex(ctx); reloadErr == nil && reloaded {
			attachmentID, err = uploadToInstagram(ctx, cli, t.ID, f)
		}
	}
	if err != nil {
		return fail(fmt.Errorf("upload failed: %w", err))
	}
	c.addPending(out.otidStr, t.ID, out.pendingID)
	resp, err := retryInstagram(ctx, func() (*slidetypes.SendMediaResponse, error) {
		return cli.SendMedia(ctx, &slidetypes.SendMediaRequest{
			AttachmentFBID: id64(attachmentID), ThreadID: ids.Short, OfflineThreadingID: out.otidStr,
		})
	})
	if err != nil {
		c.resolvePending(out.otidStr, "", err.Error())
		return err
	}
	c.storeSentInstagram(t.ID, out, resp.GetMessage(), &messageRow{
		Attachments: []storedAttachment{{apiAttachment: f.attachment(f.kind + "-0")}},
	})
	return nil
}

// uploadToInstagram uploads a file the way the web app does, falling back to its older endpoint.
func uploadToInstagram(ctx context.Context, cli *instameow.Client, threadID string, f *mediaFile) (int64, error) {
	media := &httpclient.MercuryUploadMedia{Filename: f.filename, MimeType: f.mimeType, MediaData: f.data}
	id, err := cli.GetHTTP().SendInstagramRUploadRequest(ctx, media)
	if err == nil && id != 0 {
		return id, nil
	}
	threadKey, _ := strconv.ParseInt(threadID, 10, 64)
	resp, err := cli.GetHTTP().SendMercuryUploadRequest(ctx, threadKey, media)
	if err != nil {
		return 0, err
	}
	if resp == nil || resp.Payload.RealMetadata == nil || resp.Payload.RealMetadata.GetFbId() == 0 {
		return 0, errors.New("no attachment ID")
	}
	return resp.Payload.RealMetadata.GetFbId(), nil
}

// storeSentInstagram stores a message Instagram accepted and replaces its echo, unless the
// socket already brought it.
func (c *Core) storeSentInstagram(threadID string, out outgoing, sent slidetypes.SentMessage, row *messageRow) {
	row.ID = firstNonEmpty(sent.ID, sent.MessageID)
	if row.ID == "" {
		// The socket brings it, with its offline threading ID.
		return
	}
	row.ThreadID, row.SenderID, row.OTID = threadID, c.selfID(), out.otidStr
	row.Timestamp = sent.TimestampMS.UnixMilli()
	if sent.TimestampMS.IsZero() {
		row.Timestamp = time.Now().UnixMilli()
	}
	c.igStoreLock.Lock()
	defer c.igStoreLock.Unlock()
	cs := newChangeSet()
	if c.store.GetMessage(row.ID) == nil {
		_ = c.store.PutMessage(row)
		c.store.BumpThread(threadID, row.Timestamp, snippetFor(row.Text, len(row.Attachments) > 0), row.SenderID)
	}
	cs.message(row.ID)
	cs.thread(threadID)
	c.pendingLock.Lock()
	if _, waiting := c.pending[out.otidStr]; waiting {
		cs.messages[row.ID] = out.pendingID
		delete(c.pending, out.otidStr)
	}
	c.pendingLock.Unlock()
	c.flush(cs)
}

// MARK: - Changing messages

func (c *Core) reactOnInstagram(ctx context.Context, threadID, messageID, emoji string) error {
	cli, ids, err := c.instagramChat(ctx, threadID)
	if err != nil {
		return err
	}
	self := c.selfID()
	input := slidetypes.ReactionInput{
		Emoji: variationselector.Remove(emoji), MessageID: messageID, ThreadID: ids.Short,
		ReactionStatus: slidetypes.ReactionStatusCreated,
	}
	if emoji == "" {
		current := c.store.Reaction(messageID, self)
		if current == "" {
			return nil
		}
		input.Emoji, input.ReactionStatus = variationselector.Remove(current), slidetypes.ReactionStatusDeleted
	}
	if _, err = retryInstagram(ctx, func() (*slidetypes.SendReactionResponse, error) {
		return cli.SendReaction(ctx, &slidetypes.CreateReactionRequest{Input: input})
	}); err != nil {
		return err
	}
	c.store.SetReaction(messageID, self, emoji, time.Now().UnixMilli())
	c.emitMessage(messageID)
	return nil
}

func (c *Core) unsendOnInstagram(ctx context.Context, threadID, messageID string) error {
	cli, ids, err := c.instagramChat(ctx, threadID)
	if err != nil {
		return err
	}
	if _, err = cli.UnsendMessage(ctx, &slidetypes.UnsendMessageRequest{
		MessageID: messageID, SendData: slidetypes.SendData{ThreadID: ids.Long},
	}); err != nil {
		return err
	}
	c.igStoreLock.Lock()
	defer c.igStoreLock.Unlock()
	c.removeInstagramMessage(threadID, messageID)
	return nil
}

func (c *Core) editOnInstagram(ctx context.Context, threadID, messageID, text string) error {
	cli, ids, err := c.instagramChat(ctx, threadID)
	if err != nil {
		return err
	}
	if _, err = retryInstagram(ctx, func() (*slidetypes.EditMessageResponse, error) {
		return cli.EditMessage(ctx, &slidetypes.EditMessageRequest{
			ThreadID: ids.Short, TargetMessageID: messageID, OfflineThreadingID: instagramOTID(),
			Body: slidetypes.SensitiveString{Value: text},
		})
	}); err != nil {
		return err
	}
	cs := newChangeSet()
	c.applyEdit(cs, messageID, text)
	c.flush(cs)
	return nil
}

func (c *Core) pinOnInstagram(ctx context.Context, threadID, messageID string, pinned bool) error {
	cli, ids, err := c.instagramChat(ctx, threadID)
	if err != nil {
		return err
	}
	req := &slidetypes.PinMessageRequest{ThreadID: ids.Short, MessageID: messageID}
	if pinned {
		_, err = cli.PinMessage(ctx, req)
	} else {
		_, err = cli.UnpinMessage(ctx, req)
	}
	if err != nil {
		return err
	}
	c.store.SetPinned(threadID, messageID, pinned, 0)
	cs := newChangeSet()
	cs.message(messageID)
	cs.thread(threadID)
	c.flush(cs)
	return nil
}

// MARK: - Chat actions

// markInstagramRead marks the chat read up to its newest message, here and on Instagram (which
// shows the others that you've seen it).
func (c *Core) markInstagramRead(ctx context.Context, threadID string) error {
	t, err := c.thread(threadID)
	if err != nil {
		return err
	}
	now := time.Now().UnixMilli()
	if t.IsRequest() {
		// The sender of a request doesn't learn that you opened it: read here only.
		c.markThreadReadLocally(threadID, now)
		return nil
	}
	cli, ids, err := c.instagramChat(ctx, threadID)
	if err != nil {
		return err
	}
	ts, messageID := c.store.NewestMessage(threadID)
	if messageID == "" {
		// Only the chat list's preview so far, which doesn't name the message.
		if err = c.loadNewestInstagramMessages(ctx, threadID); err != nil {
			return err
		}
		ts, messageID = c.store.NewestMessage(threadID)
	}
	if messageID != "" {
		itemID := ""
		metadata := slidetypes.MarkReadMetadata{IGThreadIGID: ids.Long}
		if _, err = cli.MarkRead(ctx, &slidetypes.MarkReadRequest{
			Metadata: metadata, Data: slidetypes.MarkReadData{MessageID: messageID, ItemID: &itemID},
		}); err != nil {
			return err
		}
		// The web app follows up with this; the chat is read without it.
		if _, err = cli.MarkReadValidation(ctx, &slidetypes.MarkReadRequest{
			Metadata: metadata,
			Data:     slidetypes.MarkReadData{MessageID: messageID, MessageTimestampMS: jsontime.UnixMilliString{Time: time.UnixMilli(ts)}},
		}); err != nil {
			c.log.Debug().Err(err).Msg("Validating an Instagram read failed")
		}
	}
	c.markThreadReadLocally(threadID, now)
	return nil
}

func (c *Core) sendInstagramTyping(ctx context.Context, threadID string, typing bool) error {
	t, err := c.thread(threadID)
	if err != nil || t.IsRequest() {
		return err
	}
	cli, err := c.requireInstagram()
	if err != nil {
		return err
	}
	// A chat without messages has no ID to type in yet.
	if ids := c.store.InstagramThread(threadID); ids.Short != "" {
		return cli.SetTyping(ctx, ids.Short, typing)
	}
	return nil
}

func (c *Core) muteInstagramChat(ctx context.Context, threadID string, muted bool) error {
	cli, ids, err := c.instagramChat(ctx, threadID)
	if err != nil {
		return err
	}
	until := 0
	if muted {
		until = -1
	}
	if _, err = cli.MuteThread(ctx, &slidetypes.MuteThreadRequest{
		ThreadID: ids.Short, MuteSeconds: until, OfflineThreadingID: instagramOTID(),
	}); err != nil {
		return err
	}
	c.store.SetThreadMute(threadID, int64(until))
	c.emitThread(threadID)
	return nil
}

func (c *Core) deleteInstagramChat(ctx context.Context, threadID string) error {
	cli, ids, err := c.instagramChat(ctx, threadID)
	if err == nil {
		_, err = retryInstagram(ctx, func() (*slidetypes.DeleteThreadResponse, error) {
			return cli.DeleteThread(ctx, &slidetypes.DeleteThreadRequest{ThreadID: ids.Short})
		})
	}
	// A chat started here without sending anything only exists here.
	if err != nil && !errors.Is(err, instameow.ErrThreadNotFound) {
		return err
	}
	c.store.ForgetThreadSettings(threadID)
	c.store.DeleteThreadMessages(threadID)
	c.removeThread(threadID)
	return nil
}

func (c *Core) leaveInstagramGroup(ctx context.Context, threadID string) error {
	cli, ids, err := c.instagramChat(ctx, threadID)
	if err != nil {
		return err
	}
	_, err = cli.LeaveGroup(ctx, &slidetypes.LeaveThreadRequest{ThreadID: ids.Short})
	return err
}

func (c *Core) renameInstagramGroup(ctx context.Context, threadID, name string) error {
	cli, ids, err := c.instagramChat(ctx, threadID)
	if err != nil {
		return err
	}
	if err = cli.EditGroupTitle(ctx, ids.Short, name); err != nil {
		return err
	}
	c.store.SetThreadName(threadID, name)
	c.emitThread(threadID)
	return nil
}

func (c *Core) addInstagramMembers(ctx context.Context, threadID string, userIDs []string) error {
	cli, ids, err := c.instagramChat(ctx, threadID)
	if err != nil {
		return err
	}
	igIDs := make([]string, 0, len(userIDs))
	for _, userID := range userIDs {
		igID, err := c.instagramUserID(ctx, cli, userID)
		if err != nil {
			return err
		}
		igIDs = append(igIDs, igID)
	}
	if len(igIDs) == 0 {
		return errors.New("no one to add")
	}
	if _, err = cli.AddMembers(ctx, slidetypes.MakeAddMembersRequest(ids.Short, igIDs...)); err != nil {
		return err
	}
	for _, userID := range userIDs {
		c.store.EnsureParticipant(threadID, userID)
	}
	c.emitThread(threadID)
	return nil
}

// instagramBrowserPath is the chat's path on instagram.com.
func (c *Core) instagramBrowserPath(threadID string) string {
	if ids := c.store.InstagramThread(threadID); ids.Short != "" {
		return "/direct/t/" + ids.Short + "/"
	}
	return "/direct/inbox/"
}

// MARK: - Requests

// loadInstagramRequests loads a page of a request list: the newest, or (`more`) the one after the
// last page loaded since launch.
func (c *Core) loadInstagramRequests(ctx context.Context, list string, more bool) error {
	folder := map[string]string{requestListMayKnow: "PENDING", requestListSpam: "SPAM"}[list]
	if folder == "" {
		return fmt.Errorf("unknown request list %q", list)
	}
	c.threadPageMu.Lock()
	defer c.threadPageMu.Unlock()
	cursor := ""
	if more {
		if cursor = c.igRequestCursors[list]; cursor == "" {
			return nil
		}
	}
	page, _, err := c.fetchInstagramFolderPage(ctx, cursor, folder)
	if err != nil {
		return err
	}
	if c.igRequestCursors == nil {
		c.igRequestCursors = map[string]string{}
	}
	c.igRequestCursors[list] = ""
	if page.PageInfo.HasNextPage {
		c.igRequestCursors[list] = page.PageInfo.EndCursor
	}
	return nil
}

func (c *Core) acceptInstagramRequest(ctx context.Context, threadID string) error {
	cli, ids, err := c.instagramChat(ctx, threadID)
	if err != nil {
		return err
	}
	if _, err = cli.AcceptMessageRequest(ctx, &slidetypes.AcceptMessageRequestRequest{
		ThreadID: ids.Short, OfflineThreadingID: instagramOTID(),
	}); err != nil {
		return err
	}
	c.store.SetThreadFolder(threadID, folderInbox)
	c.emitThread(threadID)
	return nil
}

// MARK: - People

// instagramUserID is the person's Instagram ID, asked for if it isn't known.
func (c *Core) instagramUserID(ctx context.Context, cli *instameow.Client, userID string) (string, error) {
	if id := c.store.InstagramID(userID); id != "" {
		return id, nil
	}
	if err := c.fetchInstagramUser(ctx, cli, userID); err != nil {
		return "", err
	}
	if id := c.store.InstagramID(userID); id != "" {
		return id, nil
	}
	return "", errors.New("this person isn't on Instagram")
}

// fetchInstagramUser asks who the messaging ID is, and stores it.
func (c *Core) fetchInstagramUser(ctx context.Context, cli *instameow.Client, userID string) error {
	key, err := strconv.ParseInt(userID, 10, 64)
	if err != nil {
		return err
	}
	resp, err := cli.GetUserForNewDM(ctx, key)
	if err != nil {
		return err
	}
	if resp == nil || resp.Data == nil {
		return errors.New("person not found on Instagram")
	}
	user := *resp.Data
	user.InteropMessagingUserFBID = key
	c.storeInstagramUser(&user)
	return nil
}

func (c *Core) searchInstagram(ctx context.Context, query string) ([]apiParticipant, error) {
	cli, err := c.requireInstagram()
	if err != nil {
		return nil, err
	}
	resp, err := cli.SearchUsers(ctx, query)
	if err != nil {
		return nil, err
	}
	self := c.selfID()
	out := []apiParticipant{}
	if resp == nil {
		return out, nil
	}
	for _, r := range resp.Data.Results {
		if r == nil || r.InteropMessagingUserFBID == 0 || id64(r.InteropMessagingUserFBID) == self {
			continue
		}
		person := apiParticipant{
			ID: id64(r.InteropMessagingUserFBID), Name: firstNonEmpty(r.FullName, r.Username), AvatarURL: r.ProfilePicURL, Username: r.Username,
		}
		if r.Username != "" {
			person.Detail = "@" + r.Username
		}
		c.store.UpsertInstagramContact(person.ID, person.Name, person.AvatarURL, person.Username, r.PK)
		out = append(out, person)
	}
	return out, nil
}

func (c *Core) blockInstagramUser(ctx context.Context, userID string) error {
	cli, err := c.requireInstagram()
	if err != nil {
		return err
	}
	igID, err := c.instagramUserID(ctx, cli, userID)
	if err != nil {
		return err
	}
	return cli.SetUserBlocked(ctx, igID, true)
}

// openInstagramChat returns the 1:1 chat with someone, which the first message starts on
// Instagram if there's none. Its history loads like any chat's once it's opened.
func (c *Core) openInstagramChat(userID string) (apiConversation, error) {
	if userID == "" {
		return apiConversation{}, errors.New("missing user ID")
	}
	self := c.selfID()
	if t := c.store.GetThread(userID); t == nil || t.LastActivity == 0 {
		c.store.EnsureThread(userID, table.ONE_TO_ONE, folderInbox)
		c.store.EnsureParticipant(userID, self)
		c.store.EnsureParticipant(userID, userID)
		c.store.BumpThread(userID, time.Now().UnixMilli(), "", "")
	}
	conv := c.store.Conversation(c.store.GetThread(userID), self)
	c.emitEvent("thread", conv)
	return conv, nil
}

func (c *Core) createInstagramGroup(ctx context.Context, userIDs []string) (apiConversation, error) {
	if len(userIDs) < 2 {
		return apiConversation{}, errors.New("a group needs at least two people")
	}
	cli, err := c.requireInstagram()
	if err != nil {
		return apiConversation{}, err
	}
	resp, err := cli.CreateGroup(ctx, &slidetypes.CreateGroupRequest{RecipientFBIDs: userIDs, OfflineThreadingID: instagramOTID()})
	if err != nil {
		return apiConversation{}, err
	}
	if resp == nil || resp.Data.ID == "" {
		return apiConversation{}, errors.New("unexpected response creating the group")
	}
	threadID, err := c.ensureInstagramChat(ctx, resp.Data.ID, true)
	if err != nil {
		return apiConversation{}, err
	}
	t := c.store.GetThread(threadID)
	if t == nil {
		return apiConversation{}, errors.New("the group was created, but couldn't be loaded")
	}
	return c.store.Conversation(t, c.selfID()), nil
}
