# Hermes — handoff notes for Claude

This file lets a new Claude Code session pick up this project, also on another machine. Read it fully before making changes.

## What this is

A personal, learning-purpose native macOS client for **Facebook Messenger**. Owner's brief: "a native macOS app, just for myself, for learning purposes… it has to look similar to the Apple Messages app, but support the features of the FB network."

- UI: **AppKit** (no SwiftUI), styled like Apple Messages.
- Backend: a **Go core** wrapping [`go.mau.fi/mautrix-meta`](https://github.com/mautrix/meta) `pkg/messagix` (Facebook web protocol, LightSpeed over MQTT/WebSocket), plus `whatsmeow` for end-to-end encrypted chats. It's built as a static c-archive and linked into the app.
- Owner's choices: "Go core + Swift UI" over pure Swift or a web wrapper; a **plain .xcodeproj** (not XcodeGen).

## How the user wants you to work

These come from the user's global `~/.claude/CLAUDE.md` plus feedback given during the project. Recreate them in memory on a new machine.

- Keep answers **short and easy to understand**.
- **Don't commit or push** unless explicitly asked. When asked, commit and push to `main` directly (no branches).
- **Always edit files with Edit/Write**, never sed/perl/heredocs in Bash. The user wants inline diffs.
- Be careful with debug logs: no force-unwraps, and only log values that are actually accessible.
- **Always build, install and relaunch after every change** (`Support/install.sh`), without asking. A running web history import doesn't need to finish first: the queue is kept and resumes at the next launch (a chat stopped part way is read again).
- Don't drive the screen (osascript clicks, screencapture) to test; ask the user to try things instead.
- **Off-limits:** don't help reverse-engineer Meta's PIN-protected encrypted backup ("Labyrinth"). That was declined. The hidden-WebView approach below is what the user chose instead.

## Building, installing, testing

1. Install Xcode 26+ and Go (`brew install go`). `Support/build-core.sh` adds `/opt/homebrew/bin` and `/usr/local/go/bin` to `PATH`.
2. **Day to day: `Support/install.sh`.** It builds Release, installs it to `/Applications`, unregisters the build-folder copies, relaunches the app, and restarts `intelligenceflowd` (Siri/Shortcuts keep an app's old actions until it restarts). Siri and Shortcuts need a team-signed app with only one registered copy.
   - `DEVELOPER_DIR` defaults to `/Applications/Xcode.app` in the script; override it on another machine.
3. Go checks:
   ```sh
   cd Core && CC="xcrun --sdk macosx clang" go vet . && go test -run 'TestSearchFold|TestParseAge|TestAvatarKey|TestWebMessageID|TestUnrestoredPlaceholder|TestWithoutEmoji' .
   ```
4. Shortcuts end-to-end tests: `shortcuts run "MM Test Send"` (also `Edit`, `Unsend`, `Unread`, `Read`). They act on your chat with yourself (its thread ID is your Facebook user ID); check the result in `app.db` (`messages`, and the kv key `unread:<thread ID>`). A run can hang on a one-time "Allow" prompt, so wrap it in a timeout.
5. The first launch shows facebook.com's login in a web view. The app then registers itself as a new E2EE device; restore encrypted chats with the PIN once ("Restore Encrypted Chats…").

Releasing: set `MARKETING_VERSION` to the new version and **increment `CURRENT_PROJECT_VERSION` by one every release** (all six configurations in `project.pbxproj`: app, ShareExtension and the widget, Debug and Release). Write the changelog in `build/Hermes-<version>.md` (`## What's new` and `## Fixes` bullets, user-facing, as in earlier releases), then run `Support/release.sh`: it archives Release universal (arm64 and x86_64), exports it signed with Developer ID (which re-signs Sparkle's helpers too), notarizes and staples the app and `build/Hermes-<version>.dmg`, and writes `build/appcast.xml` (`Support/release-appcast.sh`). Publish both with `gh release create v<version> build/Hermes-<version>.dmg build/appcast.xml`. Notarizing needs the paid team in Xcode's accounts (the export uses its cloud-managed Developer ID certificate) and notarytool's credentials in the Keychain as `hermes-notary` (`xcrun notarytool store-credentials hermes-notary --apple-id … --team-id …`, with an app-specific password). Every release needs its `appcast.xml`: the app's updater (Sparkle, `SUFeedURL`) reads the latest release's. **Every release needs a changelog**: the script puts it in the appcast (`<description sparkle:format="markdown">`), which the updater shows before updating; the GitHub release notes start with the same text. The script signs the DMG with Sparkle's private key from the login Keychain (`generate_keys`, made on the owner's Mac; a release from another Mac needs it exported with `generate_keys -x` and imported with `-f`).

Website: `docs/index.html` (GitHub Pages, from `main`'s `docs/` folder), with screenshots in `docs/images/`. They're the real app in **demo mode**: `Support/Demo/screenshots.sh [scene …]` builds a separate, locally signed copy (bundle ID prefix `demo.hermes`, so no shared settings or data), writes made-up chats (`Support/Demo/make-demo.py`, pictures from Unsplash in `Support/Demo/Images/`), launches it with `-DemoData <folder>` and stages each scene (`Support/Demo/capture.py`, its `SCENES`). In demo mode (`App/Util/DemoMode.swift`) the app never starts the core: `DemoCore` answers its requests from `demo.json`, and `DemoDirector` runs the scene commands written to `<folder>/command`. The terminal needs the Screen Recording permission; the demo app comes to the front while it runs.

Signing: `Support/Signing.xcconfig` holds placeholders; the real bundle ID prefix and team go in `Support/Signing.local.xcconfig`, which isn't committed (create it on a new machine). The App Group (`<team>.<prefix>.Hermes`, shared with the share extension) is derived from them, also in the entitlements and Info.plists. The owner's are `hu.lka.gk` and team `Y5273ASFGA` (gk@lka.hu's paid membership, since 0.9; before that `com.kristofgruber` on a personal team). The hardened runtime is on (notarization needs it), so the app's entitlements ask for the microphone, the camera and Contacts. Signing is automatic (`install.sh` and `release.sh` pass `-allowProvisioningUpdates`): the communication notifications entitlement (the sender's picture on notifications, badged with the app icon) needs a provisioning profile. macOS can't give a group notification a picture, so a group's message is posted as the sender's, with the group's name as the subtitle (`Notifier`).

## Architecture

```
AppKit UI (App/)  ──JSON-RPC over C calls──▶  Go core (Core/ → Core/build/libmmcore.a)
                                              ├─ messagix  → facebook.com (threads, messages, contacts)
                                              └─ whatsmeow → E2EE chats (Signal protocol)
Hidden WKWebView (App/WebSync/) → facebook.com/messages, to read E2EE history and themes the web app has
Share extension (ShareExtension/) ──App Group files + hermes:// URL──▶ the app
```

### Xcode and build plumbing
- `Hermes.xcodeproj`: **synchronized folder groups**, so new files in `App/`, `Shared/` and `ShareExtension/` are picked up automatically. `Shared/` is in both targets.
- The "Build Go Core" phase runs `Support/build-core.sh`: builds the c-archive per arch and lipos it into `Core/build/libmmcore.a` and `.h` (`CC="xcrun --sdk macosx clang"`).
- Bridging header: `Support/Hermes-Bridging-Header.h`.
- `SWIFT_VERSION` 5 with **default actor isolation MainActor**. Off-main code must be `nonisolated` (e.g. `OutgoingMedia.prepare`, `ImageSize.probe`, decoded web types). Pass closures, not function references, to `map` and friends, or the compiler warns about isolation.
- The build has **no warnings**; keep it that way.
- SourceKit "Cannot find type … in scope" diagnostics are cross-file indexing noise. Trust `xcodebuild`.

### Go core (`Core/`)
- `go.mod` has a replace directive: `github.com/imroc/req/v3 => github.com/beeper/req/v3 …`.
- `main.go`: the cgo exports `MMStart`/`MMRequest`; responses and events go back through one callback (`emitResponse`/`emitEvent`).
- `api.go`: **the JSON shapes, mirrored in `App/Core/Models.swift`. Keep them in sync.** Every event and result has a typed struct.
- `rpc.go`: `HandleRequest` and `dispatch`, the list of every request. Requests that send or change messages run on a serial `sendQueue`, in order.
- `core.go`: the `Core`, login/connect/logout, the E2EE device, `requireClient`/`requireE2EE`.
- `changes.go`: `changeSet` and `flush` (emit `thread`/`message` events once per update), `emitThread`/`emitMessage`/`removeThread`, `applyRead`/`applyEdit`/`applyUnsend` (shared by both connections), pending (optimistic) sends.
- `meta.go`: `handleTable` for LightSpeed sync tables (threads, messages, reads), the FB-key↔JID thread mapping, sync group constants (1 regular, 95 encrypted).
- `e2ee.go`: whatsmeow events (messages, receipts, typing, presence).
- `threads.go`: chat list paging, chat actions (mark read/unread, mute, delete, leave, block), typing and presence.
- `presencestream.go`: contacts' active status ("Active 5m ago"), as the web app gets it: its own gateway socket (`/ws/streamcontroller`, stream method `PresenceUnifiedJSON`, which also reports you as available), opened per connection. Publishes (a full list, then changes every few minutes) are JSON (`presenceUpdates`: `userId`, `presenceStatus` 2 = active, `lastActiveTimeSeconds`) inside a Thrift compact envelope. whatsmeow's presence subscription never answers for Messenger users. `presence.go`: the app state report (foreground/background, task 123) and the LightSpeed presence table (not seen sent).
- `history.go`: message pages and backfill from Messenger. `search.go`: Find in Chat.
- `send.go`: sending text and files over either connection. `message_actions.go`: react, unsend, edit. `media.go`: downloads.
- `reactions.go`: incoming reactions (and the "reaction" event for notifications). `names.go`: looking up names the sync didn't give. `themes.go`: chat themes and quick reactions.
- `store.go`: SQLite (modernc), tables kv, contacts, threads, participants, messages, reactions. The kv key prefixes (`map:`, `webmap:`, `webid:`, `colors:`, `emoji:`, `unread:`, `edits:`, `themecolors:`) and folder names are constants at the top. `threadRow.Visible()` decides what's in the chat list.
- `marketplace.go`: a Marketplace chat's listing link (the toolbar's storefront button), from the chat banner the web app fetches (task label 72). messagix drops the banner's `upsertCTA` rows, so it sends the task through messagix's unexported request functions (`go:linkname`) and decodes the reply itself. Kept in kv `listing:`.
- `webimport.go`: turns chats and messages read from the web app into rows. A message's timestamp is `messageID >> 22`.
- `polls.go`: group chat polls, as Messenger's web app does them (its modules `MWChatPollFlyout`, `MWChatPollDetailsDialog`, `MWLSPollsHooks`). A poll is a system message ("… created a poll") with an XMA card (button type `xma_poll_details_card`, its target is the poll ID; the options it had then, three at most, in `ListItem*1…3`). Every change (a vote, an added option) is a new system message with a new card: only the first (where it was created, kv `pollcard:`) shows the poll, filled from the synced options and votes; the others are text. Messenger sends some of these messages again without the card; the stored card is kept. Options and votes come in `LSAddPollOption(V2)` / `LSAddPollVote(V2)` (stored in `poll_options`, `poll_votes`). A vote row is one vote cast (only the option that changed; polls are multiple choice). Votes taken back don't come as rows: each change's card lists up to three options with their voters (IDs in `ListItemContactUrlFallbackList*`, `entity_id=`), which replace those options' voters (kv `pollvoters:`, the newest card used). Creating: `CreatePollTask` (label 163). Voting: `poll_update` (label 164) with every option you chose (`selected_options`) and new ones as `{text: voted}`. Not in encrypted chats. The raw poll rows are logged ("Poll tables", "Poll card"), to check against real data.

### Swift app (`App/`)
- `main.swift`, `AppDelegate.swift`: start the core, show login or the main window, start the importers, Spotlight and share support once connected; the Dock menu; `openChat(_:revealing:)` brings a chat forward.
- `MainMenu.swift`: menus (⌘N New Message, ⌘F finds a chat, ⌥⌘F Find in Chat, ⌘E Edit Message, ⌘L Like, ⌘1–⌘9 pick a chat, …).
- **`Core/`**
  - `CoreBridge.swift`: calls into Go; `log(...)` writes to `core.log` with `source=app`. `AppData.folder` is the data folder.
  - `Models.swift`: mirrors `Core/api.go`. `Attachment.Kind.label` names attachments ("Photo", "Voice Message").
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
- `Login/LoginWindowController.swift`: facebook.com login in a WKWebView; captures the cookies. Facebook's "Verify with Google" check: Google refuses web views and Chrome user agents on WebKit, so Google's pages get the installed Safari's user agent (Facebook's the core's Chrome one), loaded again with it; pop-ups open in the same view. If Google still rejects it (`/signin/rejected`), an alert sends them to the browser.
- **Accounts** (`Core/Accounts.swift`, `AccountMenu.swift`): several Messenger accounts, **one running at a time**; File › Add Account… and choosing one in the Account menu save the active account in UserDefaults and relaunch the app (a shell waits for this process to exit, then `open`s the app), so the core and web view only ever see one account. Each account has its own data folder, web view data store (`webStoreID`) and account-specific settings (`Accounts.defaultsKey`, a `.<key>` suffix); the first one keeps the original folder, store and unsuffixed keys. The first account to log in is the **main** one: only it is in Spotlight, Siri and Shortcuts (`IntentSupport.ready` refuses otherwise), communication notifications (donated to Siri), the share sheet and the widget; opening a Spotlight/widget/share item from another account switches to the main one (`AccountChatToOpen`). Log Out deletes the account and switches to the main (or next) one; a removed account's folder and web store are deleted at the next launch (`Accounts.cleanUp`). Logging in to an account that's already on this Mac switches to it.
- `Util/`: `ImageCache`, `AvatarView`, `Formatters`, `LinkPreviews`, `ChatExport` (Markdown transcript), `SpotlightIndex`, `ShareSupport`, `DockBadge`, `ImageSize`, `Debouncer`, `ViewHelpers` (snapshots, fades, popovers, confirm alerts, `Facebook` URLs).
- **`WebSync/`**: the hidden web view.
  - `WebSyncController.swift`: a hidden `WKWebView` with a persistent data store (UUID `6F1C2B7E-4E1A-4C55-9B7A-2D0E7F9A1C31`). It **must use a Safari user agent** (a fake Chrome one broke the PIN restore). Embedded invisibly in the chat pane so WebKit doesn't throttle it. The page is told it's hidden (so it doesn't mark messages read) and doesn't load Facebook's pictures and videos (a content rule). `withExclusiveAccess`, `navigate(toPath:)`, `evaluate`.
  - `WebChatImporter.swift`: at launch and every 10 minutes, reads the encrypted chats the web chat list shows at first; scrolling the sidebar to its bottom reads the web list's next page (`loadMore`), as on the web. The sidebar shows as many chats as the web list has loaded (`listedChats`; all of them while searching).
  - `WebHistoryImporter.swift`: when an encrypted 1:1 chat opens, scrolls its web chat back and collects messages, pictures, links and reactions. Its queue (and scheduled re-checks) is kept in UserDefaults and resumes at launch. After a new login it checks whether the PIN restore is needed (the chat list's restore banner).
  - `WebThemeReader.swift`: an encrypted chat's theme, from the web app.
  - `WebDOMInspector.swift`: dev hooks (`defaults write <bundle ID> WebDumpEnabled -bool YES`; `webeval.js` in the data folder runs in the page).
- **`Calls/`**: audio and video calls through the hidden web view (Meta's calling has no open implementation).
  - `CallManager.swift`: outgoing calls click the web chat header's call button (found by its SVG icon path, since labels are localized); the page opens a blank popup (`createWebViewWith`), which becomes a `CallWindowController`. Popups are only accepted when a call expects one. Grants mic/camera to call pages on facebook.com. Incoming calls: a page script wraps the `/ws/rpsignaling` WebSocket (otherwise only 1-byte keepalives); a real frame starts watching for a new dialog, whose buttons are mirrored in `IncomingCallPanel` (red = decline, green = answer). Logs `Calls:` lines (frames, the dialog, or a page snapshot when no dialog showed up). Outgoing calls work (2026-10-16); incoming ones are untested.
  - `CallCardView.swift`: a call in the chat (attachment kind `call`), like Messenger's card with Call Back. The core makes them from regular chats' call log cards (CTA type `xma_rtc_<ended|missed>_<audio|video>`, `callFromXMA`) and, for encrypted chats, from whatsmeow's unhandled `fb:call` notifications, picked out of its log by a zerolog hook (`Core/calls.go`).
- `Shared/`: `ShareHandoff` (how the extension and the app talk), `RoundAvatar`. `ShareExtension/`: the Share menu's chat picker.

### Data on disk
`~/Library/Application Support/Hermes/`: `app.db`, `e2ee.db` (the whatsmeow device and keys; never commit it), `core.log` (zerolog JSON), `media/`, `outgoing/`, `linkpreviews/`, `account.png` (the Account menu's picture). Accounts added later have the same in `Accounts/<key>/` inside it.

The app used to be called MessengerMac (bundle ID `<prefix>.MessengerMac`). `App/Util/RenameMigration.swift` moves that name's data folder, web view data (the Messenger web login) and settings over on the first launch as Hermes, and likewise the web view data and settings of the bundle ID before 0.9 (`com.kristofgruber.Hermes`).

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
- Encrypted history and themes via the web view, once the PIN has been entered there.

Known limitations:
- Siri can't send: Apple's messages-schema intents never received a recipient (macOS 27.1), so they were removed.
- Encrypted chats further down the web chat list are matched only once the sidebar is scrolled down to them.
- History import: about 400 messages when a chat is opened, 40 for the recent chats imported in the background after a restore (scrolling up loads more); preview-quality photos; no stickers, voice or video; 1:1 chats only.
- Opening a chat in the web view may mark it read on Messenger.
- Each picture is sent as its own message (no albums).
