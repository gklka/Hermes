import AppKit
import Combine

/// A chat: its messages in a table, the compose bar under them, and Find in Chat over them.
/// The main window and chat windows each have one.
///
/// The work is split across files by topic: +Search (Find in Chat), +Animations (rows moving,
/// arriving and fading), +Scrolling, +MessageActions (menus, reactions, Quick Look) and
/// +Compose (sending, editing, typing). Their state is here, since extensions can't hold it.
final class ChatViewController: NSViewController {
    private(set) var threadID: String?

    enum Row: Hashable {
        case separator(String)
        case caption(String, CaptionCellView.Placement)
        /// A poll, under its system message ("… created a poll"), on its creator's side.
        case pollCard(ChatMessage, Poll)
        /// "Not Delivered" under a failed message; clicking offers to resend or delete it.
        case notDelivered(ChatMessage)
        case restore
        /// A spinner while an older native history page is loading.
        case loading
        case message(ChatMessage, MessageCellView.Layout)
        /// Under a message: the people whose read position it is (their last seen message).
        case readers([Participant])
        case typing
    }

    let store = ChatStore.shared
    let scrollView = NSScrollView()
    /// The chat theme's background, behind the messages.
    let backgroundView = ChatBackgroundView()
    /// Theme colors are resolved per appearance when rows are configured: a light/dark switch
    /// reloads them.
    private var appearanceObservation: NSKeyValueObservation?
    let tableView = ChatTableView()
    let compose = ComposeView()
    /// In place of the compose bar in a message request (+Requests).
    let requestBar = RequestActionsView()
    private let emptyLabel = NSTextField(labelWithString: "No Conversation Selected")
    var rows: [Row] = []
    private var cancellables: Set<AnyCancellable> = []
    private var lastConversation: Conversation?
    /// A reload asked for by a change, done once for a burst of them (setNeedsReload).
    private var reloadScheduled = false
    private var lastReload = Date.distantPast
    /// Checks for the user coming back while the chat on screen waits to be read.
    private var idleTimer: Timer?
    private var themeRefreshTimer: Timer?
    private var lastBubbleMaxWidth: CGFloat = 0

    /// Measured row heights, for the current bubble width.
    var rowHeights: [Row: CGFloat] = [:]
    private var rowHeightsWidth: CGFloat = 0
    /// Cells used only for measuring rows.
    private var sizingCells: [String: NSView] = [:]

    /// Every chat view (the main window's and those in chat windows), for app-wide callbacks.
    private static let instances = NSHashTable<ChatViewController>.weakObjects()

    // MARK: State of Find in Chat (+Search)

    let searchBar = ChatSearchBar()
    /// The messages found while Find in Chat has text (shown instead of the chat's messages).
    var searchResults: [ChatMessage]?
    var searchTask: Task<Void, Never>?

    // MARK: State of the animations (+Animations)

    /// Above the messages (under the compose bar, which isn't in this view): what fades out
    /// after its row is gone, and the read pictures flying to a new message. Rows rebuilt
    /// meanwhile can't cover them here.
    let animationOverlay = PassthroughView()
    /// The rows the last reload showed (by `rowKey`), to tell what's new, and in which chat.
    var shownKeys: Set<String> = []
    var shownThreadID: String?
    /// New rows (by `rowKey`) that zoom in when their cells appear.
    var appearing: Set<String> = []
    /// Until when `appearing` may still zoom in: a row whose cell only appears later (scrolled
    /// to, or made again by a later reload) is no longer arriving.
    var appearingUntil = Date.distantPast
    /// "Sending…", "Sent" and "Not Delivered" as last shown.
    var statusesShown: Set<String> = []
    /// Which message each person's read picture is under (by person ID), as last shown.
    var readerPositionsShown: [String: String] = [:]
    /// People whose picture is flying to its new place (with the flight, so an older flight
    /// landing doesn't show a newer one's picture early). Their picture there stays hidden.
    var flyingReaders: [String: UUID] = [:]
    /// The typing bubble stays a little after typing stops, so a message arriving right after
    /// can take its place.
    var typingLingerUntil: Date?
    var typingLingerTimer: Timer?
    /// The cell animating from typing to the message. Reloads (e.g. the read receipt right
    /// after) get this same cell for its row until it's done; a new cell would cut it short.
    var transitioning: (key: String, cell: MessageCellView, until: Date)?

    // MARK: State of polls (PollViews)

    /// Each poll's bubbles (by message), kept across reloads so changes to them animate (the
    /// table makes new cells on every reload).
    var pollViews: [String: PollBubblesView] = [:]

    // MARK: State of scrolling (+Scrolling)

    var isLoadingOlder = false
    /// Loads in a row (at the top) that brought nothing older, to stop asking by itself.
    var olderLoadsWithoutNews = 0
    /// The chat whose older messages were asked for because the spinner showed without
    /// scrolling (a short chat can't scroll); once per chat shown, so it can't repeat forever.
    var autoLoadedOlder: String?
    /// A message to scroll to and select once it's loaded (from a clicked notification, a
    /// Spotlight result or a Find in Chat result).
    var pendingReveal: String?
    /// The chat whose first page is still loading (openThread). While it is, a reveal stays
    /// pending so the reload that finishes the open scrolls to the message, not to the bottom.
    var openingThread: String?
    /// Older pages loaded while looking for the pending message, and the most to load.
    var revealPagesLoaded = 0
    var revealPageLimit = 40
    /// New messages scroll the chat: it was at the bottom when it was last scrolled. Rows
    /// growing (a picture loading) move the bottom without a scroll, so this is kept, not
    /// measured each time.
    var followsBottom = true
    /// The visible area's size at the last scroll, to tell a resize from a scroll.
    var lastClipSize: NSSize = .zero

