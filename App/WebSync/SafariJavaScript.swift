import Foundation

/// Runs a single, bounded snapshot in Safari. Bulk caching uses its own dedicated tab.
enum SafariJavaScript {
    enum Failure: LocalizedError {
        case chat, safariClosed, account, authorization, javaScriptDisabled, timeout, snapshot

        var errorDescription: String? {
            switch self {
            case .chat: "Safari is no longer showing the expected encrypted Messenger chat."
            case .safariClosed: "Open the encrypted Messenger chat in Safari first."
            case .account: "Open Messenger in Safari with the same account as Hermes."
            case .authorization: "Allow Hermes to control Safari in System Settings → Privacy & Security → Automation."
            case .javaScriptDisabled: "In Safari, choose Develop → Allow JavaScript from Apple Events. Safari’s Advanced settings can show the Develop menu."
            case .timeout: "Safari took too long to return a history snapshot."
            case .snapshot: "Safari couldn’t return the messages in view."
            }
        }
    }

    static func collect(path: String, accountID: String, script: String) async throws -> String {
        try await collect(path: path, accountID: accountID, script: script, cacheTab: nil, timeout: nil)
    }

    /// A tab created for the cache. Ordinary Safari tabs are never reused.
    final class CacheTab {
        fileprivate let windowID: Int
        fileprivate let tabIndex: Int
        fileprivate let marker: String
        private let accountID: String
        private var route: String
        private var pendingRoute: String?
        private var closed = false

        fileprivate init(windowID: Int, tabIndex: Int, marker: String, accountID: String, route: String) {
            self.windowID = windowID
            self.tabIndex = tabIndex
            self.marker = marker
            self.accountID = accountID
            self.route = route
        }

        func navigate(to path: String) async throws {
            try await switchRoute(to: path, force: false)
        }

        private func switchRoute(to path: String, force: Bool) async throws {
            guard !closed, pendingRoute == nil, let next = SafariJavaScript.cacheRoute(path) else { throw Failure.chat }
            if next == route, !force { return }
            pendingRoute = next
            do {
                let source = navigationSource(to: next)
                try await command("navigate", route: route, source: source, expecting: "HERMES_SAFARI_NAVIGATING")
                try await claim(next)
                route = next
                pendingRoute = nil
            } catch {
                pendingRoute = nil
                throw error
            }
        }

        /// Return to the target through Messenger's own sidebar so React keeps the existing
        /// page session instead of reloading facebook.com for every chat.
        func recover(path: String) async throws {
            try await switchRoute(to: path, force: true)
        }

        private func navigationSource(to path: String) -> String {
            """
            (() => {
              \(SafariJavaScript.guardAccount(accountID))
              // Safari can strip the URL fragment while Messenger performs its first
              // redirect, before the initial claim script runs. The caller reaches this
              // page only through the exact Hermes-created window and checks the account.
              sessionStorage.setItem('\(marker)', '\(marker)');
              window.name = '\(marker)';
              // Messenger can update its route while a previous chat is closing. The
              // AppleScript caller already pins this to the cache window and checks the
              // Facebook origin; avoid rejecting a valid session because pathname is in
              // the middle of a client-side transition.
              if (!['facebook.com', 'www.facebook.com'].includes(location.hostname)
                  || location.protocol !== 'https:') return 'HERMES_SAFARI_CACHE_ORIGIN';
              const target = '\(path)';
              const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
              const findLink = () => Array.from(document.querySelectorAll('a[href]')).find(link => {
                try {
                  const url = new URL(link.href, location.href);
                  return url.origin === location.origin && [target, target + '/'].includes(url.pathname);
                } catch { return false; }
              });
              const cacheMarker = '#\(marker)';
              const preserveCacheMarker = () => {
                if (!location.pathname.startsWith('/messages/') || location.hash === cacheMarker) return;
                history.replaceState(history.state, '', location.pathname + location.search + cacheMarker);
              };
              const grid = document.querySelector('[role="grid"]');
              const findScroller = () => {
                if (!grid) return null;
                const rows = Array.from(grid.querySelectorAll('[role="row"]')).filter(row => row.getClientRects().length);
                const first = rows[0], last = rows[rows.length - 1];
                for (let el = first?.parentElement || grid; el; el = el.parentElement) {
                  if (el.clientHeight <= 0 || !/(auto|scroll)/.test(getComputedStyle(el).overflowY)
                      || (last && !el.contains(last))) continue;
                  if (el.scrollHeight > el.clientHeight + 2) return el;
                }
                return null;
              };
              const visit = async () => {
                let scroller = findScroller();
                let quietAtBottom = 0;
                for (let step = 0; step < 180; step++) {
                  const link = findLink();
                  if (link) {
                    link.click();
                    preserveCacheMarker();
                    setTimeout(preserveCacheMarker, 100);
                    setTimeout(preserveCacheMarker, 500);
                    setTimeout(preserveCacheMarker, 1200);
                    return;
                  }
                  if (!scroller?.isConnected) scroller = findScroller();
                  if (!scroller) { await sleep(200); continue; }
                  const oldTop = scroller.scrollTop;
                  const oldHeight = scroller.scrollHeight;
                  const bottom = oldHeight - scroller.clientHeight - oldTop <= 2;
                  if (bottom) {
                    quietAtBottom = oldHeight === scroller.scrollHeight ? quietAtBottom + 1 : 0;
                    if (quietAtBottom >= 5) break;
                  } else {
                    quietAtBottom = 0;
                    scroller.scrollTop = Math.min(oldTop + Math.max(1, Math.floor(scroller.clientHeight * 0.75)),
                                                  Math.max(0, oldHeight - scroller.clientHeight));
                  }
                  await sleep(200);
                }
                // The list may not contain a link for archived chats. Fall back to the
                // known E2EE route only after trying Messenger's own client-side navigation.
                location.assign(target + '/' + cacheMarker);
              };
              void visit();
              return 'HERMES_SAFARI_NAVIGATING';
            })()
            """
        }

