import MeatboxCore
import SwiftUI

struct PairingForm: View {
    @Environment(\.palette) private var palette
    @Binding var link: String
    #if os(macOS)
        @Binding var draft: PairingDraft
    #else
        @State var draft = PairingDraft()
    #endif
    let server: URL?
    let localAvailable: Bool
    let device: String
    let servers: [ServerCandidate]
    let requestApproval: (ServerAccount, @escaping @MainActor @Sendable (String) -> Void)
    async throws -> Void
    let cancel: (() -> Void)?
    let verify: (PairingOffer) async throws -> Void
    let join: (PairingInvitation, PairingOffer, String) async throws -> Void
    let finish: () -> Void
    var openInbox: () -> Void = {}
    var openingSample = false
    #if os(iOS)
        var openSampleInbox: (() -> Void)?
        @Binding var inUse: Bool
        var focusHeading: Binding<Bool>?
        @Environment(\.horizontalSizeClass) var horizontalSizeClass
        @Environment(\.verticalSizeClass) var verticalSizeClass
        @Environment(\.dynamicTypeSize) var dynamicTypeSize
        @AccessibilityFocusState var headingFocused: Bool
        @State var scanning = false
        @State var noCamera = false
        @State var requestingApproval = false
        @State var viewportSize: CGSize = .zero
    #endif
    @State private var help = false
    @State var attempt: Task<Void, Never>?
    @State var problem: PairingProblem?
    @State private var inspected: PairingInvitation?
    @State var preview: PairingOffer?
    @State var connected = false

    private var isLink: Bool {
        draft.input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .hasPrefix("meatbox:")
    }

    private var destination: String {
        if !draft.changing, let server {
            return server.absoluteString
        }
        return draft.address
    }

    private var invitation: PairingInvitation? {
        try? parse()
    }

    private func parse() throws -> PairingInvitation {
        #if os(iOS) && !targetEnvironment(simulator)
            try PairingInvitation(draft.input, server: destination, physicalPhone: true)
        #else
            try PairingInvitation(draft.input, server: destination)
        #endif
    }

