import MeatboxCore
import SwiftUI

struct DeviceCheckMacView: View {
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
        let observed = Binding(get: { engine.observedBuild }, set: { build in
            record(spec) { $0.observe(build) }
        })
        return VStack(alignment: .leading, spacing: 16) {
            BuildEntry(engine: engine, observed: observed, writable: writable)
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
                enabled: writable && !build.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
            if let screenshot = result.screenshot {
                if result.attachmentId == nil {
                    Text("Screenshot pending upload on iPhone")
                } else if let store {
                    CheckImage(media: screenshot, store: store).id(screenshot.digest)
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

extension BuildCheckSpec {
    func heading(for item: BuildCheck, in request: DecisionRequest) -> String? {
        let question = request.presentation.question.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = item.label.trimmingCharacters(in: .whitespacesAndNewlines)
        return checks.count == 1 && label.caseInsensitiveCompare(question) == .orderedSame ?
            nil : item.label
    }
}

struct BuildActions: View {
    let request: DecisionRequest
    let spec: BuildCheckSpec
    let session: DraftSession
    let writable: Bool
    let correcting: Bool
    let submit: (AnswerPayload) -> Void
    @State private var disposition: Disposition?
    @Environment(\.palette) private var palette

    var body: some View {
        let engine = DeviceCheckEngine(spec: spec, document: session.document)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { dispositionControls(engine) }
            VStack(alignment: .leading, spacing: 8) { dispositionControls(engine) }
        }
    }

    @ViewBuilder private func dispositionControls(_ engine: DeviceCheckEngine) -> some View {
        if correcting {
            Picker("Disposition", selection: $disposition) {
                Text("Approve build").tag(Disposition.approved as Disposition?)
                Text("Request changes").tag(Disposition.needsChanges as Disposition?)
                Text("Reject build").tag(Disposition.rejected as Disposition?)
                Text("Later").tag(Disposition.later as Disposition?)
            }
            .onAppear {
                guard disposition == nil else { return }
                let answer = request.outcome
                guard case let .answered(record) = answer else { return }
                if case let .buildCheck(value) = record.submission.answer {
                    disposition = value.disposition
                }
            }
            send("Update answer", disposition.flatMap { engine.answer($0) })
                .buttonStyle(ReaderButton(primary: true))
        } else {
            let approved = engine.answer(.approved)
            if let hint = hint(engine, approved: approved) {
                Text(hint).font(Appearance.metadata).foregroundStyle(palette.detail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Menu("More") {
                send("Reject build", engine.answer(.rejected), role: .destructive)
                send("Submit as later", engine.answer(.later))
            }
            .menuStyle(.button).buttonStyle(ReaderButton(link: true))
            send("Request changes", engine.answer(.needsChanges))
                .buttonStyle(ReaderButton(height: Appearance.actionHeight))
            send("Approve build", approved)
                .buttonStyle(ReaderButton(primary: true))
        }
    }

    private func hint(_ engine: DeviceCheckEngine, approved: BuildAnswer?) -> String? {
        guard writable else { return nil }
        if let approved {
            return InboxActionController.issues(for: .buildCheck(approved), request: request,
                                                correcting: false).first?.message
        }
        if engine.observedBuild.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter observed build"
        }
        if !engine.observedBuild.utf8.elementsEqual(spec.requiredBuild.utf8) {
            return "Check the required build"
        }
        if spec.checks.contains(where: { engine.result(for: $0.id).status != .pass }) {
            return "Mark all checks Pass to approve"
        }
        for check in spec.checks {
            let result = engine.result(for: check.id)
            if result.screenshot != nil, result.attachmentId == nil {
                return "Finish screenshot uploads"
            }
        }
        return "Build approval unavailable"
    }

    private func send(
        _ label: String, _ answer: BuildAnswer?, role: ButtonRole? = nil
    ) -> some View {
        let payload = answer.map(AnswerPayload.buildCheck)
        let accepted = payload.map {
            InboxActionController.issues(for: $0, request: request,
                                         correcting: correcting).isEmpty
        } ?? false
        return Button(label, role: role) {
            guard writable, let payload, accepted else { return }
            Task {
                await session.flush()
                submit(payload)
            }
        }.disabled(!accepted)
    }
}

private struct CheckImage: View {
    let media: PresentMedia
    let store: AttachmentStore
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().accessibilityLabel("Screenshot")
            } else {
                Text("Screenshot unavailable")
            }
        }.task(id: media) {
            guard let bytes = try? await store.data(for: media) else { return }
            image = NSImage(data: bytes)
        }
    }
}

struct BuildEntry: View {
    let engine: DeviceCheckEngine
    let observed: Binding<String>
    let writable: Bool
    @Environment(\.palette) private var palette

    var body: some View {
        let spec = engine.spec
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Required build").font(Appearance.metadata).foregroundStyle(palette.detail)
                Text(verbatim: spec.requiredBuild).font(Appearance.subject)
                    .foregroundStyle(palette.text)
            }
            if let link = spec.appLink {
                Button("Open Build") { NSWorkspace.shared.open(link) }
            }
            Label("Hand off to iPhone", systemImage: "iphone")
            TextField("Observed build", text: observed,
                      prompt: Text("Observed build").foregroundStyle(palette.detail))
                .draftField().disabled(!writable)
            ForEach(engine.previousLater, id: \.self) { build in
                Text("Unresolved checks from build \(build)")
            }
        }
        .insetOptionSurface().decisionBoundary()
    }
}

struct BuildResultFields: View {
    let heading: String?
    let status: Binding<CheckStatus>
    let note: Binding<String>
    let enabled: Bool
    @Environment(\.palette) private var palette

    private var tint: Color {
        switch status.wrappedValue {
        case .untouched: palette.detail
        case .pass: palette.received
        case .fail: palette.problem
        case .later: palette.attention
        }
    }

    var body: some View {
        if let heading {
            Text(verbatim: heading).font(Appearance.section)
        }
        if enabled {
            Picker("Result", selection: status) {
                Text("Untouched").tag(CheckStatus.untouched)
                Text("Pass").tag(CheckStatus.pass)
                Text("Fail").tag(CheckStatus.fail)
                Text("Later").tag(CheckStatus.later)
            }
        } else {
            LabeledContent("Result") {
                Text(status.wrappedValue.rawValue.capitalized)
                    .foregroundStyle(tint)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(status.wrappedValue == .untouched ?
                        Color(sRGB: palette.tokens.raised) : tint.opacity(0.12), in: Capsule())
            }
        }
        TextField("Note", text: note,
                  prompt: Text("Note").foregroundStyle(palette.detail), axis: .vertical)
            .draftField()
            .disabled(!enabled)
    }
}