        func collect(path: String, accountID: String, script: String, timeout: TimeInterval? = nil) async throws -> String {
            guard !closed, pendingRoute == nil, accountID == self.accountID,
                  SafariJavaScript.cacheRoute(path) == route else { throw Failure.chat }
            return try await SafariJavaScript.collect(path: path, accountID: accountID, script: script, cacheTab: self, timeout: timeout)
        }

        func close() async {
            guard !closed else { return }
            closed = true
            // The per-session marker identifies the cache tab. Leave any unmarked tab alone.
            for candidate in [pendingRoute, route].compactMap({ $0 }) {
                let source = """
                    (() => {
                      return 'HERMES_SAFARI_OWNED';
                    })()
                    """
                if (try? await command("close", route: candidate, source: source, expecting: "HERMES_SAFARI_CLOSED_TAB",
                                      cancellable: false)) != nil { return }
            }
        }

        fileprivate func claim(_ route: String) async throws {
            let source = """
                (() => {
                  \(SafariJavaScript.guardAccount(accountID, pendingAllowed: true))
                  sessionStorage.setItem('\(marker)', '\(marker)');
                  window.name = '\(marker)';
                  return 'HERMES_SAFARI_OWNED';
                })()
                """
            try await command("claim", route: route, source: source, expecting: "HERMES_SAFARI_OWNED")
        }

        private func command(_ action: String, route: String, source: String, expecting result: String,
                             cancellable: Bool = true) async throws {
            let response = try await SafariJavaScript.execute(
                script: SafariJavaScript.cacheScript,
                arguments: [action, String(windowID), String(tabIndex), "https://www.facebook.com" + route,
                            "https://facebook.com" + route, source, marker],
                timeout: cancellable ? (action == "claim" ? 55 : 25) : 6, cancellable: cancellable
            )
            guard response == result else {
                CoreBridge.shared.log("SafariCache: \(action) returned \(response), expected \(result)")
                throw SafariJavaScript.failure(for: response)
            }
        }

        func claimInitial() async throws {
            try await claim(route)
        }
    }

