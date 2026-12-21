import ActivityKit
import MeatboxCore
import SwiftUI

struct DeviceCheckiOSView: View {
    let request: DecisionRequest
    let session: DraftSession
    let store: DraftFileStore
    let transport: (any ScreenshotTransport)?
    let writable: Bool
    let correcting: Bool
    let allowLiveActivity: Bool
    @State private var disposition: Disposition?
    let submit: (AnswerPayload) async throws -> Bool
    @State private var pinned = false
    @State private var sending = false
    @State private var message: String?
    @Environment(\.scenePhase) private var phase
    @Environment(\.palette) private var palette

    private var snapshot: DeviceCheckActivitySnapshot? {
        DeviceCheckActivitySnapshot(request: request, document: session.document)
    }

    var body: some View {
        if case let .buildCheck(spec) = request.interaction {
            form(DeviceCheckEngine(spec: spec, document: session.document))
        }
    }

    private func form(_ engine: DeviceCheckEngine) -> some View {
        let missing = engine.observedBuild.trimmingCharacters(in: .whitespaces).isEmpty
        return VStack(alignment: .leading, spacing: 16) {
            build(engine, missing: missing).insetOptionSurface().decisionBoundary()
            ForEach(engine.spec.checks, id: \.id) { check in
                section(check, engine).insetOptionSurface().disabled(!writable || missing)
            }
            VStack(alignment: .leading, spacing: 8) {
                dispositionControls(engine)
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

    private func build(_ engine: DeviceCheckEngine, missing: Bool) -> some View {
        let spec = engine.spec
        let observed = Binding(get: { engine.observedBuild }, set: { build in
            record(spec) { $0.observe(build) }
        })
        return VStack(alignment: .leading, spacing: 8) {
            Text("Required build \(spec.requiredBuild)").font(Appearance.subject)
            if let url = spec.testFlightLink {
                Link("Open in TestFlight", destination: url)
            }
            if allowLiveActivity, let snapshot, ActivityAuthorizationInfo().areActivitiesEnabled {
                Button(pinned ? "Unpin Live Activity" : "Pin Live Activity while testing") {
                    toggle(snapshot)
                }
            }
            TextField("Observed build", text: observed,
                      prompt: Text("Observed build").foregroundStyle(palette.detail))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .draftField()
                .disabled(!writable)
            if writable, missing {
                Text("Enter the observed build to record results.")
                    .font(Appearance.metadata).foregroundStyle(palette.detail)
            }
            ForEach(engine.previousLater, id: \.self) { build in
                Text("Unresolved checks from build \(build)")
            }
        }
    }

    private func section(_ check: BuildCheck, _ engine: DeviceCheckEngine) -> some View {
        let (spec, id, build) = (engine.spec, check.id, engine.observedBuild)
        return VStack(alignment: .leading, spacing: 8) {
            Text(check.label).font(Appearance.section)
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
            TextField("Note", text: note,
                      prompt: Text("Note").foregroundStyle(palette.detail), axis: .vertical)
                .draftField()
            CheckScreenshotPickerView(spec: spec, check: id,
                                      project: request.identity.projectId, session: session,
                                      store: store, transport: transport, writable: writable)
                .id(engine.observedBuild)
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
                let answer = request.outcome
                guard case let .answered(record) = answer else { return }
                if case let .buildCheck(value) = record.submission.answer {
                    disposition = value.disposition
                }
            }
            send("Update answer", disposition.flatMap { engine.answer($0) })
                .buttonStyle(ReaderButton(primary: true))
        } else {
            send("Approve build", engine.answer(.approved))
                .buttonStyle(ReaderButton(primary: true))
            send("Request changes", engine.answer(.needsChanges))
                .buttonStyle(ReaderButton(tinted: true)).optionSurface()
            send("Reject build", engine.answer(.rejected), role: .destructive)
                .buttonStyle(ReaderButton(tinted: true)).optionSurface()
            send("Submit as later", engine.answer(.later))
                .buttonStyle(ReaderButton(tinted: true)).optionSurface()
        }
    }

    private func send(
        _ label: String, _ answer: BuildAnswer?, role: ButtonRole? = nil
    ) -> some View {
        let payload = answer.map(AnswerPayload.buildCheck)
        let accepted = payload.map {
            InboxActionController.issues(for: $0, request: request,
                                         correcting: correcting).isEmpty
        } ?? false
        return Button(role: role) {
            guard writable, let payload, accepted else { return }
            sending = true
            Task {
                defer { sending = false }
                await session.flush()
                do {
                    guard try await submit(payload) else { return }
                    if allowLiveActivity {
                        await DeviceCheckActivityController.reconcile(request, snapshot: nil)
                        pinned = DeviceCheckActivityController.pinned(request)
                    }
                } catch { message = "Couldn’t submit the check." }
            }
        } label: {
            Text(verbatim: label).frame(maxWidth: .infinity)
        }
        .disabled(!accepted)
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
