import AppKit
import MeatboxCore
import SwiftUI
import WebKit

@MainActor @Observable
final class MacSurface {
    enum Page: Equatable {
        case collapsed, peek, pairing, setup, inbox
        case review(RequestId)

        var isReview: Bool {
            if case .review = self {
                return true
            }
            return false
        }

        var shortcut: MacShortcutPage {
            switch self {
            case .collapsed: .collapsed
            case .peek: .peek
            case .pairing: .pairing
            case .setup: .setup
            case .inbox: .inbox
            case .review: .review
            }
        }
    }

    let id = UUID()
    let workspace: MacWorkspace
    private(set) var page = Page.collapsed
    private(set) var resume: RequestId?
    var detached = false {
        didSet { attachedCard = nil }
    }

    var heavyAttachmentsReady = true
    var sidebar = false
    var pinned = false
    var constrained = false
    var attachedEar: CGFloat = 0
    var measuredHeight: CGFloat?
    private(set) var attachedCard: NotchGeometry.Visit?

    var searching = false
    var highlight: PendingDecisionSummary?
    var anchorIndex = 0
    var changed: RequestId?
    var stale = false
    struct ConversationTarget {
        let token: UUID
        let requestId: RequestId
        let canLaunch: Bool
        let launching: Bool
        let open: () -> Void
    }

    var submit: (() -> Void)?
    @ObservationIgnored var conversationTarget: ConversationTarget?
    var focused = false
    var cardFocus: MacCardFocus?
    var retrySave = false
    private var tracked: RequestId?
    private var peekHeld: PendingDecisionSummary?

    init(workspace: MacWorkspace) {
        self.workspace = workspace
    }

    var selection: RequestId? {
        guard case let .review(request) = page else { return nil }
        return request
    }

    var visiting: Bool {
        switch page {
        case .collapsed, .peek: false
        default: true
        }
    }

    var body: NotchGeometry.Body {
        switch page {
        case .collapsed: .collapsed
        case .peek: .peek
        case .pairing: .pairing(details: false)
        case .setup: .setup
        case .inbox: .inbox
        case .review: attachedCard?.body ?? .detail
        }
    }

    var wideReader: Bool {
        guard detached else { return body == .wide }
        guard let selection, let request = workspace.store?.cache.requests[selection] else {
            return false
        }
        return DecisionCardPresentation(request).attachedSize(ear: 0).body == .wide
    }

    func measureCard(in geometry: NotchGeometry) {
        guard !detached, let selection else {
            attachedCard = nil
            return
        }
        guard attachedCard?.fits(geometry, ear: attachedEar) != true,
              let store = workspace.store, let request = store.cache.requests[selection]
        else {
            return
        }
        let detail = RequestDetailPresentation(request, cache: store.cache)
        attachedCard = AttachedCardMeasurement.measure(
            request: request, detail: detail, geometry: geometry, ear: attachedEar,
            draft: request.revision.state == .open ? store.draftNotice(for: selection) : nil
        )
    }

    var peek: (rows: [PendingDecisionSummary], index: Int)? {
        guard workspace.store?.freshness == .live else { return nil }
        let rows = eligible
        guard let index = InboxOrdering.position(of: peekHeld, in: rows) else { return nil }
        return (rows, index)
    }

    func stepPeek(_ offset: Int) {
        guard let (rows, index) = peek, rows.indices.contains(index + offset) else { return }
        peekHeld = rows[index + offset]
    }

    var returnSends: Bool {
        !focused || [.options, .image, .send].contains(cardFocus)
    }

    var place: (rows: [PendingDecisionSummary], index: Int)? {
        let rows = eligible
        guard let index = rows.firstIndex(where: { $0.id == selection }) else { return nil }
        return (rows, index)
    }

    func neighbor(_ offset: Int) -> RequestId? {
        guard let (rows, index) = place, rows.indices.contains(index + offset) else { return nil }
        return rows[index + offset].id
    }

    var eligible: [PendingDecisionSummary] {
        guard let store = workspace.store else { return [] }
        return InboxOrdering.project(store.cache, freshness: store.freshness).rows.filter(\.counted)
    }

    var projectScroll = ScrollPosition()
    var findProject = false
    var focusedProject: String?
    var restoreProject: String?

