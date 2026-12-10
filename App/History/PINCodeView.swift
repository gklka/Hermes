import AppKit

/// The Messenger PIN as six large cells, like Messenger's own restore screen: typed digits show
/// as dots, the next cell is outlined, Delete removes the last one, and ⌘V pastes a PIN.
final class PINCodeView: NSView {
    static let length = 6

    /// The digits typed so far (only digits, at most six).
    private(set) var pin = "" {
        didSet {
            needsDisplay = true
            onChange?(pin)
            if pin.count == Self.length, oldValue.count < Self.length { onComplete?(pin) }
        }
    }
    var onChange: ((String) -> Void)?
    /// The sixth digit was entered.
    var onComplete: ((String) -> Void)?

    private let cellSize = NSSize(width: 46, height: 58)
    private let spacing: CGFloat = 10

    init() {
        let width = cellSize.width * CGFloat(Self.length) + spacing * CGFloat(Self.length - 1)
        // Room around the cells for the focus outline.
        super.init(frame: NSRect(x: 0, y: 0, width: width + 6, height: cellSize.height + 6))
        setAccessibilityElement(true)
        setAccessibilityRole(.textField)
        setAccessibilitySubrole(.secureTextField)
        setAccessibilityLabel("Messenger PIN")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Forgets what was typed.
    func clear() { pin = "" }

    // MARK: - Drawing

    override var isFlipped: Bool { true }

    private var isFocused: Bool { window?.isKeyWindow == true && window?.firstResponder === self }

    override func draw(_ dirtyRect: NSRect) {
        let focused = isFocused
        let current = min(pin.count, Self.length - 1)
        for index in 0..<Self.length {
            let cell = NSRect(x: 3 + CGFloat(index) * (cellSize.width + spacing), y: 3,
                              width: cellSize.width, height: cellSize.height)
            let shape = NSBezierPath(roundedRect: cell, xRadius: 9, yRadius: 9)
            NSColor.quaternaryLabelColor.setFill()
            shape.fill()
            if focused, index == current {
                let outline = NSBezierPath(roundedRect: cell.insetBy(dx: -1.5, dy: -1.5), xRadius: 10.5, yRadius: 10.5)
                outline.lineWidth = 3
                NSColor.controlAccentColor.setStroke()
                outline.stroke()
            }
            let filled = index < pin.count
            let mark = filled ? "●" : "–"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: filled ? 20 : 24, weight: .semibold),
                .foregroundColor: filled ? NSColor.labelColor : NSColor.tertiaryLabelColor,
            ]
            let size = mark.size(withAttributes: attributes)
            mark.draw(at: NSPoint(x: cell.midX - size.width / 2, y: cell.midY - size.height / 2), withAttributes: attributes)
        }
    }

    // MARK: - Typing

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        NotificationCenter.default.removeObserver(self)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowKeyChanged), name: name, object: newWindow)
        }
    }

    @objc private func windowKeyChanged() { needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        // Return, Escape and ⌘-shortcuts go to the alert's buttons and the menus.
        guard event.modifierFlags.intersection([.command, .control]).isEmpty,
              let characters = event.charactersIgnoringModifiers else {
            super.keyDown(with: event)
            return
        }
        if characters == "\u{7F}" || characters == "\u{F728}" {
            if !pin.isEmpty { pin.removeLast() }
        } else if characters.count == 1, let digit = characters.first, digit.isASCII, digit.isNumber {
            if pin.count < Self.length { pin.append(digit) }
        } else {
            super.keyDown(with: event)
        }
    }

    /// ⌘V: the digits of the copied text (a PIN copied with spaces or dashes still works).
    @objc func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        let digits = text.filter { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return }
        pin = String((pin + digits).prefix(Self.length))
    }

}

extension PINCodeView: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(paste(_:)) && NSPasteboard.general.string(forType: .string) != nil
    }
}
