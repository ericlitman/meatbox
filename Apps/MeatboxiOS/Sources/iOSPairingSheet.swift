import MeatboxCore
import SwiftUI

struct IOSPairingSheet: View {
    @Bindable var app: IOSAppCoordinator

    var body: some View {
        PairingForm(link: $app.pairingLink, server: app.accounts.first?.endpoint,
                    localAvailable: false, device: UIDevice.current.name,
                    servers: app.accounts.isEmpty ? app.discoveredServers : [],
                    requestApproval: app.requestApproval,
                    cancel: app.accountId == nil ? nil : { app.cancelPairing() },
                    verify: app.verify, join: app.join, finish: app.finishPairing,
                    openInbox: { app.pairing = false },
                    openingSample: app.openingSample,
                    openSampleInbox: app.canOpenSampleInbox ? { app.openSampleInbox() } : nil,
                    inUse: $app.pairingFormInUse, focusHeading: $app.returnedFromSample)
            .toolbar {
                if app.accountId == nil, !app.accounts.isEmpty, !app.joining {
                    Button("Settings", systemImage: "gearshape") { app.settings = true }
                }
            }
    }
}

private enum SampleCoverArtwork {
    static let image: UIImage? = {
        let name = "d219649a8bd03c08461dc6a7b55952edc7d616918f9efdce50330025ffabd3a9"
        guard let url = Bundle.main.url(
            forResource: name, withExtension: nil, subdirectory: "decision-cards/blobs"
        ), let data = try? Data(contentsOf: url) else {
            return nil
        }
        return UIImage(data: data)
    }()
}

private struct SampleCardButtonStyle: ButtonStyle {
    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let fill = hovering && enabled ? palette.hover : palette.well
        configuration.label
            .frame(maxWidth: .infinity, minHeight: Appearance.target, alignment: .leading)
            .padding(.vertical, 12)
            .padding(.horizontal, 16)
            .background(fill, in: shape)
            .overlay {
                if contrast == .increased {
                    shape.strokeBorder(palette.controlBorder, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(shape)
            .onHover { hovering = $0 }
            .animation(reduced ? nil : .easeOut(duration: 0.1), value: hovering)
            .brightness(configuration.isPressed && enabled ? -0.12 : 0)
            .animation(reduced || configuration.isPressed ? nil : .easeOut(duration: 0.12),
                       value: configuration.isPressed)
    }
}

struct SampleInboxCard: View {
    let cover: UIImage
    let opening: Bool
    let action: () -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                leading.accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(opening ? "Opening sample inbox…" : "Try the sample inbox")
                        .font(Appearance.action)
                        .foregroundStyle(opening ? palette.detail : Color.meatbox)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Which palette should we use for the cover?")
                        .font(Appearance.effect)
                        .foregroundStyle(opening ? palette.metadata : palette.detail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if !opening {
                    Image(systemName: "chevron.forward")
                        .font(Appearance.section)
                        .foregroundStyle(palette.metadata)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(SampleCardButtonStyle())
        .disabled(opening)
        .accessibilityLabel(opening ? "Opening sample inbox…" : "Try the sample inbox")
        .accessibilityHint("Opens sample decisions without connecting to a server.")
    }

    @ViewBuilder private var leading: some View {
        if opening {
            ProgressView()
                .frame(width: 40, height: 52)
        } else {
            Image(uiImage: cover)
                .resizable()
                .scaledToFit()
                .frame(width: 40, height: 52)
                .background(Color(sRGB: palette.tokens.raised))
                .clipShape(.rect(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.text.opacity(0.12), lineWidth: 0.5)
                }
        }
    }
}

struct PairingSubmitButton: View {
    let title: String
    let empty: Bool
    let action: () -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.right.circle.fill")
                .font(.title2)
                .frame(width: Appearance.target, height: Appearance.target)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .buttonStyle(.plain)
        .foregroundStyle(empty ? palette.metadata : Color.meatbox)
    }
}

struct RegularPairingActions: View {
    let regular: Bool
    let disabled: Bool
    let scan: () -> Void
    let paste: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if regular, !dynamicTypeSize.isAccessibilitySize {
                ViewThatFits(in: .horizontal) {
                    Grid(horizontalSpacing: 12) {
                        GridRow {
                            scanButton(height: 54)
                            pasteButton(minLabelHeight: 24)
                        }
                    }
                    stacked
                }
            } else {
                stacked
            }
        }
        .disabled(disabled)
    }

    private var stacked: some View {
        VStack(spacing: 12) {
            scanButton(height: nil)
            pasteButton(minLabelHeight: nil)
        }
    }

    private func scanButton(height: CGFloat?) -> some View {
        Button(action: scan) {
            Label("Scan QR code", systemImage: "qrcode.viewfinder")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(ReaderButton(primary: true, height: height))
    }

    private func pasteButton(minLabelHeight: CGFloat?) -> some View {
        Button(action: paste) {
            Label("Paste link or code", systemImage: "doc.on.clipboard")
                .font(Appearance.action)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: minLabelHeight)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .buttonBorderShape(.roundedRectangle(radius: 10))
    }
}

extension PairingForm {
    var hasPairingInProgress: Bool {
        !draft.input.isEmpty || !draft.address.isEmpty || scanning || attempt != nil
            || preview != nil || problem != nil
    }

