# Hermes — handoff notes for Claude

This file lets a new Claude Code session pick up this project, also on another machine. Read it fully before making changes.

## What this is

A personal, learning-purpose native macOS client for **Facebook Messenger** and **Instagram** direct messages. Owner's brief: "a native macOS app, just for myself, for learning purposes… it has to look similar to the Apple Messages app, but support the features of the FB network."

- UI: **AppKit** (no SwiftUI), styled like Apple Messages.
- Backend: **LibHermes**, a reusable Go library wrapping [`go.mau.fi/mautrix-meta`](https://github.com/mautrix/meta) `pkg/messagix` (Facebook web protocol, LightSpeed over MQTT/WebSocket), plus `whatsmeow` for end-to-end encrypted chats. It's built as a static c-archive and linked into the app.
- Owner's choices: "Go core + Swift UI" over pure Swift or a web wrapper; a **plain .xcodeproj** (not XcodeGen).

## How the user wants you to work

These come from the user's global `~/.claude/CLAUDE.md` plus feedback given during the project. Recreate them in memory on a new machine.

- Keep answers **short and easy to understand**.
- **Don't commit or push** unless explicitly asked. When asked, commit and push to `main` directly (no branches).
- **Always edit files with Edit/Write**, never sed/perl/heredocs in Bash. The user wants inline diffs.
- Be careful with debug logs: no force-unwraps, and only log values that are actually accessible.
- **Always build, install and relaunch after every change** (`Support/install.sh`), without asking. A running native history import doesn't need to finish first: the queue is persisted and resumes at the next launch.
- Don't drive the screen (osascript clicks, screencapture) to test; ask the user to try things instead.
- **LibHermes migration (2026-12-09):** the user requested removing every embedded WebView and explicitly accepted the normal browser for sign-in and calls. LibHermes owns native messaging/history; `Core/` is only its C bridge. Preserve this architecture. See `LibHermes/README.md` and `docs/Labyrinth.md`.

## Building, installing, testing

1. Install Xcode 26+ and Go (`brew install go`). `Support/build-core.sh` adds `/opt/homebrew/bin` and `/usr/local/go/bin` to `PATH`.
2. **Day to day: `Support/install.sh`.** It builds Release, installs it to `/Applications`, unregisters the build-folder copies, relaunches the app, and restarts `intelligenceflowd` (Siri/Shortcuts keep an app's old actions until it restarts). Siri and Shortcuts need a team-signed app with only one registered copy.
   - `DEVELOPER_DIR` defaults to `/Applications/Xcode.app` in the script; override it on another machine.
3. Go checks:
   ```sh
   cd LibHermes && go vet ./... && go test ./...
   ```
4. Shortcuts end-to-end tests: `shortcuts run "MM Test Send"` (also `Edit`, `Unsend`, `Unread`, `Read`). They act on your chat with yourself (its thread ID is your Facebook user ID); check the result in `app.db` (`messages`, and the kv key `unread:<thread ID>`). A run can hang on a one-time "Allow" prompt, so wrap it in a timeout.
5. Existing cookie sessions continue working. New sign-ins open the default browser and automatically hand off the session. Safari is supported via the bundled **Hermes Sign In** extension; users enable it once and grant Facebook access. Never ask the user to copy cookies or use developer tools. Restore encrypted history with the native PIN dialog; existing experimental backup keys migrate automatically.

Releasing: set `MARKETING_VERSION` to the new version and **increment `CURRENT_PROJECT_VERSION` by one every release** (all eight configurations in `project.pbxproj`: app, ShareExtension, widget and SafariSignIn, Debug and Release). Write the changelog in `build/Hermes-<version>.md` (`## What's new` and `## Fixes` bullets, user-facing, as in earlier releases), then run `Support/release.sh`: it archives Release universal (arm64 and x86_64), exports it signed with Developer ID (which re-signs Sparkle's helpers too), notarizes and staples the app and `build/Hermes-<version>.dmg`, and writes `build/appcast.xml` (`Support/release-appcast.sh`). Publish both with `gh release create v<version> build/Hermes-<version>.dmg build/appcast.xml`. Notarizing needs the paid team in Xcode's accounts (the export uses its cloud-managed Developer ID certificate) and notarytool's credentials in the Keychain as `hermes-notary` (`xcrun notarytool store-credentials hermes-notary --apple-id … --team-id …`, with an app-specific password). Every release needs its `appcast.xml`: the app's updater (Sparkle, `SUFeedURL`) reads the latest release's. **Every release needs a changelog**: the script puts it in the appcast (`<description sparkle:format="markdown">`), which the updater shows before updating; the GitHub release notes start with the same text. The script signs the DMG with Sparkle's private key from the login Keychain (`generate_keys`, made on the owner's Mac; a release from another Mac needs it exported with `generate_keys -x` and imported with `-f`).

Website: `docs/index.html` (GitHub Pages, from `main`'s `docs/` folder), with screenshots in `docs/images/`. They're the real app in **demo mode**: `Support/Demo/screenshots.sh [scene …]` builds a separate, locally signed copy (bundle ID prefix `demo.hermes`, so no shared settings or data), writes made-up chats (`Support/Demo/make-demo.py`, pictures from Unsplash in `Support/Demo/Images/`), launches it with `-DemoData <folder>` and stages each scene (`Support/Demo/capture.py`, its `SCENES`). In demo mode (`App/Util/DemoMode.swift`) the app never starts the core: `DemoCore` answers its requests from `demo.json`, and `DemoDirector` runs the scene commands written to `<folder>/command`. The terminal needs the Screen Recording permission; the demo app comes to the front while it runs.

Signing: `Support/Signing.xcconfig` holds placeholders; the real bundle ID prefix and team go in `Support/Signing.local.xcconfig`, which isn't committed (create it on a new machine). The App Group (`<team>.<prefix>.Hermes`, shared with the share extension) is derived from them, also in the entitlements and Info.plists. The owner's are `hu.lka.gk` and team `Y5273ASFGA` (gk@lka.hu's paid membership, since 0.9; before that `com.kristofgruber` on a personal team). The hardened runtime is on (notarization needs it), so the app's entitlements ask for Contacts. Signing is automatic (`install.sh` and `release.sh` pass `-allowProvisioningUpdates`): the communication notifications entitlement (the sender's picture on notifications, badged with the app icon) needs a provisioning profile. macOS can't give a group notification a picture, so a group's message is posted as the sender's, with the group's name as the subtitle (`Notifier`).

## Architecture

```
AppKit UI (App/) ──JSON over C calls──▶ Core/main.go ──▶ LibHermes/
                                                        ├─ messagix → LightSpeed/HTTP
                                                        ├─ instameow → Instagram web API
                                                        ├─ whatsmeow → Signal/E2EE media
                                                        └─ securehistory → HTTP encrypted backup
Share extension (ShareExtension/) ──App Group files + hermes:// URL──▶ the app
```

### Xcode and build plumbing
- `Hermes.xcodeproj`: **synchronized folder groups**, so new files in `App/`, `Shared/` and `ShareExtension/` are picked up automatically. `Shared/` is in both targets.
- The "Build Go Core" phase runs `Support/build-core.sh`: builds the c-archive per arch and lipos it into `Core/build/libmmcore.a` and `.h` (`CC="xcrun --sdk macosx clang"`).
- Bridging header: `Support/Hermes-Bridging-Header.h`.
- `SWIFT_VERSION` 5 with **default actor isolation MainActor**. Off-main code must be `nonisolated` (e.g. `OutgoingMedia.prepare`, `ImageSize.probe`, decoded web types). Pass closures, not function references, to `map` and friends, or the compiler warns about isolation.
- The build has **no warnings**; keep it that way.
- SourceKit "Cannot find type … in scope" diagnostics are cross-file indexing noise. Trust `xcodebuild`.

### Messaging library (`LibHermes/`)
- `go.mod` has a replace directive: `github.com/imroc/req/v3 => github.com/beeper/req/v3 …`.
- `Core/main.go` (outside the library): C ABI adapter exporting `MMStart`/`MMRequest`. `LibHermes/events.go` serializes per-engine JSON callbacks; the library has no C dependency.
- `api.go`: **the JSON shapes, mirrored in `App/Core/Models.swift`. Keep them in sync.** Every event and result has a typed struct.
- `rpc.go`: `HandleRequest` and `dispatch`, the list of every request. Requests that send or change messages run on a serial `sendQueue`, in order.
- `core.go`: the `Core`, login/connect/logout, the E2EE device, `requireClient`/`requireE2EE`.
- `changes.go`: `changeSet` and `flush` (emit `thread`/`message` events once per update), `emitThread`/`emitMessage`/`removeThread`, `applyRead`/`applyEdit`/`applyUnsend` (shared by both connections), pending (optimistic) sends.
- `meta.go`: `handleTable` for LightSpeed sync tables (threads, messages, reads), the FB-key↔JID thread mapping, sync group constants (1 regular, 95 encrypted).
- `read_sync.go`: reads on other devices. Since Meta's "open write" they can come as a bare mailbox sequence bump, and messagix's snapshot after one only passes on chats with new activity; while a regular chat is unread, a bump fetches the chat list's rows, which have the read marks.
- `e2ee.go`: whatsmeow events (messages, receipts, typing, presence).
- `threads.go`: chat list paging, chat actions (mark read/unread, mute, delete, leave, block), typing and presence.
- `presencestream.go`: contacts' active status ("Active 5m ago"), as the web app gets it: its own gateway socket (`/ws/streamcontroller`, stream method `PresenceUnifiedJSON`, which also reports you as available), opened per connection. Publishes (a full list, then changes every few minutes) are JSON (`presenceUpdates`: `userId`, `presenceStatus` 2 = active, `lastActiveTimeSeconds`) inside a Thrift compact envelope. whatsmeow's presence subscription never answers for Messenger users. `presence.go`: the app state report (foreground/background, task 123) and the LightSpeed presence table (not seen sent).
- `history.go`: message pages and backfill from Messenger. `search.go`: Find in Chat.
- `send.go`: sending text and files over either connection. `message_actions.go`: react, unsend, edit. `media.go`: downloads.
- `reactions.go`: incoming reactions (and the "reaction" event for notifications). `names.go`: looking up names the sync didn't give. `themes.go`: chat themes and quick reactions.
- **Instagram** (`instagram*.go`): an account is on Messenger or Instagram (told by its cookies, `platformOf`), and an Instagram one uses mautrix-meta's `pkg/instameow` (web GraphQL and a socket) instead of messagix and whatsmeow, so `c.cli` and `c.e2ee` stay nil. It writes to the same store and sends the same events. mautrix-meta's `pkg/igconnector` is the reference for how to use the API.
  - `instagram.go`: login, connecting, live changes (`handleInstagramDelta`). `instagram_sync.go`: chat list, history, catching up. `instagram_messages.go`: messages → `messageRow`. `instagram_send.go`: `dispatchInstagram`, which takes the requests that talk to the network before `dispatch`; what it doesn't handle only uses the store.
  - IDs: chats are stored by thread key and people by messaging ID (a 1:1 chat's key is the other person's), as on Messenger. Instagram's short and long chat IDs and its user IDs are mapped in `instagram_store.go` (kv `ig.…`, `contacts.ig_id`). The cookies name the account by its Instagram ID (`sessionUserID`), not `account.ID`.
  - The socket's position isn't saved: each launch loads the inbox, and chats with newer activity than their stored messages are caught up. Inbox messages are stubs, only used for previews.
  - Requests are spaced out (`instagramPageDelay`), as Instagram limits accounts quickly.
- `store.go`: SQLite (modernc), tables kv, contacts, threads, participants, messages, reactions. The kv key prefixes (`map:`, `webmap:`, `webid:`, `colors:`, `emoji:`, `unread:`, `edits:`, `themecolors:`) and folder names are constants at the top. `threadRow.Visible()` decides what's in the chat list.
- `marketplace.go`: a Marketplace chat's listing link (the toolbar's storefront button), from the chat banner the web app fetches (task label 72). messagix drops the banner's `upsertCTA` rows, so it sends the task through messagix's unexported request functions (`go:linkname`) and decodes the reply itself. Kept in kv `listing:`.
- `secure_history.go`: PIN/OPAQUE recovery, device enrollment, key migration/persistence, HTTP history ranges, epoch updates, protobuf decoding and imports. `history_media.go` renews expired encrypted attachment paths. `browser.go` resolves browser conversation URLs using native mappings.
- `polls.go`: group chat polls, as Messenger's web app does them (its modules `MWChatPollFlyout`, `MWChatPollDetailsDialog`, `MWLSPollsHooks`). A poll is a system message ("… created a poll") with an XMA card (button type `xma_poll_details_card`, its target is the poll ID; the options it had then, three at most, in `ListItem*1…3`). Every change (a vote, an added option) is a new system message with a new card: only the first (where it was created, kv `pollcard:`) shows the poll, filled from the synced options and votes; the others are text. Messenger sends some of these messages again without the card; the stored card is kept. Options and votes come in `LSAddPollOption(V2)` / `LSAddPollVote(V2)` (stored in `poll_options`, `poll_votes`). A vote row is one vote cast (only the option that changed; polls are multiple choice). Votes taken back don't come as rows: each change's card lists up to three options with their voters (IDs in `ListItemContactUrlFallbackList*`, `entity_id=`), which replace those options' voters (kv `pollvoters:`, the newest card used). Creating: `CreatePollTask` (label 163). Voting: `poll_update` (label 164) with every option you chose (`selected_options`) and new ones as `{text: voted}`. Not in encrypted chats. The raw poll rows are logged ("Poll tables", "Poll card"), to check against real data.

### Swift app (`App/`)
- `main.swift`, `AppDelegate.swift`: start the core, show login or the main window, start the importers, Spotlight and share support once connected; the Dock menu; `openChat(_:revealing:)` brings a chat forward.
- `MainMenu.swift`: menus (⌘N New Message, ⌘F finds a chat, ⌥⌘F Find in Chat, ⌘E Edit Message, ⌘L Like, ⌘1–⌘9 pick a chat, …).
- **`Core/`**
  - `CoreBridge.swift`: calls into Go; `log(...)` writes to `core.log` with `source=app`. `AppData.folder` is the data folder.
  - `Models.swift`: mirrors `LibHermes/api.go`. `Attachment.Kind.label` names attachments ("Photo", "Voice Message").
  - `ChatStore.swift`: the app state, with coalesced change notifications; `waitUntilReady` for things that can launch the app.
  - `Notifier.swift`: notifications (messages, reactions), with Reply and Mark as Read. Hidden setting `defaults write hu.lka.gk.Hermes NotificationDelayMs -int <ms>` waits before posting and drops the notification if the chat was read (or the reaction seen) meanwhile, e.g. on another device.
  - `OutgoingMedia.swift`: the `outgoing/` staging folder, HEIC/TIFF → JPEG, compose thumbnails.
- **`Main/`**
  - `MainWindowController.swift` (window, toolbar, split view), `ChatWindowController.swift` (a chat in its own window), `ConversationListViewController.swift` (sidebar, filter, context menu), `NewMessageViewController.swift`.
  - `ChatViewController.swift`: a chat, by topic: the main file (state, rows, reload, table), `+Search`, `+Animations` (arriving, sliding rows, statuses, read pictures, typing → message), `+Scrolling`, `+MessageActions` (menus, tapbacks, selection, Quick Look), `+Compose`. `ChatSupportViews.swift`: the table, drop target, tapback picker.
  - Cells: `MessageCellView.swift` (a message, and the typing bubble), `Bubble.swift` (colors, `BubbleMetrics`, `BubbleView`), `MessageTextView.swift`, `MessageParts.swift` (reply quote and line, tapback badge), `AttachmentViews.swift` (attachments, link cards, dragging out), `ChatCaptionCells.swift` (times, statuses, restore prompt, read pictures).
  - `ChatToolbarButtons.swift`: the chat's toolbar buttons (listing, pinned, calls, members) as one toolbar item on its own glass; switching chats hides buttons inside it. Separate toolbar items being hidden and shown animated badly (icons sliding over each other, the glass spilling out of the window).
  - `ComposeView.swift` (its + button: Attach File…, Create Poll…), `ChatSearchBar.swift`, `ReactionMenuView.swift`, `MediaViewer.swift` (Quick Look).
  - `PollViews.swift`: polls like in Messages. Made in the compose field (`ComposePollPanel`: choices above the text, which is the question; Add Choice reuses it). Shown as a bubble per option (`PollBubblesView`): wider with more votes, filled where you voted, a ring where not, voters' pictures on it; clicking votes or takes the vote back. The question is a bubble under them.
- `Intents/`: App Intents entities (`MessagingIntents.swift`) and the Shortcuts actions (`ChatIntents.swift`).
- `Login/LoginWindowController.swift`: opens Facebook or Instagram in the default browser and receives the session automatically. `SafariSignInExtension/` handles the authorized Safari sign-in tab; `Shared/BrowserSignInHandoff.swift` exchanges a nonce-bound, expiring, account-specific result through owner-only App Group files. The helper is active only during an explicit Hermes login and only reads that site's cookies, from the sign-in tab's own cookie store (each Safari profile has one; without its `storeId` they're the default profile's). **Use another Safari profile** (remembered in `SignInWithOtherSafariProfile`) copies the sign-in link for the user to paste in that profile's window: an app can't choose the profile a link opens in, and extensions are turned on per profile, so the enabled check is skipped. No embedded WebView or Safari Apple Events.
- **Accounts** (`Core/Accounts.swift`, `AccountMenu.swift`): several Messenger and Instagram accounts (`StoredAccount.service`; `Shared/MessagingService.swift` has each one's site, cookies and names, `Accounts.service` is the active one's). The **active** account and its **companion** (`Accounts.companion`: the first on the other network) run at the same time, each in its own engine (`MMStart`/`MMRequest` take the account's key), and their chats are in one list. `ChatStore` knows which account a chat or person belongs to, and `CoreBridge` routes each request by its `threadID` or `userID` (`accountKey(method:subject:)`), so use `store.selfID(in:)`, `isSelf`, `service(of:)` and `isConnected(_:)` rather than `store.account`. Never two accounts on one network: their 1:1 chats with the same person have the same ID. Nothing in LibHermes may be a global per-account cache. File › Add Account and choosing another account in the Account menu save the active account in UserDefaults and relaunch the app (a shell waits for this process to exit, then `open`s the app), so the engines start afresh. Each account has its own data folder and account-specific settings (`Accounts.defaultsKey`, a `.<key>` suffix); the first one keeps the original folder, store and unsuffixed keys. The first account to log in is the **main** one: only it is in Spotlight, Siri and Shortcuts (`IntentSupport.ready` refuses otherwise), communication notifications (donated to Siri), the share sheet and the widget; opening a Spotlight/widget/share item from another account switches to the main one (`AccountChatToOpen`). Log Out deletes the account and switches to the main (or next) one; a removed account's folder is deleted at the next launch (`Accounts.cleanUp`). Logging in to an account that's already on this Mac switches to it.
- `Util/`: `ImageCache`, `AvatarView`, `Formatters`, `LinkPreviews`, `ChatExport` (Markdown transcript), `SpotlightIndex`, `ShareSupport`, `DockBadge`, `ImageSize`, `Debouncer`, `ViewHelpers` (snapshots, fades, popovers, confirm alerts, `Facebook` URLs).
- **`History/`**: `EncryptedHistoryImporter` provides the native PIN UI and saved page queue, migrates old pending/bulk jobs, and supports pause/resume. `ChatDiscovery` pages native thread lists including sync group 95; `ThemeReader` fetches native metadata and catalog colors. `historyMessage` updates the UI without triggering live-message notifications.
- **`Calls/`**: `CallManager` opens the matching conversation in the normal browser; users initiate/answer the call there. Encrypted native call signals still feed `IncomingCallPanel` and call cards. Banner buttons open Messenger or dismiss the banner; dismiss does not decline the remote call. No embedded call windows or Safari automation.
- `Shared/`: `ShareHandoff` (how the extension and the app talk), `RoundAvatar`. `ShareExtension/`: the Share menu's chat picker.

### Data on disk
`~/Library/Application Support/Hermes/`: `app.db`, `e2ee.db` (the whatsmeow device and keys; never commit it), `core.log` (zerolog JSON), `secure-history/device.json` (owner-only native backup keys), `media/`, `outgoing/`, `linkpreviews/`, `account.png` (the Account menu's picture). Accounts added later have the same in `Accounts/<key>/` inside it.

The app used to be called MessengerMac. `RenameMigration` moves its account data folder and preferences to Hermes; it no longer migrates browser sessions.

Updating from 1.1.2 or earlier (the hidden web view): `app.db`, `e2ee.db` and the session carry over unchanged. `WebViewMigration` deletes `~/Library/WebKit/<bundle ID>` and the web importers' settings at launch. `EncryptedHistoryImporter` moves their queued jobs to `NativeHistoryQueue` and, for an account with `WebRestoredAt`, asks for the PIN once (explaining why) if native history is locked. Messages read from the web page (time = ID >> 22, `web…` attachments, nothing else) are replaced by the backup's copy as history loads (`readFromWebPage` in `LibHermes/store.go`); `prepareHistoryCoverage` queues a repair of the range already stored, so it is read again.

## Feature status

Working:
- Login, live sync, all thread pages backfilled; group, 1:1 and encrypted chats.
- Text, replies, files and pictures, tapbacks, unsend, edit (with earlier versions), read receipts (pictures under the last seen message), typing, presence.
- Chat themes and quick reactions; link previews; dragging links and attachments out; Quick Look.
- Find in Chat (also fetching older history), Export Chat as Markdown.
- Chats in their own windows; Open on Web; mark read/unread, mute, delete, leave, block.
- Notifications with Reply and Mark as Read; read state from other devices; Dock badge and Dock menu.
- Shortcuts actions; messages in Spotlight; the share extension.
- Animations: arriving messages, the typing bubble turning into the message, rows sliding, read pictures moving.
- Encrypted history through native HTTP and themes through native metadata/catalog requests. See `LibHermes/README.md` for the validated scope and remaining manual checks.

Known limitations:
- Siri can't send: Apple's messages-schema intents never received a recipient (macOS 27.1), so they were removed.
- Automatic sign-in currently supports Safari as the default browser and needs a one-time helper/site permission. Calls use the default browser; there is no native call media engine.
- The native HTTP path has live validation for a direct encrypted chat. Group histories, all attachment variants, browser handoff UI and calls need user testing.
- Each picture is sent as its own message (no albums).
- Instagram hasn't been checked against a real account yet (January 2027): signing in, live changes, sending and above all the request lists (`loadInstagramRequests` guesses the folder names) need user testing. No polls, themes or active status.
