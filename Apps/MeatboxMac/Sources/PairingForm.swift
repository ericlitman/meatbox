import MeatboxCore
import SwiftUI

struct PairingForm: View {
    @Environment(\.palette) private var palette
    @Binding var link: String
    let server: URL?
    let localAvailable: Bool
    let device: String
    let servers: [ServerCandidate]
    let requestApproval: (ServerAccount, @escaping @MainActor @Sendable (String) -> Void)
    async throws -> Void
    let cancel: (() -> Void)?
    let verify: (PairingOffer) async throws -> Void
    let join: (PairingInvitation, PairingOffer, String, Bool) async throws -> Void
    let finish: (Bool) async -> Void
    var openInbox: () -> Void = {}
    var delivering: () -> Bool = { false }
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

    var body: some View {
        Group {
            #if os(iOS)
                ScrollView {
                    if connected {
                        content.containerRelativeFrame(.vertical)
                    } else {
                        content
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle(preview == nil ? "Connect your inbox" : "")
                .navigationBarTitleDisplayMode(preview == nil ? .large : .inline)
                .toolbar {
                    if preview != nil, !connected {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Back", systemImage: "chevron.left", action: back)
                                .tint(.primary)
                                .disabled(attempt != nil)
                        }
                    } else if let cancel, preview == nil {
                        ToolbarItem(placement: .cancellationAction) { Button(
                            "Cancel",
                            action: cancel
                        ) }
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if connected {
                        Button(action: openInbox) {
                            Text("Open Inbox").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(ReaderButton(primary: true))
                        .padding(Appearance.inset).background(.bar)
                    } else {
                        VStack(spacing: 12) {
                            if preview == nil {
                                Button { stop(); scanning = true } label: {
                                    Label("Scan QR code", systemImage: "qrcode.viewfinder")
                                        .frame(maxWidth: .infinity)
                                }.buttonStyle(ReaderButton(primary: true))
                                paste.buttonStyle(.bordered).controlSize(.large)
                                    .buttonBorderShape(.roundedRectangle(radius: 10))
                            } else {
                                actions
                            }
                        }.padding(Appearance.inset).background(.bar)
                    }
                }
            #else
                content
            #endif
        }
        .onChange(of: link, initial: true) {
            guard !link.isEmpty, preview == nil || attempt == nil else { return }
            replace(link)
            link = ""
        }
        .onDisappear { stopInspecting() }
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
}

extension PairingForm {
    private var content: some View {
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
            #if os(macOS)
                if !connected, preview != nil {
                    actions
                }
            #endif
        }
        .padding(Appearance.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var paste: some View {
        Button {
            #if os(iOS)
                replace(UIPasteboard.general.string ?? "", inspect: true)
            #else
                replace(NSPasteboard.general.string(forType: .string) ?? "", inspect: true)
            #endif
        } label: {
            Label("Paste link or code", systemImage: "doc.on.clipboard")
                .frame(maxWidth: .infinity)
                .font(Appearance.action)
        }
    }

    @ViewBuilder private var entry: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(macOS)
                Text("Connect your inbox").font(Appearance.question)
            #endif
            Text("Use the link or code from your Meatbox server.").font(Appearance.body)
                .foregroundStyle(palette.detail).lineSpacing(Appearance.leading)
        }
        #if os(iOS)
            if noCamera {
                Text("Camera unavailable. Paste a link or code instead.")
            }
        #else
            paste.buttonStyle(ReaderButton(primary: true))
        #endif
        VStack(alignment: .leading, spacing: 8) {
            SecureField("Link or code", text: Binding(get: { input }, set: { replace($0) }),
                        prompt: Text("Link or code").foregroundColor(palette.metadata))
                .padding(.trailing, Appearance.target)
                .modifier(PairingField())
                .autocorrectionDisabled()
            #if os(iOS)
                .textContentType(.oneTimeCode)
                .submitLabel(.continue)
            #endif
                .onSubmit {
                    if !input.isEmpty {
                        proceed()
                    }
                }
                .overlay(alignment: .trailing) {
                    Button(actionTitle, systemImage: "arrow.right.circle.fill") { proceed() }
                        .labelStyle(.iconOnly).font(.title2)
                        .buttonStyle(.plain)
                        .foregroundStyle(input.isEmpty ? palette.metadata : Color.meatbox)
                        .disabled(attempt != nil || input.isEmpty)
                        .frame(width: Appearance.target, height: Appearance.target)
                        .contentShape(Rectangle())
                }
            if attempt != nil {
                HStack { ProgressView("Checking link…"); Button("Cancel") { stop() } }
            } else if problem != nil {
                Button(actionTitle) { proceed() }
            }
            if isLink, let endpoint = invitation?.endpoint {
                Text(endpoint.serverAddress).foregroundStyle(palette.detail)
            } else if !isLink, server == nil || !input.isEmpty {
                serverField
            }
        }
        .controlSize(.large)
        #if os(iOS)
            .textInputAutocapitalization(.never)
        #endif
        if !isLink, attempt == nil, server == nil || !servers.isEmpty {
            RequestApproval(candidates: servers, address: address, request: requestApproval)
        }
        DisclosureGroup("Where do I find this?", isExpanded: $help) {
            VStack(alignment: .leading, spacing: 8) {
                Text("On a connected device, open Settings and choose Add Device.")
            }.padding(.top, 8)
        }.tint(palette.detail).foregroundStyle(palette.detail)
    }

    @ViewBuilder private var serverField: some View {
        if !changing, let server {
            HStack {
                Text(server.serverHost)
                Spacer()
                Button("Change") {
                    stop()
                    address = server.absoluteString
                    changing = true
                }
            }
        } else {
            TextField("Server address", text: $address,
                      prompt: Text("Server address").foregroundColor(palette.metadata),
                      axis: .vertical)
                .modifier(PairingField())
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
        if connected {
            VStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 48)).foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text("Connected to \(offer.accountDisplayName)").font(Appearance.question)
                Text(offer.publicUrl.serverHost).foregroundStyle(palette.detail)
                Text(!notifications ? "Decision notifications off" :
                    delivering() ? "Decision notifications on" : "Notification preference saved")
                    .font(.footnote).foregroundStyle(palette.detail)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
        } else {
            Text("Connect to \(offer.accountDisplayName)?").font(Appearance.question)
                .fixedSize(horizontal: false, vertical: true)
            details(offer).tint(palette.detail)
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Decision notifications", isOn: $notifications)
                #if os(macOS)
                    .toggleStyle(.checkbox)
                #else
                    .toggleStyle(.switch)
                #endif
                    .tint(Color.meatbox)
                    .disabled(attempt != nil)
                    .pairingGroup()
                Text("When a decision needs you, this device can alert you.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 12)
            }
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

    private func back() {
        stop()
        preview = nil
    }

    private var actions: some View {
        HStack {
            #if os(macOS)
                Button("Back", action: back)
                    .buttonStyle(SecondaryAction())
                    .disabled(attempt != nil)
                Spacer()
            #endif
            Button { proceed() } label: {
                #if os(iOS)
                    Text(actionTitle).frame(maxWidth: .infinity)
                #else
                    Text(actionTitle).padding(.horizontal, 12)
                #endif
            }
            .buttonStyle(ReaderButton(primary: true))
            .keyboardShortcut(.defaultAction)
            .disabled(attempt != nil || (input.isEmpty && problem == nil))
        }.controlSize(.large)
    }
}

extension PairingForm {
    private func stop() {
        attempt?.cancel()
        attempt = nil
        inspected = nil
        problem = nil
    }

    private func stopInspecting() {
        if preview == nil {
            stop()
        }
    }

    private func replace(_ text: String, inspect: Bool = false) {
        stop()
        preview = nil
        connected = false
        input = text
        if inspect, isLink {
            proceed()
        }
    }

    private func proceed() {
        guard attempt == nil else { return }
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
                    try await join(invitation, preview, device, notifications)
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
            }
        }
    }
}
