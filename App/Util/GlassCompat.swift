import AppKit

// Compatibility layer so Hermes also runs on macOS 15 (Sequoia) and 14.
//
// Liquid Glass (NSGlassEffectView, the .glass bezel style, tint prominence) only exists in the
// macOS 26 SDK and OS. Everything here uses the real thing on macOS 26+ and a classic
// material / bezel before that. `#if compiler(>=6.2)` keeps it compiling with Xcode 16.x
// (macOS 15 SDK) too; `#available` picks the right path at runtime.

/// A rounded background that is Liquid Glass on macOS 26+ and a blurred material before.
/// Same surface as `NSGlassEffectView` (`cornerRadius`, `contentView`).
final class GlassBackgroundView: NSView {
    var cornerRadius: CGFloat = 0 {
        didSet { applyCornerRadius() }
    }

    var contentView: NSView? {
        didSet { installContent(replacing: oldValue) }
    }

    private let backing: NSView
    private let usesRealGlass: Bool

    /// `blending`: how the fallback material blurs. Use `.behindWindow` for a clear, borderless panel.
    init(fallbackBlending blending: NSVisualEffectView.BlendingMode = .withinWindow) {
        var real = false
        var view: NSView?
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            view = NSGlassEffectView()
            real = true
        }
        #endif
        if view == nil {
            let effect = NSVisualEffectView()
            effect.material = .popover
            effect.blendingMode = blending
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.masksToBounds = true
            effect.layer?.cornerCurve = .continuous
            effect.layer?.borderWidth = 0.5
            view = effect
        }
        backing = view ?? NSView()
        usesRealGlass = real
        super.init(frame: .zero)
        backing.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backing)
        NSLayoutConstraint.activate([
            backing.leadingAnchor.constraint(equalTo: leadingAnchor),
            backing.trailingAnchor.constraint(equalTo: trailingAnchor),
            backing.topAnchor.constraint(equalTo: topAnchor),
            backing.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        updateBorderColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderColor()
    }

    private func updateBorderColor() {
        guard !usesRealGlass else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            backing.layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    private func applyCornerRadius() {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), let glass = backing as? NSGlassEffectView {
            glass.cornerRadius = cornerRadius
            return
        }
        #endif
        backing.layer?.cornerRadius = cornerRadius
    }

    private func installContent(replacing old: NSView?) {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), let glass = backing as? NSGlassEffectView {
            glass.contentView = contentView
            return
        }
        #endif
        old?.removeFromSuperview()
        guard let content = contentView else { return }
        content.frame = backing.bounds
        backing.addSubview(content)
        if content.translatesAutoresizingMaskIntoConstraints {
            content.autoresizingMask = [.width, .height]
        } else {
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: backing.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: backing.trailingAnchor),
                content.topAnchor.constraint(equalTo: backing.topAnchor),
                content.bottomAnchor.constraint(equalTo: backing.bottomAnchor),
            ])
        }
    }
}

enum GlassButtonShape { case circle, capsule }

extension NSButton {
    /// Liquid Glass bezel on macOS 26+, a circular / rounded bezel before.
    func useGlassBezel(_ shape: GlassButtonShape) {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            bezelStyle = .glass
            borderShape = shape == .circle ? .circle : .capsule
            return
        }
        #endif
        bezelStyle = shape == .circle ? .circular : .rounded
    }

    /// The prominent (accent colored) look of a main action.
    func useProminentTint() {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            tintProminence = .primary
            return
        }
        #endif
        bezelColor = .controlAccentColor
    }
}