    static func openCache(path: String, accountID: String) async throws -> CacheTab {
        guard let route = cacheRoute(path), isNumeric(accountID) else { throw Failure.chat }
        let marker = "__hermesSafariCache_" + UUID().uuidString
        let markedURL = "https://www.facebook.com\(route)/#\(marker)"
        try Task.checkCancellation()
        // Keep creation atomic with obtaining the window ID. If Pause arrives while the
        // Apple Event is in flight, use that ID to reclaim the new window safely.
        let response = try await execute(script: createWindowScript,
                                         arguments: [markedURL, "https://www.facebook.com" + route, "https://facebook.com" + route, "#" + marker],
                                         timeout: 17, cancellable: false)
        let address = response.split(separator: ":")
        guard address.count == 2, let windowID = Int(address[0]), windowID > 0,
              let tabIndex = Int(address[1]), tabIndex > 0 else { throw failure(for: response) }
        let tab = CacheTab(windowID: windowID, tabIndex: tabIndex, marker: marker, accountID: accountID, route: route)
        do {
            try Task.checkCancellation()
            return tab
        } catch {
            // If Pause arrives after Safari created the document, discard only the exact
            // marked URL so the canceled run does not leave an orphan cache window.
            _ = try? await execute(script: cacheScript, arguments: ["discard", String(windowID), String(tabIndex), markedURL,
                                                                        "https://facebook.com\(route)/#\(marker)", "", marker],
                                   timeout: 6, cancellable: false)
            throw error
        }
    }

    private static func collect(path: String, accountID: String, script: String, cacheTab: CacheTab?, timeout: TimeInterval?) async throws -> String {
        guard let route = (cacheTab == nil ? chatRoute(path) : cacheRoute(path)), isNumeric(accountID) else { throw Failure.chat }
        let slot = "__hermesSafari_" + UUID().uuidString
        // Safari locates the cache tab by its unique window/session marker and verifies the
        // expected route before each read. window.name also survives Messenger full reloads.
        let routeCheck = cacheTab == nil ? guardRoute(route) : ""
        let ownerCheck = cacheTab.map {
            "if (window.name !== '\($0.marker)' && sessionStorage.getItem('\($0.marker)') !== '\($0.marker)') { sessionStorage.setItem('\($0.marker)', '\($0.marker)'); window.name = '\($0.marker)'; }"
        } ?? ""
        let duration = timeout.map { min(max($0, 8), 95) }
        let polls = duration.map { Int($0 / 0.2) } ?? 38
        let lifetime = duration.map { Int(($0 + 8) * 1000) } ?? 18000
        let startup = """
            (() => {
              \(routeCheck)
              \(guardAccount(accountID))
              \(ownerCheck)
              let result = 'HERMES_SAFARI_PENDING';
              const timer = setTimeout(() => { delete window['\(slot)']; }, \(lifetime));
              window['\(slot)'] = () => {
                if (result === 'HERMES_SAFARI_PENDING') return result;
                clearTimeout(timer);
                delete window['\(slot)'];
                return result;
              };
              (async () => { \(script) })().then(
                value => { result = typeof value === 'string' ? value : 'HERMES_SAFARI_SNAPSHOT'; },
                () => { result = 'HERMES_SAFARI_SNAPSHOT'; }
              );
              return 'HERMES_SAFARI_STARTED';
            })()
            """
        let poll = """
            (() => {
              \(routeCheck)
              \(guardAccount(accountID))
              \(ownerCheck)
              return window['\(slot)']?.() ?? 'HERMES_SAFARI_CHAT';
            })()
            """
        let arguments = ["https://www.facebook.com" + route, "https://facebook.com" + route, startup, poll,
                         cacheTab.map { String($0.windowID) } ?? "", cacheTab.map { String($0.tabIndex) } ?? "",
                         String(polls), cacheTab?.marker ?? ""]
        let result = try await execute(script: appleScript, arguments: arguments, timeout: duration.map { $0 + 8 } ?? 25)
        guard result.first == "{" else { throw failure(for: result) }
        return result
    }

    private static func execute(script: String, arguments: [String], timeout: TimeInterval,
                                cancellable: Bool = true) async throws -> String {
        let arguments = ["-e", script, "--"] + arguments
        let execution = Execution()
        if !cancellable {
            return try await Task.detached(priority: .userInitiated) { try execution.run(arguments, timeout: timeout) }.value
        }
        return try await withTaskCancellationHandler {
            let result = try await Task.detached(priority: .userInitiated) { try execution.run(arguments, timeout: timeout) }.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            execution.cancel()
        }
    }

