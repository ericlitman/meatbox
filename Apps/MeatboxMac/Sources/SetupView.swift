import MeatboxCore
import SwiftUI

struct SetupHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value += nextValue()
    }
}

extension View {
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
    @Environment(\.colorScheme) private var scheme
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
                    .setupHeight()
                }
                .id(session.step)
            }
        }
        .onPreferenceChange(SetupHeight.self) { height in
            Task { @MainActor in
                if height > 0 {
                    surface.measureSetup(height)
                }
            }
        }
        .sheet(isPresented: $session.showingCode) {
            PairingQRCode(transport: surface.workspace.transport)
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

    private var completion: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("T3 Code connected", systemImage: "checkmark.circle")
                .font(Appearance.metadata)
                .foregroundStyle(scheme == .light ? Color(sRGB: 0x147348) : palette.received)
            Text("Meatbox is ready").font(Appearance.question)
            Text(session.selection.summary).foregroundStyle(palette.detail)
            ForEach(InstallationOutcome.allCases, id: \.self) { status in
                if let hosts = session.outcomes[status] {
                    LabeledContent(status.rawValue, value: hosts.joined(separator: ", "))
                        .font(Appearance.section)
                }
            }
            HStack {
                Button("Edit projects") { session.step = .projects }
                    .buttonStyle(ReaderButton(link: true))
                Spacer()
                Button("Add Device") { session.showingCode = true }.buttonStyle(ReaderButton())
                Button("Done") { controller?.visit(.inbox) }
                    .buttonStyle(ReaderButton(primary: true)).keyboardShortcut(.defaultAction)
            }
        }
    }
}
