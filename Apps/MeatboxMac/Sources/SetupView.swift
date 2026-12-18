import MeatboxCore
import SwiftUI

extension ReaderPalette {
    static func setupWindow(_ scheme: ColorScheme) -> ReaderPalette {
        let dark = scheme == .dark
        return ReaderPalette(
            text: Color(sRGB: dark ? 0xF7F7FA : 0x1C1C20),
            detail: Color(sRGB: dark ? 0xBFBFBF : 0x404048),
            metadata: Color(sRGB: dark ? 0xA8A8B2 : 0x52525A),
            well: Color(sRGB: dark ? 0x25252A : 0xF3F3F5),
            selection: Color.meatbox.opacity(dark ? 0.14 : 0.12),
            received: Color(sRGB: dark ? 0x73D9AC : 0x147348),
            attention: Color(sRGB: dark ? 0xFFD17C : 0x905400),
            problem: Color(sRGB: dark ? 0xFF938F : 0xC41E24)
        )
    }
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
                Image("MeatboxStatusCompact").resizable().frame(width: 16, height: 16)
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
        case .restricted, .awaitingAuthorization: palette.attention
        case .failed: palette.problem
        }
    }

    private var paused: Bool {
        session.selection.scope == .selected && session.selection.count == 0
            && [.failed, .restricted, .awaitingAuthorization].allSatisfy {
                session.outcomes[$0] == nil
            }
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
            } else if session.outcomes.count > 1 {
                Label("Some hosts need attention", systemImage: "exclamationmark.triangle")
                    .font(Appearance.metadata).foregroundStyle(palette.attention)
                Text("Setup partially complete").font(Appearance.question)
            } else {
                Label("T3 Code connected", systemImage: "checkmark.circle")
                    .font(Appearance.metadata).foregroundStyle(palette.received)
                Text("Meatbox is ready").font(Appearance.question)
            }
            Text(session.selection.summary).foregroundStyle(palette.detail)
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
                Button("Edit projects", action: session.editProjects)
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
