import MeatboxCore
import SwiftUI

struct EvidenceSelection {
    let items: [Attachment]
    let index: Binding<Int>
    let render: (Attachment) -> AnyView
}

extension EnvironmentValues {
    @Entry var inspectingEvidence = false
    @Entry var evidenceSelection: EvidenceSelection?
    #if os(iOS)
        @Entry var briefContexts: Binding<[String: WebBridgeProposal]>?
    #endif
}

struct SupplementaryEvidenceSection<Content: View>: View {
    let items: [Attachment]
    @ViewBuilder let evidence: (Attachment) -> Content
    @State private var index = 0
    #if os(iOS)
        @State private var contexts: [String: WebBridgeProposal] = [:]
    #endif

    var body: some View {
        if !items.isEmpty {
            let item = items[items.indices.contains(index) ? index : 0]
            VStack(alignment: .leading, spacing: 8) {
                evidence(item).id(item.contentKey)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.evidenceSelection, EvidenceSelection(
                items: items, index: $index, render: { AnyView(evidence($0)) }
            ))
            #if os(iOS)
            .environment(\.briefContexts, $contexts)
            #endif
            .optionSurface()
        }
    }
}

struct ChoiceEvidenceSection<Content: View>: View {
    let layout: DecisionCardPresentation.EvidenceLayout
    @ViewBuilder let evidence: (Attachment) -> Content

    var body: some View {
        ForEach(layout.choices, id: \.id) { owned in
            let shown = !layout.comparisonIDs.contains(owned.id)
            if shown || owned.transcript != nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: owned.labels.joined(separator: " / ")).font(Appearance.section)
                    if shown {
                        if let item = owned.item {
                            evidence(item)
                        } else {
                            Label("Missing evidence", systemImage: "exclamationmark.triangle")
                        }
                    }
                    if let transcript = owned.transcript {
                        evidence(transcript)
                    }
                }
                .environment(\.briefHeight, ReaderMeasurements.maximum)
            }
        }
    }
}

struct EvidenceHeading: View {
    let item: Attachment
    let blind: Bool
    var expand: (() -> Void)?
    @Environment(\.inspectingEvidence) private var inspecting
    @Environment(\.evidenceSelection) private var selection
    @Environment(\.palette) private var palette

    private var title: String {
        let text = item.visibleLabel(blind: blind).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.allSatisfy(\.isNumber) else { return text }
        if item.isHTML {
            return "Brief"
        }
        if item.mediaType.hasPrefix("image/") {
            return "Image"
        }
        if item.mediaType.hasPrefix("video/") {
            return "Video"
        }
        return "Evidence"
    }

    var body: some View {
        if !inspecting {
            heading
        }
    }

    private var heading: some View {
        HStack(spacing: 8) {
            if let selection, selection.items.count > 1 {
                let items = selection.items
                let current = items.firstIndex { $0.id == item.id } ?? 0
                Menu {
                    ForEach(items.indices, id: \.self) { index in
                        Button("\(index + 1). \(items[index].visibleLabel(blind: blind))") {
                            selection.index.wrappedValue = index
                        }
                    }
                } label: {
                    Text("\(title) \(current + 1) of \(items.count)").monospacedDigit()
                    #if os(iOS)
                        .lineLimit(1)
                    #endif
                }
                .frame(minHeight: Appearance.target)
            } else {
                Text(verbatim: title).foregroundStyle(palette.detail)
                #if os(iOS)
                    .lineLimit(2).truncationMode(.tail)
                #endif
            }
            if !blind, let filename = item.detailFilename {
                Menu("Details", systemImage: "info.circle") {
                    Text(verbatim: filename)
                }.labelStyle(.iconOnly).frame(minHeight: Appearance.target)
            }
            Spacer(minLength: 0)
            if let expand {
                Button("Expand", systemImage: "arrow.up.left.and.arrow.down.right", action: expand)
                    .buttonStyle(ReaderButton(link: true))
                    .fixedSize()
            }
        }
        .font(Appearance.section)
        .padding(.horizontal, selection == nil ? 0 : 12)
        .padding(.vertical, selection == nil ? 0 : 4)
    }
}

