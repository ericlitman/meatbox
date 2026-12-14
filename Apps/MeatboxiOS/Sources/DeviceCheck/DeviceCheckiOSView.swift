import ActivityKit
import MeatboxCore
import SwiftUI

struct DeviceCheckiOSView: View {
    let request: DecisionRequest
    let session: DraftSession
    let store: DraftFileStore
    let transport: HTTPInboxTransport?
    let writable: Bool
    let submit: (AnswerPayload) async throws -> Bool
    @State private var pinned = false
    @State private var sending = false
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
        let spec = engine.spec
        let observed = Binding(get: { engine.observedBuild }, set: { build in
            record(spec) { $0.observe(build) }
        })
        return Form {
            Section("Required build \(spec.requiredBuild)") {
                if let url = spec.testFlightLink {
                    Link("Open in TestFlight", destination: url)
                }
                if let snapshot, ActivityAuthorizationInfo().areActivitiesEnabled {
                    Button(pinned ? "Unpin Live Activity" : "Pin Live Activity while testing") {
                        toggle(snapshot)
                    }
                }
                TextField("Observed build", text: observed)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .disabled(!writable)
                ForEach(engine.previousLater, id: \.self) { build in
                    Text("Unresolved checks from build \(build)")
                }
            }
            ForEach(spec.checks, id: \.id) { check in
                section(check, engine)
                    .disabled(!writable
                        || engine.observedBuild.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Section {
                send("Approve build", engine.answer(.approved))
                send("Request changes", engine.answer(.needsChanges))
                send("Reject build", engine.answer(.rejected))
                send("Submit as later", engine.answer(.later))
                if let message = message ?? session.status {
                    Text(message).foregroundStyle(.red)
                }
            }
            .disabled(!writable)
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

    private func section(_ check: BuildCheck, _ engine: DeviceCheckEngine) -> some View {
        let (spec, id, build) = (engine.spec, check.id, engine.observedBuild)
        return Section(check.label) {
            let status = Binding(get: { engine.result(for: id).status }, set: { status in
                record(spec) { $0.mark(id, status, on: build) }
            })
            let note = Binding(get: { engine.result(for: id).note }, set: { text in
                record(spec) { $0.note(text, for: id, on: build) }
            })
            Picker("Result", selection: status) {
                Text("Untouched").tag(CheckStatus.untouched)
                Text("Pass").tag(CheckStatus.pass)
                Text("Fail").tag(CheckStatus.fail)
                Text("Later").tag(CheckStatus.later)
            }
            TextField("Note", text: note, axis: .vertical)
            CheckScreenshotPickerView(spec: spec, check: id,
                                      project: request.identity.projectId, session: session,
                                      store: store, transport: transport, writable: writable)
                .id(engine.observedBuild)
        }
    }

    private func send(_ label: String, _ answer: BuildAnswer?) -> some View {
        let payload = answer.map(AnswerPayload.buildCheck)
        let accepted = payload.map {
            InboxActionController.issues(for: $0, request: request).isEmpty
        } ?? false
        return Button(label) {
            guard writable, let payload, accepted else { return }
            sending = true
            Task {
                defer { sending = false }
                await session.flush()
                await restage(payload)
                do {
                    guard try await submit(payload) else { return }
                    await DeviceCheckActivityController.reconcile(request, snapshot: nil)
                    pinned = DeviceCheckActivityController.pinned(request)
                } catch { message = "Couldn’t submit the check." }
            }
        }.disabled(!accepted)
    }

    private func restage(_ payload: AnswerPayload) async {
        guard let transport, case let .buildCheck(answer) = payload else { return }
        let ids = answer.checks.flatMap(\.attachmentIds)
        for digest in ids.compactMap({ try? ContentDigest($0.stringValue) }) {
            _ = try? await transport.uploadScreenshot(digest, project: request.identity.projectId,
                                                      from: store)
        }
    }

    private func record(
        _ spec: BuildCheckSpec, _ edit: @escaping (inout DeviceCheckEngine) -> Void
    ) {
        guard writable else { return }
        session.check(spec, edit)
    }

    private func toggle(_ current: DeviceCheckActivitySnapshot) {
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
        await DeviceCheckActivityController.reconcile(request, snapshot: snapshot)
        pinned = DeviceCheckActivityController.pinned(request)
    }
}
