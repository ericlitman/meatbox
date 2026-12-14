import MeatboxCore
import SwiftUI

#if os(macOS)
    typealias BlindStudyMacView = BlindStudyView
#endif

struct BlindStudyView: View {
    let request: DecisionRequest
    let store: AttachmentStore
    let draft: ReviewDraft
    let submit: (AnswerPayload) -> Void
    @State var engine: BlindStudyEngine
    @State private var reason = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Picker(
                    "Set",
                    selection: Binding(get: { engine.index }, set: { engine.go(to: $0) })
                ) {
                    ForEach(engine.spec.sets.indices, id: \.self) { index in
                        Text("Set \(index + 1) of \(engine.spec.sets.count)").tag(index)
                    }
                }.pickerStyle(.menu)
                variants
                if let index = engine.current.variants.firstIndex(where: {
                    $0.id == engine.viewedVariantId
                }) {
                    let item = engine.current.variants[index]
                    ReviewSample(item: item, blind: engine.spec.blind, title: label(index),
                                 evidence: engine.evidence, store: store,
                                 review: $engine.progress.media)
                        .id(item.id)
                        .id(item.attachmentDigest)
                }
                ranking
                Button("Next unrated set") { engine.nextUnrated() }
                Divider()
                Button("Submit rankings") {
                    if let answer = submittable(engine.answer()) {
                        submit(answer)
                    }
                }.disabled(submittable(engine.answer()) == nil)
                if engine.spec.completion == .allowEarlyStop {
                    TextField("Feedback", text: $engine.progress.feedback, axis: .vertical)
                    let early = engine.answer(earlyStop: engine.progress.feedback)
                    Button("Stop early with feedback") {
                        if let answer = submittable(early) {
                            submit(answer)
                        }
                    }.disabled(submittable(early) == nil)
                }
            }
            #if os(macOS)
            .frame(maxWidth: ("0" as NSString).size(withAttributes: [
                .font: NSFont.preferredFont(forTextStyle: .body),
            ]).width * 66)
            #else
                    .frame(maxWidth: .infinity, alignment: .leading)
            #endif
                    .padding()
        }
        .modifier(ReviewPersistence(draft: draft, value: $engine.progress))
        .onChange(of: engine.index) { _, _ in reason = "" }
    }

    private func submittable(_ answer: RankAnswer?) -> AnswerPayload? {
        answer.flatMap { try? AnswerSubmission.checked(.rank($0), for: request).answer }
    }

    private func label(_ index: Int) -> String {
        BlindMetadataSanitizer.label(for: engine.current.variants[index], blind: engine.spec.blind,
                                     index: index, set: engine.index + 1)
    }

    private var variants: some View {
        ForEach(engine.current.variants.indices, id: \.self) { index in
            let item = engine.current.variants[index]
            Button(label(index)) { engine.view(item.id) }
                .buttonStyle(.bordered)
                .tint(engine.viewedVariantId == item.id ? .accentColor : .secondary)
        }
    }

    @ViewBuilder private var ranking: some View {
        if let preference = engine.preference {
            switch preference {
            case let .ordered(order):
                ForEach(order.variantIds.indices, id: \.self) { position in
                    if let index = engine.current.variants.firstIndex(where: {
                        $0.id == order.variantIds[position]
                    }) {
                        Text("\(position + 1). \(label(index))")
                    }
                }
            case .noPreference: Text("No preference")
            case let .broken(item): Text("Broken · \(item.reason)")
            }
        } else {
            if let place = engine.nextPlace {
                Text(place == 1 ? "Favorite" : place == engine.current.variants.count
                    ? "Last" : "Place \(place)").font(.headline)
                ForEach(engine.current.variants.indices, id: \.self) { index in
                    let item = engine.current.variants[index]
                    if !engine.picks.selected.contains(item.id) {
                        Button("Pick \(label(index))") { engine.pick(item.id) }
                    }
                }
            } else {
                Text("Cannot rank an incomplete set")
            }
            if engine.spec.allowNoPreference {
                Button("No preference") { engine.noPreference() }
            }
            if engine.spec.permittedExceptions.contains("broken") {
                TextField("What’s broken?", text: $reason)
                Button("Report broken sample") { engine.broken(reason: reason) }
            }
        }
        if engine.preference != nil || !engine.picks.selected.isEmpty {
            Button("Undo last pick") { engine.undoLastPick() }
        }
    }
}
