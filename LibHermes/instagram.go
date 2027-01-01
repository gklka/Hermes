package libhermes

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime/debug"
	"slices"
	"strconv"
	"strings"
	"time"

	"go.mau.fi/util/exhttp"

	"go.mau.fi/mautrix-meta/pkg/instameow"
	"go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/dgw"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
)

// MARK: - Instagram accounts

// An Instagram account's direct messages don't use messagix's LightSpeed connection but
// Instagram's own web API (instameow): GraphQL requests, and a socket with live changes. They're
// stored and sent to the app the same way as Messenger's. An account is on one or the other, so
// c.cli and c.e2ee stay nil while c.ig is connected.

// platformOf tells which network the session cookies are for.
func platformOf(values map[cookies.MetaCookieName]string) types.Platform {
	if values[cookies.IGCookieSessionID] != "" && values[cookies.FBCookieXS] == "" {
		return types.Instagram
	}
	return types.Facebook
}

// newCookies are session cookies, for the network they belong to.
func newCookies(values map[string]string) *cookies.Cookies {
	converted := make(map[cookies.MetaCookieName]string, len(values))
	for name, value := range values {
		converted[cookies.MetaCookieName(name)] = value
	}
	ck := &cookies.Cookies{Platform: platformOf(converted)}
	ck.UpdateValues(converted)
	return ck
}

// isInstagram tells whether the account is an Instagram one.
func (c *Core) isInstagram() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.cookies != nil {
		return c.cookies.Platform == types.Instagram
	}
	return c.account != nil && c.account.Service == serviceInstagram
}

// requireInstagram is the Instagram connection, or errNotConnected.
func (c *Core) requireInstagram() (*instameow.Client, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.ig == nil {
		return nil, errNotConnected
	}
	return c.ig, nil
}

// instagramForSending is the Instagram connection, waiting for it up to sendTimeout.
func (c *Core) instagramForSending(ctx context.Context) (*instameow.Client, error) {
	waitCtx, cancel := context.WithDeadline(ctx, sendDeadline(ctx))
	defer cancel()
	cli, err := waitForConnection(waitCtx, c, c.requireInstagram)
	if err != nil {
		if waitCtx.Err() != nil {
			return nil, errors.New("not connected: couldn't connect to Instagram in 10 seconds")
		}
		return nil, err
	}
	return cli, nil
}

func (c *Core) newInstagramClient(ck *cookies.Cookies) *instameow.Client {
	return instameow.NewClient(instameow.ClientParams{
		Cookies:  ck,
		Log:      c.log.With().Str("component", "instameow").Logger(),
		Settings: exhttp.SensibleClientSettings,
	})
}

// loadInstagram loads the inbox page with the cookies: who the account is, and its newest chats.
func (c *Core) loadInstagram(ctx context.Context, ck *cookies.Cookies) (*instameow.Client, *apiAccount, *slidetypes.Mailbox, error) {
	cli := c.newInstagramClient(ck)
	viewer, mailbox, err := cli.LoadIndex(ctx)
	if err != nil {
		return nil, nil, nil, err
	}
	sessionUserID := id64(ck.GetUserID())
	if viewer.ID != sessionUserID {
		return nil, nil, nil, fmt.Errorf("%w: browser account mismatch", httpclient.ErrTokenInvalidated)
	}
	id := cli.GetOwnFBID()
	if id == 0 {
		return nil, nil, nil, errors.New("Instagram didn't say which account this is")
	}
	return cli, &apiAccount{
		ID:            id64(id),
		Name:          firstNonEmpty(viewer.GetName(), viewer.GetUsername()),
		AvatarURL:     viewer.Data.ProfilePicURL,
		Service:       serviceInstagram,
		Username:      viewer.GetUsername(),
		SessionUserID: sessionUserID,
	}, mailbox, nil
}

// loginInstagram validates browser cookies by loading the inbox, then connects.
func (c *Core) loginInstagram(ctx context.Context, ck *cookies.Cookies) error {
	cli, account, mailbox, err := c.loadInstagram(ctx, ck)
	if err != nil {
		return humanizeInstagramError(err)
	}
	c.disconnect()
	c.forgetAccount()
	c.mu.Lock()
	c.cookies = ck
	c.account = account
	c.mu.Unlock()
	c.saveCookies()
	c.saveAccount()
	c.attachInstagram(cli, mailbox)
	return nil
}

func humanizeInstagramError(err error) error {
	switch {
	case errors.Is(err, httpclient.ErrCheckpointRequired), errors.Is(err, httpclient.ErrChallengeRequired):
		return errors.New("Instagram wants you to verify this login. Open instagram.com in a browser, complete the check, then try again")
	case errors.Is(err, httpclient.ErrConsentRequired):
		return errors.New("Instagram requires you to accept new terms. Log in on instagram.com first")
	case errors.Is(err, httpclient.ErrAccountSuspended):
		return errors.New("this account is suspended")
	case errors.Is(err, httpclient.ErrTokenInvalidated):
		return errors.New("the session is no longer valid, please log in again")
	case errors.Is(err, httpclient.ErrRateLimited):
		return errors.New("Instagram is limiting requests right now. Wait a few minutes, then try again")
	default:
		return err
	}
}

