package libhermes

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/useragent"
)

// MARK: - Requests from the app

type rpcRequest struct {
	ID     int64           `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
}

// HandleRequest routes one request. Anything that sends to a chat runs on a single
// sequential queue so messages go out in the order they were typed. A message waits there for
// the connection (at launch, after waking) up to sendTimeout after it was sent.
func (c *Core) HandleRequest(data []byte) {
	var req rpcRequest
	if err := json.Unmarshal(data, &req); err != nil {
		c.log.Err(err).Msg("Invalid request")
		return
	}
	received := time.Now()
	answer := func() {
		result, err := c.dispatch(req, received)
		c.respond(req, result, err)
	}
	switch req.Method {
	case "messages.send", "messages.sendMedia":
		// Shown as pending at once, in the order sent (prepareQueue), then sent in that order
		// (sendQueue), which may wait for the connection.
		c.prepareQueue <- func() {
			var send sendFunc
			c.guard(req, func() {
				var err error
				if send, err = c.prepareSend(req); err != nil {
					c.respond(req, nil, err)
				}
			})
			if send == nil {
				return
			}
			c.sendQueue <- func() {
				c.guard(req, func() {
					ctx, cancel := requestContext(received)
					defer cancel()
					c.respond(req, nil, send(ctx))
				})
			}
		}
	case "messages.react", "messages.unsend", "messages.edit", "messages.setPinned", "polls.create", "polls.vote":
		c.sendQueue <- func() { c.guard(req, answer) }
	default:
		go c.guard(req, answer)
	}
}

// guard runs (part of) a request, answering it with an error if it panics.
func (c *Core) guard(req rpcRequest, run func()) {
	defer func() {
		if r := recover(); r != nil {
			c.log.Error().Any("panic", r).Str("method", req.Method).Msg("Request panicked")
			c.emitResponse(req.ID, nil, fmt.Errorf("internal error: %v", r))
		}
	}()
	run()
}

func (c *Core) respond(req rpcRequest, result any, err error) {
	if err != nil {
		c.log.Warn().Err(err).Str("method", req.Method).Msg("Request failed")
	}
	c.emitResponse(req.ID, result, err)
}

// requestContext is a request's context: it ends after 2 minutes, and knows when the request
// came (a send's wait for the connection counts from then, sendDeadline).
func requestContext(received time.Time) (context.Context, context.CancelFunc) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	return context.WithValue(ctx, receivedKey{}, received), cancel
}

type receivedKey struct{}

// sendDeadline is when a send stops waiting for the connection: sendTimeout after it came.
func sendDeadline(ctx context.Context) time.Time {
	received, ok := ctx.Value(receivedKey{}).(time.Time)
	if !ok {
		received = time.Now()
	}
	return received.Add(sendTimeout)
}

// prepareSend shows a message being sent (messages.send, messages.sendMedia) as pending, and
// returns what sends it.
func (c *Core) prepareSend(req rpcRequest) (sendFunc, error) {
	if c.store == nil {
		return nil, errors.New("core failed to start")
	}
	var p requestParams
	if len(req.Params) > 0 {
		if err := json.Unmarshal(req.Params, &p); err != nil {
			return nil, fmt.Errorf("invalid params: %w", err)
		}
	}
	if req.Method == "messages.send" {
		return c.prepareText(p.ThreadID, p.Text, p.ReplyTo, p.Mentions)
	}
	paths := p.Paths
	if len(paths) == 0 && p.Path != "" {
		paths = []string{p.Path}
	}
	return c.prepareMedia(p.ThreadID, paths)
}

// requestParams are every request's parameters; each request uses the ones it needs.
type requestParams struct {
	ThreadID     string             `json:"threadID"`
	UserID       string             `json:"userID"`
	UserIDs      []string           `json:"userIDs"`
	MessageID    string             `json:"messageID"`
	AttachmentID string             `json:"attachmentID"`
	Text         string             `json:"text"`
	ReplyTo      string             `json:"replyTo"`
	Mentions     []apiMention       `json:"mentions"`
	Emoji        string             `json:"emoji"`
	Path         string             `json:"path"`
	Paths        []string           `json:"paths"`
	IsTyping     bool               `json:"isTyping"`
	Enabled      bool               `json:"enabled"`
	Pinned       bool               `json:"pinned"`
	Before       int64              `json:"before"`
	NoServer     bool               `json:"noServer"`
	Limit        int                `json:"limit"`
	Cookies      map[string]string  `json:"cookies"`
	RequestList  string             `json:"requestList"`
	More         bool               `json:"more"`
	PollID       string             `json:"pollID"`
	Options      []string           `json:"options"`
	Selected     []string           `json:"selected"`
	Added        []apiNewPollOption `json:"added"`
	PIN          string             `json:"pin"`
}

func (c *Core) dispatch(req rpcRequest, received time.Time) (any, error) {
	if c.store == nil {
		return nil, errors.New("core failed to start")
	}
	var p requestParams
	if len(req.Params) > 0 {
		if err := json.Unmarshal(req.Params, &p); err != nil {
			return nil, fmt.Errorf("invalid params: %w", err)
		}
	}
	ctx, cancel := requestContext(received)
	defer cancel()

	if c.isInstagram() {
		if result, handled, err := c.dispatchInstagram(ctx, req.Method, p); handled {
			return result, err
		}
	}
	switch req.Method {
	case "history.status":
		return c.historyStatus(), nil
	case "history.restore":
		return c.restoreHistory(ctx, p.PIN)
	case "history.fetch":
		return c.fetchSecureHistory(ctx, p.ThreadID, p.Before, p.Limit)
	case "history.older":
		c.store.prepareHistoryCoverage(p.ThreadID)
		if c.store.Get(historyEndKey+p.ThreadID) != "" {
			return apiHistoryPage{}, nil
		}
		before, _ := strconv.ParseInt(c.store.Get(historyCursorKey+p.ThreadID), 10, 64)
		return c.fetchSecureHistory(ctx, p.ThreadID, before, p.Limit)
	case "threads.browserPath":
		return map[string]string{"path": c.browserThreadPath(p.ThreadID)}, nil
	// Session
	case "log":
		c.log.Info().Str("source", "app").Msg(p.Text)
		return nil, nil
	case "userAgent":
		return map[string]string{"userAgent": useragent.UserAgent}, nil
	case "login":
		return nil, c.Login(ctx, p.Cookies)
	case "logout":
		c.Logout(ctx)
		return nil, nil
	case "connection.reconnect":
		// The network came back or changed, or the Mac woke: `text` says which.
		c.reconnectNow(p.Text)
		return nil, nil

	// Chats
	case "threads.list":
		return c.listThreads(), nil
	case "threads.refresh":
		return nil, c.refreshThreads(ctx)
	case "threads.loadMore":
		return nil, c.loadMoreThreads(ctx)
	case "threads.open":
		return c.openDirectThread(p.UserID)
	case "threads.createGroup":
		return c.createGroupChat(ctx, p.UserIDs)
	case "threads.resync":
		return nil, c.resyncThread(p.ThreadID)
	case "threads.refreshThemeAssets":
		return nil, c.refreshThemeAssets(ctx, p.ThreadID)
	case "threads.fetchExtras":
		go c.fetchThreadExtras(p.ThreadID)
		return nil, nil
	case "threads.markRead":
		return nil, c.markRead(ctx, p.ThreadID)
	case "threads.setUnread":
		return nil, c.setUnread(ctx, p.ThreadID, p.Enabled)
	case "threads.typing":
		return nil, c.sendTyping(ctx, p.ThreadID, p.IsTyping)
	case "threads.mute":
		return nil, c.muteThread(ctx, p.ThreadID, p.Enabled)
	case "requests.load":
		// A page of a request list ("mayKnow" or "spam"); `more`: the next one.
		return nil, c.loadRequests(ctx, p.RequestList, p.More)
	case "requests.accept":
		return nil, c.acceptRequest(ctx, p.ThreadID)
	case "threads.delete":
		return nil, c.deleteThread(ctx, p.ThreadID)
	case "threads.leave":
		return nil, c.leaveThread(ctx, p.ThreadID)
	case "threads.addParticipants":
		return nil, c.addParticipants(ctx, p.ThreadID, p.UserIDs)
	case "threads.rename":
		return nil, c.renameThread(ctx, p.ThreadID, p.Text)
	case "threads.refreshTheme":
		return nil, c.refreshTheme(ctx, p.ThreadID)
	case "threads.marketplaceListing":
		// A Marketplace chat's listing on facebook.com.
		url, err := c.marketplaceListingURL(ctx, p.ThreadID)
		if err != nil {
			return nil, err
		}
		return map[string]string{"url": url}, nil
	case "app.setActive":
		c.setAppActive(p.Enabled)
		return nil, nil
	case "threads.subscribePresence":
		return nil, c.subscribePresence(ctx, p.ThreadID)
	case "users.block":
		return nil, c.blockUser(ctx, p.UserID)
	case "contacts.search":
		return c.store.SearchContacts(p.Text, c.selfID(), 50), nil
	case "contacts.searchPeople":
		return c.searchPeople(ctx, p.Text)

	// Messages
	case "messages.list":
		// `noServer`: only what's stored (no history fetched from Messenger now).
		return c.listMessages(p.ThreadID, p.Before, p.Limit, p.NoServer), nil
	case "messages.stored":
		// The newest stored messages, without fetching history (for the Spotlight index).
		return c.messagesPage(c.store.ListMessages(p.ThreadID, p.Before, p.Limit), false), nil
	case "messages.search":
		return c.searchMessages(p.ThreadID, p.Text, p.Limit), nil
	case "messages.media":
		return c.mediaMessages(p.ThreadID), nil
	case "messages.pinned":
		return c.pinnedMessagesList(p.ThreadID), nil
	case "messages.fetchOlder":
		return c.fetchOlder(p.ThreadID), nil
	case "messages.react":
		return nil, c.react(ctx, p.ThreadID, p.MessageID, p.Emoji)
	case "messages.unsend":
		return nil, c.unsend(ctx, p.ThreadID, p.MessageID)
	case "messages.edit":
		return nil, c.editMessage(ctx, p.ThreadID, p.MessageID, p.Text)
	case "messages.setPinned":
		return nil, c.setPinned(ctx, p.ThreadID, p.MessageID, p.Pinned)
	case "polls.create":
		// `text` is the question.
		return nil, c.createPoll(ctx, p.ThreadID, p.Text, p.Options)
	case "polls.vote":
		// `selected`: every option voted for; `added`: new options.
		return nil, c.votePoll(ctx, p.ThreadID, p.PollID, p.Selected, p.Added)
	case "media.download":
		path, err := c.downloadMedia(ctx, p.MessageID, p.AttachmentID)
		if err != nil {
			return nil, err
		}
		return map[string]string{"path": path}, nil
	default:
		return nil, fmt.Errorf("unknown method %q", req.Method)
	}
}