    private static func failure(for result: String) -> Failure {
        switch result {
        case "HERMES_SAFARI_CHAT": .chat
        case "HERMES_SAFARI_CLOSED": .safariClosed
        case "HERMES_SAFARI_ACCOUNT": .account
        case "HERMES_SAFARI_AUTHORIZATION": .authorization
        case "HERMES_SAFARI_JAVASCRIPT": .javaScriptDisabled
        case "HERMES_SAFARI_TIMEOUT": .timeout
        default: result.hasPrefix("HERMES_SAFARI_CACHE_") ? .chat : .snapshot
        }
    }

    private static func chatRoute(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        guard parts.count == 4, parts[0] == "messages", parts[1] == "e2ee", parts[2] == "t", isNumeric(String(parts[3])) else { return nil }
        return "/messages/e2ee/t/\(parts[3])"
    }

    private static func cacheRoute(_ path: String) -> String? {
        if path == "/messages/new" || path == "/messages/new/" { return "/messages/new" }
        return chatRoute(path)
    }

    private static func guardRoute(_ route: String) -> String {
        """
        if (location.protocol !== 'https:' || !['facebook.com', 'www.facebook.com'].includes(location.host)
            || !['\(route)', '\(route)/'].includes(location.pathname)) return 'HERMES_SAFARI_CHAT';
        """
    }

    private static func guardAccount(_ accountID: String, pendingAllowed: Bool = false) -> String {
        """
        // The account ID stays in this page and is used only for equality.
        const cookieID = document.cookie.match(/(?:^|;\\s*)c_user=([0-9]+)(?=;|$)/)?.[1];
        let pageID;
        try { pageID = String(window.require?.('CurrentUserInitialData')?.USER_ID || ''); } catch {}
        const identifiers = [cookieID, pageID].filter(id => id && id !== '0' && /^[0-9]+$/.test(id));
        if (!identifiers.length && \(pendingAllowed)) return 'HERMES_SAFARI_PENDING';
        if (!identifiers.length || identifiers.some(id => id !== '\(accountID)')) return 'HERMES_SAFARI_ACCOUNT';
        """
    }

    private static func isNumeric(_ value: String) -> Bool {
        guard let number = UInt64(value), number > 0 else { return false }
        return String(number) == value
    }

    private static let urlCheckScript = """
        on matchesURL(value, wwwRoute, apexRoute)
          ignoring case
            repeat with prefix in {wwwRoute, apexRoute}
              set expectedURL to contents of prefix
              if value is expectedURL or value is expectedURL & "/" then return true
              if value starts with (expectedURL & "?") or value starts with (expectedURL & "#") then return true
              if value starts with (expectedURL & "/?") or value starts with (expectedURL & "/#") then return true
            end repeat
          end ignoring
          return false
        end matchesURL
        """

    // The opened URL's unique fragment identifies the new tab before the page can be
    // verified. Existing Safari windows and their tabs never enter this search.
    private static let createWindowScript = """
        \(urlCheckScript)

        on run argv
          set markedURL to item 1 of argv
          set wwwRoute to item 2 of argv
          set apexRoute to item 3 of argv
          set markerSuffix to item 4 of argv
          try
            with timeout of 5 seconds
              tell application id "com.apple.Safari"
                set previousWindows to id of windows
                make new document with properties {URL:markedURL}
              end tell
              repeat 24 times
                tell application id "com.apple.Safari"
                  set currentWindows to id of windows
                  repeat with candidate in currentWindows
                    set candidateID to contents of candidate
                    if previousWindows does not contain candidateID then
                      set cacheWindow to a reference to window id candidateID
                      set cacheTab to current tab of cacheWindow
                      set tabURL to URL of cacheTab
                      if tabURL is not missing value then
                        if tabURL ends with markerSuffix and my matchesURL(tabURL, wwwRoute, apexRoute) then
                          return (candidateID as text) & ":" & ((index of cacheTab) as text)
                        end if
                      end if
                    end if
                  end repeat
                end tell
                delay 0.2
              end repeat
            end timeout
            return "HERMES_SAFARI_TIMEOUT"
          on error reason number code
            \(errorScript)
          end try
        end run
        """

