package libhermes

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waArmadilloBackupMessage"
	"go.mau.fi/whatsmeow/proto/waMsgApplication"
	waTypes "go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

const historyCursorKey = "secure-history-cursor:"
const historyEndKey = "secure-history-end:"
const historyInvalidKey = "secure-history-invalid"

// historyDeviceState also reads the successful personal experiment's device format.
type historyDeviceState struct {
	UserID int64                 `json:"user_id"`
	Device *securehistory.Device `json:"device"`
}

type apiHistoryStatus struct {
	Ready    bool `json:"ready"`
	NeedsPIN bool `json:"needsPIN"`
}

type apiHistoryPage struct {
	Fetched       int   `json:"fetched"`
	Received      int   `json:"received"`
	HasMore       bool  `json:"hasMore"`
	NextBefore    int64 `json:"nextBefore"`
	RepairPending bool  `json:"repairPending,omitempty"`
}

func (c *Core) historyPath() string { return filepath.Join(c.dataDir, "secure-history", "device.json") }

// Call while historyMu is held. Import the existing experiment keys once, without
// another PIN attempt or server-side enrollment. Never reuse another account's keys.
func (c *Core) readHistoryDevice() (*historyDeviceState, error) {
	data, err := os.ReadFile(c.historyPath())
	if errors.Is(err, os.ErrNotExist) {
		data, err = os.ReadFile(filepath.Join(c.dataDir, "history-http", "device.json"))
	}
	if err != nil {
		return nil, err
	}
	var state historyDeviceState
	if err = json.Unmarshal(data, &state); err != nil {
		return nil, errors.New("invalid encrypted history keys")
	}
	if strconv.FormatInt(state.UserID, 10) != c.selfID() || state.Device == nil || state.Device.BackupID == "" {
		return nil, errors.New("encrypted history keys belong to a different account")
	}
	return &state, nil
}

func (c *Core) saveHistoryDevice(state *historyDeviceState) error {
	dir := filepath.Dir(c.historyPath())
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	if err := os.Chmod(dir, 0700); err != nil {
		return err
	}
	data, err := json.Marshal(state)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".device-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(data); err != nil {
		f.Close()
		return err
	}
	if err = f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	return os.Rename(f.Name(), c.historyPath())
}

func (c *Core) historyStatus() apiHistoryStatus {
	// Device writes are atomic; local message-list reads must not wait on network work.
	state, err := c.readHistoryDevice()
	ready := err == nil && state.Device.ID != "" && c.store.Get(historyInvalidKey) == ""
	return apiHistoryStatus{Ready: ready, NeedsPIN: !ready}
}

// Link HTTP work to the active connection, so logout cancels it before the store
// is wiped. historyMu serializes enrollment, epoch updates, and history imports.
func (c *Core) historyContext(parent context.Context) (context.Context, context.CancelFunc, error) {
	c.mu.Lock()
	connection := c.connCtx
	c.mu.Unlock()
	if connection == nil {
		return nil, nil, errNotConnected
	}
	ctx, cancel := context.WithCancel(parent)
	stop := context.AfterFunc(connection, cancel)
	if connection.Err() != nil {
		cancel()
	}
	return ctx, func() { stop(); cancel() }, nil
}

