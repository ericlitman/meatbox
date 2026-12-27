import MeatboxCore
import SwiftUI

struct DeviceCheckMacView: View {
    @Environment(\.heavyAttachmentsReady) private var heavyAttachmentsReady
    let request: DecisionRequest
    let session: DraftSession
    let store: AttachmentStore?
    let writable: Bool

    var body: some View {
        if case let .buildCheck(spec) = request.interaction {
            checks(DeviceCheckEngine(spec: spec, document: session.document))
        }
    }

    private func checks(_ engine: DeviceCheckEngine) -> some View {
        let spec = engine.spec
        return VStack(alignment: .leading, spacing: 16) {
            BuildEntry(engine: engine, writable: writable) { record(spec, $0) }
                .insetOptionSurface().decisionBoundary()
            ForEach(spec.checks, id: \.id) { item in
                section(item, engine).insetOptionSurface()
            }
            if let status = session.status {
                Text(status).foregroundStyle(.red)
            }
        }
        .onDisappear { Task { await session.flush() } }
    }

    private func section(_ item: BuildCheck, _ engine: DeviceCheckEngine) -> some View {
        let (spec, id, build) = (engine.spec, item.id, engine.observedBuild)
        let result = engine.result(for: id)
        let status = Binding(get: { result.status }, set: { status in
            record(spec) { $0.mark(id, status, on: build) }
        })
        let note = Binding(get: { result.note }, set: { text in
            record(spec) { $0.note(text, for: id, on: build) }
        })
        return VStack(alignment: .leading, spacing: 8) {
            BuildResultFields(
                heading: spec.heading(for: item, in: request),
                status: status,
                note: note,
                enabled: writable
            )
            if let screenshot = result.screenshot {
                if result.attachmentId == nil {
                    Text("Screenshot pending upload on iPhone")
                } else if let store {
                    if heavyAttachmentsReady {
                        CheckImage(media: screenshot, store: store).id(screenshot.digest)
                    }
                } else {
                    Text("Screenshot unavailable")
                }
                if writable {
                    Button("Remove screenshot") {
                        record(spec) { $0.removeScreenshot(screenshot.digest, for: id, on: build) }
                    }
                }
            }
        }
    }

    private func record(
        _ spec: BuildCheckSpec,
        _ edit: @escaping (inout DeviceCheckEngine) -> Void
    ) {
        guard writable else { return }
        session.check(spec, edit)
    }
}

struct BuildActions: View {
    let request: DecisionRequest
    let spec: BuildCheckSpec
    let session: DraftSession
    let writable: Bool
    let correcting: Bool
    let submit: (AnswerPayload) -> Void
    @Binding var disposition: Disposition?
    @Environment(\.palette) private var palette

    var body: some View {
        let engine = DeviceCheckEngine(spec: spec, document: session.document)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { dispositionControls(engine) }
            VStack(alignment: .leading, spacing: 8) { dispositionControls(engine) }
        }
    }

    @ViewBuilder private func dispositionControls(_ engine: DeviceCheckEngine) -> some View {
        let hint = engine.hint(for: request, correcting: correcting, disposition: disposition)
        if writable, let hint {
            Text(verbatim: hint).font(Appearance.metadata).foregroundStyle(palette.detail)
                .fixedSize(horizontal: false, vertical: true)
        }
        if correcting {
            DispositionPicker(disposition: $disposition)
            send("Update answer", disposition, engine)
                .buttonStyle(ReaderButton(primary: true))
        } else {
            Spacer(minLength: 0)
            Menu("More") {
                send("Reject build", .rejected, engine, role: .destructive)
                send("Submit as later", .later, engine)
            }
            .menuStyle(.button).buttonStyle(ReaderButton(link: true))
            send("Request changes", .needsChanges, engine)
                .buttonStyle(ReaderButton(height: Appearance.actionHeight))
            send("Approve \(spec.requiredBuild)", .approved, engine)
                .buttonStyle(ReaderButton(primary: true))
        }
    }

    private func send(
        _ label: String, _ disposition: Disposition?, _ engine: DeviceCheckEngine,
        role: ButtonRole? = nil
    ) -> some View {
        let payload = disposition.flatMap {
            try? engine.submission($0, for: request, correcting: correcting).get()
        }
        return Button(role: role) {
            guard writable, let payload else { return }
            Task {
                await session.flush()
                submit(payload)
            }
        } label: { Text(verbatim: label) }
            .disabled(payload == nil)
    }
}

private struct CheckImage: View {
    let media: PresentMedia
    let store: AttachmentStore
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
                    .opensImage("Screenshot", source: .media(media, store))
            } else if failed {
                Text("Screenshot unavailable")
            } else {
                ProgressView("Loading screenshot")
            }
        }.task(id: media) {
            failed = false
            let bytes = try? await store.data(for: media)
            guard !Task.isCancelled else { return }
            image = bytes.flatMap { NSImage(data: $0) }
            failed = image == nil
        }
    }
}
