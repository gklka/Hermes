// An isolated experiment: Messenger encrypted history over HTTP, without WebKit.
package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/rs/zerolog"
	"github.com/rs/zerolog/log"
	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
	"go.mau.fi/util/exhttp"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waArmadilloBackupMessage"
	"go.mau.fi/whatsmeow/proto/waMsgApplication"
	"go.mau.fi/whatsmeow/util/keys"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
	_ "modernc.org/sqlite"
)

type savedDevice struct {
	UserID int64                 `json:"user_id"`
	Device *securehistory.Device `json:"device"`
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "History HTTP:", err)
		os.Exit(1)
	}
}

func run() error {
	log.Logger = zerolog.Nop()
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	dataDir := flag.String("data", filepath.Join(home, "Library/Application Support/Hermes"), "Hermes account data directory (opened read-only)")
	restore := flag.Bool("restore", false, "unlock with a local secure PIN prompt and enroll one backup device")
	thread := flag.String("thread", "", "numeric archive thread ID; empty only checks backup availability")
	group := flag.Bool("group", false, "thread is an encrypted group")
	before := flag.Int64("before", 0, "fetch before this Unix millisecond timestamp (0 = now)")
	count := flag.Int("count", 100, "messages per HTTP request (1–500)")
	pages := flag.Int("pages", 1, "maximum HTTP history pages (1–1000)")
	output := flag.String("out", "", "new private JSONL export file; default is in the experiment directory")
	flag.Parse()
	if *count < 1 || *count > 500 || *pages < 1 || *pages > 1000 || *before < 0 || *before > 1<<48-1 {
		return errors.New("invalid count, pages or before")
	}
	if *thread != "" {
		id, err := strconv.ParseInt(*thread, 10, 64)
		if err != nil || id <= 0 {
			return errors.New("thread must be a positive numeric archive thread ID")
		}
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	ctx, timeout := context.WithTimeout(ctx, 10*time.Minute)
	defer timeout()
	db, err := openReadOnly(filepath.Join(*dataDir, "app.db"))
	if err != nil {
		return err
	}
	defer db.Close()
	var raw string
	if err = db.QueryRowContext(ctx, "SELECT value FROM kv WHERE key = 'cookies'").Scan(&raw); err != nil {
		return fmt.Errorf("read Hermes session: %w", err)
	}
	var ck cookies.Cookies
	if err = json.Unmarshal([]byte(raw), &ck); err != nil {
		return errors.New("invalid saved session")
	}
	ck.Platform = types.Facebook
	if !ck.IsLoggedIn() {
		return errors.New("sign in to Hermes first")
	}
	userID := ck.GetUserID()
	// No upstream logging: some debug/trace entries contain full GraphQL bodies.
	client := messagix.NewClient(&ck, zerolog.Nop(), &messagix.Config{ClientSettings: exhttp.SensibleClientSettings})
	started := time.Now()
	fmt.Println("Loading session configuration over HTTP (no JavaScript execution)…")
	if _, _, err = client.LoadMessagesPage(ctx); err != nil {
		return fmt.Errorf("HTTP bootstrap: %w", err)
	}
	history := client.GetSecureHistoryClient()
	fmt.Println("Querying encrypted backup over HTTP…")
	backup, err := history.GetBackup(ctx)
	if err != nil {
		return err
	}
	fmt.Printf("Authenticated; PIN backup found (%d virtual devices), bootstrap + lookup %s.\n", len(backup.Devices), time.Since(started).Round(time.Millisecond))
	if !*restore && *thread == "" {
		return nil
	}
	experimentDir := filepath.Join(*dataDir, "history-http")
	if err = os.MkdirAll(experimentDir, 0700); err != nil {
		return err
	}
	if err = os.Chmod(experimentDir, 0700); err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(experimentDir, "lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return errors.New("another history experiment is already using this account")
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
	devicePath := filepath.Join(experimentDir, "device.json")
	state, err := loadDevice(devicePath, userID, backup.ID)
	if errors.Is(err, os.ErrNotExist) && *restore {
		identity, err := readIdentity(ctx, db, *dataDir, userID)
		if err != nil {
			return err
		}
		pin, err := promptPIN(ctx)
		if err != nil {
			return err
		}
		fmt.Println("Recovering backup keys over HTTP (one PIN attempt; no automatic retry)…")
		recovery, err := history.RecoverPIN(ctx, backup, pin)
		pin = ""
		if err != nil {
			return err
		}
		virtual, err := history.GetVirtualDevice(ctx, backup, userID, recovery.Code)
		clear(recovery.Code)
		if err != nil {
			return err
		}
		epochs, err := virtual.DeriveEpochs()
		if err != nil {
			return err
		}
		enrollment, err := virtual.PrepareDevice(backup.ID, history.RegistrationID, identity, epochs)
		if err != nil {
			return err
		}
		enrollment.Device.Enrollment = enrollment.Info
		state = &savedDevice{UserID: userID, Device: enrollment.Device}
		// Persist before the request so a failed network response cannot lose enrollment keys.
		if err = savePrivate(devicePath, state); err != nil {
			return err
		}
	} else if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return errors.New("no native backup keys yet; run once with -restore")
		}
		return err
	}
	if state.Device.ID == "" {
		if !*restore {
			return errors.New("pending enrollment; run with -restore to finish it")
		}
		fmt.Println("Enrolling the experiment's backup device over HTTP…")
		device, err := history.AddDevice(ctx, &securehistory.Enrollment{Device: state.Device, Info: state.Device.Enrollment})
		if err != nil {
			return err
		}
		state.Device = device
		if err = savePrivate(devicePath, state); err != nil {
			return err
		}
	}
	fmt.Printf("Native backup device ready (%d cached epochs).\n", len(state.Device.Epochs))
	if *thread == "" {
		return nil
	}
	if *before == 0 {
		*before = time.Now().UnixMilli()
	}
	if *output == "" {
		*output = filepath.Join(experimentDir, "messages-"+time.Now().Format("20060102-150405.000000000")+".jsonl")
	}
	f, err := os.OpenFile(*output, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	defer f.Close()
	encoder := json.NewEncoder(f)
	total := 0
	for pageIndex := 0; pageIndex < *pages; pageIndex++ {
		start := time.Now()
		page, err := history.FetchMessages(ctx, state.Device, *thread, true, *before, *count)
		if err != nil {
			return err
		}
		device, err := state.Device.WithEpochs(page.Epochs)
		if err != nil {
			return err
		}
		state.Device = device
		if err = savePrivate(devicePath, state); err != nil {
			return err
		}
		messages := page.Decrypt(ctx, device, *thread, userID, *group)
		for _, msg := range messages {
			if msg.Message == nil || msg.Message.Message == nil {
				return errors.New("decrypted message missing payload")
			}
			payload, err := protojson.Marshal(msg.Message.Message)
			if err != nil {
				return err
			}
			supplementals := make(map[string]json.RawMessage, len(msg.Supplementals))
			for key, value := range msg.Supplementals {
				if value == nil || value.Message == nil {
					continue
				}
				encoded, err := protojson.Marshal(value.Message)
				if err != nil {
					return err
				}
				supplementals[key] = encoded
			}
			record := map[string]any{"id": msg.ID, "thread_id": *thread, "timestamp_ms": msg.Message.TimestampMS, "message": json.RawMessage(payload), "supplementals": supplementals, "attachments": msg.Attachments, "tags": msg.Tags}
			// The backup's misleadingly named encryptedTransportMessage field is now
			// plaintext protobuf. Decode its application wrapper to expose readable text.
			application, text, decodeErr := decodeApplication(msg.Message.Message)
			if decodeErr != nil {
				record["application_decode_error"] = decodeErr.Error()
			} else if application != nil {
				record["application"] = application
				record["text"] = text
			}
			if err = encoder.Encode(record); err != nil {
				return err
			}
		}
		if err = f.Sync(); err != nil {
			return err
		}
		total += len(messages)
		fmt.Printf("Page %d: %d records received, %d decrypted/exported in %s; more before: %t; next timestamp: %d.\n", pageIndex+1, len(page.Messages), len(messages), time.Since(start).Round(time.Millisecond), *page.Range.HasMoreBefore, page.Range.Before)
		// Decrypt intentionally skips unsupported records. Surface that, never claim a complete export.
		if len(messages) != len(page.Messages) {
			return fmt.Errorf("partial export: %d of %d records decrypted (some may be metadata); saved output at %s", len(messages), len(page.Messages), *output)
		}
		if !*page.Range.HasMoreBefore {
			break
		}
		if page.Range.Before <= 0 || page.Range.Before >= *before {
			return errors.New("server pagination cursor did not move backwards")
		}
		*before = page.Range.Before
	}
	fmt.Printf("Exported %d messages to %s. Hermes databases were opened read-only.\n", total, *output)
	return nil
}

func decodeApplication(message *waArmadilloBackupMessage.BackupMessage) (json.RawMessage, string, error) {
	payload := message.GetEncryptedTransportMessage()
	if len(payload) == 0 {
		return nil, "", nil
	}
	var application waMsgApplication.MessageApplication
	if err := proto.Unmarshal(payload, &application); err != nil {
		return nil, "", errors.New("invalid application protobuf")
	}
	decoded, err := whatsmeow.DecodeFBApplication(&application)
	if err != nil {
		return nil, "", err
	}
	messageProto, ok := decoded.Message.(proto.Message)
	if !ok {
		return nil, "", errors.New("unsupported application type")
	}
	encoded, err := protojson.Marshal(messageProto)
	if err != nil {
		return nil, "", err
	}
	content := decoded.GetConsumerApplication().GetPayload().GetContent()
	text := content.GetMessageText().GetText()
	if text == "" {
		text = content.GetExtendedTextMessage().GetText().GetText()
	}
	if text == "" {
		text = decoded.GetArmadillo().GetPayload().GetContent().GetExtendedContentMessage().GetMessageText()
	}
	return encoded, text, nil
}

func openReadOnly(path string) (*sql.DB, error) {
	u := &url.URL{Scheme: "file", Path: path}
	q := url.Values{"mode": {"ro"}, "_pragma": {"busy_timeout(5000)"}}
	u.RawQuery = q.Encode()
	return sql.Open("sqlite", u.String())
}

func readIdentity(ctx context.Context, db *sql.DB, dir string, userID int64) (*keys.KeyPair, error) {
	var deviceID string
	if err := db.QueryRowContext(ctx, "SELECT value FROM kv WHERE key = 'wa_device_id'").Scan(&deviceID); err != nil {
		return nil, err
	}
	e2ee, err := openReadOnly(filepath.Join(dir, "e2ee.db"))
	if err != nil {
		return nil, err
	}
	defer e2ee.Close()
	var private []byte
	jid := fmt.Sprintf("%d:%s@msgr", userID, deviceID)
	if err = e2ee.QueryRowContext(ctx, "SELECT identity_key FROM whatsmeow_device WHERE jid = ?", jid).Scan(&private); err != nil {
		return nil, fmt.Errorf("read existing Hermes device identity: %w", err)
	}
	if len(private) != 32 {
		return nil, errors.New("invalid Hermes device identity length")
	}
	return keys.NewKeyPairFromPrivateKey(*(*[32]byte)(private)), nil
}

func promptPIN(ctx context.Context) (string, error) {
	// The secret travels only through the child's stdout pipe into memory, never argv or a file.
	script := `text returned of (display dialog "Hermes HTTP history experiment: enter your 6-digit Messenger PIN. This unlocks your backup and enrolls one native backup device. One attempt only." default answer "" with hidden answer buttons {"Cancel", "Unlock"} default button "Unlock" cancel button "Cancel" with title "Hermes encrypted history")`
	secret, err := exec.CommandContext(ctx, "/usr/bin/osascript", "-e", script).Output()
	if err != nil {
		return "", errors.New("PIN prompt cancelled or unavailable")
	}
	defer clear(secret)
	pin := strings.TrimSpace(string(secret))
	if !regexp.MustCompile(`^[0-9]{6}$`).MatchString(pin) {
		return "", errors.New("PIN must contain exactly six digits; no request sent")
	}
	return pin, nil
}

func loadDevice(path string, userID int64, backupID string) (*savedDevice, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var state savedDevice
	if err = json.Unmarshal(data, &state); err != nil {
		return nil, errors.New("invalid experiment device file")
	}
	if state.UserID != userID || state.Device == nil || state.Device.BackupID != backupID {
		return nil, errors.New("experiment device belongs to another account or backup")
	}
	return &state, nil
}

func savePrivate(path string, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".history-http-*")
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
	return os.Rename(f.Name(), path)
}