    var destination: Page {
        if workspace.store == nil, !workspace.preview || SetupFixtures.enabled {
            return .setup
        }
        let rows = eligible
        if let resume, rows.contains(where: { $0.id == resume }) {
            return .review(resume)
        }
        guard rows.count == 1, let row = rows.first else { return .inbox }
        if let request = try? workspace.store?.request(for: row), request.lightweight {
            return .review(row.id)
        }
        return .inbox
    }

    func measureSetup(_ height: CGFloat) {
        guard page == .setup else { return }
        let height = ceil(height) + 44
        measuredHeight = height
        let panel = workspace.coordinator?.panel
        if let window = panel?.hostingWindow as? DetachedReviewWindow {
            window.fitSetup(height)
        } else {
            panel?.position()
        }
    }

    func measurePairing(_ height: CGFloat) {
        guard page == .pairing, !detached else { return }
        measuredHeight = min(680, max(280, ceil(height) + 44))
        workspace.coordinator?.panel.position()
    }

    func navigate(_ next: Page) {
        if page == .setup, next != .setup {
            workspace.setup.leave()
        }
        let previous = selection
        if page != next {
            searching = false
            measuredHeight = nil
            attachedCard = nil
        }
        page = next
        changed = nil
        stale = false
        if next == .inbox {
            resume = nil
        }
        if next == .peek {
            peekHeld = workspace.store?.freshness == .live ? eligible.first : nil
        }
        guard previous != selection else { return }
        submit = nil
        conversationTarget = nil
        cardFocus = nil
        if let previous {
            if let revision = workspace.store?.cache.requests[previous]?.revision.revision {
                workspace.store?.flushDraft(previous, revision: revision)
            }
            workspace.store?.release(previous, surface: id)
        }
        if let selection {
            resume = selection
            if workspace.store?.cache.requests[selection]?.reviewsVisually == true {
                sidebar = false
            }
        }
        trackReview()
    }

    func trackReview(visible: Bool = true) {
        let request = visible && workspace.coordinator?.locked != true ? selection : nil
        guard request != tracked else { return }
        tracked = request
        let notifications = workspace.notifications
        Task {
            guard tracked == request else { return }
            await notifications?.setActiveReview(request, surface: id)
        }
    }

    func reset() {
        navigate(.collapsed)
        resume = nil
        highlight = nil
        detached = false
        retrySave = false
    }

    func setConversationTarget(_ target: ConversationTarget) {
        guard selection == target.requestId else { return }
        conversationTarget = target
    }

    func clearConversationTarget(token: UUID) {
        if conversationTarget?.token == token {
            conversationTarget = nil
        }
    }

    func save() -> Bool {
        guard let selection else { return true }
        retrySave = !workspace.savePending(selection)
        return !retrySave
    }
}

extension DecisionRequest {
    var lightweight: Bool {
        guard evidence.attachments.isEmpty,
              ContractCompatibility.checkWriteSupport(self).isEmpty else { return false }
        switch interaction {
        case .choice, .response: return true
        default: return false
        }
    }
}

final class DetachedReviewWindow: NSWindow {
    init() {
        super.init(contentRect: .zero, styleMask: [.titled, .resizable, .closable, .miniaturizable],
                   backing: .buffered, defer: true)
        title = MeatboxRuntime.appName
        isReleasedWhenClosed = false
        isRestorable = false
    }

    var resized = false

    func fitSetup(_ height: CGFloat) {
        guard !resized, let screen else { return }
        var next = frame
        next.size.height = height + frame.height - contentLayoutRect.height
        next.origin.y = frame.maxY - next.height
        setFrame(screen.notch.detached(next, setup: true), display: true)
    }

    func fit(on screen: NSScreen, initial: Bool = false, setup: Bool = false) {
        let layout = screen.notch
        minSize = CGSize(width: min(360, layout.visible.width),
                         height: min(320, layout.visible.height))
        setFrame(layout.detached(initial ? nil : frame, setup: setup), display: true)
    }
}

extension NSScreen {
    static var working: NSScreen? {
        screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? main
    }

    var displayID: NSNumber? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    }

    var notch: NotchGeometry {
        NotchGeometry(frame: frame, visible: visibleFrame, scale: backingScaleFactor,
                      inset: safeAreaInsets.top, left: auxiliaryTopLeftArea,
                      right: auxiliaryTopRightArea)
    }
}

extension NSWindow {
    var webEditing: Bool {
        var view = firstResponder as? NSView
        while let current = view {
            if current is WKWebView {
                return true
            }
            view = current.superview
        }
        return false
    }

    var composing: Bool {
        (firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }
}