    // MARK: State of the message actions (+MessageActions)

    /// The selected messages, shown dimmed until a click lands anywhere else. One by a plain
    /// click; several by Shift-click (a range) or Command-click (toggling one).
    var selectedMessageIDs: Set<String> = []
    /// Where a Shift-click range starts (the last plainly clicked or toggled message).
    var selectionAnchor: String?
    /// The sole selected message, for the actions that only make sense for one (edit, reply).
    var selectedMessageID: String? { selectedMessageIDs.count == 1 ? selectedMessageIDs.first : nil }
    var deselectMonitor: Any?
    /// The typing and selection key handlers, removed when a chat window closes (`removeKeyMonitors`).
    private var keyMonitors: [Any] = []
    /// Edited messages whose earlier versions are shown.
    var expandedEdits: Set<String> = []
    /// Identifies the latest request to open a media viewer from this chat.
    var previewSession: UUID?
    /// Files shown in the system Quick Look panel (non-media attachments).
    var quickLookFiles: [URL] = []

    // MARK: State of the compose bar (+Compose)

    var replyTarget: ChatMessage?
    var isTypingSent = false
    var typingStopTimer: Timer?
    /// What was typed in each chat, kept when switching chats.
    var drafts: [String: NSAttributedString] = [:]
    /// The sent message being edited in the compose field, and what the field held before.
    var editTarget: ChatMessage?
    var draftBeforeEditing: NSAttributedString?

    // MARK: - Setting up

