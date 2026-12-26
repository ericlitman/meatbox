import MeatboxCore
import SwiftUI

struct SetupServerView: View {
    @Bindable var session: SetupSession
    @FocusState private var pairingFocused: Bool
    @FocusState private var addressFocused: Bool
    @Environment(\.palette) private var palette
    @State private var copied = false
    @FocusState private var focused: SetupServer.ID?

    var body: some View {
        if session.step == .otherHost {
            VStack(alignment: .leading, spacing: 14) { otherHost }
                .task { await session.loadHosts() }
                .onAppear {
                    if !session.address.isEmpty, session.pairing.isEmpty {
                        pairingFocused = true
                    }
                }
        } else {
            launch
        }
    }

    private var launch: some View {
        let servers = session.servers
        let selected = session.choice?.id
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image("MeatboxStatus").resizable().frame(width: 21, height: 21)
                    .foregroundStyle(palette.metadata)
                    .frame(width: 34, height: 34)
                    .background(palette.well, in: .rect(cornerRadius: 9))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(servers.count == 1 ? "Set up Meatbox" : "Choose your Meatbox server")
                        .font(Appearance.subject)
                    Text("Install locally or select a remote server.")
                        .font(Appearance.metadata).foregroundStyle(palette.metadata)
                }
            }
            VStack(spacing: 6) {
                ForEach(servers) { server in
                    row(server, selected: server.id == selected)
                }
            }
            .onMoveCommand { direction in
                guard let index = servers.firstIndex(where: { $0.id == selected }) else { return }
                let next = index + (direction == .down || direction == .right ? 1 : -1)
                if servers.indices.contains(next) {
                    session.selected = servers[next].id
                    focused = session.selected
                }
            }
            .accessibilityRepresentation {
                Picker("Meatbox server", selection: Binding(
                    get: { selected }, set: { session.selected = $0 }
                )) {
                    ForEach(servers) { server in
                        Text("\(server.name), \(server.location), \(server.status)")
                            .tag(Optional(server.id))
                    }
                }.pickerStyle(.radioGroup)
            }
            HStack {
                Button("Use server on another host…", action: session.openOtherHost)
                    .buttonStyle(ReaderButton.quiet)
                Spacer()
                if session.busy {
                    ProgressView().controlSize(.small)
                }
                Button("Connect T3 Code") {
                    if let choice = session.choice {
                        session.connect(choice, connectT3: true)
                    }
                }
                .buttonStyle(ReaderButton(height: 36)).disabled(selected == nil)
                Button("Continue") {
                    if let choice = session.choice {
                        session.connect(choice, connectT3: false)
                    }
                }
                .buttonStyle(ReaderButton(primary: true))
                .keyboardShortcut(.defaultAction).disabled(selected == nil)
            }
        }
        .disabled(session.busy)
    }

    private func row(_ server: SetupServer, selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11)
        return Button { session.selected = server.id } label: {
            HStack(spacing: 11) {
                Image(systemName: selected ? "circle.inset.filled" : "circle")
                    .font(.system(size: 16)).foregroundStyle(selected ? .meatbox : palette.metadata)
                hostIcon(mac: server.isThisMac, elevated: !selected)
                name(server)
                Spacer()
                Text(server.status).font(Appearance.metadata)
                    .foregroundStyle(server.ready ? palette.received : palette.detail)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(selected ? palette.selection : palette.well, in: shape)
            .overlay {
                shape.strokeBorder(selected ? Color.meatbox.opacity(0.48) : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusable().focused($focused, equals: server.id)
        .focusEffectDisabled()
        .overlay {
            if !selected, focused == server.id {
                shape.strokeBorder(Color.meatbox, lineWidth: 2)
            }
        }
    }

    private func hostIcon(mac: Bool, elevated: Bool = false) -> some View {
        Image(systemName: mac ? "laptopcomputer" : "server.rack")
            .font(.system(size: 16)).foregroundStyle(palette.detail)
            .frame(width: 30, height: 30)
            .background(elevated ? palette.text.opacity(0.07) : palette.well,
                        in: .rect(cornerRadius: 8))
            .accessibilityHidden(true)
    }

    private func name(_ server: SetupServer) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(server.name).font(Appearance.action)
            Text(server.location).font(Appearance.metadata).foregroundStyle(palette.metadata)
        }
        .multilineTextAlignment(.leading)
    }

    @ViewBuilder private var otherHost: some View {
        let found = session.servers.filter { !$0.isThisMac }
        Text("Servers found").font(Appearance.subject)
        if found.isEmpty {
            Text("No other servers found.").foregroundStyle(palette.detail)
        }
        VStack(spacing: 0) {
            ForEach(found) { server in
                if server.id != found.first?.id {
                    palette.separator.frame(height: 1)
                }
                HStack(spacing: 10) {
                    hostIcon(mac: false)
                    name(server)
                    Spacer()
                    if let account = server.account {
                        Button("Use code") {
                            session.useCode(account)
                            pairingFocused = true
                        }
                        .buttonStyle(ReaderButton.quiet).disabled(session.busy)
                    }
                    Button("Connect") { session.connect(server) }
                        .buttonStyle(ReaderButton(height: 32)).disabled(session.busy)
                }.frame(minHeight: 50)
            }
        }
        ReaderDivider()
        Text("Connect to an existing server").font(Appearance.subject)
        VStack(spacing: 8) {
            SecureField("Pairing link or short code", text: $session.pairing)
                .focused($pairingFocused)
                .setupField(icon: "link", focused: pairingFocused)
            if !session.link {
                TextField("Server address", text: $session.address)
                    .focused($addressFocused)
                    .setupField(focused: addressFocused)
            }
        }
        HStack {
            Button("Paste link or code", action: session.paste)
                .buttonStyle(ReaderButton.quiet)
                .disabled(session.busy || session.workspace.joining)
            Spacer()
            if session.busy {
                ProgressView().controlSize(.small)
            }
            Button(session.pairing.isEmpty ? "Request approval" : "Continue",
                   action: session.inspect)
                .buttonStyle(ReaderButton(primary: true))
                .disabled(session.busy || session.workspace.joining
                    || !session.link && session.address.isEmpty || SetupFixtures.enabled)
        }
        ReaderDivider()
        Text("Install server on another host").font(Appearance.subject)
        if let hosts = session.linkedHosts {
            if hosts.isEmpty {
                Text("No eligible linked hosts.").foregroundStyle(palette.detail)
            }
            VStack(spacing: 0) {
                ForEach(hosts) { host in
                    if host.id != hosts.first?.id {
                        palette.separator.frame(height: 1)
                    }
                    installRow(host)
                }
            }
        } else {
            Button("Connect T3 Code to see linked hosts") {
                session.intent = .chooseServerHost
                session.step = .t3Approval
            }.buttonStyle(ReaderButton(link: true)).disabled(session.busy)
        }
        DisclosureGroup("Another Linux or Mac host…") {
            installCommand.padding(.top, 8)
        }
        .fullRowDisclosure()
    }

    private func installRow(_ host: LinkedHost) -> some View {
        HStack(spacing: 10) {
            hostIcon(mac: host.system == .mac)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.name).font(Appearance.action)
                HStack(spacing: 5) {
                    Circle().fill(palette.received).frame(width: 7, height: 7)
                    Text(host.system?.rawValue ?? "Reachable")
                        .font(Appearance.metadata).foregroundStyle(palette.metadata)
                }
            }
            Spacer()
            if let remote = session.remote, remote.host == host.id {
                VStack(alignment: .trailing) {
                    Text("Tailnet only · \(remote.endpoint.absoluteString) → 127.0.0.1:7420")
                        .textSelection(.enabled)
                    if let enrollment = remote.enrollment {
                        Text(enrollment.service)
                        Text("Compare \(PairRequestCode.display(enrollment.code)) in T3 Code.")
                        Button("Codes match · Claim server") { session.claim(remote) }
                    } else {
                        Button("Approve HTTPS and install") { session.approve(remote) }
                    }
                }.disabled(session.busy)
            } else {
                Button("Install on \(host.name)") { session.prepare(host) }
                    .buttonStyle(ReaderButton(height: 32)).disabled(session.busy)
            }
        }.frame(minHeight: 50)
    }
}

extension SetupServerView {
    private var installCommand: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(command).font(.system(.caption, design: .monospaced))
            Button(copied ? "Copied" : "Copy install command") {
                guard !SetupFixtures.enabled else { return }
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(command, forType: .string)
            }.buttonStyle(ReaderButton())
        }
    }

    static func installer(release: CLIRelease?) -> String {
        let install = release.map { $0.installCommand() + " >/dev/null && " } ?? ""
        return install + LinkedHostSetup.binary + " setup"
    }

    private var command: String {
        let install = CLIRelease.current.map {
            $0.installCommand(allowUnmanaged: true) + " && \\\n"
        } ?? ""
        return """
        : "${MEATBOX_PUBLIC_URL:?Set MEATBOX_PUBLIC_URL to the HTTPS URL of this host}" && \\
        \(install)\(LinkedHostSetup.binary) serve --bootstrap-owner \
        --public-url "$MEATBOX_PUBLIC_URL"
        """
    }
}
