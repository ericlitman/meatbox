import MeatboxCore
import SwiftUI

struct ManifestInspector: View {
    let review: VisualReview
    var showCaption = false
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        if let manifest = review.annotations.manifest {
            let all = Binding(get: { review.annotations.manifest?.showingAll == true },
                              set: { value in
                                  review.annotations.manifest?.showingAll = value
                                  review.show(pair: review.annotations.manifest?.visiblePairs.first)
                              })
            let title = "All pairs (\(manifest.pairs.count))"
            if manifest.showsExceptionsFilter {
                if size.isAccessibilitySize {
                    Picker("Review", selection: all) {
                        Text("Exceptions").tag(false)
                        Text(title).tag(true)
                    }.pickerStyle(.menu)
                } else {
                    ReviewModes(all: all, title: title)
                }
            }
            if case let .incomplete(missing) = manifest.coverageStatus {
                let count = manifest.declaredItemCount.map { " of \($0)" } ?? ""
                Label("Incomplete coverage · \(manifest.pairs.count)\(count) pairs listed",
                      systemImage: "exclamationmark.triangle")
                if !missing.isEmpty {
                    let unit = missing.count == 1 ? "pair" : "pairs"
                    Text("\(missing.count) \(unit) with missing or unverified images")
                        .font(Appearance.effect).monospacedDigit()
                }
            } else if review.needsCoverage {
                ProgressView("Checking images")
            }
            if let pair = review.pair {
                pairControls(pair, manifest)
            }
        }
    }

    @ViewBuilder private func pairControls(
        _ pair: ComparisonPair, _ manifest: ComparisonManifestEngine
    ) -> some View {
        let flagged = manifest.isFlagged(pair.id)
        let pairs = review.pairOptions
        if review.pairOptions.count > 1 {
            PairTabs(review: review)
        }
        if showCaption, let summary = pair.exceptionSummary {
            Text(summary)
        }
        if !manifest.hasBothImages(pair) {
            Label("Missing or unverified image", systemImage: "exclamationmark.triangle")
        }
    }
}

struct PairTabs: View {
    let review: VisualReview
    @Environment(\.palette) private var palette
    @Environment(\.heavyAttachmentsReady) private var heavyAttachmentsReady

    var body: some View {
        #if os(iOS)
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(review.pairOptions, id: \.id) { pair in tab(pair, compact: true) }
                }
            }.scrollIndicators(.hidden)
        #else
            if review.pairOptions.count <= 5 {
                HStack(spacing: 6) {
                    ForEach(review.pairOptions, id: \.id) { pair in tab(pair, compact: false) }
                }
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(review.pairOptions, id: \.id) { pair in tab(pair, compact: false) }
                    }
                }.scrollIndicators(.hidden)
            }
        #endif
    }

    private func tab(_ pair: ComparisonPair, compact: Bool) -> some View {
        Button { review.show(pair: pair) } label: {
            #if os(iOS)
                VStack(spacing: 4) { thumbnail(pair, side: 104, height: 64); label(pair) }
                    .frame(width: 116, height: 104)
            #else
                HStack(spacing: 6) { thumbnail(pair, side: 36, height: 28); label(pair) }
                    .frame(maxWidth: .infinity, minHeight: Appearance.target)
            #endif
        }
        .padding(.horizontal, compact ? 4 : 8)
        .background(review.pair == pair ? Color.meatbox.opacity(0.15) : .clear,
                    in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(
            review.pair == pair ? Color.meatbox : palette.separator, lineWidth: 1
        ))
        .buttonStyle(.plain)
        .accessibilityLabel("\(pair.name), \(position(pair)) of \(review.pairOptions.count)")
        .accessibilityValue(review.isPairViewed(pair) ? "Viewed" : "")
        .accessibilityAddTraits(review.pair == pair ? .isSelected : [])
    }

    @ViewBuilder private func thumbnail(_ pair: ComparisonPair, side: CGFloat,
                                        height: CGFloat) -> some View
    {
        if heavyAttachmentsReady, let id = pair.afterAttachmentId,
           let attachment = review.annotations.evidence.attachments.first(where: { $0.id == id }),
           case let .present(media) = attachment.availability
        {
            RowThumbnail(media: media, files: review.attachments, side: side, height: height)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "photo").frame(width: side, height: height).accessibilityHidden(true)
        }
    }

    private func label(_ pair: ComparisonPair) -> some View {
        HStack(spacing: 4) {
            Text(pair.name).lineLimit(1)
            if review.isPairViewed(pair) {
                Image(systemName: "checkmark").foregroundStyle(palette.received)
                    .accessibilityHidden(true)
            }
        }
    }

    private func position(_ pair: ComparisonPair) -> Int {
        (review.pairOptions.firstIndex(of: pair) ?? 0) + 1
    }
}

struct BeforeAfterSwitch: View {
    let review: VisualReview

