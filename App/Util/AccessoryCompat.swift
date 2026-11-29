import AppKit

// Split view item accessories (a search bar docked above a chat, the compose bar docked below
// it) are `NSSplitViewItemAccessoryViewController`, new in macOS 26. There the content scrolls
// under them with a soft edge. Before macOS 26, the content is hosted in a view controller that
// stacks the accessory views above and below it instead.

/// A view docked at the top or bottom of a split view item.
@MainActor
final class SplitAccessory {
    let view: NSView

    /// The real accessory controller on macOS 26+; nil before.
    private(set) var native: NSViewController?

    init(_ view: NSView) {
        self.view = view
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let accessory = NSSplitViewItemAccessoryViewController()
            accessory.view = view
            accessory.automaticallyAppliesContentInsets = false
            if #available(macOS 26.1, *) {
                accessory.preferredScrollEdgeEffectStyle = .soft
            }
            native = accessory
        }
        #endif
    }

    var isHidden: Bool {
        get {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *), let accessory = native as? NSSplitViewItemAccessoryViewController {
                return accessory.isHidden
            }
            #endif
            return view.isHidden
        }
        set {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *), let accessory = native as? NSSplitViewItemAccessoryViewController {
                accessory.isHidden = newValue
                return
            }
            #endif
            view.isHidden = newValue
        }
    }
}

extension NSSplitViewItem {
    /// A split view item for `content` with accessories docked above (`top`) and below (`bottom`).
    /// `sidebar`: make it a sidebar item.
    @MainActor
    static func docked(
        _ content: NSViewController, sidebar: Bool = false,
        top: [SplitAccessory] = [], bottom: [SplitAccessory] = []
    ) -> NSSplitViewItem {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let item = sidebar ? NSSplitViewItem(sidebarWithViewController: content) : NSSplitViewItem(viewController: content)
            for accessory in bottom {
                if let native = accessory.native as? NSSplitViewItemAccessoryViewController {
                    item.addBottomAlignedAccessoryViewController(native)
                }
            }
            for accessory in top {
                if let native = accessory.native as? NSSplitViewItemAccessoryViewController {
                    item.addTopAlignedAccessoryViewController(native)
                }
            }
            return item
        }
        #endif
        let host = AccessoryHostViewController(content: content, top: top.map(\.view), bottom: bottom.map(\.view))
        return sidebar ? NSSplitViewItem(sidebarWithViewController: host) : NSSplitViewItem(viewController: host)
    }
}

/// macOS 15 and earlier: shows `content` between the accessory views, top ones above and bottom
/// ones below. Hiding an accessory view (`isHidden`) collapses its space.
final class AccessoryHostViewController: NSViewController {
    private let content: NSViewController
    private let topViews: [NSView]
    private let bottomViews: [NSView]

    init(content: NSViewController, top: [NSView], bottom: [NSView]) {
        self.content = content
        self.topViews = top
        self.bottomViews = bottom
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        view = root
        addChild(content)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        for accessory in topViews { stack.addArrangedSubview(accessory) }
        stack.addArrangedSubview(content.view)
        for accessory in bottomViews { stack.addArrangedSubview(accessory) }
        // The content takes the leftover height; accessories keep their own.
        content.view.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
        content.view.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .vertical)
        for accessory in topViews + bottomViews {
            accessory.setContentHuggingPriority(.required, for: .vertical)
            accessory.setContentCompressionResistancePriority(.required, for: .vertical)
        }

        root.addSubview(stack)
        // Every arranged view (accessories and content) spans the full width.
        for arranged in topViews + [content.view] + bottomViews {
            NSLayoutConstraint.activate([
                arranged.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
                arranged.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            // Below the titlebar / toolbar.
            stack.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
    }
}
