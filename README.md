# Hermes

An unofficial, learning-purpose macOS client for Facebook Messenger and Instagram direct messages with a native AppKit UI modeled on Apple's Messages.

**Website: [gklka.github.io/Hermes](https://gklka.github.io/Hermes/)**

> **Not affiliated with Meta.** This is an independent project. It is not made, endorsed or supported by Meta Platforms, Inc. Facebook, Messenger, Instagram and their logos are trademarks of Meta Platforms, Inc.

<p align="center"><img src="docs/screenshot.png" alt="Hermes showing a chat list and a conversation with a link preview, a tapback and the typing bubble" width="760"></p>

## Download

**[Download the latest version](https://github.com/gklka/Hermes/releases/latest)** (`Hermes-<version>.dmg`, under Assets). It needs macOS 14 or later, on an Apple silicon or Intel Mac.

1. Open the DMG and drag Hermes to Applications.
2. Open Hermes. It's notarized by Apple, so it opens like any downloaded app.
3. Log in with your Facebook account. To see your encrypted chats' history, choose **Restore Encrypted Chats…** and enter your Messenger PIN once.

After that, Hermes updates itself: it checks daily, or choose **Hermes › Check for Updates…**. Read [Before you use it](#before-you-use-it) first.

## Features

### A real Mac app

No Electron and no web page in a window. Hermes is written in Swift with AppKit, and looks and behaves like Apple's Messages:

- **Native UI:** Liquid Glass toolbar and compose field, a source-list sidebar, Messages-style bubbles, tapbacks and read pictures.
- **Mac conventions:** full menus and keyboard shortcuts (⌘1–⌘9 pick a chat, ⌘F, ⌥⌘F Find in Chat, ⌘E Edit, ⌘L Like…), chats in their own windows, drag and drop, Quick Look, Copy Image and Save to Downloads, three-finger swipes between chats, a Dock badge and Dock menu.
- **System integration:** notifications with Reply and Mark as Read, an incoming call banner like a system notification, Shortcuts actions, messages in Spotlight, a Share extension, and contact cards from your Contacts.
- **Smooth animations:** arriving messages, the typing bubble turning into the message, rows sliding, read pictures moving, and poll votes.
- **Light and dark mode,** and each chat's Messenger theme colors.
- **Fast:** messages are stored locally, so chats open instantly.
- **Updates itself** from the GitHub releases (Hermes › Check for Updates…).

### Messenger

- 1:1, group and end-to-end encrypted chats, with live sync and full history.
- Text, replies, pictures and files, link previews, tapbacks and quick reactions.
- Tag people with @ in group chats.
- Edit (with earlier versions) and unsend, typing indicators, read receipts and presence.
- **Polls** in group chats, like in Messages: make one from the + menu (its choices right in the message field), and vote by clicking the options' bubbles, which grow with their votes and show who voted. Several choices are allowed, and you can add choices.
- **Audio and video calls,** made and answered in your normal browser, with call cards in the chat (Call Back, and when a missed call was).
- **Message requests:** Messenger's You May Know and Spam lists, with Accept, Delete and Block.
- Shared posts, reels and stories as rich cards, and shared locations.
- Find in Chat (also fetching older history) and Export Chat as Markdown.
- Start chats with anyone on Messenger, see a group's members, mute, mark read or unread, delete, leave and block.
- Native encrypted history through LibHermes, unlocked once with your PIN; themes from thread metadata and the HTTP catalog.

### Instagram

Add an Instagram account with **File › Add Account › Instagram…**. Its chats are in the same list as your Messenger ones, each with a badge for its network, and both stay connected.

- 1:1 and group chats with live sync and history: text, replies, photos, videos, voice messages, GIFs, stickers, and shared posts and reels as cards.
- Tapbacks, edit, unsend, pinned messages, typing indicators, read receipts, message requests, and finding people by name or username.
- Each file is sent as its own message. Themes, polls and active status are Messenger's only, calls open in the browser, and disappearing photos and videos are only named (Instagram has to show them).

### What Hermes will never have

Hermes is for messaging. These won't be added, ever:

- **Meta AI:** no AI chats, AI suggestions or AI features.
- **Ads:** no ads or sponsored messages, and no promoted content.
- **Chat heads:** no floating bubbles over other apps. Chats stay in their windows.
- **Stories:** no viewing or posting stories. Stories shared in a chat still show as cards there.
- **Meta profile management:** no editing your profile, account or privacy settings. Use facebook.com for that.

**Hermes is free and will always remain completely free:** no paid version, no subscriptions, no in-app purchases.

## Before you use it

- **It may break Facebook's Terms.** Meta's [Terms of Service](https://www.facebook.com/terms.php) don't allow accessing their products by automated means or with unofficial tools without their permission. Meta can restrict, suspend or disable an account it believes breaks its terms.
- **Your account is your responsibility.** Use it only with an account you're willing to risk. Nothing here is a promise that it's safe to use.
- **No warranty.** It's provided as is (see the license): it can stop working at any time if Meta changes its service, lose or misshow messages, or fail to deliver them. Don't rely on it for anything important.
- **Your data stays on your Mac.** Messages, keys and session cookies are stored in `~/Library/Application Support/Hermes/` and go only to Meta's servers. Keep that folder private: anyone with it can use your session.

## How it works

```
AppKit UI (App/) → C bridge (Core/) → LibHermes (Go library)
                                      ├─ messagix → LightSpeed / HTTP GraphQL
                                      ├─ instameow → Instagram's web API and socket
                                      ├─ whatsmeow → Signal messaging / encrypted media
                                      └─ securehistory → native encrypted backup recovery / history
```

- **Login:** Hermes opens your default browser and receives the session automatically after you sign in. With Safari, enable the bundled **Hermes Sign In** helper once and allow it on Facebook. To sign in with a Safari profile other than your main one, choose **Use another Safari profile** in the sign-in window and paste the link it copies in that profile. No cookie copying or developer tools are needed. Sessions already saved by Hermes continue to work.
- **LibHermes:** a reusable Go library owns live messaging, chat discovery, themes, history and the local store. It uses [mautrix-meta](https://github.com/mautrix/meta) and whatsmeow.
- **Bridge:** Swift sends JSON through `MMRequest`; the C adapter forwards it to LibHermes. See `App/Core/CoreBridge.swift`, `Core/main.go` and `LibHermes/rpc.go`.
- **Encrypted history:** the native PIN dialog unlocks the backup once. LibHermes retrieves and decrypts HTTP history pages, preserving unread state. The Activity window supports pause/resume and saved queues. No embedded browser or JavaScript execution is involved.
- **Themes:** native thread metadata and the HTTP catalog supply colors, gradients, backgrounds and quick reactions.
- **Calls:** call buttons open the matching Messenger conversation in your browser, where you start or answer the call. Encrypted incoming signals can still show Hermes's native call banner. Dismissing it only dismisses the banner.

## Building

Requires Xcode 26+ and Go (`brew install go`).

The app, share extension, widget, and Go core target macOS 14. On macOS 14 and 15,
blurred backgrounds and docked search/compose bars replace Liquid Glass and native split-view
accessories. Newer macOS versions keep their native appearance. macOS 27-only App Intents,
message entity indexing, and menu APIs are enabled automatically when building with its SDK.

1. Create `Support/Signing.local.xcconfig` with your own bundle ID prefix and Apple developer team (see `Support/Signing.xcconfig`). Signing is automatic; with a free (personal) team, remove the communication notifications entitlement from `Support/Hermes.entitlements` (it needs a paid one; notifications then attach the sender's picture instead).
2. Build the `Hermes` scheme. The "Build Go Core" phase runs `Support/build-core.sh`, which produces `Core/build/libmmcore.a` before Swift compiles.
3. `Support/install.sh` builds Release and installs it to `/Applications` (Shortcuts and Spotlight need the installed, team-signed copy).

See `HANDOFF.md` for the architecture and the file layout.

### Restoring encrypted chat history

Use **File → Restore Encrypted Chats…** and enter your Messenger PIN in Hermes's native
secure field. LibHermes recovers the backup keys and enrolls a native history device over
HTTP. Saved keys are reused after relaunch; the successful HTTP experiment's keys migrate
automatically. An incorrect PIN consumes a recovery attempt and is never retried automatically.

Opening an encrypted chat loads a recent history page; scrolling up and Find in Chat load
older pages directly. **Restore All Older Chats…** queues encrypted chats in the background.
Pause or resume in Activity; work is saved across relaunches. Existing cached messages and
read state are preserved. No Safari automation permission is needed.

For library details and validation, see [`LibHermes/README.md`](LibHermes/README.md).

## Limitations

- Automatic browser sign-in currently supports Safari as the default browser and requires its one-time extension/site permission. Calls run in your default browser.
- Polls can't be made in encrypted chats (Messenger's web app can't either).
- Siri can't send messages (Apple's messages schema didn't hand the app a recipient).
- The HTTP history path has been live-validated for an encrypted direct chat; group history and all attachment variants still need broader testing.

## License

Hermes is free software, licensed under the [GNU Affero General Public License v3.0](LICENSE) (AGPL-3.0). It has to be: it's built on [mautrix-meta](https://github.com/mautrix/meta), which is AGPL-3.0. If you distribute it or a modified version, you must make the source available under the same license.

It also uses [whatsmeow](https://github.com/tulir/whatsmeow) and [go.mau.fi/util](https://github.com/mautrix/go-util) (Mozilla Public License 2.0), and other Go modules under their own licenses (see `LibHermes/go.mod`). Updates use [Sparkle](https://sparkle-project.org) (MIT License).

This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU Affero General Public License for more details.