    var body: some View {
        HStack(spacing: 4) {
            side("Before", 0)
            side("After", 1)
        }
        .padding(4).background(.quaternary, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Before or after")
    }

    private func side(_ title: String, _ index: Int) -> some View {
        let selected = review.frameIndex == index
        return Button(title) { review.showSide(index) }
            .buttonStyle(ReaderButton(
                primary: selected,
                selected: selected,
                height: Appearance.target
            ))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ReviewModes: View {
    @Binding var all: Bool
    let title: String
    @Environment(\.layoutDirection) private var direction
    @FocusState private var focused: Bool
    @FocusState private var focusedMode: Bool?

    var body: some View {
        HStack(spacing: 4) {
            mode("Exceptions", value: false)
            mode(title, value: true)
        }
        .padding(4).optionSurface()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Review")
        .focusable()
        .focused($focused)
        .modifier(ReaderFocusRing(active: focused && focusedMode == nil))
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
            let value = (key.key == .rightArrow) == (direction == .leftToRight)
            if all != value {
                all = value
            }
            return .handled
        }
    }

    private func mode(_ name: String, value: Bool) -> some View {
        let selected = all == value
        return Button {
            focused = true
            if all != value {
                all = value
            }
        } label: {
            HStack(spacing: 4) {
                if selected {
                    Image(systemName: "checkmark").accessibilityHidden(true)
                }
                Text(verbatim: name)
            }
            .frame(maxWidth: .infinity, minHeight: Appearance.target)
        }
        .buttonStyle(ReaderButton(primary: selected, selected: selected,
                                  height: Appearance.target))
        .focused($focusedMode, equals: value)
        .modifier(ReaderFocusRing(active: focusedMode == value, outset: 4))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct ChoiceButton: View {
    let review: VisualReview
    let choice: Choice
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let chosen = review.annotations.isSelected(choice.id)
        Button {
            let deselect = chosen && review.annotations.spec.allowCustomResponse
            review.annotations.select(deselect ? nil : choice.id)
            #if os(iOS)
                if !chosen {
                    UISelectionFeedbackGenerator().selectionChanged()
                }
            #endif
        } label: {
            label(selected: chosen).contentShape(Rectangle())
        }
        #if os(macOS)
        .buttonStyle(ReaderButton(selected: chosen))
        #else
        .buttonStyle(.plain)
        .frame(minHeight: Appearance.target)
        .background(chosen ? Appearance.selection : .clear, in: .rect(cornerRadius: 10))
        #endif
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .disabled(!review.editable || !review.canSelect(choice))
    }

    private func label(selected: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? Color.meatbox : palette.metadata)
                .contentTransition(.opacity)
                .animation(reduced ? nil : .easeOut(duration: 0.14), value: selected)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                let recommended = choice.id.sameBytes(review.annotations.spec.recommendedChoiceId)
                OptionTitle(label: choice.displayLabel, recommended: recommended)
                if let effect = choice.displayEffect {
                    Text(effect).font(Appearance.effect).foregroundStyle(palette.detail)
                }
                if let estimate = choice.nonBindingEstimate {
                    let terms = [estimate.priceRange, estimate.timeEstimate, estimate.tradeoff]
                    Text(terms.compactMap(\.self).joined(separator: " · "))
                        .font(Appearance.effect).foregroundStyle(palette.detail)
                }
            }
        }
        .lineSpacing(Appearance.leading)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CompareButton: View {
    let review: VisualReview
    var sideBySide = false
    @GestureState private var held = false

    var body: some View {
        Text("Hold to compare")
            .font(Appearance.metadata)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.quaternary, in: Capsule())
            .frame(minHeight: Appearance.target)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).updating($held) { _, state, _ in
                state = true
            })
            .onChange(of: held) { review.peek(held) }
            .onDisappear { review.peek(false) }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                if !sideBySide, review.viewedIndex == 0 {
                    review.inspect(1)
                } else {
                    review.toggleBaseline()
                }
            }
    }
}

struct ZoomControls: View {
    let review: VisualReview
    var canSwitchLayout = false

    private var scale: String {
        let base = review.actualPixels ? "1:1" : "Fit"
        return review.zoom == 1 ? base : "\(base) × \(review.zoom.formatted())"
    }

    var body: some View {
        Menu {
            Button("Fit") {
                review.inspectFillHeight = false
                review.reset()
            }
            Button("1:1") {
                review.inspectFillHeight = false
                review.reset()
                review.actualPixels = true
            }
            #if os(iOS)
                if review.inspecting, review.isBeforeAfter {
                    Button("Fill") {
                        review.reset()
                        review.inspectFillHeight = true
                    }
                }
            #endif
            Divider()
            Button("Zoom in", systemImage: "plus.magnifyingglass") { review.zoom *= 2 }
            Button("Zoom out", systemImage: "minus.magnifyingglass") { review.zoomOut() }
                .disabled(review.zoom == 1)
            if canSwitchLayout {
                Divider()
                Button(review.flipInPlace ? "Side by side" : "Single image") {
                    review.flipInPlace.toggle()
                }
            }
        } label: {
            Label(scale, systemImage: "magnifyingglass")
        }
        .menuStyle(.button)
        .buttonStyle(CanvasTool(active: false))
        .accessibilityLabel("Zoom")
        .accessibilityValue(scale)
        .help(canSwitchLayout ? "Zoom and layout" : "Zoom and image size")
    }
}