// endsInstagramSession tells whether the error means logging in again.
func endsInstagramSession(err error) bool {
	return errors.Is(err, httpclient.ErrTokenInvalidated) || errors.Is(err, httpclient.ErrCheckpointRequired) ||
		errors.Is(err, httpclient.ErrChallengeRequired) || errors.Is(err, httpclient.ErrConsentRequired) ||
		errors.Is(err, httpclient.ErrAccountSuspended)
}

// MARK: - Connection

func (c *Core) connectInstagramWithRetry() {
	delay := 2 * time.Second
	for attempt := 1; ; attempt++ {
		ck := c.currentCookies()
		if ck == nil {
			return
		}
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
		cli, account, mailbox, err := c.loadInstagram(ctx, ck)
		cancel()
		if c.currentCookies() != ck {
			// Logged out (or in again) meanwhile.
			return
		}
		if err == nil {
			c.mu.Lock()
			c.account = account
			c.mu.Unlock()
			c.saveAccount()
			c.saveCookies()
			_ = os.Remove(filepath.Join(c.dataDir, "browser-session.json"))
			c.attachInstagram(cli, mailbox)
			return
		}
		c.log.Err(err).Int("attempt", attempt).Msg("Failed to load the Instagram inbox")
		if endsInstagramSession(err) {
			c.endInstagramSession(err)
			return
		}
		c.setState(stateDisconnected, err.Error())
		select {
		case <-time.After(delay):
		case <-c.retryNow:
		}
		// Instagram limits page loads sooner than Messenger, so the waits get longer.
		delay = min(delay*2, 5*time.Minute)
	}
}

// attachInstagram takes ownership of a loaded client, stores its inbox and opens the socket.
func (c *Core) attachInstagram(cli *instameow.Client, mailbox *slidetypes.Mailbox) {
	ctx, cancel := context.WithCancel(context.Background())
	c.mu.Lock()
	c.cancel = cancel
	c.connCtx = ctx
	c.ig = cli
	c.igMailboxAt = time.Now()
	c.mu.Unlock()

	c.setState(stateConnecting, "")
	// The chats as of the socket's starting point, before its changes.
	lastActivity := c.store.LatestActivity()
	stale := c.storeInstagramInbox(mailbox.ThreadsByFolder.Edges, mailbox.PinnedThreadsV2)
	c.emitEvent("threadsLoaded", struct{}{})

	cli.SetEventHandler(func(ctx context.Context, evt slidetypes.ClientEvent) error {
		return c.handleInstagramEvent(ctx, cli, evt)
	})
	go cli.Connect(ctx)
	go c.persistCookiesPeriodically(ctx)
	go func() {
		c.catchUpInstagramChats(ctx, stale)
		c.backfillInstagramChats(ctx, mailbox.ThreadsByFolder.PageInfo, lastActivity)
		c.lookUpAllNames()
	}()
}

// reconnectInstagramNow opens the socket again at once if it's down, instead of waiting out
// instameow's backoff (which the new connection loop replaces).
func (c *Core) reconnectInstagramNow(reason string) {
	c.mu.Lock()
	cli, ctx, connected := c.ig, c.connCtx, c.igConnected
	c.mu.Unlock()
	if cli == nil {
		select {
		case c.retryNow <- struct{}{}:
		default:
		}
		return
	}
	if ctx == nil || ctx.Err() != nil || connected {
		return
	}
	c.log.Info().Str("reason", reason).Msg("Reconnecting to Instagram now")
	c.setState(stateConnecting, "")
	go cli.Connect(ctx)
}

const (
	// A session the socket refuses right after starting over isn't tried again sooner than this.
	instagramRestartInterval = time.Hour
	instagramRestartWait     = 5 * time.Minute
)

// restartInstagram drops the connection and starts over from the inbox page: the socket can't go
// on from where it was (e.g. after a long sleep), or `refused` the session (then loading the page
// tells whether it ended).
func (c *Core) restartInstagram(cli *instameow.Client, reason string, refused bool) {
	c.mu.Lock()
	if c.ig != cli {
		c.mu.Unlock()
		return
	}
	ctx := c.connCtx
	wait := refused && time.Since(c.igRefusedAt) < instagramRestartInterval
	if refused {
		c.igRefusedAt = time.Now()
	}
	c.mu.Unlock()
	c.log.Info().Str("reason", reason).Bool("waiting", wait).Msg("Starting the Instagram connection over")
	if wait {
		select {
		case <-ctx.Done():
			return
		case <-time.After(instagramRestartWait):
		}
	}
	c.mu.Lock()
	current := c.ig == cli
	c.mu.Unlock()
	if !current {
		return
	}
	c.disconnect()
	c.connectInstagramWithRetry()
}

