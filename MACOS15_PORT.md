# Building Hermes for macOS 15 (Sequoia)

This change lowers the deployment target from macOS 26 to **macOS 15.0**.

## What changed

| Area | Change |
|---|---|
| `MACOSX_DEPLOYMENT_TARGET` | 26.0 → 15.0 (project, so app, Share and Widget extensions) |
| `Support/build-core.sh` | default minimum for the Go core 26.0 → 15.0 |
| `App/Util/GlassCompat.swift` (new) | `GlassBackgroundView`: real `NSGlassEffectView` on macOS 26+, `NSVisualEffectView` blur before. `NSButton.useGlassBezel/useProminentTint`, `useSoftScrollEdgeEffect()` |
| `ComposeView`, `ChatToolbarButtons`, `IncomingCallPanel` | use `GlassBackgroundView` |
| `ViewHelpers.glassClose`, `RequestsViews` | use the compat button helpers |
| `ChatViewController`, `ConversationListViewController` | scroll-edge effect through the helper |
| macOS 27 code (`App/Intents/*`, Spotlight entity indexing, menu `preferredImageVisibility`) | wrapped in `#if HERMES_MACOS27_SDK` (off by default) |

On macOS 26+ the app looks exactly as before. On macOS 15 you get a blurred material instead of Liquid Glass.

## Requirements

- Xcode 26.1+ (needs macOS 15.6+ to run) **or** Xcode 16.4 (macOS 15 SDK); the code compiles with both.
- Go (`brew install go`).

## Building with Xcode 26 / 16

1. Create `Support/Signing.local.xcconfig` (see `Support/Signing.xcconfig`).
2. Build the `Hermes` scheme (or run `Support/install.sh`).

The macOS 27 features (Siri/Shortcuts message entities, Spotlight message entities) are compiled
out with older SDKs. Builds against the macOS 27 SDK enable them automatically.

## If the build fails

Any remaining macOS 26+ API shows up as "'x' is only available in macOS 26.0 or newer".
Wrap it with `if #available(macOS 26.0, *)` (and `#if compiler(>=6.2)` if you build with Xcode 16),
and add a fallback, as `GlassCompat.swift` does.

## Messenger web page on demand

Hermes opens Messenger web for encrypted history and themes when you open a chat, for chat-list
refreshes, during encrypted restore, and for calls. It releases the page after the work ends.
The persistent website data store keeps your sign-in and restored chats between uses.

- The initially selected chat shows local history. Click the chat or scroll back to request its
  encrypted web history. Use **File → Refresh Encrypted Chat List** to discover encrypted chats.
- For an existing Safari cache queue, use **Window → Activity** to view progress, pause, or
  resume with **Resume Caching**. Hermes saves each batch before scrolling in its dedicated
  Safari window. Closing that window pauses the queue.
- In **File → Restore Encrypted Chats…**, scroll back in a matched encrypted one-to-one chat
  to save the messages shown in the Messenger window. **Import Visible Messages** retries the
  current view. The status bar reports how many new messages Hermes saved from the open chat.
- Incoming encrypted calls can ring through the native connection. During the ring, Hermes
  loads Messenger web and shows its answer and decline controls if the live call dialog appears.
- For continuous Messenger web signaling, run `defaults write <bundle ID> WebKeepAlive -bool YES`
  with your installed bundle ID and restart Hermes.