    override func loadView() {
        let root = DropTargetView()
        root.onDrop = { [weak self] pasteboard in
            guard let self, self.threadID != nil else { return false }
            return self.compose.addAttachments(from: pasteboard)
        }
        root.onEndLiveResize = { [weak self] in
            self?.reloadIfBubbleWidthChanged()
        }
        view = root

        let column = NSTableColumn(identifier: .init("message"))
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.usesAutomaticRowHeights = false
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.gridStyleMask = []
        tableView.style = .plain
        tableView.dataSource = self
        tableView.delegate = self

        // Finder-style rubber-band selection, dragged over empty space in the list.
        tableView.hitsMessage = { [weak self] point in
            self?.visibleCells(MessageCellView.self).contains { $0.cell.hitsMessageContent(point) } ?? false
        }
        tableView.messageIDs = { [weak self] rect in self?.messageIDs(coveredBy: rect) ?? [] }
        tableView.currentSelection = { [weak self] in self?.selectedMessageIDs ?? [] }
        tableView.applyMarqueeSelection = { [weak self] ids, anchor in
            self?.setSelection(ids, anchor: anchor)
            self?.focusMessages()
        }
        // The list takes the focus while messages are selected (for their shortcuts), without a ring.
        tableView.focusRingType = .none

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = true

        compose.delegate = self
        setUpRequestBar()

        emptyLabel.font = .systemFont(ofSize: 15, weight: .medium)
        emptyLabel.textColor = .tertiaryLabelColor

        // The compose bar is a split view accessory (see composeAccessory); messages scroll under it.
        // The theme background first, so everything else is on top of it.
        for view in [backgroundView, scrollView, animationOverlay, emptyLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            backgroundView.topAnchor.constraint(equalTo: root.topAnchor),
            backgroundView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            backgroundView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            backgroundView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            animationOverlay.topAnchor.constraint(equalTo: scrollView.topAnchor),
            animationOverlay.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            animationOverlay.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            animationOverlay.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])
        updateEmptyState()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // AppKit changes the appearance on the main thread.
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.threadID != nil else { return }
                // The views take on the new appearance only after this, so the colors the rows
                // resolve now (layer colors, a theme's text colors, map tiles) would be the old
                // mode's: resolve them with the app's new appearance.
                NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
                    self.updateComposeTheme()
                    self.reload()
                }
            }
        }
        store.changes
            .sink { [weak self] change in self?.storeChanged(change) }
            .store(in: &cancellables)

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )

        Self.instances.add(self)
        EncryptedHistoryImporter.shared.onStateChange = { threadID in
            for chat in Self.instances.allObjects where chat.threadID == threadID { chat.setNeedsReload() }
        }

        // No notifications for a chat that's on screen (in the main window or its own).
        Notifier.shared.isThreadVisible = { threadID in
            Self.instances.allObjects.contains { $0.threadID == threadID && $0.isOnScreen }
        }
        // Coming back to the app (its window may have stayed key) or uncovering the window: the
        // chat on screen is read now, and its notifications go.
        NotificationCenter.default.addObserver(
            self, selector: #selector(maybeBecameVisible), name: NSApplication.didBecomeActiveNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(maybeBecameVisible), name: NSWindow.didChangeOcclusionStateNotification, object: nil
        )

        // Typing while no text field is active goes to the compose field. The event is returned,
        // so it's delivered to the field once it's focused (dead keys and input methods work too).
        keyMonitors += [NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.shouldRedirectTyping(event) else { return event }
            self.compose.focus()
            return event
        }].compactMap { $0 }
        // ⌘C, ⌘A, arrows, Esc and Delete act on the selected messages.
        keyMonitors += [NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.handleSelectionKey(event) else { return event }
            return nil
        }].compactMap { $0 }
    }

    /// A chat window closed: its key handlers would otherwise stay installed for good.
    func removeKeyMonitors() {
        keyMonitors.forEach(NSEvent.removeMonitor)
        keyMonitors = []
    }

    private func storeChanged(_ change: ChatStore.Change) {
        guard let threadID else { return }
        switch change {
        case .messages(let id) where id == threadID:
            setNeedsReload()
            markReadIfVisible()
        case .typing(let id) where id == threadID:
            typingChanged()
            reload(keepCells: true)
        case .conversations:
            // A new reaction in this chat (an unseen one is noted in the store).
            if store.unseenReactions[threadID] != nil { markReadIfVisible() }
            // Participant names / read markers or the theme may have changed. Other updates
            // (snippet, activity time, unread) happen constantly while syncing and don't change
            // the chat, so they don't reload it.
            let conversation = store.conversation(threadID)
            let old = lastConversation
            lastConversation = conversation
            let changed = conversation?.participants != old?.participants
                || conversation?.isGroup != old?.isGroup
                || conversation?.isEncrypted != old?.isEncrypted
                || conversation?.supportsEveryoneMention != old?.supportsEveryoneMention
                || conversation?.bubbleColors != old?.bubbleColors
                || conversation?.bubbleColorsDark != old?.bubbleColorsDark
                || conversation?.theme != old?.theme
                || conversation?.quickEmoji != old?.quickEmoji
                || conversation?.requestList != old?.requestList
            if changed {
                updateComposeTheme()
                reload()
            }
        default:
            break
        }
    }

    private func shouldRedirectTyping(_ event: NSEvent) -> Bool {
        // Not in a message request: there's no compose field until it's accepted.
        guard threadID != nil, !composeAccessory.isHidden, let window = view.window, event.window === window,
              window.attachedSheet == nil else { return false }
        if let text = window.firstResponder as? NSTextView, text.isEditable {
            return false
        }
        // ⌘V pastes into the message field too.
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
            return true
        }
        guard modifiers.intersection([.command, .control]).isEmpty else { return false }
        // Printable characters only: no Return, Tab, Esc, Delete, arrows or function keys.
        guard let characters = event.charactersIgnoringModifiers, !characters.isEmpty else { return false }
        return characters.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && !(0xF700...0xF8FF).contains(scalar.value)
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // Reloading re-measures every row, far too slow for each step of a live resize; the
        // bubbles keep their width until the resize ends.
        if !view.inLiveResize {
            reloadIfBubbleWidthChanged()
        }
    }

    /// Bubble widths depend on the chat's width (up to a maximum), so reload when they change.
    private func reloadIfBubbleWidthChanged() {
        let width = bubbleMaxWidth
        guard abs(width - lastBubbleMaxWidth) > 1 else { return }
        lastBubbleMaxWidth = width
        // Defer so we don't re-enter layout from inside viewDidLayout.
        DispatchQueue.main.async { [weak self] in self?.reload() }
    }

    // MARK: - Showing a chat

    func show(threadID: String?) {
        themeRefreshTimer?.invalidate()
        themeRefreshTimer = nil
        if editTarget != nil {
            // Leaving the chat cancels the edit and brings back what was typed before it.
            finishEditing()
        }
        let previous = self.threadID
        if previous != threadID {
            // A poll being made belongs to its chat.
            compose.endPoll()
            pollViews = [:]
        }
        if let previous {
            drafts[previous] = compose.hasContent ? compose.draft : nil
            stopTyping()
        }
        self.threadID = threadID
        autoLoadedOlder = nil
        if let previous, previous != threadID {
            // A queued recent-page refresh is no longer needed for the chat we left.
            EncryptedHistoryImporter.shared.chatLeft(previous)
        }
        // Find in Chat and a lingering typing bubble belong to the chat they were in.
        resetSearch()
        endTypingLinger()
        selectMessage(nil)
        pendingReveal = nil
        lastConversation = threadID.flatMap { store.conversation($0) }
        updateComposeTheme()
        replyTarget = nil
        compose.hideReply()
        if let draft = threadID.flatMap({ drafts[$0] }) {
            compose.draft = draft
        } else {
            compose.text = ""
        }
        updateEmptyState()
        reload(scrollToBottom: true)
        guard let threadID else { return }
        let encrypted = store.conversation(threadID)?.isEncrypted == true
        // A chat whose theme arrived only as a sampled color: its row brings the theme's ID,
        // and with it the catalog's real gradient stops.
        if !encrypted, (store.conversation(threadID)?.bubbleColors?.count ?? 0) < 2 {
            store.refreshTheme(threadID)
        }
        // Refresh native theme metadata if another device changes it while the chat stays open.
        themeRefreshTimer = Timer.scheduledTimer(withTimeInterval: 10 * 60, repeats: true) { [weak self] _ in
            guard let self, self.threadID == threadID else { return }
            Task { await ThemeReader.shared.refresh(threadID: threadID) }
        }
        store.clearMarkedUnread(threadID)
        Notifier.shared.clear(threadID: threadID)
        compose.focus()
        if encrypted {
            // Queued at once (the Activity window shows it), even while another chat is being
            // read; and before the first page, which then doesn't fetch the server's history
            // (the unencrypted past) ahead of the latest messages.
            EncryptedHistoryImporter.shared.importHistory(threadID: threadID)
        } else {
            Task { await ThemeReader.shared.refresh(threadID: threadID) }
        }
        openingThread = threadID
        Task {
            await store.openThread(threadID)
            if self.threadID == threadID {
                openingThread = nil
                // A pending reveal (e.g. from Spotlight) scrolls to its message instead.
                reload(scrollToBottom: pendingReveal == nil)
                markReadIfVisible()
            }
            if encrypted { await ThemeReader.shared.refresh(threadID: threadID) }
        }
    }

    /// The compose button shows the chat's quick reaction, tinted with its theme color (a
    /// gradient's lower color, which is the one next to the compose bar).
    private func updateComposeTheme() {
        backgroundView.configure(theme: lastConversation?.theme, threadID: threadID)
        compose.setQuickReaction(lastConversation?.quickEmoji, tint: BubbleColors.theme(lastConversation?.bubbleColors, dark: lastConversation?.bubbleColorsDark).last)
        updateMentionCandidates()
        updateRequestBar()
    }

    /// Group chats can offer @everyone when the core supports it. Individual tags are sent in
    /// unencrypted groups.
    private func updateMentionCandidates() {
        guard let conversation = lastConversation, conversation.isGroup else {
            compose.mentionCandidates = []
            return
        }
        let selfID = store.selfID(in: conversation.id)
        let people = conversation.isEncrypted ? [] : conversation.participants
            .filter { $0.id != selfID && !$0.name.isEmpty }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { MentionCandidate(id: $0.id, name: $0.name, avatarURL: $0.avatarURL) }
        compose.mentionCandidates = conversation.supportsEveryoneMention == true ? [.everyone] + people : people
    }

    /// The chat is in front of the user, who is there: shown, and the computer isn't idle (a
    /// chat left open on an unattended Mac isn't being read).
    var isOnScreen: Bool {
        isShown && !Self.isUserIdle
    }

    /// Its window is the active app's key window, and showing.
    private var isShown: Bool {
        guard threadID != nil, let window = view.window else { return false }
        return NSApp.isActive && window.isKeyWindow && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    /// No keyboard, mouse or trackpad input for this long: the user is away.
    private static let idleAfter: TimeInterval = 5 * 60

    private static var isUserIdle: Bool {
        let anyInput = CGEventType(rawValue: ~0) ?? .mouseMoved
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) > idleAfter
    }

    @objc private func maybeBecameVisible(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window !== view.window { return }
        readIfOnScreen()
    }

    /// The chat is read now, and its notifications go.
    private func readIfOnScreen() {
        guard isOnScreen, let threadID else { return }
        markReadIfVisible()
        Notifier.shared.clear(threadID: threadID)
    }

    func markReadIfVisible() {
        guard let threadID, isShown else { return }
        guard !Self.isUserIdle else {
            readWhenUserReturns()
            return
        }
        // Its new reactions are seen too (they count in the Dock badge); marked unread, only here.
        guard !store.markedUnread.contains(threadID) else {
            store.clearUnseenReactions(threadID)
            return
        }
        guard let conversation = store.conversation(threadID), store.isUnread(conversation) else { return }
        store.markRead(threadID)
    }

    /// The chat on screen while the user is away: read once there's input again (and it's
    /// still on screen).
    private func readWhenUserReturns() {
        guard idleTimer == nil else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, !Self.isUserIdle else {
                    if self == nil { timer.invalidate() }
                    return
                }
                timer.invalidate()
                self.idleTimer = nil
                self.readIfOnScreen()
            }
        }
    }

    private func updateEmptyState() {
        emptyLabel.isHidden = threadID != nil
        scrollView.isHidden = threadID == nil
        // The compose bar, or a request's bar (none without a chat).
        updateRequestBar()
        if threadID == nil { searchAccessory.isHidden = true }
    }

    /// The compose bar, at the bottom of the chat's split view item; messages scroll under it
    /// with a soft edge, like Messages. A message request shows its Block / Delete / Accept bar
    /// there instead.
    lazy var composeAccessory: SplitAccessory = SplitAccessory(compose)

    /// In a message request, instead of the compose bar: Block / Delete / Accept (+Requests).
    lazy var requestAccessory: SplitAccessory = {
        let accessory = SplitAccessory(requestBar)
        accessory.isHidden = true
        return accessory
    }()

    /// Find in Chat's bar, at the top of the chat's split view item (hidden until used).
    lazy var searchAccessory: SplitAccessory = {
        searchBar.onChange = { [weak self] text in self?.searchChanged(text) }
        searchBar.onClose = { [weak self] in self?.endSearch() }
        let accessory = SplitAccessory(searchBar)
        accessory.isHidden = true
        return accessory
    }()

    // MARK: - Rows

    var bubbleMaxWidth: CGFloat {
        min(520, max(220, scrollView.contentSize.width * 0.68))
    }

    /// Messages from the same person less than this far apart form a run (one name, one picture).
    private static let runGap: Int64 = 5 * 60 * 1000
    /// A gap this long starts a new section, under its time.
    private static let sectionGap: Int64 = 60 * 60 * 1000

    /// Messenger's notice where a chat became end-to-end encrypted.
    private static let encryptionNotice = "🔒 New messages and calls are secured with end-to-end encryption. Only people in this chat can read, listen to or share them."

    private func buildRows() -> [Row] {
        guard let threadID, let conversation = store.conversation(threadID) else { return [] }
        // Find in Chat shows only what it found: each result alone, under its exact time (the
        // result count is in the search bar).
        if let searchResults {
            return searchResults.flatMap { message in
                [.separator(Formatters.exact(message.date)),
                 messageRow(message, in: conversation, continuesPrevious: false, continuesToNext: false)]
            }
        }

        let messages = store.messages(in: threadID)
        let seenAt = Self.readPositions(in: messages, of: conversation, selfID: store.selfID(in: conversation.id))
        var result: [Row] = []
        if EncryptedHistoryImporter.shared.isPending(threadID) {
            // Queued or loading an encrypted HTTP history page.
            result.append(.loading)
        } else if conversation.isRequest {
            // No restore prompt or older history: a request is what Messenger sent with it.
        } else if conversation.isEncrypted && (messages.isEmpty || EncryptedHistoryImporter.shared.needsRestore.contains(threadID)) {
            result.append(.restore)
        } else if !messages.isEmpty && (store.hasOlderMessages(threadID) || EncryptedHistoryImporter.shared.hasEarlier(threadID)) {
            // Scrolling up to it loads them (scrolled()).
            result.append(.loading)
        }

        // Each poll's latest change (system messages about a poll, other than where it was made).
        var latestPollChanges: [String: String] = [:]
        for message in messages where message.isSystem {
            if let poll = message.attachments.compactMap(\.poll).first, poll.options.isEmpty {
                latestPollChanges[poll.id] = message.id
            }
        }
        // A chat that became end-to-end encrypted keeps its earlier, unencrypted messages (their
        // IDs are Messenger's "mid." ones); Messenger notes the switch after the last of them.
        let lastUnencrypted = conversation.isEncrypted ? messages.lastIndex { $0.id.hasPrefix("mid.") } : nil
        for (index, message) in messages.enumerated() {
            defer {
                if index == lastUnencrypted {
                    result.append(.caption(Self.encryptionNotice, .center))
                }
            }
            // Of a poll's changes ("… voted for …"), only the latest shows, like on Messenger's web app.
            if message.isSystem, let poll = message.attachments.compactMap(\.poll).first, poll.options.isEmpty,
               latestPollChanges[poll.id] != message.id {
                continue
            }
            let previous = index > 0 ? messages[index - 1] : nil
            let next = index + 1 < messages.count ? messages[index + 1] : nil
            let startsSection = previous.map { message.timestamp - $0.timestamp > Self.sectionGap } ?? true
            if startsSection {
                result.append(.separator(Formatters.separator(message.date)))
            }
            if message.isSystem {
                let polls = message.attachments.compactMap(\.poll)
                result.append(.caption(message.text, .center))
                // "… created a poll": the poll under it.
                if let poll = polls.first(where: { !$0.options.isEmpty }) {
                    result.append(.pollCard(message, poll))
                }
                continue
            }
            result.append(messageRow(
                message, in: conversation,
                continuesPrevious: !startsSection && previous.map { Self.inSameRun($0, message) } ?? false,
                continuesToNext: next.map { Self.inSameRun(message, $0) } ?? false,
                isSetApart: Self.showsQuote(message) || previous.map(Self.showsQuote) ?? false
            ))
            if let readers = seenAt[message.id] {
                result.append(.readers(readers))
            }
        }

        if let status = Self.statusRow(for: messages, seenAt: seenAt) {
            result.append(status)
        }
        if conversation.isRequest {
            result.append(.caption(requestInfo(for: conversation), .center))
        }
        if !(store.typing[threadID]?.isEmpty ?? true) || isTypingLingering {
            result.append(.typing)
        }
        return result
    }

    private func messageRow(_ message: ChatMessage, in conversation: Conversation, continuesPrevious: Bool, continuesToNext: Bool,
                            isSetApart: Bool = false) -> Row {
        var layout = MessageCellView.Layout()
        layout.maxWidth = bubbleMaxWidth
        layout.isFirstInGroup = !continuesPrevious
        layout.isSetApart = isSetApart
        let both = BubbleColors.pair(conversation.bubbleColors, conversation.bubbleColorsDark)
        layout.outgoingColors = both.light
        layout.outgoingColorsDark = both.dark
        if let theme = conversation.theme {
            layout.incomingColors = BubbleColors.colors(theme.light.incomingColors)
            layout.incomingColorsDark = BubbleColors.colors(theme.dark.incomingColors)
            layout.incomingTextColor = theme.light.incomingTextColor.flatMap { BubbleColors.color($0) }
            layout.incomingTextColorDark = theme.dark.incomingTextColor.flatMap { BubbleColors.color($0) }
        }
        layout.showsEditHistory = expandedEdits.contains(message.id)
        if conversation.isGroup && !message.isFromMe {
            let participant = store.participant(message.senderID, in: conversation.id)
            layout.senderName = participant?.name ?? "Unknown"
            layout.senderRealName = participant?.realName
            layout.avatarURL = participant?.avatarURL
            layout.showSenderName = !continuesPrevious
            layout.reserveAvatarSpace = true
            layout.showAvatar = !continuesToNext
        }
        return .message(message, layout)
    }

    /// Whether the message shows the one it replies to above it.
    private static func showsQuote(_ message: ChatMessage) -> Bool {
        message.replyTo != nil && !message.isUnsent
    }

    private static func inSameRun(_ earlier: ChatMessage, _ later: ChatMessage) -> Bool {
        !earlier.isSystem && !later.isSystem && earlier.senderID == later.senderID
            && later.timestamp - earlier.timestamp < runGap
    }

    /// The status under your message when it's the chat's last: "Sending…", "Not Delivered",
    /// or "Sent" until someone has seen it (then their picture under it says so).
    private static func statusRow(for messages: [ChatMessage], seenAt: [String: [Participant]]) -> Row? {
        guard let last = messages.last(where: { !$0.isSystem }), last.isFromMe, last.id == messages.last?.id else { return nil }
        switch last.status {
        case .pending: return .caption("Sending…", .trailing)
        case .failed: return .notDelivered(last)
        default: return seenAt[last.id] == nil ? .caption("Sent", .trailing) : nil
        }
    }

    /// Each other person's read position: the last loaded message they've seen (by their read
    /// watermark), by message ID. Not one they sent themselves: that they've seen their own
    /// message says nothing (and someone who wrote last has read everything before).
    private static func readPositions(in messages: [ChatMessage], of conversation: Conversation, selfID: String?) -> [String: [Participant]] {
        let candidates = messages.filter { !$0.isSystem && $0.status != .pending && $0.status != .failed }
        guard !candidates.isEmpty else { return [:] }
        var positions: [String: [Participant]] = [:]
        for participant in conversation.participants where participant.id != selfID {
            // Sending a message means having read everything up to it, even when the read
            // watermark (stale, or not synced yet) is older.
            let ownLast = candidates.last { $0.senderID == participant.id }?.timestamp ?? 0
            let watermark = max(participant.readWatermark ?? 0, ownLast)
            guard watermark > 0 else { continue }
            // The last message at or before the watermark (the messages are in time order).
            var low = 0, high = candidates.count
            while low < high {
                let mid = (low + high) / 2
                if candidates[mid].timestamp <= watermark { low = mid + 1 } else { high = mid }
            }
            guard low > 0 else { continue }
            let seen = candidates[low - 1]
            guard seen.senderID != participant.id else { continue }
            positions[seen.id, default: []].append(participant)
        }
        return positions
    }

    /// The row showing the message, if it's loaded.
    func rowIndex(ofMessage id: String) -> Int? {
        rows.firstIndex {
            if case .message(let message, _) = $0 { return message.id == id }
            return false
        }
    }

    /// The rows on screen (within the rows there are, also in the middle of a reload).
    var visibleRowIndices: Range<Int> {
        let range = tableView.rows(in: tableView.visibleRect)
        let upper = min(range.upperBound, rows.count)
        return min(range.lowerBound, upper)..<upper
    }

    /// The cells of one kind on screen, with their rows.
    func visibleCells<Cell: NSView>(_ type: Cell.Type) -> [(row: Int, cell: Cell)] {
        visibleRowIndices.compactMap { row in
            (tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? Cell).map { (row, $0) }
        }
    }

    // MARK: - Reloading

    /// The chat's messages changed: reloads once for all the changes coming together, on the next
    /// run loop pass. While its history is loading (a page of messages, then the loader's
    /// state, many times a second), at most every 0.3 seconds: each reload rebuilds every row,
    /// which kept the app busy for seconds on slower Macs.
    func setNeedsReload() {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        let loadingHistory = threadID.map { EncryptedHistoryImporter.shared.isPending($0) } ?? false
        let delay = loadingHistory ? max(0, Self.historyReloadInterval - Date().timeIntervalSince(lastReload)) : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.reloadScheduled else { return }
            self.reload(keepCells: true)
        }
    }

    private static let historyReloadInterval: TimeInterval = 0.3

    /// Rebuilds the rows from the store and shows them. What was on screen stays put (or, at
    /// the bottom, the chat stays at the bottom), and what changed animates: new messages zoom
    /// in, rows that moved glide, statuses fade, read pictures fly to their new message, and a
    /// message replacing the typing bubble grows out of it.
    /// `keepCells`: only the rows changed (messages, typing, read pictures), not what the cells
    /// show around them (names, theme, appearance), so rows that stayed the same keep their cells.
    func reload(scrollToBottom forceBottom: Bool = false, keepCells: Bool = false) {
        reloadScheduled = false
        lastReload = Date()
        let wasAtBottom = followsBottom
        let anchor = forceBottom || wasAtBottom ? nil : scrollAnchor()

        // Heights depend on the bubble width; old messages' heights are kept (also across chats).
        if rowHeightsWidth != bubbleMaxWidth || rowHeights.count > 20_000 {
            rowHeights.removeAll()
            rowHeightsWidth = bubbleMaxWidth
        }
        // Where the read pictures and the rows are now, to animate the ones that move.
        let readerFramesBefore = readerFramesOnScreen()
        let rowsBefore = rowPositionsOnScreen()
        let statusesBefore = statusSnapshots()
        var newRows = buildRows()
        let sameChat = shownThreadID == threadID
        // New messages (or the typing indicator) at the bottom of the chat being read animate in.
        var fresh = anchor == nil ? Self.appended(newRows, after: shownKeys, sameChat: sameChat) : []
        // A message arriving while the typing bubble showed: the bubble turns into it. (Typing
        // may have stopped before or with the message; the updates come in either order.)
        var arrivedFromTyping: (index: Int, row: Row)?
        if sameChat, shownKeys.contains(Self.typingKey), typingCellOnScreen() != nil,
           let arrived = newRows.last(where: { Self.isIncoming($0, in: fresh) }),
           let key = Self.rowKey(arrived) {
            endTypingLinger()
            newRows = buildRows()
            fresh.remove(Self.typingKey)
            fresh.remove(key)
            if let index = newRows.firstIndex(where: { Self.rowKey($0) == key }) {
                arrivedFromTyping = (index, newRows[index])
                // First the chat around it, with the typing bubble still in the message's place
                // (the typing cell is unique, so it's the same cell after the reload).
                newRows[index] = .typing
            }
        }
        if !sameChat || Date() > appearingUntil { appearing = [] }
        // The message replacing the typing bubble is shown (its row is the typing bubble only
        // until the transition below); otherwise the next reload takes it for a new arrival.
        var shownRows = newRows
        if let arrived = arrivedFromTyping { shownRows[arrived.index] = arrived.row }
        let shown = Set(shownRows.compactMap { Self.rowKey($0) })
        // Earlier reloads' new rows keep their animation until their cells appear (a reload can
        // follow before the animated scroll brings them on screen), for a moment.
        appearing = appearing.intersection(shown).union(fresh)
        if !fresh.isEmpty { appearingUntil = Date().addingTimeInterval(1) }
        shownKeys = shown
        shownThreadID = threadID
        let reactionsBefore = sameChat ? Self.reactions(in: rows) : [:]
        let oldRows = rows
        rows = newRows
        if sameChat, keepCells {
            updateRows(from: oldRows)
        } else {
            tableView.reloadData()
        }
        tableView.layoutSubtreeIfNeeded()
        if let arrived = arrivedFromTyping {
            finishTypingTransition(at: arrived.index, into: arrived.row)
        }
        let positions = Self.readerPositions(in: rows)
        // Moved to another message, or newly shown (e.g. replacing "Sent").
        let moved = Set(positions.compactMap { reader, messageID in
            readerPositionsShown[reader] != messageID ? reader : nil
        })
        readerPositionsShown = positions
        let statuses = Set(Self.statusKeys(in: rows).values)

        if let anchor {
            // Keep the same messages on screen (e.g. when older ones are added above).
            restore(anchor)
        } else if forceBottom || wasAtBottom {
            // At once: the rows glide from where they were instead (below).
            scrollToBottom()
        }
        // On screen positions are final now: rows glide, a gone status fades where it was.
        if sameChat {
            slideMovedRows(from: rowsBefore)
            fadeStatuses(appeared: statuses.subtracting(statusesShown), gone: statusesBefore.filter { !statuses.contains($0.key) })
        }
        statusesShown = statuses
        revealPendingMessage()
        alignGradients()
        if sameChat, !moved.isEmpty {
            slideReaders(moved, from: readerFramesBefore)
        }
        if sameChat {
            animateAddedReactions(since: reactionsBefore)
        }
        // The spinner at the top is on screen without scrolling (the chat is short): no scroll
        // will ask for what's older, so it's asked for now.
        let importer = EncryptedHistoryImporter.shared
        if case .loading = rows.first, let threadID, autoLoadedOlder != threadID, !importer.isPending(threadID),
           scrollView.contentView.bounds.minY < 200 {
            if store.reachedHistoryStart(threadID), importer.hasEarlier(threadID) {
                autoLoadedOlder = threadID
                importer.loadEarlier(threadID: threadID)
            } else if !isLoadingOlder {
                autoLoadedOlder = threadID
                DispatchQueue.main.async { [weak self] in self?.scrolled() }
            }
        }
    }

    /// Takes the table from `old` to the current rows in place. reloadData makes new cells for
    /// every row on screen (AppKit doesn't reuse them within the reload), a pause of a few hundred
    /// ms each time an older page arrives while scrolling back. Here rows that stayed keep their
    /// cells, changed ones get new cells, and the rest are inserted or removed.
    private func updateRows(from old: [Row]) {
        let oldKeys = Self.slideKeys(in: old)
        let newKeys = Self.slideKeys(in: rows)
        let oldList = old.indices.compactMap { oldKeys[$0] }
        let newList = rows.indices.compactMap { newKeys[$0] }
        // Every row has a key; if one didn't, it couldn't be matched.
        guard oldList.count == old.count, newList.count == rows.count else {
            tableView.reloadData()
            return
        }
        var removed = IndexSet()
        var inserted = IndexSet()
        for change in newList.difference(from: oldList) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        // The rows that stayed, in order: the ones whose content changed get new cells.
        var changed = IndexSet()
        var oldIndex = 0
        for newIndex in rows.indices where !inserted.contains(newIndex) {
            while removed.contains(oldIndex) { oldIndex += 1 }
            if old[oldIndex] != rows[newIndex] { changed.insert(newIndex) }
            oldIndex += 1
        }
        guard !removed.isEmpty || !inserted.isEmpty || !changed.isEmpty else { return }
        // At once: the rows that moved glide afterwards (slideMovedRows).
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            tableView.beginUpdates()
            tableView.removeRows(at: removed, withAnimation: [])
            tableView.insertRows(at: inserted, withAnimation: [])
            tableView.endUpdates()
            if !changed.isEmpty {
                tableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
                tableView.noteHeightOfRows(withIndexesChanged: changed)
            }
        }
    }

    /// The reactions on each message shown (who and which emoji), by message ID.
    private static func reactions(in rows: [Row]) -> [String: Set<String>] {
        var reactions: [String: Set<String>] = [:]
        for case let .message(message, _) in rows {
            reactions[message.id] = reactionKeys(message)
        }
        return reactions
    }

    /// A reaction is the same one when its time changes (the server's is more precise than the
    /// one stored when it arrived), so it doesn't bounce again.
    private static func reactionKeys(_ message: ChatMessage) -> Set<String> {
        Set(message.reactions.map { "\($0.senderID) \($0.emoji)" })
    }

    /// Messages on screen that got a reaction since `before`: their badge pops in, or bounces.
    private func animateAddedReactions(since before: [String: Set<String>]) {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return }
        for row in visible.location..<NSMaxRange(visible) {
            guard case let .message(message, _) = rows[row],
                  let old = before[message.id],
                  !Self.reactionKeys(message).isSubset(of: old),
                  let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? MessageCellView
            else { continue }
            cell.animateReactionAdded(badgeWasShown: !old.isEmpty)
        }
    }
}

