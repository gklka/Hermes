package libhermes

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/rs/zerolog"
	zlog "github.com/rs/zerolog/log"
	"go.mau.fi/util/exhttp"
	"go.mau.fi/whatsmeow"
	waStore "go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	waTypes "go.mau.fi/whatsmeow/types"
	waLog "go.mau.fi/whatsmeow/util/log"

	"go.mau.fi/mautrix-meta/pkg/instameow"
	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
)

var errNotConnected = errors.New("not connected")

// Core is the app's connection to Messenger: the Facebook (LightSpeed) socket, the end-to-end
// encrypted (WhatsApp-protocol) connection, and the store both write to.
type Core struct {
	historyMu    sync.Mutex
	threadPageMu sync.Mutex
	output       func([]byte)
	emitLock     sync.Mutex
	dataDir      string
	log          zerolog.Logger
	store        *Store
	wa           *sqlstore.Container

	mu     sync.Mutex
	cancel context.CancelFunc
	// The connection's context (canceled on logout), for reconnecting now (reconnectNow).
	connCtx context.Context
	// Wakes connectWithRetry's wait (Messenger couldn't be loaded yet) to try again now.
	retryNow     chan struct{}
	cli          *messagix.Client
	e2ee         *whatsmeow.Client
	cookies      *cookies.Cookies
	account      *apiAccount
	initialTable *table.LSTable

	// The connection of an Instagram account (instagram.go), in place of cli and e2ee.
	ig          *instameow.Client
	igConnected bool
	igRefusedAt time.Time // when its socket last refused the session
	igMailboxAt time.Time // when the newest chats were last loaded
	igStoreLock sync.Mutex
	// Where each request list's next page starts (under threadPageMu).
	igRequestCursors map[string]string

	pendingLock sync.Mutex
	pending     map[string]pendingSend // otid → local echo

	// Requests that send or change messages run one at a time, in the order they came. A
	// message is shown as pending first (prepareQueue), also in order, so one waiting for the
	// connection doesn't hold back showing the next.
	prepareQueue chan func()
	sendQueue    chan func()

	threadMap       threadMappings
	nameLookups     nameLookups
	backfillRunning sync.Map // chats whose older history is being fetched

	// Link pictures and video thumbnails already asked for this launch ("<message>/<attachment>"),
	// by loadMissingPictures.
	pictureLoads sync.Map

	// Fetching what was read on other devices (scheduleReadSync).
	readSync readSync

	// Whether the app is active, reported to Messenger on connecting (reportAppState).
	appActive atomic.Bool
}

// configureMessagix guards messagix's global settings: several engines can start at once.
var configureMessagix sync.Once

