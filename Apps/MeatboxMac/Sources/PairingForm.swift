import MeatboxCore
import SwiftUI

struct PairingForm: View {
    @Binding var link: String
    let server: URL?
    let localAvailable: Bool
    let device: String
    let cancel: (() -> Void)?
    let verify: (PairingOffer) async throws -> Void
    let join: (PairingInvitation, PairingOffer, String) async throws -> Void
    let finish: (Bool) async -> Void
    var details: (Bool) -> Void = { _ in }
    @State private var input = ""
    @State private var address = ""
    @State private var changing = false
    @State private var help = false
    @State private var notifications = true
    @State private var attempt: Task<Void, Never>?
    @State private var problem: PairingProblem?
    @State private var inspected: PairingInvitation?
    @State private var preview: PairingOffer?
    @State private var connected = false
    @State private var retryAfter: Date?
    #if os(iOS)
        @State private var scanning = false
        @State private var noCamera = false
    #endif

    private var isLink: Bool {
        input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("meatbox:")
    }

    private var destination: String {
        if !changing, let server {
            return server.absoluteString
        }
        return address
    }

    private var invitation: PairingInvitation? {
        try? parse()
    }

    private func parse() throws -> PairingInvitation {
        #if os(iOS) && !targetEnvironment(simulator)
            try PairingInvitation(input, server: destination, physicalPhone: true)
        #else
            try PairingInvitation(input, server: destination)
        #endif
    }