// MARK: - NSTableViewDataSource, NSTableViewDelegate

extension ChatViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        // Configured in the app's appearance: the cells set layer colors (CGColors, which don't
        // follow it), and a row can be made outside a drawing pass, where the current appearance
        // can still be the one before a light/dark switch.
        var view: NSView?
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            view = cell(for: rows[row], sizing: false)
        }
        return view
    }

    /// Every row is measured up front (and cached), so the chat's height is exact and scrolling
    /// back doesn't jump as rows get measured (as with automatic row heights).
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if let height = rowHeights[rows[row]] { return height }
        let cell = cell(for: rows[row], sizing: true)
        let width = cell.widthAnchor.constraint(equalToConstant: max(tableView.bounds.width, scrollView.contentSize.width))
        width.isActive = true
        let height = max(1, cell.fittingSize.height.rounded(.up))
        width.isActive = false
        rowHeights[rows[row]] = height
        return height
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        false
    }

    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        animateIfArriving(rowView, at: row)
    }

    /// A configured cell for the row: reused from the table, or for measuring, one kept for that.
    private func cell(for row: Row, sizing: Bool) -> NSView {
        switch row {
        case .separator(let text):
            let cell = reuse("Caption", sizing: sizing) { CaptionCellView() }
            cell.configure(text, maxWidth: bubbleMaxWidth)
            cell.onClick = nil
            return cell
        case .caption(let text, let placement):
            let cell = reuse("Caption", sizing: sizing) { CaptionCellView() }
            cell.configure(text, placement: placement, maxWidth: bubbleMaxWidth)
            cell.onClick = nil
            return cell
        case .pollCard(let message, let poll):
            let cell = reuse("PollCard", sizing: sizing) { PollCardCellView() }
            let theme = BubbleColors.theme(store.conversation(message.threadID)?.bubbleColors, dark: store.conversation(message.threadID)?.bubbleColorsDark)
            let color = message.isFromMe ? theme.first ?? BubbleColors.outgoing : BubbleColors.incoming
            let bubbles: PollBubblesView
            if !sizing, let shown = pollViews[message.id], shown.fits(outgoing: message.isFromMe, maxWidth: bubbleMaxWidth, questionColor: color) {
                shown.update(poll, animated: true)
                bubbles = shown
            } else {
                bubbles = PollBubblesView(poll: poll, outgoing: message.isFromMe, maxWidth: bubbleMaxWidth, questionColor: color)
                if !sizing { pollViews[message.id] = bubbles }
            }
            // You as the chat's members list has you (with your picture; the account may not have it).
            bubbles.me = store.account(in: message.threadID).map { account in
                store.conversation(message.threadID)?.participants.first { $0.id == account.id }
                    ?? Participant(id: account.id, name: account.name, avatarURL: account.avatarURL)
            }
            bubbles.onVote = { [weak self, weak bubbles] selected in
                guard let self, let bubbles else { return }
                self.sendPollVote(selected, in: poll, threadID: message.threadID, from: bubbles)
            }
            bubbles.onAddChoice = { [weak self] in self?.compose.startAddingChoices(to: poll) }
            cell.host(bubbles, outgoing: message.isFromMe)
            return cell
        case .notDelivered(let message):
            let cell = reuse("Caption", sizing: sizing) { CaptionCellView() }
            cell.configure("Not Delivered", placement: .trailing, color: .systemRed, maxWidth: bubbleMaxWidth)
            cell.onClick = { [weak self] in self?.messageCellDidClickFailure(message) }
            return cell
        case .restore:
            let cell = reuse("Restore", sizing: sizing) { RestoreCellView() }
            cell.configure(maxWidth: bubbleMaxWidth)
            return cell
        case .loading:
            return reuse("Loading", sizing: sizing) { LoadingCellView() }
        case .message(let message, let layout):
            let cell = (sizing ? nil : transitioningCell(for: row)) ?? reuse("Message", sizing: sizing) { MessageCellView() }
            cell.delegate = self
            cell.configure(message, layout: layout, store: store)
            let selected = !sizing && selectedMessageIDs.contains(message.id)
            cell.isMessageSelected = selected
            cell.setTextSelectable(selected && selectedMessageIDs.count == 1)
            return cell
        case .readers(let readers):
            let cell = reuse("Readers", sizing: sizing) { ReadersCellView() }
            cell.configure(readers, hiding: sizing ? [] : Set(flyingReaders.keys))
            return cell
        case .typing:
            // A message cell in its typing state, under its own identifier: there's one typing
            // row, so it's the same cell across reloads and can turn into the message.
            let cell = reuse("TypingMessage", sizing: sizing) { MessageCellView() }
            var layout = MessageCellView.Layout()
            layout.maxWidth = bubbleMaxWidth
            let conversation = threadID.flatMap { store.conversation($0) }
            layout.reserveAvatarSpace = conversation?.isGroup ?? false
            // In a group, show who's typing.
            var typers: [Participant] = []
            if let threadID, conversation?.isGroup == true {
                typers = (store.typing[threadID] ?? []).sorted().compactMap { store.participant($0, in: threadID) }
            }
            cell.configureTyping(layout: layout, typers: typers)
            return cell
        }
    }

    private func reuse<T: NSView>(_ identifier: String, sizing: Bool, _ make: () -> T) -> T {
        if sizing {
            if let cell = sizingCells[identifier] as? T { return cell }
            let cell = make()
            sizingCells[identifier] = cell
            return cell
        }
        let id = NSUserInterfaceItemIdentifier(identifier)
        if let view = tableView.makeView(withIdentifier: id, owner: self) as? T {
            return view
        }
        let view = make()
        view.identifier = id
        return view
    }
}
