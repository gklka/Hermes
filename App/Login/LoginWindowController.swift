import AppKit
import SafariServices

/// Opens the default browser and receives the authenticated session automatically.
///
/// The window: the app icon on a blue header, the three steps of signing in (turn on the Safari
/// extension, sign in to Facebook, Hermes continues) with where you are, one button for what to do
/// next, and "How does this work?", which explains the extension and what happens to your data.
final class LoginWindowController: NSWindowController, NSWindowDelegate {
    private let onCookies: ([String: String]) -> Void
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let actionButton = NSButton(title: "Sign In", target: nil, action: nil)
    private let infoButton = NSButton(title: "How does this work?", target: nil, action: nil)
    private let profileButton = NSButton(title: "", target: nil, action: nil)
    /// The first two steps' texts are set in `updateSteps`.
    private let steps = [
        SignInStepView(number: 1, title: "", detail: ""),
        SignInStepView(number: 2, title: "", detail: ""),
        SignInStepView(number: 3, title: "Hermes continues by itself",
                       detail: "The sign-in tab closes and your chats appear."),
    ]
    private var infoPopover: NSPopover?
    private var task: Task<Void, Never>?
    private var request: BrowserSignInHandoff.Request?
    private var started = false
    private var extensionID: String { (Bundle.main.bundleIdentifier ?? "") + ".SafariSignIn" }
    private static let loginURL = URL(string: "https://www.facebook.com/login/")!

    /// Whether to sign in with a Safari profile other than the one links open in. Remembered, so
    /// signing in again or adding an account doesn't open Facebook in the wrong profile.
    private var usesOtherProfile: Bool {
        get { UserDefaults.standard.bool(forKey: "SignInWithOtherSafariProfile") }
        set { UserDefaults.standard.set(newValue, forKey: "SignInWithOtherSafariProfile") }
    }