    private var expanded: Bool {
        preview != nil || help || problem != nil || !input.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let preview {
                confirmation(preview)
            } else {
                entry
            }
            if let problem {
                Label(problem.message, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !connected {
                actions
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: expanded, initial: true) { details(expanded) }
        .onChange(of: link, initial: true) {
            guard !link.isEmpty, preview == nil || attempt == nil else { return }
            replace(link)
            link = ""
        }
        .onDisappear { stop() }
        #if os(iOS)
            .sheet(isPresented: $scanning) {
                PairingScanner { result in
                    scanning = false
                    switch result {
                    case let .found(value): replace(value, inspect: true)
                    case .unavailable: noCamera = true
                    case .cancelled: break
                    }
                }
            }
        #endif
    }

    @ViewBuilder private var entry: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Connect your inbox", systemImage: "tray")
                .font(.title2.weight(.semibold))
            Text("Use the link or code from your Meatbox server.").foregroundStyle(.secondary)
        }
        #if os(iOS)
            Button { stop(); scanning = true } label: {
                Label("Scan QR code", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent)
            if noCamera {
                Text("Camera unavailable. Paste a link or code instead.")
            }
        #endif
        VStack(alignment: .leading, spacing: 8) {
            Button("Paste link or code", systemImage: "doc.on.clipboard") {
                #if os(iOS)
                    replace(UIPasteboard.general.string ?? "", inspect: true)
                #else
                    replace(NSPasteboard.general.string(forType: .string) ?? "", inspect: true)
                #endif
            }.frame(minHeight: target)
            SecureField("Link or code", text: Binding(get: { input }, set: { replace($0) }))
                .textFieldStyle(.roundedBorder)
                .frame(minHeight: target)
                .autocorrectionDisabled()
                .onSubmit { proceed() }
            if isLink, let endpoint = invitation?.endpoint {
                Text(endpoint.absoluteString).foregroundStyle(.secondary)
            } else if !isLink, !input.isEmpty {
                serverField
            }
        }
        .controlSize(.large)
        #if os(iOS)
            .textInputAutocapitalization(.never)
        #endif
        DisclosureGroup("Where do I find this?", isExpanded: $help) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Ask the inbox owner for a fresh invitation for each device.")
                Text("meatbox pair create --kind owner_device --label reviewer --short-code")
                    .font(.callout.monospaced()).textSelection(.enabled)
            }.padding(.top, 8)
        }
    }

    private var target: CGFloat {
        #if os(iOS)
            44
        #else
            28
        #endif
    }

    @ViewBuilder private var serverField: some View {
        if !changing, let server {
            HStack {
                Text(server.absoluteString)
                Spacer()
                Button("Change") {
                    stop()
                    address = server.absoluteString
                    changing = true
                }
            }
        } else {
            TextField("Server address", text: $address, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .onChange(of: address) { stop() }
            #if os(iOS)
                .keyboardType(.URL)
            #endif
            if localAvailable {
                Button("This Mac") { address = MeatboxRuntime.defaultEndpoint }
            }
        }
    }

    @ViewBuilder private func confirmation(_ offer: PairingOffer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(connected ? "Connected to \(offer.accountDisplayName)" :
                "Connect to \(offer.accountDisplayName)?",
                systemImage: connected ? "checkmark.circle.fill" : "tray")
                .font(.title2.weight(.semibold))
            Text(offer.publicUrl.absoluteString).foregroundStyle(.secondary)
        }.fixedSize(horizontal: false, vertical: true)
        if !connected {
            VStack(alignment: .leading, spacing: 8) {
                Label("Full inbox access", systemImage: "tray.full")
                LabeledContent("Device", value: device)
                LabeledContent("Expires", value: offer.expiresAt.date.formatted())
                DisclosureGroup("Server key") {
                    Text(offer.publicKeyEd25519).font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Decision notifications", isOn: $notifications).toggleStyle(.switch)
                Text("When a decision needs you, this device can alert you.")
                    .foregroundStyle(.secondary).font(.callout)
            }.disabled(attempt != nil)
        }
    }

    private var actionTitle: String {
        if preview != nil {
            return attempt == nil ? "Connect" : "Connecting…"
        }
        if attempt != nil {
            return "Checking link…"
        }
        if let problem {
            return problem.retryable ? "Try again" : "Use another link"
        }
        return "Continue"
    }

    private var actions: some View {
        HStack {
            if preview != nil || cancel != nil || attempt != nil {
                Button("Back") {
                    if preview != nil || attempt != nil {
                        stop(); preview = nil
                    } else {
                        cancel?()
                    }
                }
                .disabled(preview != nil && attempt != nil)
                .frame(minHeight: target)
            }
            Spacer()
            Button { proceed() } label: {
                Text(actionTitle).frame(minHeight: target - 8).padding(.horizontal, 12)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(attempt != nil || retryAfter != nil || (input.isEmpty && problem == nil))
        }.controlSize(.large)
            .task(id: retryAfter) {
                guard let retryAfter else { return }
                try? await Task.sleep(for: .seconds(max(0, retryAfter.timeIntervalSinceNow)))
                if !Task.isCancelled {
                    self.retryAfter = nil
                }
            }
    }
}

extension PairingForm {
    private func stop() {
        attempt?.cancel()
        attempt = nil
        inspected = nil
        problem = nil
    }

    private func replace(_ text: String, inspect: Bool = false) {
        stop()
        preview = nil
        input = text
        if inspect, isLink || invitation != nil {
            proceed()
        }
    }

    private func proceed() {
        guard attempt == nil, retryAfter == nil else { return }
        if problem?.retryable == false {
            replace(""); return
        }
        problem = nil
        attempt = Task {
            defer {
                if !Task.isCancelled {
                    attempt = nil
                }
            }
            do {
                if let preview, let invitation = inspected {
                    try await join(invitation, preview, device)
                    input = ""
                    inspected = nil
                    connected = true
                    #if os(iOS)
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    #endif
                    await finish(notifications)
                } else {
                    let invitation = try parse()
                    let offer = try await invitation.inspect()
                    try await verify(offer)
                    try Task.checkCancellation()
                    notifications = try NotificationController.preference(
                        account: offer.accountId, device: .installed()
                    )
                    inspected = invitation
                    preview = offer
                }
            } catch {
                guard !Task.isCancelled else { return }
                let failure = PairingProblem.failure(error, exchanging: preview != nil)
                preview = nil
                inspected = nil
                problem = failure
                if !failure.retryable || isLink && failure == .address {
                    input = ""
                }
                if failure == .limited {
                    retryAfter = Date().addingTimeInterval(60)
                }
            }
        }
    }
}