func (c *Core) restoreHistory(parent context.Context, pin string) (apiHistoryStatus, error) {
	c.historyMu.Lock()
	defer c.historyMu.Unlock()
	ctx, cancel, err := c.historyContext(parent)
	if err != nil {
		return apiHistoryStatus{}, err
	}
	defer cancel()
	cli, err := c.requireClient()
	if err != nil {
		return apiHistoryStatus{}, err
	}
	history := cli.GetSecureHistoryClient()
	backup, err := history.GetBackup(ctx)
	if err != nil {
		return apiHistoryStatus{}, err
	}
	state, err := c.readHistoryDevice()
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return apiHistoryStatus{}, err
	}
	if state != nil && (state.Device.BackupID != backup.ID || c.store.Get(historyInvalidKey) != "") {
		state = nil
	}
	resetCoverage := state == nil
	if state == nil {
		if len(pin) != 6 {
			return apiHistoryStatus{}, errors.New("enter your six-digit Messenger PIN")
		}
		for _, digit := range pin {
			if digit < '0' || digit > '9' {
				return apiHistoryStatus{}, errors.New("PIN must contain six digits")
			}
		}
		e2ee, err := waitForConnection(ctx, c, c.requireE2EE)
		if err != nil {
			return apiHistoryStatus{}, err
		}
		recovery, err := history.RecoverPIN(ctx, backup, pin)
		if err != nil {
			return apiHistoryStatus{}, err
		}
		virtual, err := history.GetVirtualDevice(ctx, backup, ckUserID(c), recovery.Code)
		clear(recovery.Code)
		if err != nil {
			return apiHistoryStatus{}, err
		}
		epochs, err := virtual.DeriveEpochs()
		if err != nil {
			return apiHistoryStatus{}, err
		}
		enrollment, err := virtual.PrepareDevice(backup.ID, history.RegistrationID, e2ee.Store.IdentityKey, epochs)
		if err != nil {
			return apiHistoryStatus{}, err
		}
		enrollment.Device.Enrollment = enrollment.Info
		state = &historyDeviceState{UserID: ckUserID(c), Device: enrollment.Device}
		if err = c.saveHistoryDevice(state); err != nil {
			return apiHistoryStatus{}, err
		}
	}
	if state.Device.ID == "" {
		device, err := history.AddDevice(ctx, &securehistory.Enrollment{Device: state.Device, Info: state.Device.Enrollment})
		if err != nil {
			return apiHistoryStatus{}, err
		}
		state.Device = device
	}
	if err = c.saveHistoryDevice(state); err != nil {
		return apiHistoryStatus{}, err
	}
	c.store.Delete(historyInvalidKey)
	if resetCoverage {
		for _, prefix := range []string{historyCursorKey, historyEndKey, historyHeadKey, historyRepairKey} {
			for _, entry := range c.store.KVWithPrefix(prefix) {
				c.store.Delete(entry[0])
			}
		}
	}
	return apiHistoryStatus{Ready: true}, nil
}

func ckUserID(c *Core) int64 { value, _ := strconv.ParseInt(c.selfID(), 10, 64); return value }

