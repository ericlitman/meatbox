import MeatboxCore
import SwiftUI

struct BackgroundCopy: View {
    let source: String
    @Environment(\.palette) private var palette

    var body: some View {
        let blocks = (try? BackgroundBlock.blocks(in: source)) ?? [.paragraph([.text(source)])]
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks.indices, id: \.self) { index in
                block(blocks[index])
            }
        }
        .readingText(alignment: .leading)
        .tint(palette.accent)
        .openCardLinks()
    }

    @ViewBuilder private func block(_ block: BackgroundBlock) -> some View {
        switch block {
        case let .heading(level, runs):
            let font = Appearance.headings[min(level, 3) - 1]
            inline(runs, font: font, palette: palette).font(font)
                .accessibilityAddTraits(.isHeader)
                .accessibilityHeading(.init(rawValue: UInt(level)) ?? .unspecified)
                .linkAccessibility(runs)
        case let .paragraph(runs):
            inline(runs, palette: palette).linkAccessibility(runs)
        case let .listItem(marker, depth, runs):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker).monospacedDigit().accessibilityHidden(marker == "•")
                inline(runs, palette: palette).linkAccessibility(runs)
            }.padding(.leading, CGFloat(16 * depth))
        }
    }
}

private extension View {
    @ViewBuilder
    func linkAccessibility(_ runs: [BackgroundRun]) -> some View {
        let destinations = linkDestinations(in: runs)
        if !destinations.isEmpty {
            accessibilityCustomContent(
                "Link destinations",
                Text(destinations.joined(separator: ", "))
            )
        } else {
            self
        }
    }
}

private func linkDestinations(in runs: [BackgroundRun]) -> [String] {
    runs.flatMap { run -> [String] in
        switch run {
        case let .link(_, destination): [destination.absoluteString]
        case let .strongRuns(nested), let .emphasisRuns(nested): linkDestinations(in: nested)
        default: []
        }
    }
}

private func inline(
    _ runs: [BackgroundRun],
    font: Font = Appearance.body,
    palette: ReaderPalette
) -> Text {
    Text(attributed(runs, font: font, palette: palette))
}

private func attributed(
    _ runs: [BackgroundRun], font: Font, palette: ReaderPalette
) -> AttributedString {
    var result = AttributedString()
    for run in runs {
        switch run {
        case let .text(text): result += AttributedString(text)
        case let .code(text): result += styled(text, font.monospaced())
        case let .strong(text): result += styled(text, font.bold())
        case let .emphasis(text): result += styled(text, font.italic())
        case let .strongRuns(nested): result += attributed(
                nested,
                font: font.bold(),
                palette: palette
            )
        case let .emphasisRuns(nested): result += attributed(
                nested,
                font: font.italic(),
                palette: palette
            )
        case let .link(label, destination):
            var span = AttributedString(label)
            span.link = destination
            span.foregroundColor = palette.accent
            span.font = font
            result += span
        }
    }
    return result
}

private func styled(_ text: String, _ font: Font) -> AttributedString {
    var span = AttributedString(text)
    span.font = font
    return span
}

private struct CardLinksModifier: ViewModifier {
    @Environment(\.openURL) private var parentOpenURL
    @State private var failed: URL?
    @State private var openTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                guard BackgroundRun.validAbsoluteURL(url) else { return .discarded }
                openTask?.cancel()
                let links = ThreadLinkResolver(url)
                openTask = Task { @MainActor in
                    let opened = await links.open(with: { parentOpenURL($0, completion: $1) })
                    guard !Task.isCancelled, !opened else { return }
                    failed = links.portableCopyURL
                }
                return .handled
            })
            .onDisappear {
                openTask?.cancel()
                openTask = nil
            }
        #if os(iOS)
            .alert("Couldn’t open the link", isPresented: Binding(
                get: { failed != nil }, set: { _ in failed = nil }
            ), presenting: failed) { url in
                Button("Copy link") { copy(url) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Copy the link to open it manually.")
            }
        #else
            .onChange(of: failed) { url in
                guard let url else { return }
                failed = nil
                let alert = NSAlert()
                alert.messageText = "Couldn’t open the link"
                alert.informativeText = "Copy the link to open it manually."
                alert.addButton(withTitle: "Copy link")
                alert.addButton(withTitle: "Cancel")
                guard let window = NSApp.keyWindow ?? NSApp.mainWindow else {
                    NSSound.beep()
                    return
                }
                alert.beginSheetModal(for: window) { response in
                    if response == .alertFirstButtonReturn {
                        copy(url)
                    }
                }
            }
        #endif
    }
}

extension View {
    func openCardLinks() -> some View {
        modifier(CardLinksModifier())
    }
}
