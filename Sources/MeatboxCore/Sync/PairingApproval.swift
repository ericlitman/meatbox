import Foundation
import Observation

@MainActor @Observable
public final class PairingApproval {
    public typealias AccountResolver = @MainActor (HTTPInboxTransport) async throws -> ServerAccount
    public typealias HostResolver = @MainActor (String, Set<String>) async -> PairingHost
    public static let noHost: HostResolver = { _, _ in PairingHost() }

    public private(set) var request: PairRequest?
    public private(set) var account: ServerAccount?
    public private(set) var host = PairingHost()
    private var transport: HTTPInboxTransport?
    private var watch: Task<Void, Never>?
    private var expiration: Task<Void, Never>?
    private var present: (() -> Void)?
    private var resolveHost: HostResolver = noHost
    private var resolveAccount: AccountResolver?
    private var approved: () -> Void = {}
    public var problem: String?
    public var projects: [String: String] = [:]
    public var selected: Set<String> = []

    public init() {}

    public func start(
        _ client: HTTPInboxTransport?, resolveAccount: @escaping AccountResolver,
        present: @escaping () -> Void = {},
        resolveHost: @escaping HostResolver = noHost,
        approved: @escaping () -> Void = {}
    ) {
        if client !== transport {
            stop()
            transport = client
            self.resolveAccount = resolveAccount
            self.present = present
            self.resolveHost = resolveHost
            self.approved = approved
        }
        guard let client, watch == nil, request == nil else { return }
        watch = Task {
            defer {
                if !Task.isCancelled {
                    watch = nil
                }
            }
            do {
                var account = try await resolveAccount(client)
                while !Task.isCancelled {
                    let requests = try await client.listPairingRequests()
                    try Task.checkCancellation()
                    if await client.endpoint != account.endpoint {
                        account = try await resolveAccount(client)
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

    public func stop() {
        watch?.cancel()
        expiration?.cancel()
        watch = nil
        transport = nil
        request = nil
        account = nil
        problem = nil
    }

    public func dismiss() {
        expiration?.cancel()
        request = nil
        problem = nil
        guard let resolveAccount, let present else { return }
        start(transport, resolveAccount: resolveAccount, present: present,
              resolveHost: resolveHost, approved: approved)
    }

    public func decide(_ approve: Bool) async {
        guard let transport, let request, let account else { return }
        do {
            try await transport.decidePairingRequest(
                request,
                account: account,
                approve: approve,
                projects: approve && request.environmentId != nil ? selected.sorted() : nil
            )
            if approve, request.environmentId != nil {
                approved()
            }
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