func (c *Core) fetchSecureHistory(parent context.Context, threadID string, before int64, limit int) (apiHistoryPage, error) {
	started := time.Now()
	c.historyMu.Lock()
	defer c.historyMu.Unlock()
	ctx, cancel, err := c.historyContext(parent)
	if err != nil {
		return apiHistoryPage{}, err
	}
	defer cancel()
	thread := c.store.GetThread(threadID)
	if thread == nil || !thread.Type.IsWhatsApp() {
		return apiHistoryPage{}, errors.New("not an encrypted chat")
	}
	c.store.prepareHistoryCoverage(threadID)
	state, err := c.readHistoryDevice()
	if err != nil || state.Device.ID == "" || c.store.Get(historyInvalidKey) != "" {
		return apiHistoryPage{}, errors.New("restore encrypted history with your Messenger PIN first")
	}
	cli, err := c.requireClient()
	if err != nil {
		return apiHistoryPage{}, err
	}
	if before == 0 {
		before = time.Now().UnixMilli()
	}
	if limit <= 0 || limit > 500 {
		limit = 100
	}
	page, err := cli.GetSecureHistoryClient().FetchMessages(ctx, state.Device, threadID, true, before, limit)
	if errors.Is(err, securehistory.ErrArchiveDeleted) || errors.Is(err, securehistory.ErrArchiveBackupMismatch) {
		c.store.Set(historyInvalidKey, "1")
		return apiHistoryPage{}, errors.New("Messenger's backup changed or this device was revoked; restore with your PIN again")
	}
	if errors.Is(err, securehistory.ErrArchiveThreadNotFound) {
		return apiHistoryPage{}, c.store.recordHistoryRange(threadID, before, 0, true)
	}
	if err != nil {
		return apiHistoryPage{}, err
	}
	device, err := state.Device.WithEpochs(page.Epochs)
	if err != nil {
		return apiHistoryPage{}, err
	}
	state.Device = device
	if err = c.saveHistoryDevice(state); err != nil {
		return apiHistoryPage{}, err
	}
	decrypted := page.Decrypt(ctx, device, threadID, state.UserID, thread.Type == table.ENCRYPTED_OVER_WA_GROUP)
	expected := 0
	for _, record := range page.Messages {
		if record != nil && !(record.Protobufs != nil && slices.Contains(record.Protobufs.Tags, "EB_VISIBILITY_METADATA")) {
			expected++
		}
	}
	if len(decrypted) != expected {
		return apiHistoryPage{}, fmt.Errorf("only %d of %d history records decrypted; pagination was not advanced", len(decrypted), expected)
	}
	nextBefore, err := historyContinuationCursor(before, page.Range.Before, *page.Range.HasMoreBefore)
	if err != nil {
		return apiHistoryPage{}, err
	}
	// Decode every application before importing or moving the cursor.
	for _, msg := range decrypted {
		if msg.Message == nil {
			return apiHistoryPage{}, errors.New("missing decrypted history payload")
		}
		if _, err = decodeHistoryApplication(msg.Message.Message, msg.Message.TimestampMS, thread, c.selfID()); err != nil {
			return apiHistoryPage{}, err
		}
	}
	if err = ctx.Err(); err != nil {
		return apiHistoryPage{}, err
	}
	previousCount := c.store.MessageCount(threadID)
	for _, msg := range decrypted {
		if err = c.importHistoryMessage(msg, thread); err != nil {
			return apiHistoryPage{}, err
		}
	}
	if thread.Snippet == "" {
		if latest := c.store.ListMessages(threadID, 0, 1); len(latest) > 0 {
			c.store.SetThreadSnippet(threadID, snippetFor(latest[0].Text, len(latest[0].Attachments) > 0), latest[0].SenderID)
			c.emitThread(threadID)
		}
	}
	if err = c.store.recordHistoryRange(threadID, before, nextBefore, !*page.Range.HasMoreBefore); err != nil {
		return apiHistoryPage{}, err
	}
	result := apiHistoryPage{Fetched: c.store.MessageCount(threadID) - previousCount, Received: len(decrypted), HasMore: c.store.Get(historyEndKey+threadID) == "", NextBefore: nextBefore}
	result.RepairPending = c.store.Get(historyRepairKey+threadID) != "" && result.HasMore
	c.log.Info().Int("received", result.Received).Int("imported", result.Fetched).Dur("elapsed", time.Since(started)).Msg("Loaded native encrypted history")
	return result, nil
}

func decodeHistoryApplication(message *waArmadilloBackupMessage.BackupMessage, timestamp int64, thread *threadRow, self string) (*events.FBMessage, error) {
	if message == nil {
		return nil, errors.New("missing backup message")
	}
	if len(message.GetEncryptedTransportMessage()) == 0 {
		return nil, nil
	} // Preserve progress across non-message admin/event records.
	var application waMsgApplication.MessageApplication
	if err := proto.Unmarshal(message.GetEncryptedTransportMessage(), &application); err != nil {
		return nil, errors.New("invalid history application")
	}
	decoded, err := whatsmeow.DecodeFBApplication(&application)
	if err != nil {
		return nil, err
	}
	metadata := message.GetMetadata()
	if metadata.GetMessageID() == "" || metadata.GetSenderID() == "" || timestamp < 0 {
		return nil, errors.New("missing history message metadata")
	}
	server := waTypes.MessengerServer
	if thread.Type == table.ENCRYPTED_OVER_WA_GROUP {
		server = waTypes.GroupServer
	}
	decoded.Info = waTypes.MessageInfo{MessageSource: waTypes.MessageSource{
		Chat: waTypes.NewJID(thread.ID, server), Sender: waTypes.NewJID(metadata.GetSenderID(), waTypes.MessengerServer),
		IsFromMe: metadata.GetSenderID() == self, IsGroup: server == waTypes.GroupServer,
	}, ID: metadata.GetMessageID(), Timestamp: time.UnixMilli(timestamp)}
	return &decoded, nil
}

