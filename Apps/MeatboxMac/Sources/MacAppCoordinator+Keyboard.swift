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

    private func selectChoice(_ ordinal: Int, on surface: MacSurface) -> Bool {
        guard let id = surface.selection, let store = workspace.store,
              store.editOwners[id] == surface.id,
              let request = store.cache.requests[id], case let .choice(spec) = request.interaction,
              let review = try? workspace.review(request, in: store) else { return false }
        let editor = MacEditor(review: review, surface: surface)
        let ids = editor.visual ? review.choiceOrder : spec.orderedChoices.map(\.id)
        guard editor.writable, ids.indices.contains(ordinal - 1) else { return false }
        editor.choose(ids[ordinal - 1])
        return true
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
        let digit = modifiers.isEmpty ? event.characters.flatMap { Int($0) } : nil
        if !editing, !event.isARepeat, let digit, selectChoice(digit, on: surface) {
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
        guard let id = surface.selection, let request = workspace.store?.cache.requests[id],
              [.choice, .response].contains(InteractionKind(request.interaction)),
              let editor = workspace.activeEditor(for: request, surface: surface), editor.writable,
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