func NewCore(dataDir string, output ...func([]byte)) *Core {
	// Messenger's connection is tried again sooner than messagix's default (up to 5 minutes
	// after repeated failures: the app showed "Waiting for network…" long after it was back).
	// The app also reconnects at once when the network comes back (reconnectNow).
	configureMessagix.Do(func() { messagix.MaxConnectBackoff = 30 * time.Second })
	logFile, err := os.OpenFile(filepath.Join(dataDir, "core.log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	var log zerolog.Logger
	if err == nil {
		log = zerolog.New(logFile).With().Timestamp().Logger().Level(zerolog.DebugLevel)
		// messagix's LightSpeed decoder logs to zerolog's global logger (for example when it
		// skips a stored procedure it doesn't know), which otherwise goes to stderr unseen.
		zlog.Logger = log.With().Str("component", "lightspeed").Logger().Level(zerolog.InfoLevel)
	} else {
		log = zerolog.Nop()
	}
	c := &Core{
		dataDir:      dataDir,
		log:          log,
		pending:      make(map[string]pendingSend),
		sendQueue:    make(chan func(), 128),
		prepareQueue: make(chan func(), 128),
		retryNow:     make(chan struct{}, 1),
	}
	c.appActive.Store(true)
	if len(output) > 0 {
		c.output = output[0]
	}
	_ = os.MkdirAll(c.mediaDir(), 0o700)
	for _, queue := range []chan func(){c.prepareQueue, c.sendQueue} {
		go func() {
			for fn := range queue {
				fn()
			}
		}()
	}
	return c
}

// mediaDir holds downloaded attachments and pictures imported from the web app.
func (c *Core) mediaDir() string {
	return filepath.Join(c.dataDir, "media")
}

// Start opens the databases, closes `ready` (so requests start being served) and connects
// if a session was saved.
func (c *Core) Start(ready chan struct{}) {
	defer close(ready)
	var err error
	c.store, err = OpenStore(filepath.Join(c.dataDir, "app.db"))
	if err != nil {
		c.log.Err(err).Msg("Failed to open app database")
		c.setState(stateLoggedOut, "Failed to open database: "+err.Error())
		return
	}
	waDB, err := sql.Open("sqlite", "file:"+filepath.Join(c.dataDir, "e2ee.db")+"?_pragma=foreign_keys(1)&_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)")
	if err == nil {
		c.wa = sqlstore.NewWithDB(waDB, "sqlite", waLog.Zerolog(c.log.With().Str("component", "whatsmeow-store").Logger()))
		err = c.wa.Upgrade(context.Background())
	}
	if err != nil {
		c.log.Err(err).Msg("Failed to open E2EE database")
		c.setState(stateLoggedOut, "Failed to open E2EE database: "+err.Error())
		return
	}

	if raw := c.store.Get(kvAccount); raw != "" {
		_ = json.Unmarshal([]byte(raw), &c.account)
	}
	savedCookies := c.loadCookies()
	if fresh, err := c.loadBrowserSession(); err != nil {
		c.log.Warn().Err(err).Msg("Ignored an invalid browser session handoff")
		_ = os.Remove(filepath.Join(c.dataDir, "browser-session.json"))
	} else if fresh != nil {
		savedCookies = fresh
	}
	if savedCookies == nil || !savedCookies.IsLoggedIn() {
		c.setState(stateLoggedOut, "")
		return
	}
	c.cookies = savedCookies
	c.setState(stateConnecting, "")
	if c.isInstagram() {
		go c.connectInstagramWithRetry()
	} else {
		go c.connectWithRetry()
	}
}

// MARK: - State

func (c *Core) setState(state, errMsg string) {
	c.mu.Lock()
	account := c.account
	c.mu.Unlock()
	// The account often comes without a picture; your contact entry has it.
	if account != nil && account.AvatarURL == "" && c.store != nil {
		withPicture := *account
		withPicture.AvatarURL = c.store.ContactAvatarURL(account.ID)
		account = &withPicture
	}
	c.emitEvent("state", apiState{State: state, Account: account, Error: errMsg})
}

func (c *Core) selfID() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.account != nil {
		return c.account.ID
	}
	if c.cookies != nil {
		return id64(c.cookies.GetUserID())
	}
	return ""
}

// currentCookies is the session's cookies, or nil when logged out.
func (c *Core) currentCookies() *cookies.Cookies {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.cookies
}

func (c *Core) client() *messagix.Client {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.cli
}

func (c *Core) e2eeClient() *whatsmeow.Client {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.e2ee
}

// requireClient is the Facebook connection, or errNotConnected.
func (c *Core) requireClient() (*messagix.Client, error) {
	if cli := c.client(); cli != nil {
		return cli, nil
	}
	return nil, errNotConnected
}

// requireE2EE is the end-to-end encrypted connection (with its device), or errNotConnected.
func (c *Core) requireE2EE() (*whatsmeow.Client, error) {
	if e2ee := c.e2eeClient(); e2ee != nil && e2ee.Store != nil && e2ee.Store.ID != nil {
		return e2ee, nil
	}
	return nil, errNotConnected
}

// waitForConnection waits for a connection (c.requireClient or c.requireE2EE) until the
// context ends or the user logs out: the chat shown at launch asks for its pictures and theme
// before the connections are up.
func waitForConnection[T any](ctx context.Context, c *Core, connection func() (T, error)) (T, error) {
	for {
		conn, err := connection()
		if err == nil || c.currentCookies() == nil {
			return conn, err
		}
		select {
		case <-ctx.Done():
			return conn, err
		case <-time.After(500 * time.Millisecond):
		}
	}
}

// sendTimeout is how long after it's sent a message (or a reaction, edit, poll…) waits for
// its connection before it fails: sent right after launch, waking or a network change, it
// goes out as soon as the connection is up. Sends are queued (sendQueue), so they go out in
// order; the time counts from each one's sending, not from its turn (sendDeadline).
const sendTimeout = 10 * time.Second

var errSendTimeout = errors.New("not connected: couldn't connect to Messenger in 10 seconds")

// clientForSending is the Facebook connection once it can send, waiting up to sendTimeout.
func (c *Core) clientForSending(ctx context.Context) (*messagix.Client, error) {
	ctx, cancel := context.WithDeadline(ctx, sendDeadline(ctx))
	defer cancel()
	cli, err := waitForConnection(ctx, c, c.requireClient)
	if err != nil {
		return nil, sendWaitError(ctx, err)
	}
	if err := cli.WaitUntilCanSendMessages(ctx, sendTimeout); err != nil {
		return nil, sendWaitError(ctx, err)
	}
	return cli, nil
}

// e2eeForSending is the encrypted connection once it's signed in, waiting up to sendTimeout.
func (c *Core) e2eeForSending(ctx context.Context) (*whatsmeow.Client, error) {
	ctx, cancel := context.WithDeadline(ctx, sendDeadline(ctx))
	defer cancel()
	e2ee, err := waitForConnection(ctx, c, func() (*whatsmeow.Client, error) {
		e2ee, err := c.requireE2EE()
		if err == nil && !e2ee.IsLoggedIn() {
			return nil, errNotConnected
		}
		return e2ee, err
	})
	if err != nil {
		return nil, sendWaitError(ctx, err)
	}
	return e2ee, nil
}

// sendWaitError is errSendTimeout when the wait ran out, else the error.
func sendWaitError(ctx context.Context, err error) error {
	if ctx.Err() != nil {
		return errSendTimeout
	}
	return err
}

// MARK: - Cookies

func (c *Core) loadCookies() *cookies.Cookies {
	raw := c.store.Get(kvCookies)
	if raw == "" {
		return nil
	}
	ck := &cookies.Cookies{}
	if err := json.Unmarshal([]byte(raw), ck); err != nil {
		c.log.Err(err).Msg("Failed to parse saved cookies")
		return nil
	}
	ck.Platform = platformOf(ck.GetAll())
	return ck
}

func (c *Core) saveCookies() {
	ck := c.currentCookies()
	if ck == nil {
		return
	}
	if data, err := json.Marshal(ck); err == nil {
		c.store.Set(kvCookies, string(data))
	}
}

// MARK: - Login

// Login validates browser cookies by loading the messages page, then connects.
func (c *Core) Login(ctx context.Context, values map[string]string) error {
	ck := newCookies(values)
	if missing := ck.GetMissingCookieNames(); len(missing) > 0 {
		return fmt.Errorf("missing cookies: %v", missing)
	}
	if ck.Platform == types.Instagram {
		return c.loginInstagram(ctx, ck)
	}

	cli := c.newClient(ck)
	user, tbl, err := cli.LoadMessagesPage(ctx)
	if err != nil {
		return humanizeLoginError(err)
	}
	if user.GetFBID() != ck.GetUserID() {
		return fmt.Errorf("logged in user ID mismatch")
	}

	c.disconnect()
	c.forgetAccount()
	c.mu.Lock()
	c.cookies = ck
	c.account = accountFromUser(user)
	c.mu.Unlock()
	c.saveCookies()
	c.saveAccount()
	c.attach(cli, tbl)
	return nil
}

func humanizeLoginError(err error) error {
	switch {
	case errors.Is(err, httpclient.ErrCheckpointRequired), errors.Is(err, httpclient.ErrChallengeRequired):
		return fmt.Errorf("Facebook wants you to verify this login. Open facebook.com in a browser, complete the check, then try again")
	case errors.Is(err, httpclient.ErrConsentRequired):
		return fmt.Errorf("Facebook requires you to accept new terms. Log in on facebook.com first")
	case errors.Is(err, httpclient.ErrAccountSuspended):
		return fmt.Errorf("this account is suspended")
	case errors.Is(err, httpclient.ErrTokenInvalidated):
		return fmt.Errorf("the session is no longer valid, please log in again")
	default:
		return err
	}
}

func accountFromUser(user types.UserInfo) *apiAccount {
	return &apiAccount{
		ID:        id64(user.GetFBID()),
		Name:      user.GetName(),
		AvatarURL: user.GetAvatarURL(),
	}
}

func (c *Core) saveAccount() {
	c.mu.Lock()
	account := c.account
	c.mu.Unlock()
	if data, err := json.Marshal(account); err == nil {
		c.store.Set(kvAccount, string(data))
	}
}

func (c *Core) Logout(ctx context.Context) {
	e2ee := c.e2eeClient()
	c.disconnect()
	if e2ee != nil && e2ee.Store != nil && e2ee.Store.ID != nil {
		if err := e2ee.Store.Delete(ctx); err != nil {
			c.log.Err(err).Msg("Failed to delete E2EE device")
		}
	}
	c.forgetAccount()
	c.mu.Lock()
	c.cookies = nil
	c.account = nil
	c.mu.Unlock()
	c.setState(stateLoggedOut, "")
}

// forgetAccount deletes everything of the account that was logged in (at logout, and at a
// login, which may be another account): its chats, media and in-memory caches.
func (c *Core) forgetAccount() {
	_ = os.Remove(filepath.Join(c.dataDir, "browser-session.json"))
	c.historyMu.Lock()
	_ = os.RemoveAll(filepath.Join(c.dataDir, "secure-history"))
	_ = os.RemoveAll(filepath.Join(c.dataDir, "history-http"))
	c.historyMu.Unlock()
	_ = c.store.Wipe()
	c.forgetThreadMappings()
	c.forgetNameLookups()
	c.pendingLock.Lock()
	c.pending = make(map[string]pendingSend)
	c.pendingLock.Unlock()
	_ = os.RemoveAll(c.mediaDir())
	_ = os.MkdirAll(c.mediaDir(), 0o700)
}

// MARK: - Connection

func (c *Core) newClient(ck *cookies.Cookies) *messagix.Client {
	log := c.log.With().Str("component", "messagix").Logger().Hook(callNotificationHook{c})
	return messagix.NewClient(ck, log, &messagix.Config{
		ClientSettings: exhttp.SensibleClientSettings,
	})
}

func (c *Core) connectWithRetry() {
	delay := time.Second
	for attempt := 1; ; attempt++ {
		ck := c.currentCookies()
		if ck == nil {
			return
		}
		cli := c.newClient(ck)
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
		user, tbl, err := cli.LoadMessagesPage(ctx)
		cancel()
		if err == nil && user.GetFBID() != ck.GetUserID() {
			err = fmt.Errorf("%w: browser account mismatch", httpclient.ErrTokenInvalidated)
		}
		if err == nil {
			c.mu.Lock()
			c.account = accountFromUser(user)
			c.mu.Unlock()
			c.saveAccount()
			c.saveCookies()
			_ = os.Remove(filepath.Join(c.dataDir, "browser-session.json"))
			c.attach(cli, tbl)
			return
		}
		c.log.Err(err).Int("attempt", attempt).Msg("Failed to load messages page")
		if errors.Is(err, httpclient.ErrTokenInvalidated) || errors.Is(err, httpclient.ErrCheckpointRequired) ||
			errors.Is(err, httpclient.ErrChallengeRequired) || errors.Is(err, httpclient.ErrConsentRequired) ||
			errors.Is(err, httpclient.ErrAccountSuspended) {
			c.mu.Lock()
			c.cookies = nil
			c.mu.Unlock()
			c.store.Delete(kvCookies)
			_ = os.Remove(filepath.Join(c.dataDir, "browser-session.json"))
			c.setState(stateLoggedOut, humanizeLoginError(err).Error())
			return
		}
		c.setState(stateDisconnected, err.Error())
		// Until the next try, or sooner when the network comes back (reconnectNow).
		select {
		case <-time.After(delay):
		case <-c.retryNow:
		}
		delay = min(delay*2, 30*time.Second)
	}
}

// attach takes ownership of a freshly loaded client and opens the socket.
func (c *Core) attach(cli *messagix.Client, initialTable *table.LSTable) {
	ctx, cancel := context.WithCancel(context.Background())
	c.mu.Lock()
	c.cancel = cancel
	c.connCtx = ctx
	c.cli = cli
	c.initialTable = initialTable
	c.mu.Unlock()

	cli.SetEventHandler(c.handleMetaEvent)
	c.setState(stateConnecting, "")
	if err := cli.Connect(ctx); err != nil {
		c.log.Err(err).Msg("Failed to connect")
		c.setState(stateDisconnected, err.Error())
		return
	}
	go c.persistCookiesPeriodically(ctx)
	go c.runPresenceStream(ctx, cli)
}

// reconnectNow connects Messenger again at once if it's disconnected (the network came back,
// the Mac woke), instead of waiting out messagix's backoff. A new connection loop replaces the
// waiting one; it reports a reconnect, like messagix's own.
func (c *Core) reconnectNow(reason string) {
	if c.isInstagram() {
		c.reconnectInstagramNow(reason)
		return
	}
	c.mu.Lock()
	cli, ctx := c.cli, c.connCtx
	c.mu.Unlock()
	if cli == nil {
		// Messenger isn't loaded yet (connectWithRetry is waiting): it tries again now.
		select {
		case c.retryNow <- struct{}{}:
		default:
		}
		return
	}
	if ctx == nil || ctx.Err() != nil || cli.IsConnected() {
		return
	}
	c.log.Info().Str("reason", reason).Msg("Reconnecting now")
	c.setState(stateConnecting, "")
	if err := cli.Connect(ctx); err != nil {
		c.log.Err(err).Msg("Failed to reconnect")
		c.setState(stateDisconnected, err.Error())
	}
}

func (c *Core) persistCookiesPeriodically(ctx context.Context) {
	ticker := time.NewTicker(5 * time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			c.saveCookies()
		}
	}
}