    var isRegularEntry: Bool {
        preview == nil && !connected
            && horizontalSizeClass == .regular && verticalSizeClass != .compact
            && viewportSize.width >= Appearance.measure + 2 * Appearance.inset
    }

    var isInlineCompact: Bool {
        preview == nil && !connected && !isRegularEntry
            && (verticalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize)
    }

    var showsBottomBar: Bool {
        connected || preview != nil || (!isRegularEntry && !isInlineCompact)
    }

    @ViewBuilder var iosScrollContent: some View {
        if connected {
            content()
                .frame(maxWidth: Appearance.measure, alignment: .leading)
                .frame(maxWidth: .infinity)
                .containerRelativeFrame(.vertical)
        } else {
            content(regularEntry: isRegularEntry,
                    inlineActions: isRegularEntry || isInlineCompact)
                .frame(maxWidth: Appearance.measure, alignment: .leading)
                .padding(.bottom, isRegularEntry ? 32 : 0)
                .frame(
                    maxWidth: .infinity,
                    minHeight: isRegularEntry ? viewportSize.height : nil,
                    alignment: isRegularEntry ? .center : .top
                )
        }
    }

    @ToolbarContentBuilder var iosToolbar: some ToolbarContent {
        if preview != nil, !connected {
            ToolbarItem(placement: .topBarLeading) {
                Button("Back", systemImage: "chevron.left", action: back)
                    .tint(.primary)
                    .disabled(attempt != nil)
            }
        } else if let cancel, preview == nil {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: cancel)
            }
        }
    }

    var iosBottomBar: some View {
        VStack(spacing: 12) {
            if preview == nil {
                Button { stop(); scanning = true } label: {
                    Label("Scan QR code", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(ReaderButton(primary: true))
                .disabled(openingSample)
                paste.buttonStyle(.bordered).controlSize(.large)
                    .buttonBorderShape(.roundedRectangle(radius: 10))
                    .disabled(openingSample)
            } else {
                actions
            }
        }
        .frame(maxWidth: Appearance.measure)
        .frame(maxWidth: .infinity)
        .padding(Appearance.inset).background(.bar)
    }

    func iosInlineActions(regularEntry: Bool) -> some View {
        RegularPairingActions(regular: regularEntry, disabled: openingSample, scan: {
            stop()
            scanning = true
        }, paste: {
            replace(UIPasteboard.general.string ?? "", inspect: true)
        })
        .padding(.top, regularEntry ? 8 : 0)
    }

    @ViewBuilder var iosSampleEntry: some View {
        let eligible = (openSampleInbox != nil || openingSample)
            && preview == nil && !connected && attempt == nil && !scanning && !requestingApproval
        if eligible, let cover = SampleCoverArtwork.image {
            SampleInboxCard(cover: cover, opening: openingSample) {
                openSampleInbox?()
            }
        }
    }

    var iosRegularHeading: some View {
        Text("Connect your inbox")
            .font(.largeTitle.bold())
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($headingFocused)
    }

    func restoreHeadingFocus() {
        guard viewportSize.width > 0, focusHeading?.wrappedValue == true else { return }
        focusHeading?.wrappedValue = false
        if isRegularEntry {
            headingFocused = true
        } else {
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
    }
}

extension IOSAppCoordinator {
    func monitorApprovals() {
        guard let enrollment, demo == nil, !openingSample,
              UIApplication.shared.applicationState == .active
        else { return }
        approval.start(sessions?.transport,
                       resolveAccount: { try await enrollment.export($0).account })
    }

    func browse() async {
        guard enrollment != nil, shouldBrowse else { return }
        for await endpoints in ServerDiscovery.bonjour() {
            guard shouldBrowse else { return }
            do { try await discover(endpoints) } catch is CancellationError { return } catch {}
        }
    }

    func discover(_ endpoints: [URL]) async throws {
        guard storageError == nil, let enrollment else { return }
        discoveredServers = try await ServerDiscovery.discover(saved: accounts,
                                                               additionalEndpoints: endpoints)
        guard !joining, accounts.isEmpty, !pairing, demo == nil, !openingSample,
              !enrollingAutomatically else { return }
        enrollingAutomatically = true
        defer { enrollingAutomatically = false }
        let owner = try await enrollment.automatic(discoveredServers, device: UIDevice.current.name)
        guard let owner, !joining, accounts.isEmpty, !pairing, demo == nil else { return }
        try await selectDiscovered(owner)
    }

    func verify(_ offer: PairingOffer) async throws {
        guard cloudAccounts.allSatisfy({
            $0.id != offer.accountId || $0.key == offer.publicKeyEd25519
        }) else { throw PairingProblem.changed }
        guard let sessions,
              let known = accounts.first(where: { $0.id == offer.accountId }) else { return }
        guard offer.publicKeyEd25519 == known.key,
              try await sessions.recognizes(offer.publicUrl, for: offer.accountId,
                                            saved: known.endpoint, key: known.key)
        else { throw PairingProblem.changed }
    }
}
