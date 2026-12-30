import MeatboxCore
import Testing

struct MacShortcutActionTests {
    struct ShortcutCase: Sendable {
        let page: MacShortcutPage
        var hasPeekedCard = false
        var inUse = false
        var sheetAttached = false
        let expected: MacShortcutAction
    }

    static let shortcutCases = [
        ShortcutCase(page: .peek, hasPeekedCard: true, expected: .openPeeked),
        ShortcutCase(page: .peek, expected: .resume),
        ShortcutCase(page: .review, inUse: true, expected: .backToInbox),
        ShortcutCase(page: .review, inUse: true, sheetAttached: true, expected: .ignore),
        ShortcutCase(page: .review, expected: .resume),
        ShortcutCase(page: .review, hasPeekedCard: true, inUse: true, expected: .backToInbox),
        ShortcutCase(page: .inbox, inUse: true, expected: .dismiss),
        ShortcutCase(page: .inbox, expected: .resume),
        ShortcutCase(page: .setup, inUse: true, expected: .dismiss),
        ShortcutCase(page: .pairing, inUse: true, expected: .dismiss),
        ShortcutCase(page: .collapsed, hasPeekedCard: true, expected: .resume),
    ]

    @Test(arguments: shortcutCases)
    func shortcutMatrix(_ item: ShortcutCase) {
        #expect(MacShortcutAction.resolve(
            page: item.page, hasPeekedCard: item.hasPeekedCard,
            inUse: item.inUse, sheetAttached: item.sheetAttached
        ) == item.expected)
    }

    struct TabCase: Sendable {
        let from: MacCardFocus?
        var backward = false
        var hasOptions = true
        var canSend = true
        let expected: MacCardFocus.Step
    }

    static let tabCases = [
        TabCase(from: nil, expected: .move(.note)),
        TabCase(from: .options, expected: .move(.note)),
        TabCase(from: .note, expected: .move(.attach)),
        TabCase(from: .attach, expected: .move(.send)),
        TabCase(from: .attach, canSend: false, expected: .passThrough),
        TabCase(from: .send, expected: .passThrough),
        TabCase(from: .image, expected: .passThrough),
        TabCase(from: .send, backward: true, expected: .move(.attach)),
        TabCase(from: .attach, backward: true, expected: .move(.note)),
        TabCase(from: .note, backward: true, expected: .move(nil)),
        TabCase(from: .note, backward: true, hasOptions: false, expected: .passThrough),
        TabCase(from: nil, backward: true, expected: .passThrough),
        TabCase(from: .options, backward: true, expected: .passThrough),
        TabCase(from: nil, hasOptions: false, canSend: false, expected: .move(.note)),
    ]

    @Test(arguments: tabCases)
    func tabMatrix(_ item: TabCase) {
        #expect(MacCardFocus.step(
            from: item.from, backward: item.backward,
            hasOptions: item.hasOptions, canSend: item.canSend
        ) == item.expected)
    }

    struct ChoiceCase: Sendable {
        var ids = ["a", "b", "c"]
        let current: String?
        let down: Bool
        let expected: String?
    }

    static let choiceCases = [
        ChoiceCase(ids: [], current: nil, down: true, expected: nil),
        ChoiceCase(current: nil, down: true, expected: "a"),
        ChoiceCase(current: nil, down: false, expected: "c"),
        ChoiceCase(current: "b", down: true, expected: "c"),
        ChoiceCase(current: "b", down: false, expected: "a"),
        ChoiceCase(current: "a", down: false, expected: "a"),
        ChoiceCase(current: "c", down: true, expected: "c"),
        ChoiceCase(ids: ["\u{E9}", "e\u{301}", "z"], current: "e\u{301}", down: true,
                   expected: "z"),
    ]

    @Test(arguments: choiceCases)
    func choiceMatrix(_ item: ChoiceCase) {
        #expect(item.ids.steppedChoice(from: item.current, down: item.down) == item.expected)
    }

    struct ConversationCase: Sendable {
        var hasActiveCard = true
        var hasConversationOrCanLaunch = true
        var sheetAttached = false
        var composing = false
        var webEditing = false
        var launching = false
        var isRepeat = false
        let expected: Bool
    }

    static let conversationCases = [
        ConversationCase(expected: true),
        ConversationCase(hasActiveCard: false, expected: false),
        ConversationCase(hasConversationOrCanLaunch: false, expected: false),
        ConversationCase(sheetAttached: true, expected: false),
        ConversationCase(composing: true, expected: false),
        ConversationCase(webEditing: true, expected: false),
        ConversationCase(launching: true, expected: false),
        ConversationCase(isRepeat: true, expected: false),
        ConversationCase(hasActiveCard: false, sheetAttached: true, expected: false),
        ConversationCase(launching: true, isRepeat: true, expected: false),
    ]

    @Test(arguments: conversationCases)
    func conversationMatrix(_ item: ConversationCase) {
        let decision = MacConversationShortcut(
            hasActiveCard: item.hasActiveCard,
            hasConversationOrCanLaunch: item.hasConversationOrCanLaunch,
            sheetAttached: item.sheetAttached,
            composing: item.composing,
            webEditing: item.webEditing,
            launching: item.launching,
            isRepeat: item.isRepeat
        )
        #expect(decision.canTrigger == item.expected)
    }
}