    var body: some View {
        Group {
            #if os(iOS)
                ScrollView {
                    iosScrollContent
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { viewportSize = $0 }
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle(preview == nil && !isRegularEntry ? "Connect your inbox" : "")
                .navigationBarTitleDisplayMode(
                    preview == nil && !isRegularEntry ? .large : .inline
                )
                .toolbar { iosToolbar }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if connected {
                        Button(action: openInbox) {
                            Text("Open Meatbox").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(ReaderButton(primary: true))
                        .frame(maxWidth: Appearance.measure)
                        .frame(maxWidth: .infinity)
                        .padding(Appearance.inset).background(.bar)
                    } else if showsBottomBar {
                        iosBottomBar
                    }
                }
                .onChange(of: viewportSize.width > 0, initial: true) { restoreHeadingFocus() }
            #else
                content()
            #endif
        }
        .onChange(of: link, initial: true) {
            guard !link.isEmpty, preview == nil || attempt == nil else { return }
            replace(link)
            link = ""
        }
        .onDisappear {
            if preview == nil {
                stop()
            }
        }
        #if os(iOS)
        .onChange(of: hasPairingInProgress, initial: true) { inUse = hasPairingInProgress }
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
    func content(regularEntry: Bool = false, inlineActions: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let preview {
                confirmation(preview)
            } else {
                entry(regularEntry: regularEntry, inlineActions: inlineActions)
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

    var paste: some View {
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

    @ViewBuilder private func entry(regularEntry: Bool, inlineActions: Bool) -> some View {
        VStack(alignment: .leading, spacing: regularEntry ? 24 : 8) {
            #if os(macOS)
                Text("Connect your inbox").font(Appearance.question)
            #else
                if regularEntry {
                    iosRegularHeading
                }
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
        credentialsFields
        if !isLink, attempt == nil, server == nil || !servers.isEmpty {
            #if os(iOS)
                RequestApproval(candidates: servers, address: draft.address,
                                request: requestApproval, active: $requestingApproval)
                    .disabled(openingSample)
            #else
                RequestApproval(candidates: servers, address: draft.address,
                                request: requestApproval)
            #endif
        }
        #if os(iOS)
            if inlineActions {
                iosInlineActions(regularEntry: regularEntry)
            }
        #endif
        DisclosureGroup("Where do I find this?", isExpanded: $help) {
            VStack(alignment: .leading, spacing: 8) {
                Text("On a connected device, open Settings and choose Add Device.")
            }.padding(.top, 8)
        }
        .fullRowDisclosure().tint(palette.detail).foregroundStyle(palette.detail)
        #if os(iOS)
            iosSampleEntry
        #endif
    }

    private var credentialsFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            SecureField("Link or code", text: Binding(get: { draft.input }, set: { replace($0) }),
                        prompt: Text("Link or code").foregroundColor(palette.metadata))
                .padding(.trailing, Appearance.target)
                .modifier(PairingField())
                .autocorrectionDisabled()
            #if os(iOS)
                .textContentType(.oneTimeCode)
                .submitLabel(.continue)
            #endif
                .onSubmit {
                    if !draft.input.isEmpty, !openingSample {
                        proceed()
                    }
                }
                .overlay(alignment: .trailing) {
                    #if os(iOS)
                        PairingSubmitButton(title: actionTitle, empty: draft.input.isEmpty,
                                            action: proceed)
                            .disabled(attempt != nil || draft.input.isEmpty || openingSample)
                    #else
                        Button(actionTitle, systemImage: "arrow.right.circle.fill") { proceed() }
                            .labelStyle(.iconOnly).font(.title2)
                            .buttonStyle(.plain)
                            .foregroundStyle(draft.input.isEmpty ? palette.metadata : Color.meatbox)
                            .disabled(attempt != nil || draft.input.isEmpty)
                            .frame(width: Appearance.target, height: Appearance.target)
                            .contentShape(Rectangle())
                    #endif
                }
            if attempt != nil {
                HStack { ProgressView("Checking link…"); Button("Cancel") { stop() } }
            } else if problem != nil {
                Button(actionTitle) { proceed() }
            }
            if isLink, let endpoint = invitation?.endpoint {
                Text(endpoint.serverAddress).foregroundStyle(palette.detail)
            } else if !isLink, server == nil || !draft.input.isEmpty {
                serverField
            }
        }
        .controlSize(.large)
        #if os(iOS)
            .disabled(openingSample)
            .textInputAutocapitalization(.never)
        #endif
    }

    @ViewBuilder private var serverField: some View {
        if !draft.changing, let server {
            HStack {
                Text(server.serverHost)
                Spacer()
                Button("Change") {
                    stop()
                    draft.address = server.absoluteString
                    draft.changing = true
                }
            }
        } else {
            TextField("Server address", text: $draft.address,
                      prompt: Text("Server address").foregroundColor(palette.metadata),
                      axis: .vertical)
                .modifier(PairingField())
                .onChange(of: draft.address) { stop() }
            #if os(iOS)
                .keyboardType(.URL)
            #endif
            if localAvailable {
                Button("This Mac") { draft.address = MeatboxRuntime.defaultEndpoint }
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
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
        } else {
            Text("Connect to \(offer.accountDisplayName)?").font(Appearance.question)
                .fixedSize(horizontal: false, vertical: true)
            details(offer).tint(palette.detail)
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

    func back() {
        stop()
        preview = nil
    }

    var actions: some View {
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
            .disabled(attempt != nil || (draft.input.isEmpty && problem == nil))
        }.controlSize(.large)
    }
}

extension PairingForm {
    func stop() {
        attempt?.cancel()
        attempt = nil
        inspected = nil
        problem = nil
    }

    func replace(_ text: String, inspect: Bool = false) {
        stop()
        preview = nil
        connected = false
        draft.input = text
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
                    try await join(invitation, preview, device)
                    draft = PairingDraft()
                    inspected = nil
                    connected = true
                    #if os(iOS)
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    #endif
                    finish()
                } else {
                    let invitation = try parse()
                    let offer = try await invitation.inspect()
                    try await verify(offer)
                    try Task.checkCancellation()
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
                    draft.input = ""
                }
            }
        }
    }
}
