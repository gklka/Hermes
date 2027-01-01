import Foundation

/// The network an account is on. The raw values are LibHermes's (apiAccount.Service, where
/// Messenger is left out) and the Safari helper's (background.js).
nonisolated enum MessagingService: String, Codable, CaseIterable, Sendable {
    case messenger, instagram

    /// What its messages are called in the app.
    var name: String {
        switch self {
        case .messenger: "Messenger"
        case .instagram: "Instagram"
        }
    }

    /// The website its accounts sign in on.
    var siteName: String {
        switch self {
        case .messenger: "Facebook"
        case .instagram: "Instagram"
        }
    }

    var domain: String {
        switch self {
        case .messenger: "facebook.com"
        case .instagram: "instagram.com"
        }
    }

    var origin: String { "https://www.\(domain)" }

    var loginURL: URL? {
        switch self {
        case .messenger: url("/login/")
        case .instagram: url("/accounts/login/")
        }
    }

    /// The messages page, for a chat whose own address isn't known.
    var inboxPath: String {
        switch self {
        case .messenger: "/messages/"
        case .instagram: "/direct/inbox/"
        }
    }

    /// A page on the website, by its path ("/messages/").
    func url(_ path: String) -> URL? { URL(string: origin + path) }

    // MARK: - Session cookies

    /// The cookie naming the signed-in user (a number).
    var userCookie: String {
        switch self {
        case .messenger: "c_user"
        case .instagram: "ds_user_id"
        }
    }

    /// The cookies a session needs besides `userCookie`.
    var sessionCookies: [String] {
        switch self {
        case .messenger: ["xs"]
        case .instagram: ["sessionid", "csrftoken"]
        }
    }
}
