import AppKit

/// The Account menu: the accounts on this Mac with their pictures (the ones whose chats are shown
/// ticked; choosing another relaunches with it), then Log Out for each that's shown.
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
            let isShown = account.key == Accounts.active || ChatStore.shared.isRunning(account.key)
            item.state = isShown ? .on : .off
            let picture = NSImage(contentsOf: Accounts.pictureFile(for: account.key))
            item.image = RoundAvatar.image(picture, name: name, size: 20)
            // macOS 27 hides menu items' images unless asked to show them.
            #if HERMES_MACOS27_SDK
            if #available(macOS 27.0, *) { item.preferredImageVisibility = .visible }
            #endif
            var details: [String] = []
            // Which network, once there are accounts on both.
            if Set(accounts.map { $0.service ?? .messenger }).count > 1 {
                details.append((account.service ?? .messenger).name)
            }
            if !isShown, account.key == ChatStore.shared.companionKey {
                // Its session ended: choosing it relaunches with its login.
                details.append("Signed out, choose to sign in")
            }
            if accounts.count > 1, Accounts.isMainAccount(account) {
                details.append("Main account, in Spotlight, Siri and Shortcuts")
            }
            if !details.isEmpty {
                let detail = details.joined(separator: " · ")
                if #available(macOS 14.4, *) {
                    item.subtitle = detail
                } else {
                    item.toolTip = detail
                }
            }
            menu.addItem(item)
        }
        if !accounts.isEmpty { menu.addItem(.separator()) }
        let shown = accounts.filter { $0.key == Accounts.active || ChatStore.shared.isRunning($0.key) }
        for account in shown {
            // Both can have the same name.
            let name = account.name ?? "Account"
            let title = shown.count > 1 ? "\(name) (\((account.service ?? .messenger).name))" : name
            menu.addItem(withTitle: "Log Out \(title)…", action: #selector(AppDelegate.logOut(_:)), keyEquivalent: "")
                .representedObject = account.key
        }
        if shown.isEmpty {
            menu.addItem(withTitle: "Log Out…", action: #selector(AppDelegate.logOut(_:)), keyEquivalent: "")
        }
    }
}