// endInstagramSession logs out because Instagram ended the session (the chats stay stored).
func (c *Core) endInstagramSession(err error) {
	c.disconnect()
	c.mu.Lock()
	c.cookies = nil
	c.mu.Unlock()
	c.store.Delete(kvCookies)
	_ = os.Remove(filepath.Join(c.dataDir, "browser-session.json"))
	c.setState(stateLoggedOut, humanizeInstagramError(err).Error())
}

// MARK: - Events

func (c *Core) setInstagramConnected(connected bool) {
	c.mu.Lock()
	c.igConnected = connected
	c.mu.Unlock()
}

// handleInstagramEvent runs on the socket's loop: an error drops the connection, and the change
// it was about comes again. What disconnects has to run on its own, as that waits for the loop.
func (c *Core) handleInstagramEvent(ctx context.Context, cli *instameow.Client, rawEvt slidetypes.ClientEvent) error {
	switch evt := rawEvt.(type) {
	case *slidetypes.Connected:
		c.setInstagramConnected(true)
		c.setState(stateConnected, "")
	case *slidetypes.Disconnected:
		c.setInstagramConnected(false)
		c.setState(stateDisconnected, evt.Error.Error())
		if dgw.IsUnauthorized(evt.Error) || errors.Is(evt.Error, instameow.ErrMainStreamRejected) ||
			evt.FailureCount > 5 && errors.Is(evt.Error, instameow.ErrMainStreamClosed) {
			go c.restartInstagram(cli, evt.Error.Error(), true)
			return fmt.Errorf("starting over: %w", evt.Error)
		}
	case *slidetypes.ResnapshotRequired:
		c.setInstagramConnected(false)
		go c.restartInstagram(cli, "resnapshot required", false)
	case *slidetypes.AuthError:
		c.log.Warn().Err(evt.Error).Msg("Instagram ended the session")
		go func() {
			if current, _ := c.requireInstagram(); current == cli {
				c.endInstagramSession(evt.Error)
			}
		}()
	case *slidetypes.Delta:
		return c.handleInstagramDelta(ctx, evt)
	case *slidetypes.TypingNotification:
		threadID := c.store.Get(kvIGLong + evt.ThreadID)
		senderID := c.store.ContactWithInstagramID(strconv.FormatInt(evt.SenderID, 10))
		if threadID != "" && senderID != "" && senderID != c.selfID() {
			c.emitEvent("typing", apiTypingEvent{ThreadID: threadID, SenderID: senderID, IsTyping: evt.ActivityStatus != 0})
		}
	}
	// Where the socket is and how to resume it (SeqIDUpdate, ReconnectionStateUpdate) isn't kept:
	// each launch starts from the inbox, and loads what the stored chats missed.
	return nil
}

