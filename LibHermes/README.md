# LibHermes

LibHermes is Hermes's reusable Go messaging library. It owns the account connection,
Signal messaging device, SQLite message store, live message operations, native chat
discovery and themes, encrypted backup recovery, paged history, and media downloads.
It uses `mautrix-meta` and `whatsmeow` and is distributed under Hermes's AGPL-3.0 license.

The macOS app uses the small C ABI adapter in `../Core`. LibHermes itself does not
import C, WebKit, AppKit, browser automation, or a JavaScript engine. The HTTP
bootstrap parses session configuration from Messenger HTML/static modules without
executing JavaScript. Live messaging uses the native LightSpeed and Signal sockets.

## Embedding

```go
engine := libhermes.NewCore(accountDirectory, func(message []byte) {
    // Serialized JSON response/event callback; copy/queue it without blocking.
    // Callbacks must not synchronously re-enter the library.
})
ready := make(chan struct{})
go engine.Start(ready)
<-ready
engine.HandleRequest([]byte(`{"id":1,"method":"threads.list"}`))
```

Import path: `hermes/libhermes`. Consumers in this repository use a local module
replacement. Hermes runs one active account per process; thread/name/backfill
caches currently assume that usage. This is not a multi-account server API.

The request/event contracts are in `rpc.go`, `api.go`, `secure_history.go` and
`events.go`. Events and responses use the existing Hermes JSON envelopes, so
the Swift UI, share extension and messaging intents keep their established bridge.

## Encrypted history API

| Request | Parameters | Result |
|---|---|---|
| `history.status` | None | `{ready, needsPIN}` |
| `history.restore` | `{pin}` | `{ready, needsPIN}` |
| `history.fetch` | `{threadID, before?, limit?}` | `{fetched, received, hasMore, nextBefore}` |
| `history.older` | `{threadID, limit?}` | Same result, using the persisted older cursor |

`threads.refresh` requests the newest inbox page separately for encrypted (95)
and regular (1) chats. `threads.loadMore` continues older pagination. Hybrid inbox
rows supply activity/read watermarks even when no plaintext message is included;
these watermarks must be stored so recent encrypted chats appear in the sidebar.

`before` is Unix milliseconds; zero fetches the latest range. `threadID` is the
other person's Facebook ID for a direct chat, or the native numeric group ID.
Each page applies epoch changes, decrypts Labyrinth/Minos records, decodes the
application protobufs, and stores messages using the same conversions as live
messaging. Reactions, edits, revocations and quoted-message metadata are handled
locally. Existing edited/unsent messages and downloaded media are preserved.
Unsupported or undecryptable top-level records fail the page without advancing
the cursor. Non-message backup metadata is excluded from the decrypt count.

Historical imports emit `historyMessage`, rather than the live `message` event.
The app updates its UI without posting new-message notifications or sending read
receipts for old messages. Loading history preserves existing read watermarks,
manual unread markers and chat previews. Pagination records the continuously fetched
range. An overlapping latest refresh preserves its older cursor; a disjoint refresh
restarts at the gap rather than jumping to the old cursor. Legacy cursors are replayed
without deleting cached messages. Local pages include every message sharing their
boundary timestamp, and background imports cannot move the visible paging boundary.
Messenger's next-message cursor is overlapped by one millisecond because its
`before` query excludes the reference timestamp. `repairPending` in a history
response tells the app to keep paging until the previously cached extent has
been rechecked; this appears as "Repairing history gaps" in Activity.
After the encrypted archive ends, normal 1:1 history can continue
into that conversation's unencrypted past.

The one-time PIN exchange uses Vesta/OPAQUE and native device enrollment. PINs
are neither persisted nor logged and are never retried automatically. Backup
keys and epochs are atomically saved with owner-only permissions in the account's
`secure-history/device.json`. The successful experiment's `history-http/device.json`
is accepted for a one-time migration, avoiding another PIN attempt or enrollment.
Keys are bound to their account and backup; revoked or replaced backups require
a new explicit PIN restore. Logout cancels history work before clearing its keys
and database. Native archive access is serialized so epoch updates cannot overwrite
one another.

Archive media keeps the backup's object IDs and signed paths. Downloads reuse
whatsmeow's decryption; expired backup paths are re-signed through
`EBBatchRequestResignCdnUrlQuery`. Attachment URL updates do not overwrite messages
edited while a download was running.

## App integration

`App/History/EncryptedHistoryImporter.swift` owns the native UI queue, progress,
pause/resume and PIN dialog. It migrates old pending/bulk jobs, saves current work
before each page, and resumes after the native connection becomes ready.
`ChatDiscovery` uses native thread paging, including encrypted sync group 95.
`ThemeReader` requests native metadata and the HTTP theme catalog.

Facebook sign-in and audio/video calls use the user's browser, as requested.
Sign-in opens the default browser and uses the bundled Safari sign-in helper for
automatic session handoff. Users enable **Hermes Sign In** once and allow Facebook
access; they do not copy cookies or open developer tools. The helper is bound to an
active, expiring login request and its specific browser tab. It passes only Facebook
cookies through owner-only App Group files, which the app consumes and removes.
Automatic sign-in currently supports Safari as the default browser; other defaults
show an explicit unsupported-browser message rather than silently opening a different browser. Call buttons open the matching Messenger conversation, where the
user starts or answers the call. Encrypted incoming signals can still show the
native call banner, whose buttons open Messenger or dismiss the banner. Dismiss
does not decline the remote call. No embedded browser or Safari Apple Events remain. The Safari extension is used only
for sign-in; history, discovery and themes stay native.

## Validation

```sh
cd LibHermes
go test ./...
go vet ./...
# Optional real-account HTTP test: reads the source account, imports into a temp DB.
HERMES_LIVE_TEST_DIR="$HOME/Library/Application Support/Hermes" \
  go test -run TestNativeHistoryLive -count=1 -v .
```

The live test does not send messages, enroll a device, request a PIN or write the
source database. It fetches two pages using existing keys, checks an overlapping
refresh, compares text against stored history, and verifies read/notification
behavior. Native group, new-PIN UI, live calls and all attachment variants still
need user testing; the validated live history path is a direct encrypted chat.
