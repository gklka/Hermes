import AppKit

/// The Account menu: the accounts on this Mac with their pictures (the active one ticked;
/// choosing another relaunches with it), then Log Out.
final class AccountMenu: NSObject, NSMenuDelegate {
    static let shared = AccountMenu()

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let accounts = Accounts.loggedIn
        for (index, account) in accounts.enumerated() {
            let name = account.name ?? "Account"
            // ⇧⌘1–⇧⌘9 (AppKit fills the menu in to find a key equivalent, so they work while it's closed).
            let key = index < 9 ? "\(index + 1)" : ""
            let item = NSMenuItem(title: name, action: #selector(AppDelegate.switchAccount(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = [.command, .shift]
            item.representedObject = account.key
            item.state = account.key == Accounts.active ? .on : .off
            let picture = NSImage(contentsOf: Accounts.pictureFile(for: account.key))
            item.image = RoundAvatar.image(picture, name: name, size: 20)
            // macOS 27 hides menu items' images unless asked to show them.
            #if HERMES_MACOS27_SDK
            if #available(macOS 27.0, *) { item.preferredImageVisibility = .visible }
            #endif
            if accounts.count > 1, Accounts.isMainAccount(account) {
                let detail = "Main account, in Spotlight, Siri and Shortcuts"
                if #available(macOS 14.4, *) {
                    item.subtitle = detail
                } else {
                    item.toolTip = detail
                }
            }
            menu.addItem(item)
        }
        if !accounts.isEmpty { menu.addItem(.separator()) }
        menu.addItem(withTitle: "Log Out…", action: #selector(AppDelegate.logOut(_:)), keyEquivalent: "")
    }
}