// handleInstagramDelta stores one live change and sends it to the app.
func (c *Core) handleInstagramDelta(ctx context.Context, d *slidetypes.Delta) (err error) {
	log := c.log.With().Str("delta", d.TypeName).Str("ig_thread", d.ThreadIGID).Logger()
	defer func() {
		if r := recover(); r != nil {
			log.Error().Any("panic", r).Bytes("stack", debug.Stack()).Msg("Instagram change handler panicked")
			err = fmt.Errorf("internal error: %v", r)
		}
	}()
	log.Debug().Msg("Instagram change")

	// Only what brings something to show is worth fetching a chat that isn't stored yet.
	short, fetchMissing := d.ThreadIGID, false
	switch evt := d.Data.(type) {
	case *slidetypes.NewMessageEvent:
		fetchMissing = true
		if short == "" && evt.Message != nil {
			short = evt.Message.ThreadFBID
		}
	case *slidetypes.AdminMessageEvent, *slidetypes.ParticipantJoinEvent:
		fetchMissing = true
	case *slidetypes.UpdateThreadFolderEvent:
		fetchMissing = instagramFolder(evt.Folder) != ""
	case slidetypes.IgnoredEvent, slidetypes.UnknownEvent, *slidetypes.NativePatchEvent:
		return nil
	}
	threadID, err := c.ensureInstagramChat(ctx, short, fetchMissing)
	if err != nil {
		return err
	} else if threadID == "" {
		log.Debug().Msg("Change in a chat that isn't stored")
		return nil
	}

	c.igStoreLock.Lock()
	defer c.igStoreLock.Unlock()
	cs := newChangeSet()
	cs.thread(threadID)
	self := c.selfID()
	switch evt := d.Data.(type) {
	case *slidetypes.NewMessageEvent:
		c.storeNewInstagramMessage(threadID, evt.Message, cs)
	case *slidetypes.AdminMessageEvent:
		c.storeNewInstagramMessage(threadID, evt.Message, cs)
	case *slidetypes.EditMessageEvent:
		c.applyEdit(cs, evt.MessageID, evt.TextBody)
	case *slidetypes.DeleteMessageEvent:
		c.removeInstagramMessage(threadID, evt.MessageID)
	case *slidetypes.CreateReactionEvent:
		c.setReaction(evt.MessageID, id64(evt.Reaction.SenderFBID), evt.Reaction.Reaction, evt.Reaction.ReactionTimestampMS.UnixMilli())
		if evt.Reaction.LogMessageID != "" {
			c.store.SetInstagramReaction(evt.Reaction.LogMessageID, evt.MessageID, id64(evt.Reaction.SenderFBID))
		}
		cs.message(evt.MessageID)
	case *slidetypes.DeleteReactionEvent:
		target := instagramReaction{MessageID: evt.MessageID, SenderID: id64(evt.Reaction.SenderFBID)}
		if evt.Reaction.SenderFBID == 0 {
			// Only names the reaction by its own ID.
			var ok bool
			if target, ok = c.store.InstagramReaction(evt.Reaction.LogMessageID); !ok {
				return nil
			}
		}
		c.store.SetReaction(target.MessageID, target.SenderID, "", 0)
		cs.message(target.MessageID)
	case *slidetypes.MarkReadEvent:
		c.applyRead(cs, threadID, evt.ReadTimestampMS.UnixMilli())
	case *slidetypes.MarkUnreadEvent:
		if evt.MarkedAsUnread {
			c.store.Set(kvUnread+threadID, strconv.FormatInt(time.Now().UnixMilli(), 10))
		} else {
			c.store.Delete(kvUnread + threadID)
		}
	case *slidetypes.ReadReceiptEvent:
		reader, ts := id64(evt.ReadReceipt.ParticipantFBID), evt.ReadReceipt.WatermarkTimestampMS.UnixMilli()
		c.store.SetReadWatermark(threadID, reader, ts)
		if reader == self {
			c.applyRead(cs, threadID, ts)
		} else {
			c.emitEvent("readReceipt", apiReadReceiptEvent{ThreadID: threadID, ReaderID: reader, Timestamp: ts})
		}
	case *slidetypes.DeleteThreadEvent:
		c.store.DeleteThreadMessages(threadID)
		c.removeThread(threadID)
		return nil
	case *slidetypes.UpdateThreadFolderEvent:
		if folder := instagramFolder(evt.Folder); folder != "" {
			c.store.SetThreadFolder(threadID, folder)
		}
	case *slidetypes.UpdateThreadNameEvent:
		c.store.SetThreadName(threadID, evt.ThreadName)
		c.storeNewInstagramMessage(threadID, evt.Message, cs)
	case *slidetypes.UpdateThreadImageEvent:
		c.store.SetThreadAvatar(threadID, evt.ThreadImage.URI)
		c.storeNewInstagramMessage(threadID, evt.Message, cs)
	case *slidetypes.ParticipantJoinEvent:
		if info := evt.Thread.AsIGDirectThread; info != nil {
			for _, user := range info.Users {
				if id := c.storeInstagramUser(user); id != "" {
					c.store.EnsureParticipant(threadID, id)
				}
			}
		}
		c.storeNewInstagramMessage(threadID, evt.Message, cs)
	case *slidetypes.ParticipantLeaveEvent:
		c.store.RemoveParticipant(threadID, id64(evt.LeftParticipantFBID))
		c.storeNewInstagramMessage(threadID, evt.Message, cs)
	case *slidetypes.MuteThreadEvent:
		// How long isn't told.
		until := int64(0)
		if evt.IsMutedNow {
			until = -1
		}
		c.store.SetThreadMute(threadID, until)
	case *slidetypes.PinMessageEvent:
		for _, id := range evt.UnpinnedMessages {
			c.store.SetPinned(threadID, id, false, 0)
			cs.message(id)
		}
		for _, id := range evt.PinnedMessages {
			if !slices.Contains(c.store.PinnedMessageIDs(threadID), id) {
				c.store.SetPinned(threadID, id, true, 0)
			}
			cs.message(id)
		}
	default:
		return nil
	}
	c.flushWithPending(cs)
	return nil
}

// instagramFolder is the folder a chat is stored in for Instagram's, "" for ones that don't
// change where it is.
func instagramFolder(name string) string {
	switch strings.ToUpper(name) {
	case "INBOX", "PRIMARY", "GENERAL":
		return folderInbox
	case "PENDING":
		return folderRequests
	case "SPAM":
		return folderFilteredRequests
	}
	return ""
}
