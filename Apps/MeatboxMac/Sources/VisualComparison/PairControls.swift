import MeatboxCore
import SwiftUI

struct PairTabs: View {
    let review: VisualReview
    @Environment(\.palette) private var palette
    @Environment(\.heavyAttachmentsReady) private var heavyAttachmentsReady
    @FocusState private var focusedPair: Data?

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
            Group {
                #if os(iOS)
                    VStack(spacing: 4) { thumbnail(pair, side: 104, height: 64); label(pair) }
                        .frame(width: 116, height: 104)
                #else
                    HStack(spacing: 6) { thumbnail(pair, side: 36, height: 28); label(pair) }
                        .frame(maxWidth: .infinity, minHeight: Appearance.target)
                #endif
            }
            .padding(.horizontal, compact ? 4 : 8)
            .contentShape(Rectangle())
        }
        .background(review.pair == pair ? Color.meatbox.opacity(0.15) : .clear,
                    in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(
            review.pair == pair ? Color.meatbox : palette.separator, lineWidth: 1
        ))
        .buttonStyle(.plain)
        .focusable()
        .focused($focusedPair, equals: Data(pair.id.utf8))
        .modifier(ReaderFocusRing(active: focusedPair == Data(pair.id.utf8)))
        .accessibilityLabel(accessibilityLabel(pair))
        .accessibilityValue(review.isPairViewed(pair) ? "Viewed" : "")
        .accessibilityAddTraits(review.pair == pair ? .isSelected : [])
    }

    private func afterMedia(_ pair: ComparisonPair) -> PresentMedia? {
        let attachments = review.annotations.evidence.attachments
        guard let after = attachments.first(where: { $0.id == pair.afterAttachmentId }),
              case let .present(media) = after.availability else { return nil }
        return media
    }

    @ViewBuilder private func thumbnail(
        _ pair: ComparisonPair, side: CGFloat, height: CGFloat
    ) -> some View {
        if heavyAttachmentsReady, let media = afterMedia(pair) {
            RowThumbnail(media: media, files: review.attachments, side: side, height: height)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "photo").frame(width: side, height: height).accessibilityHidden(true)
        }
    }

    private func label(_ pair: ComparisonPair) -> some View {
        HStack(spacing: 4) {
            Text(pair.name).lineLimit(1)
            if review.annotations.manifest?.isFlagged(pair.id) == true {
                Image(systemName: "flag.fill").foregroundStyle(.orange).accessibilityHidden(true)
            }
            if review.annotations.manifest?.hasBothImages(pair) == false {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).accessibilityHidden(true)
            }
            if review.isPairViewed(pair) {
                Image(systemName: "checkmark").foregroundStyle(palette.received)
                    .accessibilityHidden(true)
            }
        }
    }

    private func position(_ pair: ComparisonPair) -> Int {
        (review.pairOptions.firstIndex(of: pair) ?? 0) + 1
    }

    private func accessibilityLabel(_ pair: ComparisonPair) -> String {
        var label = "\(pair.name), \(position(pair)) of \(review.pairOptions.count)"
        if review.annotations.manifest?.isFlagged(pair.id) == true {
            label += ", flagged"
        }
        if review.annotations.manifest?.hasBothImages(pair) == false {
            label += ", missing"
        }
        return label
    }
}

struct BeforeAfterSwitch: View {
    let review: VisualReview
    @FocusState private var focusedSide: Int?

    var body: some View {
        if review.versions.all.count > 1 {
            ViewThatFits(in: .horizontal) {
                sides
                ScrollView(.horizontal) { sides }
                    .scrollIndicators(.hidden)
                    .defaultScrollAnchor(.trailing)
            }
        } else {
            sides
        }
    }

    private var sides: some View {
        HStack(spacing: 4) {
            side("Before", 0, selected: review.frameIndex == 0) { review.showSide(0) }
            if review.versions.all.count > 1 {
                ForEach(review.versions.all, id: \.number) { version in
                    let shown = review.versions.shown == version
                    side(version.label, version.number,
                         selected: review.frameIndex == 1 && shown) { review.show(version) }
                }
            } else {
                side("After", 1, selected: review.frameIndex == 1) { review.showSide(1) }
            }
        }
        .padding(4).background(.quaternary, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Before or after")
    }

    private func side(
        _ title: String, _ index: Int, selected: Bool, show: @escaping () -> Void
    ) -> some View {
        Button(action: show) {
            Text(title).lineLimit(1).fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(ReaderButton(
            primary: selected,
            selected: selected,
            height: Appearance.target
        ))
        .focusable()
        .focused($focusedSide, equals: index)
        .modifier(ReaderFocusRing(active: focusedSide == index))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
