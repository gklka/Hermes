import AppKit
import AVFoundation

enum BubbleColors {
    /// The official app's default outgoing bubble color ("Messenger blue"), in the light variant.
    static let outgoing = NSColor(srgbRed: 0, green: 0.6, blue: 1, alpha: 1)
    /// Black or white, whichever reads better on the bubble; for a gradient, on its colors on
    /// average (Messenger's gradients start light and end dark, and a bubble shows any part).
    static func contrastingText(on colors: [NSColor]) -> NSColor {
        let luminances = colors.map { color -> CGFloat in
            let resolved = color.usingColorSpace(.sRGB) ?? color
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            resolved.getRed(&red, green: &green, blue: &blue, alpha: nil)
            return 0.2126 * red + 0.7152 * green + 0.0722 * blue
        }
        guard !luminances.isEmpty else { return .white }
        return luminances.reduce(0, +) / CGFloat(luminances.count) > 0.55 ? NSColor.black : NSColor.white
    }

    /// Whether the app is in dark mode. The app's appearance, not a view's or the current drawing
    /// one: right after a switch, reused cells and NSAppearance.currentDrawing() can still have
    /// the old one, and nothing in Hermes sets its own appearance.
    static var darkMode: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
    static let incoming = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.23, green: 0.23, blue: 0.24, alpha: 1)
            : NSColor(srgbRed: 0.91, green: 0.91, blue: 0.92, alpha: 1)
    }

    /// A chat's custom Messenger theme colors ("#rrggbb"), both variants: the light one, and
    /// the dark one (the light's when the theme has no dark variant). Both fall back to solid
    /// Messenger blue — the official app's default theme — when the chat has no custom colors.
    static func pair(_ hexLight: [String]?, _ hexDark: [String]?) -> (light: [NSColor], dark: [NSColor]) {
        let light = colors(hexLight)
        let dark = colors(hexDark)
        let resolvedLight = !light.isEmpty ? light : (!dark.isEmpty ? dark : defaultLight.compactMap { color($0) })
        let resolvedDark = !dark.isEmpty ? dark : (!light.isEmpty ? light : defaultDark.compactMap { color($0) })
        return (resolvedLight, resolvedDark)
    }

    /// A chat's theme colors for the current appearance.
    static func theme(_ hexColors: [String]?, dark hexColorsDark: [String]? = nil) -> [NSColor] {
        let both = pair(hexColors, hexColorsDark)
        return variant(both.light, dark: both.dark)
    }

    /// The variant that matches the current appearance.
    static func variant(_ light: [NSColor], dark: [NSColor]?) -> [NSColor] {
        if darkMode, let dark, !dark.isEmpty { return dark }
        return light
    }

    /// A chat's custom Messenger theme colors ("#rrggbb") as they are, empty when it has none.
    static func colors(_ hexColors: [String]?) -> [NSColor] {
        (hexColors ?? []).compactMap { color($0) }
    }

    /// A "#rrggbb" string as a color, nil when malformed.
    static func color(_ hex: String) -> NSColor? {
        guard hex.count == 7, hex.hasPrefix("#"), let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }

    /// Messenger's default theme: solid blue bubbles, a different blue in the dark variant.
    static let defaultLight = ["#0099ff"]
    static let defaultDark = ["#0e92eb"]
}

/// The chat's measurements, shared by its bubbles and rows.
enum BubbleMetrics {
    static let cornerRadius: CGFloat = 17
    /// Around a bubble's text.
    static let textInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 12)
    /// From the chat's sides to the bubbles.
    static let sideInset: CGFloat = 14
    /// Incoming bubbles in group chats, which leave room for the sender's picture.
    static let avatarSideInset: CGFloat = 44
    /// From the chat's sides to captions under bubbles ("Sent", "Edited").
    static let captionSideInset: CGFloat = 18
    static let font = NSFont.systemFont(ofSize: 14)
}

/// An image view that's never a drop target (NSImageView registers for image drags and then
/// refuses them when not editable), so files dropped on a photo reach the chat's drop target.
final class DisplayImageView: NSImageView {
    override func registerForDraggedTypes(_ newTypes: [NSPasteboard.PasteboardType]) {}
}

/// Plays a looping, silent video, filling its bounds — how Messenger and WhatsApp "GIFs" (really
/// MP4s) are shown in a bubble. It plays only while on screen.
final class LoopingVideoView: NSView {
    private let playerLayer = AVPlayerLayer()
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspectFill
        layer?.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
    }

    func load(_ url: URL) {
        let queue = AVQueuePlayer()
        queue.isMuted = true
        looper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: url))
        player = queue
        playerLayer.player = queue
        if window != nil { queue.play() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { player?.pause() } else { player?.play() }
    }
}

/// A rounded rectangle whose color resolves with the current appearance.
final class BubbleView: NSView {
    var color: NSColor = BubbleColors.incoming {
        didSet { needsDisplay = true }
    }

    /// Gradient themes: like Messenger, the gradient spans the visible chat, so a bubble's color
    /// depends on where it is on screen. See `alignGradient(to:)`.
    var gradientColors: [NSColor]? {
        didSet { needsDisplay = true }
    }

    private var gradientLayer: CAGradientLayer?
    private var gradientArea: NSRect = .zero

    /// Shown over the whole bubble when set.
    var cursor: NSCursor? {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    override func resetCursorRects() {
        if let cursor { addCursorRect(bounds, cursor: cursor) }
    }

    /// Called when the bubble's background is pressed (to select the message on mouse down). When
    /// set, the press isn't passed on, so the messages table doesn't start its own tracking.
    var onMouseDown: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if let onMouseDown {
            onMouseDown()
        } else {
            super.mouseDown(with: event)
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = BubbleMetrics.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        // A bubble shares the message's vertical stack with a link-preview card, which pins itself
        // to a fixed 300pt width. With a leading-aligned stack the column would otherwise settle at
        // that 300pt and squeeze the bubble (and the text pinned inside it) down to it, clipping any
        // longer text. Resisting compression lets the bubble hold its own content width, forcing the
        // column wider than the card (up to the text view's maxWidth); hugging keeps it from growing
        // past its content when a sibling is narrower.
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The corner radius for a bubble this tall: one-line bubbles are capsules (a radius over
    /// half the height would distort the continuous corners).
    static func cornerRadius(forHeight height: CGFloat) -> CGFloat {
        min(BubbleMetrics.cornerRadius, height / 2)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = Self.cornerRadius(forHeight: bounds.height)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let gradientColors, gradientColors.count > 1 else {
            gradientLayer?.isHidden = true
            layer?.backgroundColor = color.cgColor
            return
        }
        let gradient = gradientLayer ?? CAGradientLayer()
        if gradientLayer == nil {
            // The view isn't flipped, so y = 1 is the top.
            gradient.startPoint = CGPoint(x: 0.5, y: 1)
            gradient.endPoint = CGPoint(x: 0.5, y: 0)
            layer?.insertSublayer(gradient, at: 0)
            gradientLayer = gradient
        }
        gradient.colors = gradientColors.map(\.cgColor)
        gradient.isHidden = false
        layer?.backgroundColor = nil
        alignGradient(to: gradientArea)
    }

    /// Stretches the gradient over `area` (the visible chat, in this view's coordinates).
    func alignGradient(to area: NSRect) {
        gradientArea = area
        guard let gradientLayer, !gradientLayer.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = area
        CATransaction.commit()
    }
}
