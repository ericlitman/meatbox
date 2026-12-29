import MeatboxCore
import SwiftUI

enum SetupStep: String {
    case launch = "Meatbox"
    case otherHost = "Server on another host"
    case deviceApproval = "Device approval"
    case t3Approval = "Connect T3 Code"
    case projects = "Projects"
    case installing = "Installing"
    case complete = "Setup"
}

private struct SetupField: ViewModifier {
    let icon: String?
    let focused: Bool
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        HStack(spacing: 7) {
            if let icon {
                Image(systemName: icon).foregroundStyle(palette.metadata).accessibilityHidden(true)
            }
            content.textFieldStyle(.plain).focusEffectDisabled().font(.system(size: 13))
        }
        .padding(.horizontal, 10).frame(height: 32)
        .background(palette.well, in: .rect(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(focused ? Color.meatbox : palette.separator)
                .allowsHitTesting(false)
        }
    }
}

struct SetupHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value += nextValue()
    }
}

extension View {
    func setupField(icon: String? = nil, focused: Bool) -> some View {
        modifier(SetupField(icon: icon, focused: focused))
    }

    func setupHeight() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: SetupHeight.self, value: proxy.size.height)
            }
        }
    }
}

struct SetupView<Handle: View>: View {
    @Bindable var surface: MacSurface
    @Bindable var session: SetupSession
    let handle: Handle
    @State private var sheetHeight: CGFloat = 0
    @Environment(\.palette) private var palette
    private var controller: NotchPanelController? {
        surface.workspace.coordinator?.panel
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ReaderDivider().setupHeight()
            if session.step == .projects {
                SetupProjectPicker(surface: surface, session: session)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        MacBanners(surface: surface)
                        if let problem = session.problem {
                            Label(problem, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(palette.attention)
                        }
                        content
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
                    .frame(minHeight: session.showingCode ? sheetHeight : nil, alignment: .top)
                    .setupHeight()
                }
                .id(session.step)
            }
        }
        .foregroundStyle(palette.text)
        .onPreferenceChange(SetupHeight.self) { height in
            Task { @MainActor in
                if height > 0 {
                    surface.measureSetup(height)
                }
            }
        }
        .sheet(isPresented: $session.showingCode) {
            PairingQRCode(transport: surface.workspace.transport)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sheetHeight = $0 }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if [.projects, .otherHost, .t3Approval, .deviceApproval].contains(session.step) {
                Button("Back", systemImage: "chevron.left", action: session.back)
                    .labelStyle(.iconOnly).help("Back")
            } else {
                Image("MeatboxStatus").resizable().frame(width: 16, height: 16)
                    .foregroundStyle(palette.metadata).accessibilityHidden(true)
            }
            Text(session.step.rawValue).font(Appearance.inbox).lineLimit(1)
            Spacer()
            Button("Inbox") { controller?.visit(.inbox) }
            Button(surface.detached ? "Reattach" : "Expand") {
                if surface.detached {
                    controller?.reattach()
                } else {
                    controller?.detach()
                }
            }
        }
        .buttonStyle(.plain)
        .font(Appearance.section)
        .padding(.horizontal, 18)
        .frame(height: 44)
        .overlay {
            if !surface.detached {
                handle
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch session.step {
        case .launch, .otherHost:
            SetupServerView(session: session)
        case .deviceApproval, .t3Approval:
            SetupApprovalView(session: session)
        case .installing:
            ProgressView("Installing Meatbox in T3 Code…")
        case .complete:
            completion
        case .projects: EmptyView()
        }
    }

    private func color(_ status: InstallationOutcome) -> Color {
        switch status {
        case .configured: palette.received
        case .offline: palette.metadata
        case .restricted, .awaitingAuthorization, .needsHTTPS: palette.attention
        case .conflict, .failed: palette.problem
        }
    }

    private var paused: Bool {
        session.outcomes.isEmpty
    }

    private var serverConnected: Bool {
        session.workspace.t3Integration.server == .connected
    }

    private var completion: some View {
        VStack(alignment: .leading, spacing: 14) {
            if paused {
                Label("No projects selected", systemImage: "pause.circle")
                    .font(Appearance.metadata).foregroundStyle(palette.metadata)
                Text("No active projects").font(Appearance.question)
            } else if session.outcomes[.configured] == nil {
                Label("No hosts configured", systemImage: "xmark.circle")
                    .font(Appearance.metadata).foregroundStyle(palette.problem)
                Text("Setup failed").font(Appearance.question)
            } else if session.outcomes.count > 1 || !serverConnected {
                Label("Some hosts need attention", systemImage: "exclamationmark.triangle")
                    .font(Appearance.metadata).foregroundStyle(palette.attention)
                Text("Setup partially complete").font(Appearance.question)
            } else {
                Label("T3 Code connected", systemImage: "checkmark.circle")
                    .font(Appearance.metadata).foregroundStyle(palette.received)
                Text("Meatbox is ready").font(Appearance.question)
            }
            Text(session.workspace.t3Integration.projectRule.label)
                .foregroundStyle(palette.detail)
            VStack(spacing: 6) {
                ForEach(InstallationOutcome.allCases, id: \.self) { status in
                    if let hosts = session.outcomes[status] {
                        HStack(spacing: 7) {
                            Circle().fill(color(status)).frame(width: 7, height: 7)
                            Text(status.rawValue).font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(palette.metadata)
                            Spacer()
                            Text(hosts.joined(separator: ", ")).font(.system(size: 13))
                                .multilineTextAlignment(.trailing)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            HStack {
                Button("Edit projects") { session.begin(.editProjects) }
                    .buttonStyle(ReaderButton.quiet)
                Spacer()
                Button("Add Device") { session.showingCode = true }
                    .buttonStyle(ReaderButton(height: 36))
                Button("Done") { controller?.visit(.inbox) }
                    .buttonStyle(ReaderButton(primary: true)).keyboardShortcut(.defaultAction)
            }
        }
    }
}