    init(onCookies: @escaping ([String: String]) -> Void) {
        self.onCookies = onCookies
        // Tall enough for a two-line status under the steps.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 575),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Sign In to Messenger"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        updateSteps()
        window.contentView = makeContent()
        show(step: 1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Layout

    private func makeContent() -> NSView {
        let content = NSView()

        // The header: the app icon, title and what this is, on the icon's blue.
        let header = GradientView(colors: [NSColor(srgbRed: 0.04, green: 0.44, blue: 1, alpha: 1),
                                           NSColor(srgbRed: 0.33, green: 0.36, blue: 0.98, alpha: 1)])
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.shadow = {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
            shadow.shadowBlurRadius = 12
            shadow.shadowOffset = NSSize(width: 0, height: -4)
            return shadow
        }()
        let title = NSTextField(labelWithString: "Sign in to Messenger")
        title.font = .systemFont(ofSize: 24, weight: .bold)
        title.textColor = .white
        let subtitle = NSTextField(wrappingLabelWithString: "Hermes signs in with your Facebook account in Safari, so your password only ever goes to Facebook.")
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.textColor = NSColor.white.withAlphaComponent(0.85)
        subtitle.alignment = .center
        let headerStack = NSStackView(views: [icon, title, subtitle])
        headerStack.orientation = .vertical
        headerStack.spacing = 8
        headerStack.setCustomSpacing(14, after: icon)

        // The steps, what's happening (or went wrong), and the buttons.
        let stepStack = NSStackView(views: steps)
        stepStack.orientation = .vertical
        stepStack.alignment = .leading
        stepStack.spacing = 18
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.isHidden = true

        for (button, symbol, action) in [(infoButton, "info.circle", #selector(showInfo)),
                                         (profileButton, "person.crop.circle", #selector(toggleProfileMode))] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.isBordered = false
            button.contentTintColor = .linkColor
            button.font = .systemFont(ofSize: 13)
            button.target = self
            button.action = action
        }
        let links = NSStackView(views: [profileButton, infoButton])
        links.orientation = .vertical
        links.alignment = .leading
        links.spacing = 8

        actionButton.bezelStyle = .push
        actionButton.controlSize = .large
        actionButton.keyEquivalent = "\r"
        actionButton.target = self
        let buttons = NSStackView(views: [links, NSView(), actionButton])
        buttons.distribution = .fill
        buttons.alignment = .bottom

        for view in [header, headerStack, stepStack, statusLabel, buttons] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        content.addSubview(header)
        header.addSubview(headerStack)
        content.addSubview(stepStack)
        content.addSubview(statusLabel)
        content.addSubview(buttons)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            // Below the (transparent) title bar, which the header runs under.
            headerStack.topAnchor.constraint(equalTo: header.topAnchor, constant: 40),
            headerStack.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -26),
            headerStack.centerXAnchor.constraint(equalTo: header.centerXAnchor),
            subtitle.widthAnchor.constraint(equalToConstant: 360),
            icon.widthAnchor.constraint(equalToConstant: 88),
            icon.heightAnchor.constraint(equalToConstant: 88),

            stepStack.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 28),
            stepStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 32),
            stepStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -32),
            statusLabel.topAnchor.constraint(equalTo: stepStack.bottomAnchor, constant: 20),
            statusLabel.leadingAnchor.constraint(equalTo: stepStack.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: stepStack.trailingAnchor),
            buttons.topAnchor.constraint(greaterThanOrEqualTo: statusLabel.bottomAnchor, constant: 20),
            buttons.topAnchor.constraint(greaterThanOrEqualTo: stepStack.bottomAnchor, constant: 24),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -22),
        ])
        for step in steps {
            step.widthAnchor.constraint(equalTo: stepStack.widthAnchor).isActive = true
        }
        return content
    }

    /// Where sign-in is: earlier steps are done, this one is current. The button does what's
    /// next: turn on the extension (step 1), or open Safari again (step 2).
    /// Also the demo's `signin` scene.
    func show(step: Int) {
        for (index, view) in steps.enumerated() {
            view.state = index + 1 < step ? .done : (index + 1 == step ? .current : .upcoming)
        }
        profileButton.isHidden = step == 3
        switch step {
        case 1 where usesOtherProfile, 2 where usesOtherProfile:
            actionButton.title = step == 1 ? "Copy Sign-In Link" : "Copy Link Again"
            actionButton.action = #selector(copySignInLink)
            actionButton.isEnabled = true
        case 1:
            actionButton.title = "Turn On in Safari…"
            actionButton.action = #selector(enableHelper)
            actionButton.isEnabled = true
        case 2:
            actionButton.title = "Open Safari Again"
            actionButton.action = #selector(signIn)
            actionButton.isEnabled = true
        default:
            actionButton.isEnabled = false
        }
    }

    /// The steps' texts, for the usual way or for another Safari profile.
    private func updateSteps() {
        if usesOtherProfile {
            steps[0].setText(title: "Turn on Hermes Sign In for your profile",
                             detail: "Once, in Safari › Settings › Profiles: choose the profile, then Extensions.")
            steps[1].setText(title: "Paste the sign-in link in that profile",
                             detail: "Open a Safari window in the profile, paste the link in the address bar and sign in to Facebook.")
        } else {
            steps[0].setText(title: "Turn on Hermes Sign In in Safari",
                             detail: "Once, in Safari’s settings. Allow it on facebook.com when Safari asks.")
            steps[1].setText(title: "Sign in to Facebook in Safari",
                             detail: "With your usual password and code. Hermes never sees them.")
        }
        profileButton.title = usesOtherProfile ? "Don’t use another Safari profile" : "Use another Safari profile"
    }

    private func showStatus(_ text: String, error: Bool = false) {
        statusLabel.stringValue = text
        statusLabel.textColor = error ? .systemRed : .secondaryLabelColor
        statusLabel.isHidden = text.isEmpty
    }

    // MARK: - Signing in

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        if !started { signIn() }
    }

    @objc private func signIn() {
        cancelHandoff()
        started = true
        showStatus("")
        // Another profile: nothing opens by itself, the user copies the link when ready.
        guard !usesOtherProfile else {
            show(step: 1)
            return
        }
        guard let browser = NSWorkspace.shared.urlForApplication(toOpen: Self.loginURL),
              Bundle(url: browser)?.bundleIdentifier == "com.apple.Safari" else {
            showError("Signing in works with Safari as your default browser. Change it in System Settings › Desktop & Dock, then choose Try Again.")
            return
        }
        task = Task { [weak self] in
            guard let self else { return }
            if !(await helperEnabled()) {
                show(step: 1)
                while !Task.isCancelled, !(await helperEnabled()) {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
            guard !Task.isCancelled else { return }
            show(step: 2)
            do {
                let pending = try beginHandoff()
                showStatus("Finish signing in in Safari. If Safari asks, allow Hermes Sign In on Facebook.")
                guard NSWorkspace.shared.open(signInURL(for: pending)) else { throw CocoaError(.fileReadUnknown) }
                try await receiveSession(for: pending)
            } catch {
                if !Task.isCancelled { showError("Browser sign-in couldn’t finish. Please try again.") }
            }
        }
    }

    /// Signing in with another Safari profile: an app can't choose the profile a link opens in, or
    /// see whether the extension is on there, so the user pastes the sign-in link in its window.
    /// The extension recognizes the link in any profile it's on in.
    @objc private func copySignInLink() {
        do {
            // Copying again keeps the same request, so a tab it's already open in still works.
            let pending: BrowserSignInHandoff.Request
            if let request {
                pending = request
            } else {
                pending = try beginHandoff()
                task = Task { [weak self] in
                    do {
                        try await self?.receiveSession(for: pending)
                    } catch {
                        if !Task.isCancelled { self?.showError("Browser sign-in couldn’t finish. Please try again.") }
                    }
                }
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(signInURL(for: pending).absoluteString, forType: .string)
            show(step: 2)
            showStatus("Link copied. If nothing happens after you sign in, click the Hermes Sign In button in Safari’s toolbar and allow Facebook.")
            if let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") {
                NSWorkspace.shared.openApplication(at: safari, configuration: NSWorkspace.OpenConfiguration())
            }
        } catch {
            showError("Hermes couldn’t start browser sign-in. Please reopen Hermes and try again.")
        }
    }

    /// Switches between opening Safari directly and using another profile, and starts over.
    @objc private func toggleProfileMode() {
        usesOtherProfile.toggle()
        updateSteps()
        show(step: 1)
        signIn()
    }

    private func beginHandoff() throws -> BrowserSignInHandoff.Request {
        guard let directory = BrowserSignInHandoff.folder else { throw CocoaError(.fileNoSuchFile) }
        let pending = try BrowserSignInHandoff.begin(accountKey: Accounts.active, in: directory)
        request = pending
        return pending
    }

    /// Facebook's login page, marked so the extension knows the tab is Hermes's sign-in.
    private func signInURL(for request: BrowserSignInHandoff.Request) -> URL {
        Self.loginURL.appending(queryItems: [URLQueryItem(name: "hermes_signin", value: request.id)])
    }

    /// Waits for the extension to hand over the session, until the request expires.
    private func receiveSession(for pending: BrowserSignInHandoff.Request) async throws {
        guard let directory = BrowserSignInHandoff.folder else { throw CocoaError(.fileNoSuchFile) }
        let deadline = pending.createdAt.addingTimeInterval(BrowserSignInHandoff.lifetime)
        while !Task.isCancelled, Date() < deadline {
            if let cookies = BrowserSignInHandoff.take(for: pending, in: directory) {
                request = nil
                show(step: 3)
                showStatus("Finishing sign-in…")
                NSApp.activate()
                onCookies(cookies)
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        if !Task.isCancelled { showError("Sign-in timed out. Choose Try Again to start over.") }
    }

    private func helperEnabled() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSafariExtensionManager.getStateOfSafariExtension(withIdentifier: extensionID) { state, _ in
                continuation.resume(returning: state?.isEnabled == true)
            }
        }
    }

    @objc private func enableHelper() {
        SFSafariApplication.showPreferencesForExtension(withIdentifier: extensionID) { _ in }
    }

    func showError(_ message: String) {
        cancelHandoff()
        showStatus(message, error: true)
        actionButton.title = "Try Again"
        actionButton.action = usesOtherProfile ? #selector(copySignInLink) : #selector(signIn)
        actionButton.isEnabled = true
        profileButton.isHidden = false
    }

    // MARK: - How it works

    @objc func showInfo() {
        if let infoPopover, infoPopover.isShown {
            infoPopover.close()
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = SignInInfoViewController()
        popover.show(relativeTo: infoButton.bounds, of: infoButton, preferredEdge: .maxY)
        infoPopover = popover
    }

    // MARK: - Closing

    override func close() {
        cancelHandoff()
        super.close()
    }

    func windowWillClose(_ notification: Notification) {
        cancelHandoff()
        started = false
    }

    private func cancelHandoff() {
        task?.cancel()
        task = nil
        if let request, let directory = BrowserSignInHandoff.folder {
            BrowserSignInHandoff.cancel(request, in: directory)
        }
        request = nil
    }
}

// MARK: - Steps

/// One step of signing in: a numbered circle (a checkmark once done, the accent color while
/// current), its title and a line about it.
private final class SignInStepView: NSView {
    enum State { case upcoming, current, done }

    var state: State = .upcoming {
        didSet { update() }
    }

    private let number: Int
    private let badge = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let checkmark = NSImageView()
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField

    init(number: Int, title: String, detail: String) {
        self.number = number
        titleLabel = NSTextField(labelWithString: title)
        detailLabel = NSTextField(wrappingLabelWithString: detail)
        super.init(frame: .zero)
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 14
        badgeLabel.font = .systemFont(ofSize: 13, weight: .bold)
        badgeLabel.alignment = .center
        badgeLabel.stringValue = "\(number)"
        checkmark.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Done")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .bold))
        checkmark.contentTintColor = .white
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = .secondaryLabelColor
        let text = NSStackView(views: [titleLabel, detailLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        for view in [badge, badgeLabel, checkmark, text] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        addSubview(badge)
        badge.addSubview(badgeLabel)
        badge.addSubview(checkmark)
        addSubview(text)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor),
            badge.topAnchor.constraint(equalTo: topAnchor),
            badge.widthAnchor.constraint(equalToConstant: 28),
            badge.heightAnchor.constraint(equalToConstant: 28),
            badgeLabel.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            badgeLabel.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            checkmark.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            checkmark.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            text.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 14),
            text.trailingAnchor.constraint(equalTo: trailingAnchor),
            text.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            text.bottomAnchor.constraint(equalTo: bottomAnchor),
            detailLabel.widthAnchor.constraint(equalTo: text.widthAnchor),
        ])
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        update()
    }

    func setText(title: String, detail: String) {
        titleLabel.stringValue = title
        detailLabel.stringValue = detail
        update()
    }

    private func update() {
        checkmark.isHidden = state != .done
        badgeLabel.isHidden = state == .done
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch state {
            case .done:
                badge.layer?.backgroundColor = NSColor.systemGreen.cgColor
                badge.layer?.borderWidth = 0
            case .current:
                badge.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                badge.layer?.borderWidth = 0
                badgeLabel.textColor = .white
            case .upcoming:
                badge.layer?.backgroundColor = NSColor.clear.cgColor
                badge.layer?.borderWidth = 1.5
                badge.layer?.borderColor = NSColor.tertiaryLabelColor.cgColor
                badgeLabel.textColor = .tertiaryLabelColor
            }
        }
        titleLabel.textColor = state == .upcoming ? .secondaryLabelColor : .labelColor
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        let status = state == .done ? "done" : (state == .current ? "current step" : "")
        setAccessibilityLabel("Step \(number), \(titleLabel.stringValue). \(detailLabel.stringValue) \(status)")
    }
}

