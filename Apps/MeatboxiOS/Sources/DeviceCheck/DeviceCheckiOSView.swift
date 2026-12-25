import ActivityKit
import MeatboxCore
import SwiftUI

struct DeviceCheckiOSView: View {
    let request: DecisionRequest
    let session: DraftSession
    let store: DraftFileStore
    let transport: (any ScreenshotTransport)?
    let writable: Bool
    let sending: Bool
    let allowLiveActivity: Bool
    @State private var pinned = false
    @State private var message: String?
    @Environment(\.scenePhase) private var phase

    private var snapshot: DeviceCheckActivitySnapshot? {
        DeviceCheckActivitySnapshot(request: request, document: session.document)
    }

    var body: some View {
        if case let .buildCheck(spec) = request.interaction {
            form(DeviceCheckEngine(spec: spec, document: session.document))
        }
    }

    private func form(_ engine: DeviceCheckEngine) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            build(engine).insetOptionSurface().decisionBoundary()
            ForEach(engine.spec.checks, id: \.id) { check in
                section(check, engine).insetOptionSurface()
            }
            if let message = message ?? session.status {
                Text(message).foregroundStyle(.red)
            }
        }
        .disabled(sending)
        .task(id: snapshot) { await reconcile() }
        .onDisappear { Task { await session.flush() } }
        .onChange(of: phase) { _, phase in
            switch phase {
            case .active: Task { await reconcile() }
            case .background: Task { await session.flush() }
            default: break
            }
        }
    }

    private func build(_ engine: DeviceCheckEngine) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            BuildEntry(engine: engine, writable: writable) { record(engine.spec, $0) }
            if allowLiveActivity, let snapshot, ActivityAuthorizationInfo().areActivitiesEnabled {
                Button(pinned ? "Unpin Live Activity" : "Pin Live Activity while testing") {
                    toggle(snapshot)
                }
                .frame(minHeight: Appearance.target)
            }
        }
    }

    private func section(_ check: BuildCheck, _ engine: DeviceCheckEngine) -> some View {
        let (spec, id, build) = (engine.spec, check.id, engine.observedBuild)
        let status = Binding(get: { engine.result(for: id).status }, set: { status in
            record(spec) { $0.mark(id, status, on: build) }
        })
        let note = Binding(get: { engine.result(for: id).note }, set: { text in
            record(spec) { $0.note(text, for: id, on: build) }
        })
        return VStack(alignment: .leading, spacing: 8) {
            BuildResultFields(heading: spec.heading(for: check, in: request),
                              status: status, note: note, enabled: writable)
            CheckScreenshotPickerView(spec: spec, check: id,
                                      project: request.identity.projectId, session: session,
                                      store: store, transport: transport, writable: writable)
                .id(build)
        }
    }

    private func record(
        _ spec: BuildCheckSpec, _ edit: @escaping (inout DeviceCheckEngine) -> Void
    ) {
        guard writable else { return }
        session.check(spec, edit)
    }

    private func toggle(_ current: DeviceCheckActivitySnapshot) {
        guard allowLiveActivity else { return }
        if pinned {
            Task {
                await DeviceCheckActivityController.reconcile(request, snapshot: nil)
                pinned = DeviceCheckActivityController.pinned(request)
            }
        } else {
            do {
                try DeviceCheckActivityController.pin(current)
                pinned = DeviceCheckActivityController.pinned(request)
            } catch { message = "Live Activity unavailable." }
        }
    }

    private func reconcile() async {
        guard allowLiveActivity else {
            pinned = false
            return
        }
        await DeviceCheckActivityController.reconcile(request, snapshot: snapshot)
        pinned = DeviceCheckActivityController.pinned(request)
    }
}

struct DeviceCheckiOSFooterView: View {
    let request: DecisionRequest
    let session: DraftSession
    let inline: Bool
    let allowLiveActivity: Bool
    @Binding var correcting: Bool
    @Binding var sending: Bool
    @Binding var disposition: Disposition?
    @Binding var message: String?
    let submit: @MainActor (AnswerPayload) async throws -> Bool
    @Environment(\.palette) private var palette
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        if case let .buildCheck(spec) = request.interaction {
            controls(DeviceCheckEngine(spec: spec, document: session.document))
                .disabled(sending)
                .readerFooter(inline: inline)
        }
    }

    private func controls(_ engine: DeviceCheckEngine) -> some View {
        let row = size.isAccessibilitySize ?
            AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        let hint = engine.hint(for: request, correcting: correcting, disposition: disposition)
        return VStack(alignment: .leading, spacing: 8) {
            if let message {
                Text(message).font(Appearance.metadata).foregroundStyle(palette.problem)
            }
            if let hint {
                Text(verbatim: hint).font(Appearance.metadata).foregroundStyle(palette.detail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if correcting {
                DispositionPicker(disposition: $disposition)
                row {
                    Button("Cancel") {
                        message = nil
                        correcting = false
                    }
                    .buttonStyle(ReaderButton(link: true))
                    send("Update answer", disposition, engine)
                        .buttonStyle(ReaderButton(primary: true))
                }
            } else {
                send("Approve \(engine.spec.requiredBuild)", .approved, engine)
                    .buttonStyle(ReaderButton(primary: true))
                row {
                    send("Request changes", .needsChanges, engine)
                        .buttonStyle(ReaderButton(height: Appearance.actionHeight))
                    Menu("More") {
                        send("Reject build", .rejected, engine, role: .destructive)
                        send("Submit as later", .later, engine)
                    }
                    .buttonStyle(ReaderButton(height: Appearance.actionHeight))
                }
            }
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
            guard let payload, !sending else { return }
            sending = true
            message = nil
            Task {
                defer { sending = false }
                await session.flush()
                do {
                    guard try await submit(payload), allowLiveActivity else { return }
                    await DeviceCheckActivityController.reconcile(request, snapshot: nil)
                } catch { message = "Couldn’t submit the check." }
            }
        } label: {
            Text(verbatim: label).multilineTextAlignment(.center).frame(maxWidth: .infinity)
        }
        .disabled(payload == nil)
    }
}