func (c *Core) importHistoryMessage(message *securehistory.DecryptedMessage, thread *threadRow) error {
	parent, err := decodeHistoryApplication(message.Message.Message, message.Message.TimestampMS, thread, c.selfID())
	if err != nil || parent == nil {
		return err
	}
	// Live edits/unsends/downloaded media and locally saved read state win over old backup rows.
	// A message Hermes 1.1.2 read from Messenger's web page is stored again from the backup
	// (putMessage replaces it).
	existingParent := c.store.GetMessage(parent.Info.ID)
	mayApplyEdits := existingParent == nil || !existingParent.IsEdited
	if existingParent == nil || readFromWebPage(existingParent) {
		paths := make(map[string]string, len(message.Attachments))
		for _, attachment := range message.Attachments {
			paths[attachment.ObjectID] = attachment.URL
		}
		c.storeFBMessageEvent(parent, true, paths)
		// Reactions, edits and unsends in the backup change other messages: no row of their own.
		// (A picture of an album joins the album's message: no row of its own either.)
		if storesMessageRow(parent) && c.store.GetMessage(parent.Info.ID) == nil && c.store.Get(albumPartKey+parent.Info.ID) == "" {
			return errors.New("history message could not be stored")
		}
	}
	cs := newChangeSet()
	cs.historical = true
	var supplementals []*securehistory.DecryptedProtobuf
	for _, supplemental := range message.Supplementals {
		if supplemental != nil {
			supplementals = append(supplementals, supplemental)
		}
	}
	slices.SortFunc(supplementals, func(a, b *securehistory.DecryptedProtobuf) int {
		if a.TimestampMS < b.TimestampMS {
			return -1
		}
		if a.TimestampMS > b.TimestampMS {
			return 1
		}
		return 0
	})
	for _, supplemental := range supplementals {
		decoded, err := decodeHistoryApplication(supplemental.Message, supplemental.TimestampMS, thread, c.selfID())
		if err != nil || decoded == nil {
			continue
		}
		content := decoded.GetConsumerApplication().GetPayload().GetContent()
		if reaction := content.GetReactionMessage(); reaction != nil {
			target := reaction.GetKey().GetID()
			if target != "" && target != parent.Info.ID {
				continue
			}
			// Never notify for a historical reaction; don't overwrite a newer live one.
			var existing int64
			_ = c.store.db.QueryRow("SELECT timestamp FROM reactions WHERE message_id=? AND sender_id=?", parent.Info.ID, decoded.Info.Sender.User).Scan(&existing)
			if existing <= supplemental.TimestampMS {
				c.store.SetReaction(parent.Info.ID, decoded.Info.Sender.User, reaction.GetText(), supplemental.TimestampMS)
				cs.message(parent.Info.ID)
			}
		} else if revoke := decoded.GetConsumerApplication().GetPayload().GetApplicationData().GetRevoke(); revoke != nil && decoded.Info.Sender == parent.Info.Sender {
			if target := revoke.GetKey().GetID(); target == "" || target == parent.Info.ID {
				c.applyUnsend(cs, parent.Info.ID)
			}
		} else if edit := content.GetEditMessage(); edit != nil && decoded.Info.Sender == parent.Info.Sender {
			if target := edit.GetKey().GetID(); target == "" || target == parent.Info.ID {
				row := c.store.GetMessage(parent.Info.ID)
				if row != nil && !row.IsUnsent && mayApplyEdits {
					c.applyEdit(cs, parent.Info.ID, edit.GetMessage().GetText())
				}
			}
		}
	}
	c.flush(cs)
	return nil
}