struct EvidencePreview<Preview: View, Inspector: View>: View {
    let item: Attachment
    let blind: Bool
    @Binding var expanded: Bool
    @ViewBuilder let preview: () -> Preview
    @ViewBuilder let inspector: () -> Inspector
    @Environment(\.inspectingEvidence) private var inspecting

    var body: some View {
        if inspecting {
            inspector()
        } else {
            VStack(spacing: 0) {
                EvidenceHeading(item: item, blind: blind, expand: { expanded = true })
                EvidenceWell(fitsText: item.isTextEvidence, preview: preview)
            }
            .evidenceInspector(isPresented: $expanded, item: item, blind: blind, content: inspector)
        }
    }
}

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

struct EvidenceTextView: View {
    let content: EvidenceText
    @Environment(\.palette) private var palette

    var body: some View {
        switch content {
        case let .plain(text):
            Text(verbatim: text).readingText()
        case let .markdown(blocks):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(blocks.indices, id: \.self) { index in
                    block(blocks[index])
                }
            }
            .readingText().tint(palette.accent)
            .openCardLinks()
        }
    }

    @ViewBuilder private func block(_ block: EvidenceText.Block) -> some View {
        let text = Text(block.text)
        switch block.kind {
        case .heading, .subheading:
            text.font(block.kind == .heading ? Appearance.subject : Appearance.section)
                .accessibilityAddTraits(.isHeader)
        case let .listItem(marker, depth):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker ?? "•").monospacedDigit().opacity(marker == nil ? 0 : 1)
                    .accessibilityHidden(marker == nil || marker == "•")
                text
            }.padding(.leading, CGFloat(16 * depth - 8))
        case .paragraph:
            text
        case .codeBlock:
            ScrollView(.horizontal) {
                text.font(Appearance.body.monospaced()).padding(8)
            }
            .scrollIndicators(.hidden)
            .background(palette.hover, in: .rect(cornerRadius: Appearance.radius))
        case .table:
            table(block)
        }
    }

    private func table(_ block: EvidenceText.Block) -> some View {
        ScrollView(.horizontal) {
            Grid(
                alignment: .leadingFirstTextBaseline,
                horizontalSpacing: 16,
                verticalSpacing: 8
            ) {
                GridRow {
                    ForEach(block.headers.indices, id: \.self) { index in
                        Text(block.headers[index])
                            .font(Appearance.metadata.weight(.semibold))
                            .foregroundStyle(palette.metadata)
                    }
                }
                ReaderDivider()
                ForEach(block.rows.indices, id: \.self) { row in
                    if row > 0 {
                        ReaderDivider()
                    }
                    GridRow {
                        ForEach(block.rows[row].indices, id: \.self) { column in
                            Text(block.rows[row][column])
                                .font(Appearance.body)
                                .monospacedDigit()
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
    }
}

struct EvidenceProblem: View {
    let item: Attachment
    let blind: Bool
    let message: String
    var retry: (() -> Void)?
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            EvidenceHeading(item: item, blind: blind)
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(palette.attention)
                Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
                if let retry {
                    Spacer()
                    Button("Retry", action: retry).buttonStyle(ReaderButton(link: true))
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 12)
        }
    }
}

struct EvidenceLoading: View {
    let item: Attachment
    let blind: Bool

    var body: some View {
        VStack(spacing: 0) {
            EvidenceHeading(item: item, blind: blind)
            EvidenceWell { ProgressView("Loading evidence") }
        }
    }
}

private struct EvidenceWell<Preview: View>: View {
    var fitsText = false
    @ViewBuilder let preview: () -> Preview
    @Environment(\.briefHeight) private var height
    @Environment(\.palette) private var palette
    @State private var textHeight: CGFloat = 0

    var body: some View {
        ZStack {
            if fitsText {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) { preview() }
                        .padding(12)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                            textHeight = $0
                        }
                }.scrollBounceBehavior(.basedOnSize)
            } else if height > 0 {
                preview()
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: fitsText ? max(ReaderMeasurements.minimumText, min(textHeight, height)) :
            height)
        .background(palette.well)
        .clipped()
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: ReaderMeasurements.self, value: .init(
                    previews: [proxy.frame(in: .named("readerContent"))], hasTextPreview: fitsText
                ))
            }
        }
    }
}
