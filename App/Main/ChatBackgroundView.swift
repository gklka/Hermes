import AppKit

/// A chat theme's background, behind the messages: the theme's colors at once, then its
/// picture scaled to cover the view (fixed while the messages scroll over it, as in Messenger's
/// apps). Follows the appearance; empty for themes without a background.
final class ChatBackgroundView: NSView {
    private let gradientLayer = CAGradientLayer()
    private let imageLayer = CALayer()
    private var theme: ChatTheme?
    private var threadID: String?
    /// The picture the image layer shows (or is loading), so a reload of the same doesn't blink.
    private var shownBackgroundID: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        // The view isn't flipped, so y = 1 is the top.
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0)
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        layer?.addSublayer(gradientLayer)
        layer?.addSublayer(imageLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Clicks go to the messages above it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(theme: ChatTheme?, threadID: String?) {
        guard theme != self.theme || threadID != self.threadID else { return }
        self.theme = theme
        self.threadID = threadID
        apply()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        imageLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        apply()
    }

    private var variant: ChatTheme.Variant? {
        guard let theme else { return nil }
        return effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? theme.dark : theme.light
    }

    private func apply() {
        let variant = variant
        let colors = BubbleColors.colors(variant?.backgroundColors)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.colors = (colors.count == 1 ? colors + colors : colors).map(\.cgColor)
        gradientLayer.isHidden = colors.isEmpty
        CATransaction.commit()
        guard let id = variant?.backgroundID, let link = variant?.backgroundURL, let url = URL(string: link) else {
            shownBackgroundID = nil
            imageLayer.contents = nil
            return
        }
        guard id != shownBackgroundID else { return }
        shownBackgroundID = id
        if let image = ThemeBackgrounds.shared.stored(id) {
            show(image, animated: false)
            return
        }
        imageLayer.contents = nil
        let threadID = threadID
        Task { [weak self] in
            let image = await ThemeBackgrounds.shared.image(id: id, url: url, threadID: threadID)
            guard let self, self.shownBackgroundID == id, let image else { return }
            self.show(image, animated: true)
        }
    }

    private func show(_ image: NSImage, animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.25)
        imageLayer.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        CATransaction.commit()
    }
}

/// Theme background pictures, kept on disk by their asset ID (the links to them expire, the ID
/// doesn't) and in memory while shown.
final class ThemeBackgrounds {
    static let shared = ThemeBackgrounds()

    private let directory = AppData.folder.appendingPathComponent("themebackgrounds", isDirectory: true)
    private let memory = NSCache<NSString, NSImage>()
    private var loading: [String: Task<NSImage?, Never>] = [:]
    /// Chats whose expired links were refreshed this session (once each, so a bad link can't
    /// loop).
    private var refreshed: Set<String> = []

    private init() {
        memory.countLimit = 4
    }

    /// The asset IDs are numbers; anything else isn't used as a file name.
    private func file(_ id: String) -> URL? {
        guard !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
        return directory.appendingPathComponent("\(id).png")
    }

    /// Already downloaded: at once.
    func stored(_ id: String) -> NSImage? {
        if let image = memory.object(forKey: id as NSString) { return image }
        guard let file = file(id), let image = NSImage(contentsOf: file) else { return nil }
        memory.setObject(image, forKey: id as NSString)
        return image
    }

    /// Downloads the picture (once, however many views ask). An expired link makes the core
    /// fetch the chat's theme again, which sends the chat with a fresh link.
    func image(id: String, url: URL, threadID: String?) async -> NSImage? {
        if let image = stored(id) { return image }
        if let task = loading[id] { return await task.value }
        let task = Task<NSImage?, Never> { [directory] in
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let image = NSImage(data: data) else { return nil }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let file = self.file(id) { try? data.write(to: file, options: .atomic) }
            return image
        }
        loading[id] = task
        let image = await task.value
        loading[id] = nil
        if let image {
            memory.setObject(image, forKey: id as NSString)
        } else if let threadID, refreshed.insert(threadID).inserted {
            CoreBridge.shared.log("ThemeBackgrounds: couldn't download \(id), refreshing the theme")
            struct Params: Encodable { let threadID: String }
            Task { try? await CoreBridge.shared.call("threads.refreshThemeAssets", Params(threadID: threadID)) }
        }
        return image
    }

    /// Forgets the downloaded pictures (logging out).
    func clear() {
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: directory)
    }
}