    private static let cacheScript = """
        \(urlCheckScript)

        on isMessengerURL(value)
          ignoring case
            if value is "https://www.facebook.com" or value starts with "https://www.facebook.com/" then return true
            if value is "https://facebook.com" or value starts with "https://facebook.com/" then return true
          end ignoring
          return false
        end isMessengerURL

        on isCacheTab(markerValue, candidateTab)
          try
            tell application id "com.apple.Safari"
              set candidateURL to URL of candidateTab
              if candidateURL is missing value then return false
              if candidateURL contains markerValue then return true
              if not my isMessengerURL(candidateURL) or candidateURL does not contain "/messages/" then return false
              set markerScript to "(window.name === '" & markerValue & "' || sessionStorage.getItem('" & markerValue & "') === '" & markerValue & "') ? '" & markerValue & "' : ''"
              set storedMarker to do JavaScript markerScript in candidateTab
              return storedMarker is markerValue
            end tell
          on error
            return false
          end try
        end isCacheTab

        on findCacheTab(markerValue, windowHint, indexHint)
          try
            tell application id "com.apple.Safari"
              if exists window id windowHint then
                set hintedWindow to a reference to window id windowHint
                if exists tab indexHint of hintedWindow then
                  set hintedTab to a reference to tab indexHint of hintedWindow
                  if my isCacheTab(markerValue, hintedTab) then return {windowHint, indexHint}
                  set hintedURL to URL of hintedTab
                  if hintedURL is not missing value and my isMessengerURL(hintedURL) and hintedURL contains "/messages/" then
                    return {windowHint, indexHint}
                  end if
                end if
              end if
              repeat with candidateWindow in windows
                set candidateWindowID to id of candidateWindow
                set candidateCount to count of tabs of candidateWindow
                repeat with candidateIndex from 1 to candidateCount
                  set candidateTab to a reference to tab candidateIndex of candidateWindow
                  if my isCacheTab(markerValue, candidateTab) then return {candidateWindowID, candidateIndex}
                end repeat
              end repeat
            end tell
          end try
          return {0, 0}
        end findCacheTab

        on run argv
          set action to item 1 of argv
          set windowIdentifier to (item 2 of argv) as integer
          set tabIndex to (item 3 of argv) as integer
          set wwwRoute to item 4 of argv
          set apexRoute to item 5 of argv
          set scriptText to item 6 of argv
          set markerValue to item 7 of argv
          if application id "com.apple.Safari" is not running then return "HERMES_SAFARI_CLOSED"
          try
            with timeout of 50 seconds
              set lastReferenceError to ""
              set attempts to 1
              if action is "claim" then set attempts to 180
              if action is "navigate" then set attempts to 12
              if action is "close" then set attempts to 3
              set ownerWasMissing to false
              repeat attempts times
                if action is not "discard" then
                  set locatedTab to my findCacheTab(markerValue, windowIdentifier, tabIndex)
                  if item 1 of locatedTab is not 0 and item 2 of locatedTab is not 0 then
                    set windowIdentifier to item 1 of locatedTab
                    set tabIndex to item 2 of locatedTab
                  end if
                  if windowIdentifier is 0 or tabIndex is 0 then
                    set ownerWasMissing to true
                    if action is not "claim" and action is not "navigate" then return "HERMES_SAFARI_CACHE_OWNER_MISSING"
                    delay 0.2
                  else
                    set ownerWasMissing to false
                  end if
                end if
                if windowIdentifier is not 0 and tabIndex is not 0 then
                  try
                    tell application id "com.apple.Safari"
                      if not (exists window id windowIdentifier) then return "HERMES_SAFARI_CACHE_WINDOW_MISSING"
                      set cacheWindow to a reference to window id windowIdentifier
                      if not (exists tab tabIndex of cacheWindow) then return "HERMES_SAFARI_CACHE_TAB_MISSING"
                      set cacheTab to a reference to tab tabIndex of cacheWindow
                      set tabURL to URL of cacheTab
                      if action is "discard" then
                        if tabURL is not wwwRoute and tabURL is not apexRoute then return "HERMES_SAFARI_CHAT"
                        close cacheTab
                        return "HERMES_SAFARI_CLOSED_TAB"
                      end if
                      if action is "navigate" then
                        if tabURL is missing value then return "HERMES_SAFARI_CACHE_URL_MISSING"
                        if not my isMessengerURL(tabURL) then return "HERMES_SAFARI_CACHE_URL_NOT_MESSENGER"
                        set reply to do JavaScript scriptText in cacheTab
                        if reply is not "HERMES_SAFARI_PENDING" then return reply
                      else if tabURL is not missing value and my matchesURL(tabURL, wwwRoute, apexRoute) then
                        set reply to do JavaScript scriptText in cacheTab
                        if action is "close" then
                          if reply is not "HERMES_SAFARI_OWNED" then return reply
                          set tabURL to URL of cacheTab
                          if tabURL is missing value or not my matchesURL(tabURL, wwwRoute, apexRoute) then return "HERMES_SAFARI_CHAT"
                          close cacheTab
                          return "HERMES_SAFARI_CLOSED_TAB"
                        end if
                        if reply is not "HERMES_SAFARI_PENDING" then return reply
                      else if action is "claim" and tabURL is not missing value and my isMessengerURL(tabURL) and tabURL contains "/messages/" then
                        set reply to do JavaScript scriptText in cacheTab
                        if reply is not "HERMES_SAFARI_PENDING" then return reply
                      else if action is not "claim" then
                        return "HERMES_SAFARI_CHAT"
                      end if
                    end tell
                  on error reason number code
                    if code is -1728 then
                      set lastReferenceError to reason
                    else
                      error reason number code
                    end if
                  end try
                end if
                delay 0.2
              end repeat
              if ownerWasMissing then return "HERMES_SAFARI_CACHE_OWNER_MISSING"
              if lastReferenceError is not "" then return "HERMES_SAFARI_CACHE_REFERENCE_ERROR: " & lastReferenceError
            end timeout
            return "HERMES_SAFARI_TIMEOUT"
          on error reason number code
            \(errorScript)
          end try
        end run
        """

