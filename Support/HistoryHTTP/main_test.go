package main

import (
	"context"
	"database/sql"
	"net/url"
	"os"
	"path/filepath"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory"
)

func TestHermesDatabaseCannotBeMutated(t *testing.T) {
	path := filepath.Join(t.TempDir(), "account with spaces?#.db")
	u := &url.URL{Scheme: "file", Path: path}
	db, err := sql.Open("sqlite", u.String())
	if err != nil {
		t.Fatal(err)
	}
	if _, err = db.Exec("CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT); INSERT INTO kv VALUES ('cookies', 'session')"); err != nil {
		t.Fatal(err)
	}
	db.Close()
	ro, err := openReadOnly(path)
	if err != nil {
		t.Fatal(err)
	}
	defer ro.Close()
	var got string
	if err = ro.QueryRowContext(context.Background(), "SELECT value FROM kv WHERE key = 'cookies'").Scan(&got); err != nil || got != "session" {
		t.Fatalf("read: %q, %v", got, err)
	}
	if _, err = ro.Exec("UPDATE kv SET value = 'changed'"); err == nil {
		t.Fatal("experiment can write the Hermes database")
	}
}

func TestDevicePersistenceAndAccountBinding(t *testing.T) {
	path := filepath.Join(t.TempDir(), "device.json")
	state := &savedDevice{UserID: 123, Device: &securehistory.Device{ID: "device", BackupID: "backup", MailboxRootKey: []byte("secret")}}
	if err := savePrivate(path, state); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0600 {
		t.Fatalf("secret file permissions: %o", info.Mode().Perm())
	}
	if _, err = loadDevice(path, 123, "backup"); err != nil {
		t.Fatal(err)
	}
	if _, err = loadDevice(path, 456, "backup"); err == nil {
		t.Fatal("accepted another account's keys")
	}
	if _, err = loadDevice(path, 123, "new-backup"); err == nil {
		t.Fatal("accepted keys for a replaced backup")
	}
	// Replacing an old file also restores private permissions.
	if err = os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if err = savePrivate(path, state); err != nil {
		t.Fatal(err)
	}
	info, err = os.Stat(path)
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatal("replacement did not preserve private permissions")
	}
}
