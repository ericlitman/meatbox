import MeatboxCore
import SwiftUI

struct BackgroundCopy: View {
    let source: String
    @Environment(\.palette) private var palette

    var body: some View {
        let blocks = BackgroundBlock.blocks(in: source)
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
        case let .strong(nested), let .emphasis(nested): linkDestinations(in: nested)
        default: []
        }
    }
}

private func inline(
    _ runs: [BackgroundRun],
    font: Font = Appearance.body,
    palette: ReaderPalette
) -> Text {
    Text(attributed(runs, baseFont: font, palette: palette))
}

private func attributed(
    _ runs: [BackgroundRun], baseFont: Font = Appearance.body, bold: Bool = false,
    italic: Bool = false, palette: ReaderPalette
) -> AttributedString {
    var result = AttributedString()
    for run in runs {
        switch run {
        case let .text(text): result += styledFont(text, baseFont, bold: bold, italic: italic)
        case let .code(text):
            result += styledFont(text, baseFont, bold: bold, italic: italic, monospaced: true)
        case let .strong(nested): result += attributed(
                nested, baseFont: baseFont, bold: true, italic: italic, palette: palette
            )
        case let .emphasis(nested): result += attributed(
                nested, baseFont: baseFont, bold: bold, italic: true, palette: palette
            )
        case let .link(label, destination):
            var span = styledFont(label, baseFont, bold: bold, italic: italic)
            span.link = destination
            span.foregroundColor = palette.accent
            result += span
        }
    }
    return result
}

private func styledFont(
    _ text: String, _ base: Font, bold: Bool, italic: Bool, monospaced: Bool = false
) -> AttributedString {
    var span = AttributedString(text)
    var font = monospaced ? base.monospaced() : base
    if bold {
        font = font.bold()
    }
    if italic {
        font = font.italic()
    }
    span.font = font
    return span
}

#if os(macOS)
    @MainActor
    private func showInFinder(_ link: URL) -> Bool {
        let file = URL(fileURLWithPath: link.path)
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        NSWorkspace.shared.activateFileViewerSelecting([file])
        return true
    }
#endif

private struct CardLinksModifier: ViewModifier {
    @Environment(\.openURL) private var parentOpenURL
    @State private var failed: URL?
    @State private var openTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                openTask?.cancel()
                let links = ThreadLinkResolver(url)
                openTask = Task { @MainActor in
                    let opened = await links.open(with: { candidate, completion in
                        #if os(macOS)
                            if candidate.isFileURL {
                                return completion(showInFinder(candidate))
                            }
                            guard NSWorkspace.shared.urlForApplication(toOpen: candidate) != nil
                            else { return completion(false) }
                        #endif
                        parentOpenURL(candidate, completion: completion)
                    })
                    guard !Task.isCancelled, !opened else { return }
                    failed = links.portableCopyURL
                }
                return .handled
            })
            .onDisappear {
                openTask?.cancel()
                openTask = nil
                failed = nil
            }
            .alert("Couldn’t open the link", isPresented: Binding(
                get: { failed != nil }, set: {
                    if !$0 {
                        failed = nil
                    }
                }
            ), presenting: failed) { url in
                Button("Copy link") { copy(url) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Copy the link to open it manually.")
            }
    }
}

extension View {
    func openCardLinks() -> some View {
        modifier(CardLinksModifier())
    }
}
