# Encrypted history over HTTP — personal experiment

This is the original standalone experiment. The production integration now lives
in [`LibHermes`](../../LibHermes/README.md), which can reuse this experiment's saved
device. The description below records the experiment and its isolated behavior.

This separate Go executable uses Hermes's saved Facebook cookies and existing Signal
identity to restore and read Messenger's encrypted history. It never creates a WebView,
executes Messenger JavaScript, opens a messaging WebSocket, scrolls a page, or imports
anything into Hermes. Both Hermes databases are opened with SQLite `mode=ro`.

The experiment pins a newer `mautrix-meta` in its **own module**, leaving the app's
dependencies and sync behavior unchanged. Upstream added encrypted backfill after the
version used by Hermes; reusing that implementation avoids maintaining a second copy of
the backup cryptography. See the [upstream implementation at the pinned revision](https://github.com/mautrix/meta/tree/6c319e51601757d79c1934dd35b7c789fd8e7d5a/pkg/messagix/securehistory).

## Run

From the repository root:

```sh
(cd Support/HistoryHTTP && go build -o ../../build/history-http .)
build/history-http
build/history-http -restore -thread OTHER_PERSON_FACEBOOK_ID -pages 3
build/history-http -thread OTHER_PERSON_FACEBOOK_ID -pages 10
```

The first command only checks the cookie session and backup availability. `-restore`
shows a local macOS dialog with a hidden PIN field. It makes **one** PIN attempt and
enrolls a native backup device. Later runs reuse its keys without asking for the PIN.
The PIN is never a command-line argument, log entry or saved file. Wrong PINs consume
Meta's limited recovery attempts; the experiment never retries them automatically.

For encrypted groups, use the numeric server thread ID and `-group`. A 1:1 archive
uses the other person's Facebook ID, rather than the web URL's encrypted thread ID.
`-data '/path/to/account'` selects another Hermes account's data directory explicitly.
`-before UNIX_MILLISECONDS`, `-count 100`, and `-pages 3` control the range.

Output is a new, owner-only JSONL file in the account's `history-http` directory;
`-out /absolute/path.jsonl` selects a new export file explicitly. It includes decoded
backup protobufs, decoded application payloads and readable text where supported,
supplemental records, attachment references and message IDs. An
`application_decode_error` field reports unsupported application wrappers while
preserving their decrypted backup records. It
does not download attachment bytes or turn records into Hermes UI messages.
Messages that upstream cannot decrypt cause a reported partial-export error. No
partial export is reported as complete; even metadata-only skips are surfaced.

The same directory contains `device.json`, which holds backup decryption keys and
cached epochs, and a lock preventing concurrent enrollments/epoch updates. Files
are owner-only, and state updates use atomic replacement. Account and backup IDs
are checked before reusing a device. Enrollment state is saved before submission
so keys survive an interrupted request. This enrollment is a server-side write;
history requests are reads. Deleting the local file does not revoke the server device.

## Calls identified

These are form-encoded HTTP POSTs to `https://www.facebook.com/api/graphql/`.
The upstream client supplies cookies, CSRF/session fields (`fb_dtsg`, `lsd`, `jazoest`,
etc.), `fb_api_req_friendly_name`, `doc_id`, and JSON `variables`.
The pinned document IDs below are implementation details and may change.

| Stage | Friendly name | Document ID |
|---|---|---|
| Find PIN backup | `useMWEncryptedBackupsFetchBackupIdsV2Query` | `25220416984279164` |
| Initialize recovery | `VestaServerGraphQLLoginProviderInitQuery` | `28587565877599806` |
| OPAQUE login begin | `VestaServerGraphQLLoginProviderBeginLoginMutation` | `28781838094734033` |
| OPAQUE login finish | `VestaServerGraphQLLoginProviderFinishLoginMutation` | `28557176640587196` |
| Fetch encrypted virtual-device secrets | `EBAddDeviceGraphQLEBFetchVirtualDeviceInfoQuery` | `27078903168382564` |
| Enroll native device | `EBAddDeviceMutation` | `26934669346130743` |
| Fetch a history range | `EBMessageRangeQueryForThreadsQuery` | `28543107645309813` |

These names and payloads come from upstream's reverse-engineered implementation,
and the live experiment tests them directly; this is not a fresh capture of every
request from the currently installed Messenger Web version.

The bootstrap still GETs Messenger's HTML and parses configuration/static modules
to obtain current session fields. It doesn't render HTML or execute JS. Hermes's
existing native connection already uses the same general bootstrap technique.

The history query's variables contain `app_id`, `includeAttachmentData: true`,
`restore_type: RANGE_QUERY_RESTORE`, and `restore_payload_strings` (an array with
one serialized JSON object). The inner object includes:

- `restore_context.act_thread_id`, site `www`, source `-1`, subtype `0`.
- `success.device_context.device_id` and `locally_available_epochs`.
- `success.device_context.raw_tokens.mailbox_root_key` and `ocmf_client_state_blob`.
- `success.direction` (`1` = before, `2` = after), `query_num_messages`,
  `reference_timestamp` as a decimal string, `server_thread_key` as an integer,
  and source `-1`.

The response is under `data.viewer.encrypted_backup.mailbox.messages_from_selected_threads`.
It carries encrypted messages, epoch derivation edges, Minos keys, and
`message_range_info` with `has_more_before` and `next_message_timestamp_ms_before`.
The experiment applies epoch updates, decrypts locally, and follows that timestamp
cursor. It fails if the cursor doesn't move backwards.

Cookies alone authenticate the account but do not decrypt history. Backup keys
must first be recovered through the PIN exchange and device enrollment. Subsequent
history reads need only the cookie session and the persisted native backup device.
See also [Meta's Labyrinth protocol](https://engineering.fb.com/wp-content/uploads/2026/05/Minos-Updates-2026-Encrypted-Backups-White-Paper.pdf).

## Checks

```sh
cd Support/HistoryHTTP
go test ./...
go vet ./...
```

Tests verify SQLite read-only enforcement (including paths with URI metacharacters),
private key-file permissions, atomic replacement permissions, and rejection of keys
belonging to another account or backup. Live results are recorded in `docs/Labyrinth.md`.
