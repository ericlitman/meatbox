import AppKit
import MeatboxCore

extension MacAppCoordinator {
    private var activeSurface: MacSurface? {
        panel.active ? panel.surface : nil
    }

    @objc func refresh() {
        Task { await workspace.refreshManually() }
    }

    @objc func sendAnswer() {
        guard let window = NSApp.keyWindow, !window.composing, !window.webEditing,
              window.attachedSheet == nil,
              NSApp.currentEvent?.type != .keyDown || NSApp.currentEvent?.isARepeat != true
        else { return }
        activeSurface?.submit?()
    }

    func canTalkItThrough(isRepeat: Bool = false) -> Bool {
        let target = activeConversationTarget()
        let window = panel.hostingWindow
        return MacConversationShortcut(
            hasActiveCard: activeCard() != nil,
            hasConversationOrCanLaunch: target != nil,
            sheetAttached: panel.sheetAttached || window?.attachedSheet != nil
                || NSApp.modalWindow != nil,
            composing: window?.composing == true,
            webEditing: window?.webEditing == true,
            launching: target?.launching == true,
            isRepeat: isRepeat
        ).canTrigger
    }

    @objc func talkItThrough() {
        let isRepeat = NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.isARepeat == true
        guard canTalkItThrough(isRepeat: isRepeat) else { return }
        activeConversationTarget()?.open()
    }

    private func activeCard() -> DecisionRequest? {
        guard panel.active, let id = panel.surface.selection,
              let request = workspace.store?.cache.requests[id],
              request.revision.state != .staged
        else { return nil }
        return request
    }

    private func activeConversationTarget() -> MacSurface.ConversationTarget? {
        guard let card = activeCard(),
              let target = panel.surface.conversationTarget,
              target.requestId == card.identity.requestId,
              InboxActionController.openSource(for: card) != nil || target.canLaunch
        else { return nil }
        return target
    }

    private func replyEditor(on surface: MacSurface) -> MacEditor? {
        guard let id = surface.selection, let request = workspace.store?.cache.requests[id],
              [.choice, .response].contains(InteractionKind(request.interaction)),
              let editor = workspace.activeEditor(for: request, surface: surface), editor.writable
        else { return nil }
        return editor
    }

    private func selectChoice(_ ordinal: Int, in window: NSWindow, on surface: MacSurface) -> Bool {
        guard let editor = replyEditor(on: surface) else { return false }
        let ids = editor.choiceIds
        guard ids.indices.contains(ordinal - 1) else { return false }
        editor.choose(ids[ordinal - 1])
        focus(nil, in: window, on: surface)
        return true
    }

    private func stepChoice(down: Bool, on surface: MacSurface) -> Bool {
        guard surface.returnSends, let editor = replyEditor(on: surface),
              let next = editor.choiceIds.steppedChoice(from: editor.selectedChoice, down: down)
        else { return false }
        editor.choose(next)
        return true
    }

    private func focus(_ target: MacCardFocus?, in window: NSWindow, on surface: MacSurface) {
        surface.cardFocus = target
        if target == nil {
            window.makeFirstResponder(nil)
        }
    }

    private func moveFocus(backward: Bool, in window: NSWindow, on surface: MacSurface) -> Bool {
        guard let editor = replyEditor(on: surface),
              !surface.focused || surface.cardFocus != nil,
              case let .move(target) = MacCardFocus.step(
                  from: surface.cardFocus, backward: backward,
                  hasOptions: !editor.choiceIds.isEmpty, canSend: editor.sendable
              ) else { return false }
        focus(target, in: window, on: surface)
        return true
    }

    private func cardKey(
        _ event: NSEvent, in window: NSWindow, on surface: MacSurface, editing: Bool
    ) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard !window.composing else { return false }
        if event.keyCode == 48, modifiers.isEmpty || modifiers == .shift {
            return moveFocus(backward: modifiers == .shift, in: window, on: surface)
        }
        guard modifiers.isEmpty, !editing else { return false }
        switch event.keyCode {
        case 36, 76:
            guard surface.returnSends, let submit = surface.submit else { return false }
            submit()
            return true
        case 125, 126:
            return stepChoice(down: event.keyCode == 125, on: surface)
        default:
            guard !event.isARepeat, let digit = event.characters.flatMap({ Int($0) }) else {
                return false
            }
            return selectChoice(digit, in: window, on: surface)
        }
    }

    func keyDown(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window, window.attachedSheet == nil, !window.webEditing,
              let surface = activeSurface,
              event.window === NSApp.keyWindow else { return event }
        let editing = window.firstResponder is NSTextInputClient
        if event.isARepeat, !editing, [36, 49, 76].contains(event.keyCode) {
            return nil
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if surface.page == .setup {
            return setupKey(event, on: surface, modifiers: modifiers)
        }
        let inbox = surface.page == .inbox ||
            (surface.detached && surface.sidebar &&
                window.contentLayoutRect.width >= NotchContent.splitWidth)
        if inbox, modifiers == .command, event.charactersIgnoringModifiers == "f" {
            surface.searching = true
            return nil
        }
        let paste = modifiers == .command && event.charactersIgnoringModifiers == "v"
        if paste, !event.isARepeat, !window.composing, pasteImage(on: surface) {
            return nil
        }
        if event.keyCode == 36, modifiers == .command {
            if !event.isARepeat, !window.composing {
                surface.submit?()
            }
            return nil
        }
        if cardKey(event, in: window, on: surface, editing: editing) {
            return nil
        }
        guard event.keyCode == 53, !window.composing else { return event }
        return event.isARepeat ? nil : escape(event, on: surface)
    }

    private func setupKey(
        _ event: NSEvent, on surface: MacSurface, modifiers: NSEvent.ModifierFlags
    ) -> NSEvent? {
        guard event.window?.composing == false else { return event }
        let session = workspace.setup
        let find = modifiers == .command && event.charactersIgnoringModifiers == "f"
        if find, session.step == .projects {
            surface.findProject.toggle()
            return nil
        }
        guard event.keyCode == 53, !event.isARepeat else { return event }
        if panel.cancelDrag() {
            return nil
        }
        if session.step == .projects, !session.query.isEmpty || session.pinned {
            session.query = ""
            session.pinned = false
        } else if [.otherHost, .deviceApproval, .t3Approval].contains(session.step) {
            session.back()
        } else {
            panel.dismiss(keyboard: true)
        }
        return nil
    }

    private func pasteImage(on surface: MacSurface) -> Bool {
        let board = NSPasteboard.general
        guard let editor = replyEditor(on: surface),
              board.availableType(from: [.string, .fileURL]) == nil,
              let image = board.data(forType: .png) ?? board.data(forType: .tiff).flatMap({
                  NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:])
              })
        else { return false }
        editor.shelf.paste(image)
        return true
    }

    private func escape(_ event: NSEvent, on surface: MacSurface) -> NSEvent? {
        if panel.cancelDrag() {
            return nil
        }
        let filtered = workspace.store?.filter.search.isEmpty == false
        if surface.searching || surface.page == .inbox && filtered {
            workspace.store?.filter.search = ""
            surface.searching = false
        } else if let field = event.window?.firstResponder as? NSTextView, field.isEditable {
            event.window?.makeFirstResponder(nil)
        } else if surface.detached {
            panel.dismiss(keyboard: true)
        } else if surface.selection != nil {
            panel.back()
        } else {
            panel.dismiss(keyboard: true)
        }
        return nil
    }
}
