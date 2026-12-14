import ActivityKit
import MeatboxCore
import SwiftUI

struct DeviceCheckiOSView: View {
    let request: DecisionRequest
    let draft: ReviewDraft
    let transport: HTTPInboxTransport
    let credentials: any CredentialStore
    let submit: (AnswerPayload) async throws -> Void
    @State var engine: DeviceCheckEngine
    @State private var pinned = false
    @State private var sending = false
    @State private var message: String?
    @Environment(\.scenePhase) private var phase

    private var snapshot: DeviceCheckActivitySnapshot? {
        DeviceCheckActivitySnapshot(request: request, engine: engine)
    }

    var body: some View {
        Form {
            Section("Required build \(engine.spec.requiredBuild)") {
                if let url = engine.spec.testFlightLink {
                    Link("Open in TestFlight", destination: url)
                }
                if let snapshot, ActivityAuthorizationInfo().areActivitiesEnabled {
                    Button(pinned ? "Unpin Live Activity" : "Pin Live Activity while testing") {
                        toggle(snapshot)
                    }
                }
                TextField("Observed build", text: Binding(get: { engine.observedBuild },
                                                          set: { engine.observe($0) }))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                ForEach(engine.previousLater, id: \.self) { build in
                    Text("Unresolved checks from build \(build)")
                }
            }
            ForEach(engine.spec.checks, id: \.id) { check in
                section(check)
                    .disabled(engine.observedBuild.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Section {
                send("Approve build", .approved)
                send("Request changes", .needsChanges)
                send("Reject build", .rejected)
                send("Submit as later", .later)
                if let message {
                    Text(message).foregroundStyle(.red)
                }
            }
        }
        .disabled(sending)
        .modifier(ReviewPersistence(draft: draft, value: engine.progress))
        .task(id: snapshot) {
            await reconcile()
            guard let expiry = snapshot?.expiresAt else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
                await reconcile()
            } catch {}
        }
        .onChange(of: phase) { _, phase in
            if phase == .active {
                Task { await reconcile() }
            }
        }
    }

    private func section(_ check: BuildCheck) -> some View {
        Section(check.label) {
            let result = Binding(get: { engine.result(for: check.id).status },
                                 set: { engine.mark(check.id, $0) })
            Picker("Result", selection: result) {
                Text("Untouched").tag(CheckStatus.untouched)
                Text("Pass").tag(CheckStatus.pass)
                Text("Fail").tag(CheckStatus.fail)
                Text("Later").tag(CheckStatus.later)
            }
            TextField("Note", text: Binding(get: { engine.result(for: check.id).note },
                                            set: { engine.note($0, for: check.id) }),
                      axis: .vertical)
            CheckScreenshotPickerView(engine: $engine, check: check.id, store: draft.store,
                                      transport: transport, credentials: credentials)
                .id(engine.observedBuild)
        }
    }

    private func send(_ label: String, _ disposition: Disposition) -> some View {
        Button(label) {
            guard let answer = engine.answer(disposition), snapshot != nil else { return }
            sending = true
            Task {
                defer { sending = false }
                do {
                    try await submit(.buildCheck(answer))
                    await DeviceCheckActivityController.end(request.identity.requestId)
                    pinned = false
                } catch { message = "Couldn’t submit the check." }
            }
        }.disabled(engine.answer(disposition) == nil || snapshot == nil)
    }

    private func toggle(_ current: DeviceCheckActivitySnapshot) {
        if pinned {
            Task {
                await DeviceCheckActivityController.end(current.requestId)
                pinned = false
            }
        } else {
            do {
                try DeviceCheckActivityController.pin(current)
                pinned = true
            } catch { message = "Live Activity unavailable." }
        }
    }

    private func reconcile() async {
        guard let snapshot else {
            await DeviceCheckActivityController.end(request.identity.requestId)
            pinned = false
            return
        }
        await DeviceCheckActivityController.update(snapshot)
        pinned = DeviceCheckActivityController.pinned(snapshot)
    }
}
