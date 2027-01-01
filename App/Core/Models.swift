import Foundation

/// Direct LibHermes history requests, including backfills started by scrolling.
nonisolated struct HistoryActivityEvent: Decodable {
    let threadID: String
    let running: Bool
    let count: Int
    let error: String?
}

/// LibHermes history.status / history.restore.
nonisolated struct HistoryStatus: Decodable {
    let ready: Bool
    let needsPIN: Bool
}

/// LibHermes history.fetch / history.older.
nonisolated struct HistoryPage: Decodable {
    let fetched: Int
    let received: Int
    let hasMore: Bool
    let nextBefore: Int64
    let repairPending: Bool?
}

/// Mirrors the JSON shapes emitted by LibHermes (LibHermes/api.go).

struct Participant: Codable, Hashable {
    let id: String
    var name: String
    /// The person's real Facebook name when `name` has been replaced by their contact nickname
    /// (Prefer Nicknames); nil otherwise. Shown as the hover tooltip.
    var realName: String?
    var avatarURL: String?
    /// Their Instagram username; nil on Messenger.
    var username: String?
    /// Last message timestamp (ms) this participant has read.
    var readWatermark: Int64?
    /// What Messenger's people search says about someone ("Friends", a mutual friend).
    var detail: String?
}

struct Conversation: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    /// The chat's real name when `name` has been changed by Prefer Nicknames (a 1:1's other
    /// person, or members swapped into an auto-composed group name); nil otherwise. The tooltip.
    var realName: String?
    /// The name was set on Facebook (not composed from members), so it's kept as-is.
    var hasCustomName: Bool
    var avatarURL: String?
    var snippet: String
    var snippetSenderID: String?
    /// The latest message was unsent by `snippetSenderID` (so there's no snippet text).
    var snippetUnsent: Bool?
    /// Milliseconds since epoch.
    var lastActivity: Int64
    var unreadCount: Int
    var isGroup: Bool
    var supportsEveryoneMention: Bool?
    var isEncrypted: Bool
    var isMuted: Bool
    var isMarketplace: Bool
    /// For a message request (someone you're not connected with wrote; ChatStore.requests),
    /// the list it's in.
    var requestList: RequestList?
    var participants: [Participant]
    /// The chat's custom Messenger theme for outgoing bubbles: one color, or several for a
    /// gradient (top to bottom of the visible chat). Nil for the default theme.
    var bubbleColors: [String]?
    /// The dark variant's colors, when the theme has different ones.
    var bubbleColorsDark: [String]?
    /// The theme's background and incoming bubble colors; nil for themes without any.
    var theme: ChatTheme?
    /// The chat's custom quick reaction emoji (the like button). Nil for the default like.
    var quickEmoji: String?
    /// Pinned messages' IDs, newest pin first (synced from Messenger).
    var pinnedMessageIDs: [String]?

    var lastActivityDate: Date { Date(timeIntervalSince1970: TimeInterval(lastActivity) / 1000) }

    var isRequest: Bool { requestList != nil }

    /// The other person's Instagram username, in a 1:1 chat (whose ID is theirs).
    var otherUsername: String? { participants.first { $0.id == id }?.username }
}

/// What a chat's Messenger theme shows besides the outgoing bubbles, per appearance.
struct ChatTheme: Codable, Hashable {
    struct Variant: Codable, Hashable {
        /// The background picture: a signed CDN link that expires after a few days. The ID stays
        /// the same, so the downloaded file is kept by it.
        var backgroundID: String?
        var backgroundURL: String?
        /// Fill around (and before) the picture, "#rrggbb" top to bottom.
        var backgroundColors: [String]?
        /// The incoming bubbles' colors and text color.
        var incomingColors: [String]?
        var incomingTextColor: String?
    }
    var light: Variant
    var dark: Variant
}

/// Messenger's two lists of message requests (the tabs of its Requests page).
enum RequestList: String, Codable, CaseIterable {
    case mayKnow, spam

    var title: String {
        switch self {
        case .mayKnow: "You May Know"
        case .spam: "Spam"
        }
    }
}

struct Reaction: Codable, Hashable {
    let senderID: String
    let emoji: String
    /// When it was sent (ms); nil when unknown (stored before Hermes kept it, or from the web app).
    var timestamp: Int64?
}

struct ReplyPreview: Codable, Hashable {
    let messageID: String
    let senderID: String?
    let text: String
}

struct Attachment: Codable, Hashable {
    enum Kind: String, Codable {
        case image, gif, video, audio, sticker, file, link
        /// A call in the chat (the message's sender called); see `call`.
        case call
        /// A poll (see `poll`), on the system message saying it was created. Messages about
        /// changes to it have one too, without options (only the first message shows the poll).
        case poll
        /// A shared location (see `location`): a point on a map, maybe live.
        case location
    }

    let id: String
    let kind: Kind
    var url: String?
    var previewURL: String?
    var localPath: String?
    var width: Int?
    var height: Int?
    var filename: String?
    var mimeType: String?
    var title: String?
    /// A shared post/reel/story card's description line and where it's from (e.g. "Instagram").
    var subtitle: String?
    var source: String?
    var call: Call?
    var poll: Poll?
    var location: Location?

    struct Location: Codable, Hashable {
        let latitude: Double
        let longitude: Double
        var name: String?
        var address: String?
        var live: Bool?
    }

    struct Call: Codable, Hashable {
        enum Outcome: String, Codable {
            /// Ringing or going on.
            case started, ended, missed
        }

