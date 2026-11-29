import AppKit

// MARK: - Scrolling

extension ChatViewController {
    /// Where the visible area starts with the last row just above the compose bar, which
    /// overlaps the bottom (content inset).
    var bottomOriginY: CGFloat {
        let insets = scrollView.contentInsets
        return max(-insets.top, tableView.bounds.height + insets.bottom - scrollView.contentView.bounds.height)
    }

    /// Within 20 pt of the bottom.
    var isScrolledToBottom: Bool {
        scrollView.contentView.bounds.minY >= bottomOriginY - 20
    }

    /// A scroll decides whether new messages scroll the chat; a resize (of the window) keeps
    /// it at the bottom if they did.
    func updateFollowsBottom() {
        let size = scrollView.contentView.bounds.size
        if size != lastClipSize {
            lastClipSize = size
            if followsBottom, !isScrolledToBottom { scrollToBottom() }
        } else {
            followsBottom = isScrolledToBottom
        }
    }

    /// The first message on screen and how far its top is from the top of the visible area.
    struct ScrollAnchor {
        let messageID: String
        let offset: CGFloat
    }

    /// With `changedRow`, the first message below that row (so a row growing at the top of the
    /// screen pushes what's above it up, instead of what's below it down).
    func scrollAnchor(below changedRow: Int? = nil) -> ScrollAnchor? {
        let visible = scrollView.contentView.bounds
        let range = tableView.rows(in: visible)
        let start = max(range.lowerBound, changedRow.map { $0 + 1 } ?? 0)
        guard start < range.upperBound else { return nil }
        for row in start..<range.upperBound where rows.indices.contains(row) {
            if case .message(let message, _) = rows[row] {
                return ScrollAnchor(messageID: message.id, offset: tableView.rect(ofRow: row).minY - visible.minY)
            }
        }
        return nil
    }