    private static let errorScript = """
        if code is -1743 then return "HERMES_SAFARI_AUTHORIZATION"
        if code is -1712 then return "HERMES_SAFARI_TIMEOUT"
        if code is -600 then return "HERMES_SAFARI_CLOSED"
        if code is -1728 then return "HERMES_SAFARI_CACHE_REFERENCE_ERROR"
        ignoring case
          if reason contains "JavaScript from Apple Events" then return "HERMES_SAFARI_JAVASCRIPT"
        end ignoring
        return "HERMES_SAFARI_SNAPSHOT"
        """

    // Verify the active tab for a manual import, or the cache's pinned tab otherwise.
    private static let appleScript = """
        \(urlCheckScript)

        on isMessengerMessageURL(value)
          ignoring case
            if value starts with "https://www.facebook.com/messages/" then return true
            if value starts with "https://facebook.com/messages/" then return true
          end ignoring
          return false
        end isMessengerMessageURL

        on isCacheTab(markerValue, candidateTab)
          try
            tell application id "com.apple.Safari"
              set candidateURL to URL of candidateTab
              if candidateURL is missing value then return false
              if candidateURL contains markerValue then return true
              if not my isMessengerMessageURL(candidateURL) then return false
              set markerScript to "(window.name === '" & markerValue & "' || sessionStorage.getItem('" & markerValue & "') === '" & markerValue & "') ? '" & markerValue & "' : ''"
              set storedMarker to do JavaScript markerScript in candidateTab
              return storedMarker is markerValue
            end tell
          on error
            return false
          end try
        end isCacheTab

        on findCacheTab(markerValue, windowHint, indexHint)
          try
            tell application id "com.apple.Safari"
              if exists window id windowHint then
                set hintedWindow to a reference to window id windowHint
                if exists tab indexHint of hintedWindow then
                  set hintedTab to a reference to tab indexHint of hintedWindow
                  if my isCacheTab(markerValue, hintedTab) then return {windowHint, indexHint}
                  set hintedURL to URL of hintedTab
                  if hintedURL is not missing value and my isMessengerMessageURL(hintedURL) then
                    return {windowHint, indexHint}
                  end if
                end if
              end if
              repeat with candidateWindow in windows
                set candidateWindowID to id of candidateWindow
                set candidateCount to count of tabs of candidateWindow
                repeat with candidateIndex from 1 to candidateCount
                  set candidateTab to a reference to tab candidateIndex of candidateWindow
                  if my isCacheTab(markerValue, candidateTab) then return {candidateWindowID, candidateIndex}
                end repeat
              end repeat
            end tell
          end try
          return {0, 0}
        end findCacheTab

        on run argv
          set wwwRoute to item 1 of argv
          set apexRoute to item 2 of argv
          set startSource to item 3 of argv
          set pollSource to item 4 of argv
          set cacheMode to (item 5 of argv) is not ""
          set pollCount to (item 7 of argv) as integer
          set markerValue to item 8 of argv
          if application id "com.apple.Safari" is not running then return "HERMES_SAFARI_CLOSED"
          try
            with timeout of 5 seconds
              tell application id "com.apple.Safari"
                if (count of windows) is 0 then return "HERMES_SAFARI_CLOSED"
                if cacheMode then
                  set selectedWindow to (item 5 of argv) as integer
                  set selectedIndex to (item 6 of argv) as integer
                  set locatedTab to my findCacheTab(markerValue, selectedWindow, selectedIndex)
                  set selectedWindow to item 1 of locatedTab
                  set selectedIndex to item 2 of locatedTab
                  if selectedWindow is 0 or selectedIndex is 0 then return "HERMES_SAFARI_CACHE_OWNER_MISSING"
                else
                  set selectedWindow to id of front window
                  set selectedIndex to index of current tab of front window
                end if
                if not cacheMode and index of current tab of window id selectedWindow is not selectedIndex then return "HERMES_SAFARI_CHAT"
                set selectedTab to a reference to tab selectedIndex of window id selectedWindow
                set pageURL to URL of selectedTab
                if pageURL is missing value then return "HERMES_SAFARI_CHAT"
                if not my matchesURL(pageURL, wwwRoute, apexRoute) then return "HERMES_SAFARI_CHAT"
                set initialResult to do JavaScript startSource in selectedTab
              end tell
              if initialResult is not "HERMES_SAFARI_STARTED" then return initialResult
              repeat pollCount times
                delay 0.2
                tell application id "com.apple.Safari"
                  if (count of windows) is 0 then return "HERMES_SAFARI_CHAT"
                  if cacheMode then
                    set locatedTab to my findCacheTab(markerValue, selectedWindow, selectedIndex)
                    set selectedWindow to item 1 of locatedTab
                    set selectedIndex to item 2 of locatedTab
                    if selectedWindow is 0 or selectedIndex is 0 then return "HERMES_SAFARI_CACHE_OWNER_MISSING"
                    set selectedTab to a reference to tab selectedIndex of window id selectedWindow
                  end if
                  if not (exists window id selectedWindow) then return "HERMES_SAFARI_CHAT"
                  if not cacheMode and id of front window is not selectedWindow then return "HERMES_SAFARI_CHAT"
                  if not cacheMode and index of current tab of window id selectedWindow is not selectedIndex then return "HERMES_SAFARI_CHAT"
                  set pageURL to URL of selectedTab
                  if pageURL is missing value then return "HERMES_SAFARI_CHAT"
                  if not my matchesURL(pageURL, wwwRoute, apexRoute) then return "HERMES_SAFARI_CHAT"
                  set reply to do JavaScript pollSource in selectedTab
                end tell
                if reply is not "HERMES_SAFARI_PENDING" then return reply
              end repeat
            end timeout
            return "HERMES_SAFARI_TIMEOUT"
          on error reason number code
            \(errorScript)
          end try
        end run
        """

