public enum MacShortcutPage: Sendable {
    case collapsed, peek, inbox, review, pairing, setup
}

public enum MacShortcutAction: Equatable, Sendable {
    case openPeeked, backToInbox, dismiss, resume, ignore

    public static func resolve(
        page: MacShortcutPage, hasPeekedCard: Bool, inUse: Bool, sheetAttached: Bool
    ) -> Self {
        switch page {
        case .peek where hasPeekedCard: .openPeeked
        case .review where inUse: sheetAttached ? .ignore : .backToInbox
        case .inbox where inUse, .pairing where inUse, .setup where inUse: .dismiss
        default: .resume
        }
    }
}

public enum MacCardFocus: Hashable, Sendable {
    case options, image, note, attach, send

    public enum Step: Equatable, Sendable {
        case move(MacCardFocus?)
        case passThrough
    }

    public static func step(
        from current: Self?, backward: Bool, hasOptions: Bool, canSend: Bool
    ) -> Step {
        switch (current, backward) {
        case (nil, false), (.options, false): .move(.note)
        case (.note, false): .move(.attach)
        case (.attach, false) where canSend: .move(.send)
        case (.send, true): .move(.attach)
        case (.attach, true): .move(.note)
        case (.note, true) where hasOptions: .move(nil)
        default: .passThrough
        }
    }
}

public struct MacConversationShortcut: Sendable {
    public var hasActiveCard: Bool
    public var hasConversationOrCanLaunch: Bool
    public var sheetAttached: Bool
    public var composing: Bool
    public var webEditing: Bool
    public var launching: Bool
    public var isRepeat: Bool

    public init(
        hasActiveCard: Bool = false,
        hasConversationOrCanLaunch: Bool = false,
        sheetAttached: Bool = false,
        composing: Bool = false,
        webEditing: Bool = false,
        launching: Bool = false,
        isRepeat: Bool = false
    ) {
        self.hasActiveCard = hasActiveCard
        self.hasConversationOrCanLaunch = hasConversationOrCanLaunch
        self.sheetAttached = sheetAttached
        self.composing = composing
        self.webEditing = webEditing
        self.launching = launching
        self.isRepeat = isRepeat
    }

    public var canTrigger: Bool {
        hasActiveCard && hasConversationOrCanLaunch && !sheetAttached
            && !composing && !webEditing && !launching && !isRepeat
    }
}

public extension [String] {
    func steppedChoice(from current: String?, down: Bool) -> String? {
        guard let index = firstIndex(where: { $0.sameBytes(current) }) else {
            return down ? first : last
        }
        return self[Swift.min(Swift.max(index + (down ? 1 : -1), 0), count - 1)]
    }
}