        let isVideo: Bool
        let outcome: Outcome
        /// Seconds, when known (encrypted chats).
        var duration: Int?
        /// Messenger's own wording of the duration ("9 perc"), in regular chats.
        var durationText: String?
    }
}

/// A group chat's poll (apiPoll).
struct Poll: Codable, Hashable {
    let id: String
    var question: String?
    /// In the order they were added. The card only knows the first three until the votes are synced; then
    /// `moreCount` is how many more there are.
    var options: [Option]
    var moreCount: Int?
    /// Messenger's own wording of the card's button ("Vote", "Change vote"), for when the votes
    /// aren't known here.
    var buttonTitle: String?
    /// The votes are known here (the options have IDs, counts and voters).
    var isComplete: Bool?

    struct Option: Codable, Hashable {
        let id: String
        var text: String
        var voteCount: Int
        /// The share of the chat's members who voted for it.
        var percent: Int
        var voted: Bool?
        /// Who voted for it; the card may only have their pictures.
        var voters: [Participant]
    }

    var hasVoted: Bool { options.contains { $0.voted == true } }
}

/// An option added while voting (apiNewPollOption), and whether you vote for it.
struct NewPollOption: Codable, Hashable {
    let text: String
    let voted: Bool
}

extension Attachment.Kind {
    /// What an attachment of this kind is called, where it has no name of its own.
    var label: String {
        switch self {
        case .image: "Photo"
        case .gif: "GIF"
        case .sticker: "Sticker"
        case .video: "Video"
        case .audio: "Voice Message"
        case .file: "File"
        case .link: "Link"
        case .call: "Call"
        case .poll: "Poll"
        case .location: "Location"
        }
    }
}

struct ChatMessage: Codable, Identifiable, Hashable {
    enum Status: String, Codable {
        /// Sent here, not confirmed by the server yet (a local echo).
        case pending
        case sent
        /// Set by the app when the send request fails.
        case failed
    }

    let id: String
    let threadID: String
    let senderID: String
    let isFromMe: Bool
    /// Admin/system notices ("X named the group…"), shown centered without a bubble.
    let isSystem: Bool
    var text: String
    /// Milliseconds since epoch.
    let timestamp: Int64
    var attachments: [Attachment]
    var replyTo: ReplyPreview?
    var reactions: [Reaction]
    var status: Status
    var isUnsent: Bool
    var isEdited: Bool
    /// Pinned in this chat (synced from Messenger).
    var isPinned: Bool?
    /// Earlier versions of an edited message (oldest first), as far as the app saw them.
    var previousTexts: [String]?
    /// Set for messages created locally before the server echoed them back.
    var pendingID: String?
    /// People (or @everyone) tagged in the text.
    var mentions: [Mention]?

    var date: Date { Date(timeIntervalSince1970: TimeInterval(timestamp) / 1000) }
}

/// A tag in a message's text ("@Anna"), apiMention. The range counts UTF-16 code units (NSString's).
struct Mention: Codable, Hashable {
    let offset: Int
    let length: Int
    /// The person tagged; nil for the whole chat (@everyone).
    let userID: String?

    var range: NSRange { NSRange(location: offset, length: length) }
}

struct Account: Codable, Hashable {
    let id: String
    let name: String
    var avatarURL: String?
    /// The network it's on; nil for Messenger.
    var service: MessagingService?
    /// The Instagram username.
    var username: String?
    /// Who the session cookies name, when that isn't `id` (Instagram).
    var sessionUserID: String?
}

enum ConnectionState: String, Codable {
    case loggedOut, connecting, connected, disconnected
}

// MARK: - Event payloads

struct StateEvent: Decodable {
    let state: ConnectionState
    let account: Account?
    let error: String?
}

/// A live encrypted Messenger call notification. The ID stays the same when the call ends.
struct IncomingCallEvent: Decodable {
    let id: String
    let threadID: String
    let callerID: String
    let isVideo: Bool
    /// Milliseconds since epoch.
    let timestamp: Int64
    let isRinging: Bool
}

struct MessageRemovedEvent: Decodable {
    let threadID: String
    let messageID: String
}

/// messages.fetchOlder's result (apiFetchOlderResult): one page of history from Messenger.
struct FetchOlderResult: Decodable {
    let fetched: Int
    let hasMore: Bool
}

/// The chat was read up to `timestamp`, here or on another device (apiThreadReadEvent).
struct ThreadReadEvent: Decodable {
    let threadID: String
    /// Milliseconds since epoch.
    let timestamp: Int64
}

/// Someone else reacted to one of your messages (apiReactionEvent), for a notification.
struct ReactionEvent: Decodable {
    let threadID: String
    let messageID: String
    let senderID: String
    let emoji: String
    /// Milliseconds since epoch.
    let timestamp: Int64
    let messageText: String
}

struct ThreadRemovedEvent: Decodable {
    let threadID: String
}

struct TypingEvent: Decodable {
    let threadID: String
    let senderID: String
    let isTyping: Bool
}

struct PresenceEvent: Decodable {
    let userID: String
    let isOnline: Bool
    /// Milliseconds since 1970; 0 if the contact hides it.
    let lastSeen: Int64
}

struct ReadReceiptEvent: Decodable {
    let threadID: String
    let readerID: String
    let timestamp: Int64
}

struct PendingResolvedEvent: Decodable {
    let threadID: String
    let pendingID: String
    let messageID: String?
    let error: String?
}

struct MessagesPage: Decodable {
    let messages: [ChatMessage]
    let hasMore: Bool
}