// MARK: - Header

/// A diagonal two-color gradient.
private final class GradientView: NSView {
    private let gradient = CAGradientLayer()

    init(colors: [NSColor]) {
        super.init(frame: .zero)
        wantsLayer = true
        gradient.colors = colors.map(\.cgColor)
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        layer?.addSublayer(gradient)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - How it works

/// What the Safari extension does and what happens to your data, for "How does this work?".
private final class SignInInfoViewController: NSViewController {
    private static let sections: [(symbol: String, title: String, text: String)] = [
        ("key", "Your password goes only to Facebook",
         "Hermes has no password field. You sign in on facebook.com in Safari, as you always do, so your password and two-factor codes are only ever typed into Facebook."),
        ("puzzlepiece.extension", "What the Safari extension does",
         "Hermes Sign In works only on facebook.com, and only during a sign-in you start in Hermes. It reads none of the pages you visit or what you type. Once you’re signed in, it hands Facebook’s sign-in cookies to Hermes and closes the sign-in tab. An unfinished sign-in expires after 10 minutes."),
        ("lock.shield", "Your data stays on this Mac",
         "The cookies go to Hermes through a folder on this Mac that only the two of them share, never over the internet. Hermes has no servers of its own and no analytics. Your session, messages and encryption keys stay on this Mac and go only to Meta, as with Messenger itself."),
        ("switch.2", "You stay in control",
         "Once you’re signed in, you can turn the extension off in Safari › Settings › Extensions. It’s only needed to sign in again. Signing out of Hermes deletes the session from this Mac."),
    ]

    override func loadView() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 18, right: 20)
        let heading = NSTextField(labelWithString: "How signing in works")
        heading.font = .systemFont(ofSize: 15, weight: .bold)
        stack.addArrangedSubview(heading)
        for section in Self.sections {
            stack.addArrangedSubview(row(section))
        }
        let source = NSButton(title: "Hermes is open source: read the code on GitHub", target: self, action: #selector(openSource))
        source.isBordered = false
        source.contentTintColor = .linkColor
        source.font = .systemFont(ofSize: 12)
        source.image = NSImage(systemSymbolName: "arrow.up.right.square", accessibilityDescription: nil)
        source.imagePosition = .imageTrailing
        stack.addArrangedSubview(source)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: 380).isActive = true
        view = stack
    }

    private func row(_ section: (symbol: String, title: String, text: String)) -> NSView {
        let icon = NSImageView(image: NSImage(systemSymbolName: section.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .medium)) ?? NSImage())
        icon.contentTintColor = .controlAccentColor
        let title = NSTextField(labelWithString: section.title)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        let text = NSTextField(wrappingLabelWithString: section.text)
        text.font = .systemFont(ofSize: 12)
        text.textColor = .secondaryLabelColor
        let column = NSStackView(views: [title, text])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 3
        let row = NSStackView(views: [icon, column])
        row.alignment = .top
        row.spacing = 12
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 22),
            text.widthAnchor.constraint(equalToConstant: 306),
        ])
        return row
    }

    @objc private func openSource() {
        NSWorkspace.shared.open(URL(string: "https://github.com/gklka/Hermes")!)
    }
}
