import MeatboxCore
import SwiftUI

@MainActor @Observable
final class PairingApproval {
    private(set) var request: PairRequest?
    private(set) var account: ServerAccount?
    private var transport: HTTPInboxTransport?
    private var watch: Task<Void, Never>?
    private var expiration: Task<Void, Never>?
    private var present: (() -> Void)?
    private var enrollment: OwnerEnrollment?
    var problem: String?
    var projects: [String: String] = [:]
    var selected: Set<String> = []

    func start(
        _ client: HTTPInboxTransport?, enrollment: OwnerEnrollment,
        present: @escaping () -> Void = {}
    ) {
        if client !== transport {
            stop()
            transport = client
            self.enrollment = enrollment
            self.present = present
        }
        guard let client, watch == nil, request == nil else { return }
        watch = Task {
            defer {
                if !Task.isCancelled {
                    watch = nil
                }
            }
            do {
                var account = try await enrollment.export(client).account
                while !Task.isCancelled {
                    let requests = try await client.listPairingRequests()
                    try Task.checkCancellation()
                    if await client.endpoint != account.endpoint {
                        account = try await enrollment.export(client).account
                    }
                    guard let next = requests.first else { continue }
                    try await loadProjects(next, client: client)
                    try Task.checkCancellation()
                    self.account = account
                    request = next
                    present()
                    expiration = Task {
                        let duration = next.expiresAt.date.timeIntervalSinceNow
                        try? await Task.sleep(for: .seconds(max(0, duration)))
                        if !Task.isCancelled {
                            dismiss()
                        }
                    }
                    return
                }
            } catch {}
        }
    }

    private func loadProjects(_ next: PairRequest, client: HTTPInboxTransport) async throws {
        projects = [:]
        selected = []
        if next.environmentId != nil, let config = try await client.config()?.config {
            for item in config.projects {
                if let id = item["projectId"]?.string {
                    projects[id] = item["displayName"]?.string ?? id
                }
            }
        }
    }

    func stop() {
        watch?.cancel()
        expiration?.cancel()
        watch = nil
        transport = nil
        request = nil
        account = nil
        problem = nil
    }

    func dismiss() {
        expiration?.cancel()
        request = nil
        problem = nil
        guard let enrollment, let present else { return }
        start(transport, enrollment: enrollment, present: present)
    }

    func decide(_ approve: Bool) async {
        guard let transport, let request, let account else { return }
        do {
            try await transport.decidePairingRequest(
                request,
                account: account,
                approve: approve,
                projects: approve && request.environmentId != nil ? selected.sorted() : nil
            )
        } catch InboxError.rejected(404, _) {
        } catch {
            problem = "Couldn’t update this request."
            return
        }
        if self.request?.id == request.id {
            dismiss()
        }
    }
}

struct PairingPrompt: View {
    let approval: PairingApproval
    @State private var deciding = false

    var body: some View {
        if let request = approval.request, let account = approval.account {
            VStack(spacing: 16) {
                Text("Allow \(request.deviceName) to join \(account.name)?").font(.headline)
                if let host = request.environmentId {
                    Text(request.purpose == "workflow_publisher" ?
                        "Workflow publisher · \(host)" : "Publisher · \(host)")
                    ForEach(approval.projects.keys.sorted(), id: \.self) { id in
                        Toggle(approval.projects[id] ?? id, isOn: Binding(
                            get: { approval.selected.contains(id) },
                            set: { enabled in
                                if enabled {
                                    approval.selected.insert(id)
                                } else {
                                    approval.selected.remove(id)
                                }
                            }
                        ))
                    }
                }
                Text("Approve only if this code matches the other device.")
                Text(PairRequestCode.display(request.code(for: account)))
                    .font(.title.monospaced())
                HStack {
                    Button("Deny", role: .destructive) { decide(false) }
                    Button("Approve") { decide(true) }
                        .disabled(request.environmentId != nil && approval.selected.isEmpty)
                }.disabled(deciding)
                if let problem = approval.problem {
                    Text(problem)
                    Button("Dismiss") { approval.dismiss() }
                }
            }
            .padding(24)
            .interactiveDismissDisabled()
        }
    }

    private func decide(_ approve: Bool) {
        deciding = true
        Task {
            await approval.decide(approve)
            deciding = false
        }
    }
}

struct RequestApproval: View {
    let candidates: [ServerCandidate]
    let address: String
    let request: (ServerAccount, @escaping @MainActor @Sendable (String) -> Void) async throws
        -> Void
    @State private var code: String?
    @State private var problem: PairingProblem?
    @State private var attempt: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if attempt != nil {
                if let code {
                    Text("Match this code on a connected device.")
                    Text(code).font(.title.monospaced())
                } else {
                    ProgressView()
                }
                Button("Cancel") { cancel() }
            } else {
                ForEach(candidates) { candidate in
                    let url = candidate.account.endpoint.absoluteString
                    if candidate.pinConflict {
                        Text("Server key changed at \(url)")
                    } else {
                        Button("Request Approval · \(url)") { begin(candidate.account) }
                    }
                }
                if canEnterAddress {
                    Button("Request Approval") { begin(nil) }
                }
                if let problem {
                    Text(problem.message)
                }
            }
        }
        .onDisappear { cancel() }
    }

    private var canEnterAddress: Bool {
        guard let url = URL(string: address), url.host != nil else { return false }
        return !candidates.contains(where: { $0.account.endpoint == url })
    }

    private func begin(_ candidate: ServerAccount?) {
        problem = nil
        attempt = Task {
            defer {
                if !Task.isCancelled {
                    attempt = nil
                    code = nil
                }
            }
            do {
                let account: ServerAccount
                if let candidate {
                    account = candidate
                } else {
                    guard let url = URL(string: address) else { throw PairingProblem.address }
                    let client = try HTTPInboxTransport(endpoint: url)
                    account = try await client.verifyIdentity()
                    await client.stop()
                    guard try ServerDiscovery.matchesPins(account, saved: candidates.map(\.account))
                    else { throw PairingProblem.changed }
                }
                try await request(account) { code = $0 }
            } catch where !Task.isCancelled {
                problem = PairingProblem.failure(error, exchanging: false)
            } catch {}
        }
    }

    private func cancel() {
        attempt?.cancel()
        attempt = nil
        code = nil
    }
}
