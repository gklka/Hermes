import AppKit
import SafariServices

/// Opens the default browser and receives the authenticated session automatically.
final class LoginWindowController: NSWindowController, NSWindowDelegate {
    private let onCookies: ([String: String]) -> Void
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let signInButton = NSButton(title: "Sign In", target: nil, action: nil)
    private let enableButton = NSButton(title: "Enable Sign-In Helper…", target: nil, action: nil)
    private var task: Task<Void, Never>?
    private var request: BrowserSignInHandoff.Request?
    private var started = false
    private var extensionID: String { (Bundle.main.bundleIdentifier ?? "") + ".SafariSignIn" }

    init(onCookies: @escaping ([String: String]) -> Void) {
        self.onCookies = onCookies
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 245),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Log in to Messenger"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        let title = NSTextField(labelWithString: "Sign in with your browser")
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString: "Sign in to Facebook in your default browser. Hermes will continue automatically when you’re done.")
        detail.textColor = .secondaryLabelColor
        signInButton.target = self
        signInButton.action = #selector(signIn)
        signInButton.bezelStyle = .rounded
        enableButton.target = self
        enableButton.action = #selector(enableHelper)
        enableButton.bezelStyle = .rounded
        enableButton.isHidden = true
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = .systemFont(ofSize: 12)
        let buttons = NSStackView(views: [signInButton, enableButton])
        buttons.spacing = 12
        let stack = NSStackView(views: [title, detail, buttons, statusLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        window.contentView = content
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        if !started { signIn() }
    }

    @objc private func signIn() {
        cancelHandoff()
        started = true
        signInButton.title = "Open Browser Again"
        statusLabel.textColor = .secondaryLabelColor
        guard let login = URL(string: "https://www.facebook.com/login/") else { return }
        guard let browser = NSWorkspace.shared.urlForApplication(toOpen: login),
              Bundle(url: browser)?.bundleIdentifier == "com.apple.Safari" else {
            showError("Automatic sign-in is currently available with Safari as your default browser.")
            return
        }
        guard let directory = BrowserSignInHandoff.folder else {
            showError("Hermes couldn’t start browser sign-in. Please reopen Hermes and try again.")
            return
        }
        task = Task { [weak self] in
            guard let self else { return }
            if !(await helperEnabled()) {
                signInButton.isHidden = true
                enableButton.isHidden = false
                statusLabel.stringValue = "Enable Hermes Sign In in Safari once, and allow it on Facebook. Then sign-in finishes automatically."
                while !Task.isCancelled, !(await helperEnabled()) {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
            guard !Task.isCancelled else { return }
            enableButton.isHidden = true
            signInButton.isHidden = false
            do {
                let pending = try BrowserSignInHandoff.begin(accountKey: Accounts.active, in: directory)
                request = pending
                guard var components = URLComponents(url: login, resolvingAgainstBaseURL: false) else { throw CocoaError(.fileReadUnknown) }
                components.queryItems = [URLQueryItem(name: "hermes_signin", value: pending.id)]
                guard let url = components.url else { throw CocoaError(.fileReadUnknown) }
                statusLabel.stringValue = "Finish signing in in Safari. If Safari asks, allow Hermes Sign In on Facebook."
                guard NSWorkspace.shared.open(url) else { throw CocoaError(.fileReadUnknown) }
                let deadline = Date().addingTimeInterval(BrowserSignInHandoff.lifetime)
                while !Task.isCancelled, Date() < deadline {
                    if let cookies = BrowserSignInHandoff.take(for: pending, in: directory) {
                        request = nil
                        signInButton.isEnabled = false
                        statusLabel.stringValue = "Finishing sign-in…"
                        NSApp.activate()
                        onCookies(cookies)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(500))
                }
                if !Task.isCancelled { showError("Sign-in timed out. Choose Sign In to try again.") }
            } catch {
                if !Task.isCancelled { showError("Browser sign-in couldn’t finish. Please try again.") }
            }
        }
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
        signInButton.isHidden = false
        signInButton.isEnabled = true
        signInButton.title = "Sign In"
        statusLabel.stringValue = message
        statusLabel.textColor = .systemRed
    }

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