struct CanvasTool: ButtonStyle {
    let active: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Appearance.metadata)
            .foregroundStyle(active ? Color.meatbox : Color.primary)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.quaternary, in: Capsule())
            .frame(minWidth: Appearance.target, minHeight: Appearance.target)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

struct CanvasTools: View {
    let review: VisualReview

    var body: some View {
        if review.editable, review.frames.contains(where: { !$0.sources.isEmpty }) {
            Button("Pin", systemImage: review.annotating ? "mappin.circle.fill" : "mappin") {
                review.annotations.endNoteEdit()
                review.annotating.toggle()
            }
            .buttonStyle(CanvasTool(active: review.annotating))
            .help("Place a pin")
            .accessibilityAddTraits(review.annotating ? .isSelected : [])
        }
        if review.isBeforeAfter, review.editable, let pair = review.pair {
            let flagged = review.annotations.manifest?.isFlagged(pair.id) == true
            Button(flagged ? "Unflag" : "Flag", systemImage: flagged ? "flag.fill" : "flag") {
                review.annotations.manifest?.toggleFlag(pair.id)
            }.buttonStyle(CanvasTool(active: flagged))
        }
        if !review.inspecting {
            Button("Inspect", systemImage: "arrow.up.left.and.arrow.down.right") {
                review.inspecting = true
            }.labelStyle(.iconOnly).buttonStyle(CanvasTool(active: false))
                .help("Inspect image")
        }
    }
}

struct Alternatives: View {
    let review: VisualReview
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.colorScheme) private var scheme
    @State private var width: CGFloat = 0

    var body: some View {
        let frames = review.frames
        let dark = scheme == .dark
        #if os(macOS)
            let minimum: CGFloat = 84
        #else
            let minimum: CGFloat = size.isAccessibilitySize ? 280 : 100
        #endif
        let items = Array(repeating: GridItem(.flexible(minimum: minimum), spacing: 3),
                          count: frames.count)
        let columns = width >= CGFloat(items.count) * (minimum + 3) ? items :
            [GridItem(.adaptive(minimum: minimum), spacing: 3)]
        LazyVGrid(columns: columns, spacing: 3) {
            ForEach(frames.indices, id: \.self) { index in
                let viewed = review.displayedIndex == index
                let frame = frames[index]
                let chosen = review.chosen(frame)
                Button { review.inspect(index) } label: {
                    HStack(spacing: 4) {
                        if viewed {
                            Image(systemName: "eye").foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        Text(frame.label)
                        if chosen {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.meatbox).accessibilityHidden(true)
                        }
                    }
                    .font(Appearance.metadata)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: Appearance.target)
                    .background {
                        if viewed {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(dark ? Color(sRGB: 0x2A2A32) : .white)
                                .shadow(color: .black.opacity(dark ? 0 : 0.12), radius: 2, y: 1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(chosen ? "Your choice" : "")
                .accessibilityAddTraits(viewed ? .isSelected : [])
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .padding(3)
        .background(Color(sRGB: dark ? 0x16161B : 0xEFEFF4), in: .rect(cornerRadius: 12))
    }
}

struct NoteEditor: View {
    let review: VisualReview
    let displayed: [VisualFrame]
    @FocusState private var editing: Bool

    var body: some View {
        if let editor = review.annotations.editor, review.edits(displayed) {
            HStack {
                TextField("Pin note", text: Binding(
                    get: { review.annotations.text(for: editor) },
                    set: { review.annotations.setNote($0) }
                ), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!review.editable)
                    .focused($editing)
                    .onAppear { editing = true }
                Button("Done") { review.annotations.endNoteEdit() }
            }
            .id(editor)
        }
    }
}

struct ReviewFooter: View {
    let review: VisualReview
    var body: some View {
        let stalePins = review.annotations.pins.filter { review.annotations.isStale($0) }
        ForEach(stalePins, id: \.number) { pin in
            Text("Previous image · Pin \(pin.number) \(pin.note ?? "")")
        }
        let staleNotes = review.annotations.candidateNotes.filter { review.annotations.isStale($0) }
        ForEach(staleNotes.indices, id: \.self) { index in
            let note = staleNotes[index]
            Text("Previous image · Note \(index + 1) · \(note.text)")
        }
        OptionalAddonsSection(scopes: review.annotations.spec.optionalScopes) { scope in
            Binding(get: { review.annotations.includesScope(scope) },
                    set: { review.annotations.setScope(scope, enabled: $0) })
        }
        .disabled(!review.editable)
    }
}
