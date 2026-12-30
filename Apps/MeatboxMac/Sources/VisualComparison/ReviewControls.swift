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
        .cardFocus(.options)
        #else
        .buttonStyle(.plain)
        .frame(minHeight: Appearance.target)
        .background(chosen ? Appearance.selection : .clear, in: .rect(cornerRadius: 10))
        #endif
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .disabled(!review.editable || !review.canSelect(choice))
    }

    private var unselectedSymbol: String {
        #if os(macOS)
            review.ordinal(for: choice).map { "\($0).circle" } ?? "circle"
        #else
            "circle"
        #endif
    }

    private func label(selected: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: selected ? "checkmark.circle.fill" : unselectedSymbol)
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
    let zoom: ImageZoom
    var showFill = false
    var layoutToggle: (label: String, action: () -> Void)?

    private var scale: String {
        let base = zoom.actualPixels ? "1:1" : zoom.fill ? "Fill" : "Fit"
        let factor = zoom.scale.formatted(.number.precision(.fractionLength(0 ... 2)))
        return zoom.scale == 1 ? base : "\(base) × \(factor)"
    }

    var body: some View {
        Menu {
            Button("Fit") {
                zoom.fill = false
                zoom.reset()
            }
            Button("1:1") {
                zoom.fill = false
                zoom.reset()
                zoom.actualPixels = true
            }
            if showFill {
                Button("Fill") {
                    zoom.reset()
                    zoom.fill = true
                }
            }
            Divider()
            Button("Zoom in", systemImage: "plus.magnifyingglass") { zoom.zoomIn() }
            Button("Zoom out", systemImage: "minus.magnifyingglass") { zoom.zoomOut() }
                .disabled(zoom.scale == 1)
            if let layoutToggle {
                Divider()
                Button(layoutToggle.label, action: layoutToggle.action)
            }
        } label: {
            Label(scale, systemImage: "magnifyingglass")
        }
        .menuStyle(.button)
        .buttonStyle(CanvasTool(active: false))
        .textSelection(.disabled)
        .accessibilityLabel("Zoom")
        .accessibilityValue(scale)
        .help(layoutToggle != nil ? "Zoom and layout" : "Zoom and image size")
    }
}

struct MissingPixelsLabel: View {
    var body: some View {
        Label("Full resolution unavailable", systemImage: "exclamationmark.triangle")
            .font(Appearance.metadata)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .padding(12)
            .allowsHitTesting(false)
    }
}

struct CanvasTool: ButtonStyle {
    let active: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Appearance.metadata).lineLimit(1).fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(active ? Color.meatbox : Color.primary)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.quaternary, in: Capsule())
            .frame(minWidth: Appearance.target, minHeight: Appearance.target)
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.65 : 1)
    }
}

struct CanvasTools: View {
    let review: VisualReview

    var body: some View {
        if review.offersPins {
            toggle(.pin, "Pin", icon: "mappin", active: "mappin.circle.fill", help: "Place a pin")
        }
        if review.offersMarks {
            toggle(.mark, "Markup", icon: "pencil.tip.crop.circle",
                   active: "pencil.tip.crop.circle.fill",
                   help: "Mark up a spot or area to request edits")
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
                .focusable()
                .help("Inspect image")
        }
    }
}

extension CanvasTools {
    private func toggle(
        _ tool: AnnotationTool, _ title: String, icon: String, active: String, help: String
    ) -> some View {
        let selected = review.tool == tool
        return Button(title, systemImage: selected ? active : icon) {
            review.annotations.endNoteEdit()
            review.tool = selected ? nil : tool
        }
        .buttonStyle(CanvasTool(active: selected))
        .disabled(review.earlierOnScreen != nil)
        .help(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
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