    private nonisolated final class Execution: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var stopped: (any Error)?
        private var finished = false

        func run(_ arguments: [String], timeout: TimeInterval) throws -> String {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try lock.withLock {
                if let stopped { throw stopped }
                try process.run()
                self.process = process
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.stop(with: Failure.timeout)
            }
            defer {
                if process.isRunning { process.terminate() }
                lock.withLock {
                    self.process = nil
                    finished = true
                }
            }
            var data = Data()
            while let chunk = try output.fileHandleForReading.read(upToCount: 64 * 1024), !chunk.isEmpty {
                if data.count + chunk.count > 24 * 1024 * 1024 {
                    stop(with: Failure.snapshot)
                    break
                }
                data.append(chunk)
            }
            process.waitUntilExit()
            if let error = lock.withLock({ stopped }) { throw error }
            guard process.terminationStatus == 0, let result = String(data: data, encoding: .utf8) else {
                throw Failure.snapshot
            }
            return result.trimmingCharacters(in: .newlines)
        }

        func cancel() { stop(with: CancellationError()) }

        private func stop(with error: any Error) {
            let running = lock.withLock {
                guard stopped == nil, !finished else { return nil as Process? }
                stopped = error
                return process
            }
            guard let running, running.isRunning else { return }
            running.terminate()
        }
    }
}
