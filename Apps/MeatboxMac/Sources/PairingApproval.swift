import MeatboxCore
import SwiftUI

@MainActor @Observable
final class PairingApproval {
    typealias HostResolver = @MainActor (String, Set<String>) async -> PairingHost
    static let noHost: HostResolver = { _, _ in PairingHost() }

    private(set) var request: PairRequest?
    private(set) var account: ServerAccount?
    private(set) var host = PairingHost()
    private var transport: HTTPInboxTransport?
    private var watch: Task<Void, Never>?
    private var expiration: Task<Void, Never>?
    private var present: (() -> Void)?
    private var resolveHost: HostResolver = noHost
    private var enrollment: OwnerEnrollment?
    var problem: String?
    var projects: [String: String] = [:]
    var selected: Set<String> = []

    func start(
        _ client: HTTPInboxTransport?, enrollment: OwnerEnrollment,
        present: @escaping () -> Void = {},
        resolveHost: @escaping HostResolver = noHost
    ) {
        if client !== transport {
            stop()
            transport = client
            self.enrollment = enrollment
            self.present = present
            self.resolveHost = resolveHost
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
        host = PairingHost()
        guard let environment = next.environmentId else { return }
        if let config = try await client.config()?.config {
            for item in config.projects {
                if let id = item["projectId"]?.string {
                    projects[id] = item["displayName"]?.string ?? id
                }
            }
        }
        host = await resolveHost(environment, Set(projects.keys))
        selected = host.selected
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
        start(transport, enrollment: enrollment, present: present, resolveHost: resolveHost)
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

    private var sortedProjects: [(id: String, name: String)] {
        approval.projects.map { (id: $0.key, name: $0.value) }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    var body: some View {
        if let request = approval.request, let account = approval.account {
            VStack(alignment: .leading, spacing: 0) {
                header(for: request, account: account)
                if request.environmentId != nil {
                    projectSection
                }
                footer(for: request, account: account)
            }
            .tint(.meatbox)
            #if os(macOS)
                .frame(width: 480)
            #endif
                .interactiveDismissDisabled()
        }
    }

    private func header(for request: PairRequest, account: ServerAccount) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title(for: request, account: account))
                .font(Appearance.subject)
                .fixedSize(horizontal: false, vertical: true)
            if let environment = request.environmentId {
                let name = approval.host.name(environment: environment)
                Text(
                    "\(name)’s CLI will publish decisions to \(account.name)" +
                        " in the projects you choose."
                )
                .font(Appearance.body)
                .foregroundStyle(Appearance.detail)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Appearance.inset)
        .padding(.top, Appearance.inset)
        .padding(.bottom, request.environmentId == nil ? 12 : 14)
    }

    private var projectSection: some View {
        let items = sortedProjects
        let selectedCount = items.count { approval.selected.contains($0.id) }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Toggle(sources: items.map { projectBinding($0.id) }, isOn: \.self) {
                    Text("All projects")
                        .font(Appearance.section)
                }
                .disabled(items.isEmpty)
                Spacer(minLength: 8)
                Text("\(selectedCount) of \(items.count)")
                    .font(Appearance.metadata)
                    .foregroundStyle(Appearance.detail)
                    .monospacedDigit()
            }
            .frame(minHeight: Appearance.target)
            .padding(.horizontal, Appearance.inset)
            .padding(.vertical, 4)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(items, id: \.id) { item in
                        Toggle(isOn: projectBinding(item.id)) {
                            Text(item.name)
                                .font(Appearance.body)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(
                            maxWidth: .infinity,
                            minHeight: Appearance.target,
                            alignment: .leading
                        )
                    }
                }
                .padding(.horizontal, Appearance.inset)
                .padding(.vertical, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            #if os(macOS)
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
            #endif
            Divider()
        }
        #if os(macOS)
        .toggleStyle(.checkbox)
        #endif
    }

    private func footer(for request: PairRequest, account: ServerAccount) -> some View {
        let needsProject = request.environmentId != nil && approval.selected.isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            Text("Approve only if this code matches the other device.")
                .font(Appearance.metadata)
                .foregroundStyle(Appearance.detail)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    codeView(for: request, account: account)
                    Spacer(minLength: 12)
                    actions(approveDisabled: needsProject)
                }
                VStack(alignment: .leading, spacing: 12) {
                    codeView(for: request, account: account)
                    actions(approveDisabled: needsProject)
                }
            }
            if needsProject {
                Text("Choose at least one project.")
                    .font(Appearance.metadata)
                    .foregroundStyle(Appearance.detail)
            }
            if let problem = approval.problem {
                HStack(spacing: 12) {
                    Text(problem)
                        .font(Appearance.metadata)
                        .foregroundStyle(Appearance.problem)
                    Spacer(minLength: 8)
                    Button("Dismiss") { approval.dismiss() }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Appearance.inset)
        .padding(.top, request.environmentId == nil ? 4 : 14)
        .padding(.bottom, Appearance.inset)
    }

    private func codeView(for request: PairRequest, account: ServerAccount) -> some View {
        Text(PairRequestCode.display(request.code(for: account)))
            .font(.title.monospaced())
            .fixedSize(horizontal: true, vertical: false)
    }

    private func actions(approveDisabled: Bool) -> some View {
        HStack(spacing: 8) {
            Button("Deny", role: .destructive) { decide(false) }
                .buttonStyle(.bordered)
            Button("Approve") { decide(true) }
                .buttonStyle(.borderedProminent)
                .disabled(approveDisabled)
        }
        .fixedSize(horizontal: true, vertical: false)
        .disabled(deciding)
    }

    private func title(for request: PairRequest, account: ServerAccount) -> String {
        guard let environment = request.environmentId else {
            return "Allow \(request.deviceName) to join \(account.name)?"
        }
        let name = approval.host.name(environment: environment)
        return request.purpose == "workflow_publisher"
            ? "Approve workflow publisher on \(name)?"
            : "Approve publisher on \(name)?"
    }

    private func projectBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { approval.selected.contains(id) },
            set: { enabled in
                if enabled {
                    approval.selected.insert(id)
                } else {
                    approval.selected.remove(id)
                }
            }
        )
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
    var active: Binding<Bool>?
    @State private var code: String?
    @State private var problem: PairingProblem?
    @State private var attempt: Task<Void, Never>?

    private var showsBody: Bool {
        #if os(iOS)
            attempt != nil || !candidates.isEmpty || canEnterAddress || problem != nil
        #else
            true
        #endif
    }

    var body: some View {
        if showsBody {
            VStack(alignment: .leading, spacing: 8) {
                if attempt != nil {
                    if let code {
                        Text("Match this code on a connected device.")
                        Text(code).font(.title.monospaced())
                    } else {
                        ProgressView()
                    }
                    Button("Cancel", action: cancel)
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
    }

    private var canEnterAddress: Bool {
        guard let url = URL(string: address), url.host != nil else { return false }
        return !candidates.contains(where: { $0.account.endpoint == url })
    }

    private func begin(_ candidate: ServerAccount?) {
        problem = nil
        active?.wrappedValue = true
        attempt = Task {
            defer {
                if !Task.isCancelled {
                    cancel()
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
        active?.wrappedValue = false
    }
}