func (c *Core) disconnect() {
	c.mu.Lock()
	cli, e2ee, ig, cancel := c.cli, c.e2ee, c.ig, c.cancel
	c.cli, c.e2ee, c.ig, c.cancel, c.connCtx = nil, nil, nil, nil, nil
	c.igConnected = false
	c.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if cli != nil {
		cli.SetEventHandler(nil)
		cli.Disconnect()
	}
	if e2ee != nil {
		e2ee.Disconnect()
	}
	if ig != nil {
		ig.SetEventHandler(nil)
		ig.Disconnect()
	}
	c.saveCookies()
}

func (c *Core) handleMetaEvent(ctx context.Context, rawEvt any) {
	switch evt := rawEvt.(type) {
	case *table.LSTable:
		c.handleTable(evt)
		if cli := c.client(); cli != nil {
			cli.PostHandlePublishResponse(evt)
		}
		if isSequenceBump(evt) {
			c.scheduleReadSync()
		}
	case *messagix.ConnectedEvent:
		c.mu.Lock()
		initial := c.initialTable
		c.initialTable = nil
		c.mu.Unlock()
		c.setState(stateConnected, "")
		if initial != nil {
			c.handleTable(initial)
		}
		go c.connectE2EE()
		go c.reportAppState(ctx)
		go c.backfillThreads(ctx)
		go c.lookUpAllNames()
	case *messagix.ReconnectedEvent:
		c.setState(stateConnected, "")
		go c.reportAppState(ctx)
	case *messagix.TransientDisconnectEvent:
		msg := ""
		if evt.Err != nil {
			msg = evt.Err.Error()
		}
		c.setState(stateDisconnected, msg)
	case *messagix.PermanentErrorEvent:
		c.log.Err(evt.Err).Msg("Permanent connection error, logging out")
		// Called from messagix's connection loop, which Disconnect waits for, so don't block it.
		go c.disconnect()
		c.mu.Lock()
		c.cookies = nil
		c.mu.Unlock()
		c.store.Delete(kvCookies)
		c.setState(stateLoggedOut, "Your session expired, please log in again")
	}
}