    /// Scrolls so the anchor message is back where it was on screen.
    func restore(_ anchor: ScrollAnchor) {
        guard let row = rowIndex(ofMessage: anchor.messageID) else { return }
        let y = tableView.rect(ofRow: row).minY - anchor.offset
        guard abs(y - scrollView.contentView.bounds.minY) > 0.5 else { return }
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// At once; changes at the bottom look smooth because the rows glide (slideMovedRows). Set
    /// exactly (not scrollRowToVisible): when the chat got shorter, the clip view would only
    /// catch up a moment later, a jump in the middle of the animations.
    func scrollToBottom() {
        guard !rows.isEmpty else { return }
        let clip = scrollView.contentView
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: bottomOriginY))
        scrollView.reflectScrolledClipView(clip)
        followsBottom = true
    }

    /// Gradient themes span the visible chat, so visible bubbles are realigned as it scrolls.
    func alignGradients() {
        guard (lastConversation?.bubbleColors?.count ?? 0) > 1 else { return }
        for (_, cell) in visibleCells(MessageCellView.self) {
            cell.alignGradient(to: scrollView.contentView)
        }
    }

    @objc func didLiveScroll() {
        guard let threadID, searchResults == nil, scrollView.contentView.bounds.minY < 200 else { return }
        requestOlderHistoryFromScroll(threadID: threadID)
    }

    private func requestOlderHistoryFromScroll(threadID: String) {
        requestWebHistory(threadID: threadID)
        if lastConversation?.isRequest != true {
            WebHistoryImporter.shared.loadEarlier(threadID: threadID, followingUserScroll: true)
        }
    }

    /// Near the top, older messages are loaded (from the store, or Messenger's history).
    @objc func scrolled() {
        updateFollowsBottom()
        alignGradients()
        guard let threadID, openingThread == nil, !isLoadingOlder, searchResults == nil,
              scrollView.contentView.bounds.minY < 200, !rows.isEmpty else { return }
        // An encrypted chat goes back through the web app's history first (the server only has
        // its unencrypted past, older than all of it).
        let importer = WebHistoryImporter.shared
        let shouldLoadLocal = !store.reachedHistoryStart(threadID)
        isLoadingOlder = shouldLoadLocal
        if requestsWebHistory, lastConversation?.isEncrypted == true, importer.hasEarlier(threadID) {
            importer.loadEarlier(threadID: threadID)
        }
        guard shouldLoadLocal else { return }
        let count = store.messages(in: threadID).count
        Task {
            let started = await store.loadOlderMessages(threadID)
            if self.threadID == threadID, requestsWebHistory, !started, store.reachedHistoryStart(threadID) {
                // An encrypted chat's older messages may be on the web app only.
                WebHistoryImporter.shared.loadEarlier(threadID: threadID)
            }
            // A stored page is already available. Give server backfill a moment to arrive
            // before asking again only when the request hasn't added any messages yet.
            if !started || store.messages(in: threadID).count <= count {
                try? await Task.sleep(for: .seconds(started ? 1 : 3))
            }
            isLoadingOlder = false
            guard self.threadID == threadID else { return }
            olderLoadsWithoutNews = store.messages(in: threadID).count > count ? 0 : olderLoadsWithoutNews + 1
            // Still at the top (the spinner showing): go on without a scroll, until it's clear
            // nothing more comes (the next ask learns there's no more and the spinner goes).
            if started, olderLoadsWithoutNews < 3 {
                // Apply the new rows and their scroll anchor before deciding if we're still at the top.
                DispatchQueue.main.async { [weak self] in
                    guard self?.threadID == threadID else { return }
                    self?.scrolled()
                }
            }
        }
    }

    // MARK: - Revealing a message

    /// Scrolls to the message and selects it, loading older pages until it shows up.
    /// `stored`: the message is known to be in the database (a search result), so earlier pages
    /// are loaded until it shows up, even if the chat had seemed to have no more history (the
    /// search may have fetched more since).
    func reveal(messageID: String, stored: Bool = false) {
        pendingReveal = messageID
        revealPagesLoaded = 0
        revealPageLimit = stored ? 1000 : 40
        if stored, let threadID {
            store.resetHistoryEnd(threadID)
        }
        revealPendingMessage()
    }

    func revealPendingMessage() {
        guard let id = pendingReveal else { return }
        guard let row = rowIndex(ofMessage: id) else {
            // An older message (e.g. from Spotlight): load earlier pages until it shows up.
            guard let threadID, !store.messages(in: threadID).isEmpty, revealPagesLoaded < revealPageLimit else { return }
            revealPagesLoaded += 1
            Task { await store.loadOlderMessages(threadID) }
            return
        }
        // While the chat's first page is still loading, keep it pending: the reload that
        // finishes the open scrolls to the message once more, over its final row positions.
        if openingThread == nil { pendingReveal = nil }
        // In the middle of the view between the toolbar and the compose bar (content insets,
        // both overlap the messages), with the messages around it. The newest one goes above
        // the compose bar, at the bottom, so new messages scroll the chat again.
        let rect = tableView.rect(ofRow: row)
        let visible = scrollView.contentView.bounds
        let insets = scrollView.contentInsets
        let centered = rect.midY - (visible.height + insets.top - insets.bottom) / 2
        let y = min(max(-insets.top, centered), bottomOriginY)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.3
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true
            scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: y))
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
        })
        selectMessage(id)
    }

    // MARK: - Scroll keys

    enum ScrollKey {
        case pageUp, pageDown, home, end

        /// The key pressed without modifiers, if it's one of these.
        init?(_ event: NSEvent) {
            guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  let character = event.charactersIgnoringModifiers?.unicodeScalars.first else { return nil }
            switch Int(character.value) {
            case NSPageUpFunctionKey: self = .pageUp
            case NSPageDownFunctionKey: self = .pageDown
            case NSHomeFunctionKey: self = .home
            case NSEndFunctionKey: self = .end
            default: return nil
            }
        }
    }

    /// Page Up/Down, Home and End scroll the messages wherever the focus is (also in the
    /// message field). Returns whether the key was one of them.
    func handleScrollKey(_ event: NSEvent) -> Bool {
        guard let key = ScrollKey(event), threadID != nil else { return false }
        scroll(key)
        return true
    }

    func scroll(_ key: ScrollKey) {
        guard threadID != nil, !rows.isEmpty else { return }
        let clip = scrollView.contentView
        let insets = clip.contentInsets
        let page = max(clip.bounds.height - insets.top - insets.bottom - 40, 40)
        var origin = clip.bounds.origin
        switch key {
        case .pageUp: origin.y -= page
        case .pageDown: origin.y += page
        case .home: origin.y = -insets.top
        case .end: origin.y = tableView.frame.height - clip.bounds.height + insets.bottom
        }
        let target = clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin
        if (key == .pageUp || key == .home), target.y < 200, searchResults == nil, let threadID {
            requestOlderHistoryFromScroll(threadID: threadID)
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            clip.animator().setBoundsOrigin(target)
        }
        scrollView.reflectScrolledClipView(clip)
        // Overlay scrollers only appear by themselves for trackpad and mouse scrolling.
        scrollView.flashScrollers()
    }
}
