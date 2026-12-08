package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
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
// sequential queue so messages go out in the order they were typed.
func (c *Core) HandleRequest(data []byte) {
	var req rpcRequest
	if err := json.Unmarshal(data, &req); err != nil {
		c.log.Err(err).Msg("Invalid request")
		return
	}
	run := func() {
		defer func() {
			if r := recover(); r != nil {
				c.log.Error().Any("panic", r).Str("method", req.Method).Msg("Request panicked")
				emitResponse(req.ID, nil, fmt.Errorf("internal error: %v", r))
			}
		}()
		result, err := c.dispatch(req)
		if err != nil {
			c.log.Warn().Err(err).Str("method", req.Method).Msg("Request failed")
		}
		emitResponse(req.ID, result, err)
	}
	switch req.Method {
	case "messages.send", "messages.sendMedia", "messages.react", "messages.unsend", "messages.edit", "messages.setPinned", "polls.create", "polls.vote":
		c.sendQueue <- run
	default:
		go run()
	}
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

	// What the app read from Messenger's web app (the web.* requests).
	WebID             *string        `json:"webID"`
	ObservedDOMIDs    []string       `json:"observedDOMIDs"`
	Rows              []webThreadRow `json:"rows"`
	Messages          []webMessage   `json:"messages"`
	Reacted           []webReacted   `json:"reacted"`
	Colors            []string       `json:"colors"`
	ColorsLight       []string       `json:"colorsLight"`
	ColorsDark        []string       `json:"colorsDark"`
	PreserveReadState bool           `json:"preserveReadState"`
	// The web app's incoming bubble and text colors for the chat ("#rrggbb", "" when unset).
	IncomingLight     string `json:"incomingLight"`
	IncomingDark      string `json:"incomingDark"`
	IncomingTextLight string `json:"incomingTextLight"`
	IncomingTextDark  string `json:"incomingTextDark"`
}

func (c *Core) dispatch(req rpcRequest) (any, error) {
	if c.store == nil {
		return nil, errors.New("core failed to start")
	}
	var p requestParams
	if len(req.Params) > 0 {
		if err := json.Unmarshal(req.Params, &p); err != nil {
			return nil, fmt.Errorf("invalid params: %w", err)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()

	switch req.Method {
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
	case "session.cookies":
		return c.sessionCookies()

	// What the app read from the web app
	case "web.importThreads":
		return c.importWebThreads(p.Rows), nil
	case "web.importMessages":
		if p.WebID != nil && (p.ThreadID == "" || c.resolveVisibleWebThread(*p.WebID) != p.ThreadID) {
			return nil, errors.New("The visible Messenger chat no longer matches the Hermes chat")
		}
		return c.importWebMessages(p.ThreadID, p.Messages, p.PreserveReadState)
	case "web.importReactions":
		c.importWebReactionUpdates(p.ThreadID, p.Reacted)
		return nil, nil
	case "web.setThreadTheme":
		c.setWebThreadTheme(p.ThreadID, p.ColorsLight, p.ColorsDark, p.Emoji, apiTheme{
			Light: apiThemeVariant{IncomingColors: nonEmpty(p.IncomingLight), IncomingTextColor: p.IncomingTextLight},
			Dark:  apiThemeVariant{IncomingColors: nonEmpty(p.IncomingDark), IncomingTextColor: p.IncomingTextDark},
		})
		return nil, nil
	case "web.threadWebID":
		return map[string]string{"webID": c.webThreadID(p.ThreadID)}, nil
	case "web.resolveThread":
		var threadID string
		if p.WebID != nil {
			threadID = c.resolveVisibleWebThread(*p.WebID)
			if threadID == "" && len(p.ObservedDOMIDs) > 0 {
				var err error
				threadID, err = c.bindObservedWebThread(ctx, *p.WebID, p.ObservedDOMIDs)
				if err != nil {
					return nil, err
				}
			}
		}
		return map[string]string{"threadID": threadID}, nil
	case "web.threadPath":
		return map[string]string{"path": c.webThreadPath(p.ThreadID)}, nil
	case "web.oldestEncrypted":
		return map[string]int64{"timestamp": c.store.OldestEncryptedMessage(p.ThreadID)}, nil

	// Chats
	case "threads.list":
		return c.listThreads(), nil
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
	case "messages.send":
		return nil, c.sendText(ctx, p.ThreadID, p.Text, p.ReplyTo, p.Mentions)
	case "messages.sendMedia":
		paths := p.Paths
		if len(paths) == 0 && p.Path != "" {
			paths = []string{p.Path}
		}
		return nil, c.sendMedia(ctx, p.ThreadID, paths)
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

// sessionCookies lets the app's hidden web view share this session (to read encrypted chats
// from the web app).
func (c *Core) sessionCookies() (map[string]string, error) {
	ck := c.currentCookies()
	if ck == nil {
		return nil, errors.New("not logged in")
	}
	out := map[string]string{}
	for name, value := range ck.GetAll() {
		out[string(name)] = value
	}
	return out, nil
}