// MARK: - E2EE

func (c *Core) connectE2EE() {
	cli := c.client()
	if cli == nil {
		return
	}
	ck := c.currentCookies()
	if ck == nil {
		// Logged out meanwhile.
		return
	}
	ctx := context.Background()
	fbid := ck.GetUserID()

	dev := c.loadDevice(ctx, fbid)
	isNew := dev == nil
	if isNew {
		dev = c.wa.NewDevice()
	}
	cli.SetDevice(dev)
	if isNew {
		if err := cli.RegisterE2EE(ctx, fbid); err != nil {
			c.log.Err(err).Msg("Failed to register E2EE device")
			return
		}
		if err := dev.Save(ctx); err != nil {
			c.log.Err(err).Msg("Failed to save E2EE device")
			return
		}
		c.store.Set(kvWADeviceID, strconv.Itoa(int(dev.ID.Device)))
	}

	e2ee, err := cli.PrepareE2EEClient()
	if err != nil {
		c.log.Err(err).Msg("Failed to prepare E2EE client")
		return
	}
	e2ee.SynchronousAck = true
	e2ee.AddEventHandler(c.handleWAEvent)
	c.mu.Lock()
	if c.cli != cli {
		// Disconnected while we were setting up.
		c.mu.Unlock()
		return
	}
	c.e2ee = e2ee
	c.mu.Unlock()
	if err = e2ee.Connect(); err != nil {
		c.log.Err(err).Msg("Failed to connect E2EE client")
	}
}

func (c *Core) loadDevice(ctx context.Context, fbid int64) *waStore.Device {
	raw := c.store.Get(kvWADeviceID)
	if raw == "" {
		return nil
	}
	deviceID, err := strconv.Atoi(raw)
	if err != nil {
		return nil
	}
	dev, err := c.wa.GetDevice(ctx, waTypes.JID{
		User:   id64(fbid),
		Device: uint16(deviceID),
		Server: waTypes.MessengerServer,
	})
	if err != nil {
		c.log.Err(err).Msg("Failed to load E2EE device")
		return nil
	}
	return dev
}

// resetE2EE throws away the E2EE device and registers a fresh one.
func (c *Core) resetE2EE() {
	ctx := context.Background()
	c.mu.Lock()
	e2ee := c.e2ee
	c.e2ee = nil
	c.mu.Unlock()
	if e2ee != nil {
		e2ee.Disconnect()
		if e2ee.Store != nil && e2ee.Store.ID != nil {
			_ = e2ee.Store.Delete(ctx)
		}
	}
	c.store.Delete(kvWADeviceID)
	go c.connectE2EE()
}
