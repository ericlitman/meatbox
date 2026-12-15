import MeatboxCore
import SwiftUI

struct AnswerCard: View {
    let detail: RequestDetailPresentation
    let files: AttachmentStore?
    let refresh: () -> Void
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme

    private var thumbnail: PresentMedia? {
        guard let original = detail.original, !original.blinded, original.reviewsVisually,
              let selected = detail.record?.submission.answer.choiceId,
              case let .choice(spec) = original.interaction,
              let choice = spec.candidate(selected) else { return nil }
        for id in choice.attachmentIds {
            let item = original.evidence.attachments.first { $0.id == id }
            guard let item, item.mediaType.hasPrefix("image/") else { continue }
            if case let .present(media) = item.availability {
                return media
            }
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(detail.heading).font(Appearance.metadata).foregroundStyle(palette.metadata)
                        .accessibilityAddTraits(.isHeader)
                    if let first = detail.facts.first {
                        Text(verbatim: first).font(Appearance.question).lineSpacing(2)
                    }
                }
                Spacer(minLength: 0)
                if let thumbnail, let files {
                    RowThumbnail(media: thumbnail, files: files, side: Appearance.answerThumbnail)
                        .id(thumbnail.digest)
                }
            }
            ForEach(detail.facts.indices.dropFirst(), id: \.self) { index in
                Text(verbatim: detail.facts[index])
            }
            if !detail.localFacts.isEmpty {
                Label("On this device", systemImage: "clock").font(Appearance.section)
                ForEach(detail.localFacts.indices, id: \.self) { index in
                    Text(verbatim: detail.localFacts[index])
                }
            }
            if let disclosure = detail.disclosure {
                Label(disclosure, systemImage: "info.circle").font(.footnote)
                    .foregroundStyle(Appearance.detail)
            }
            if let record = detail.record, let status = detail.delivery {
                let saved = Text("Saved \(record.answeredAt.date.inboxTimestamp)").monospacedDigit()
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { saved; Text("·"); delivery(status) }.fixedSize()
                    VStack(alignment: .leading, spacing: 4) { saved; delivery(status) }
                }
                .font(Appearance.metadata).foregroundStyle(palette.metadata)
            } else if detail.status.needsRefresh {
                checkAgain
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.selection, in: .rect(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder private func delivery(_ status: InboxStatus) -> some View {
        switch status {
        case .received:
            Label {
                Text("Agent received")
                    .foregroundStyle(scheme == .dark ? palette.received : palette.text)
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(palette.received)
            }
        case .unknown:
            if let info = status.unconfirmedDelivery {
                let unconfirmed = Label(info.label, systemImage: info.symbol)
                ViewThatFits(in: .horizontal) {
                    HStack { unconfirmed; checkAgain }.fixedSize()
                    VStack(alignment: .leading) { unconfirmed; checkAgain }
                }
            }
        case .agent: Label("Waiting for agent", systemImage: "clock")
        default: Text(status.rawValue)
        }
    }

    private var checkAgain: some View {
        Button("Check again", action: refresh).buttonStyle(.plain).foregroundStyle(Color.meatbox)
            .contentShape(Rectangle())
    }
}

extension View {
    func optionSurface() -> some View {
        background(Appearance.well)
            .clipShape(.rect(cornerRadius: 12, style: .continuous))
    }

    func sectionLabelStyle() -> some View {
        font(.footnote.weight(.semibold)).foregroundStyle(Appearance.detail)
            .accessibilityAddTraits(.isHeader)
    }
}

struct RecommendedTag: View {
    var body: some View {
        Text("Recommended").font(.caption.weight(.medium)).foregroundStyle(Appearance.detail)
            .padding(.horizontal, 7).padding(.vertical, 3).background(.quaternary, in: Capsule())
    }
}

enum ReplyStrings {
    static let custom = "Custom reply"
    static func include(_ scope: String) -> String {
        "Also include \(scope)"
    }

    static func unchanged(_ request: DecisionRequest) -> String {
        if case .choice = request.interaction {
            return "Choose a different option to update"
        }
        return "Edit your answer to update"
    }
}

struct OptionsGroup: View {
    let options: [RequestDetailPresentation.Option]
    var local = false
    var select: ((Int) -> Void)?
    @Environment(\.palette) private var palette
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Options").sectionLabelStyle()
            VStack(spacing: 0) {
                ForEach(options.indices, id: \.self) { index in
                    if index > 0 {
                        ReaderDivider().padding(.leading, 16)
                    }
                    let option = options[index]
                    if let select {
                        Button { select(index) } label: { row(option) }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(option.selected ? .isSelected : [])
                    } else {
                        row(option)
                    }
                }
            }
            .optionSurface()
        }
    }

    private func row(_ option: RequestDetailPresentation.Option) -> some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) :
            AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            if select != nil {
                Image(systemName: option.selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(option.selected ? Color.meatbox : palette.metadata)
                    .accessibilityHidden(true)
            }
            layout {
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.label).font(Appearance.effect.weight(.semibold))
                    Text(option.effect).font(Appearance.effect).foregroundStyle(palette.detail)
                    if let estimate = option.estimate, !estimate.isEmpty {
                        Text(estimate).font(.footnote).foregroundStyle(Appearance.detail)
                            .monospacedDigit()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if option.recommended || (select == nil && option.selected) {
                    VStack(alignment: .trailing, spacing: 6) {
                        if option.recommended {
                            RecommendedTag()
                        }
                        if select == nil, option.selected {
                            Label(local ? "Selected on this device" : "Your choice",
                                  systemImage: "checkmark.circle.fill")
                                .font(Appearance.metadata).foregroundStyle(Color.meatbox)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .contentShape(Rectangle())
        .background(option.selected ? palette.selection : .clear)
        .accessibilityElement(children: .combine)
    }
}
