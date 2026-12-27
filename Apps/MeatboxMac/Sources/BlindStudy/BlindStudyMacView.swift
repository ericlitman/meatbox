import MeatboxCore
import SwiftUI

struct SampleIdentity: Hashable {
    let id: Data
    let digest: ContentDigest

    init(_ item: StudyItem) {
        id = Data(item.id.utf8)
        digest = item.attachmentDigest
    }
}

struct BlindStudyView: View {
    let request: DecisionRequest
    let store: AttachmentStore?
    let session: DraftSession
    let writable: Bool
    let correcting: Bool
    let submit: (AnswerPayload) -> Void
    var offer: (AnswerPayload?) -> Void = { _ in }
    @State private var position: Int?
    @State private var viewed: String?
    @State private var reason = ""
    @Environment(\.scenePhase) private var phase
    @Environment(\.palette) private var palette

    var body: some View {
        if let engine {
            study(engine)
        }
    }

    private var engine: BlindStudyEngine? {
        guard case let .rank(spec) = request.interaction,
              var engine = try? BlindStudyEngine(spec: spec, evidence: request.evidence,
                                                 document: session.document) else { return nil }
        if let position {
            engine.go(to: position)
        }
        return engine
    }

    private func study(_ engine: BlindStudyEngine) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Picker("Set", selection: Binding(get: { engine.index }, set: {
                        selectSet($0, current: engine.index)
                    })) {
                        ForEach(engine.spec.sets.indices, id: \.self) { index in
                            Text("Set \(index + 1)").tag(index)
                        }
                    }.pickerStyle(.menu).fixedSize()
                    Button("Next unrated set") {
                        selectSet(engine.nextUnrated(), current: engine.index)
                    }.buttonStyle(ReaderButton(tinted: true))
                }
                variants(engine)
            }
            .insetOptionSurface()
            sample(engine)
            VStack(alignment: .leading, spacing: 8) {
                ranking(engine).disabled(!writable)
            }
            .buttonStyle(ReaderButton()).insetOptionSurface()
            submission(engine).disabled(!writable)
            if let status = session.status {
                Text(status).foregroundStyle(.red)
            }
        }
        .onChange(of: viewed) { _, next in
            guard next != nil else { return }
            Task { await session.flush() }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background {
                Task { await session.flush() }
            }
        }
        .onDisappear { Task { await session.flush() } }
    }

    @ViewBuilder private func sample(_ engine: BlindStudyEngine) -> some View {
        if let index = engine.current.variants.firstIndex(where: { $0.id == viewed }) {
            let item = engine.current.variants[index]
            ReviewSample(request: request, item: item, sample: request.sample(for: item),
                         title: label(engine, index), store: store, session: session,
                         writable: writable)
                .id(SampleIdentity(item))
        }
    }

    private func submission(_ engine: BlindStudyEngine) -> some View {
        StudySubmission(request: request, session: session, correcting: correcting,
                        completion: engine.spec.completion, feedback: Binding(
                            get: { engine.feedback },
                            set: { text in change(engine) { $0.setFeedback(text) } }
                        ), complete: engine.answer().map(AnswerPayload.rank),
                        partial: engine.answer(earlyStop: engine.feedback).map(AnswerPayload.rank),
                        offer: offer, submit: submit)
    }

    private func selectSet(_ next: Int, current: Int) {
        guard next != current else { return }
        position = next
        viewed = nil
        reason = ""
        Task { await session.flush() }
    }

    private func change(
        _ engine: BlindStudyEngine,
        _ edit: @escaping (inout BlindStudyEngine) -> Void
    ) {
        guard writable else { return }
        let (spec, evidence, index) = (engine.spec, engine.evidence, engine.index)
        position = index
        session.update { document in
            guard var engine = try? BlindStudyEngine(spec: spec, evidence: evidence,
                                                     document: document) else { return }
            engine.go(to: index)
            edit(&engine)
            document = engine.document
        }
    }

    private func label(_ engine: BlindStudyEngine, _ index: Int) -> String {
        BlindMetadataSanitizer.label(for: engine.current.variants[index], blind: engine.spec.blind,
                                     index: index)
    }

    private func variants(_ engine: BlindStudyEngine) -> some View {
        ForEach(engine.current.variants.indices, id: \.self) { index in
            let item = engine.current.variants[index]
            Button(label(engine, index)) { viewed = item.id }
                .buttonStyle(ReaderButton(selected: viewed == item.id))
                .accessibilityAddTraits(viewed == item.id ? .isSelected : [])
        }
    }

    @ViewBuilder private func ranking(_ engine: BlindStudyEngine) -> some View {
        if let preference = engine.preference {
            switch preference {
            case let .ordered(order):
                ForEach(order.variantIds.indices, id: \.self) { position in
                    if let index = engine.current.variants.firstIndex(where: {
                        $0.id == order.variantIds[position]
                    }) {
                        Text("\(position + 1). \(label(engine, index))")
                    }
                }
            case .noPreference: Text("No preference")
            case let .broken(item): Text("Broken · \(item.reason)")
            }
        } else {
            if let place = engine.nextPlace {
                Text(place == 1 ? "Favorite" : place == engine.current.variants.count
                    ? "Last" : "Place \(place)").font(Appearance.section)
                ForEach(engine.current.variants.indices, id: \.self) { index in
                    let item = engine.current.variants[index]
                    if !engine.picks.contains(item.id) {
                        StudyOption(title: label(engine, index)) {
                            change(engine) { $0.pick(item.id, as: place) }
                        }
                        .accessibilityLabel("Pick \(label(engine, index))")
                    }
                }
            } else {
                Text("Cannot rank an incomplete set")
            }
            if engine.spec.allowNoPreference {
                StudyOption(title: "No preference") { change(engine) { $0.noPreference() } }
            }
            if engine.spec.permittedExceptions.contains("broken") {
                TextField("What’s broken?", text: $reason,
                          prompt: Text("What’s broken?").foregroundStyle(palette.detail))
                    .draftField()
                Button("Report broken sample") {
                    let reason = reason
                    change(engine) { $0.broken(reason: reason) }
                }
            }
        }
        if engine.preference != nil || !engine.picks.isEmpty {
            Button("Undo last pick") {
                let (shown, preference) = (engine.picks, engine.preference)
                change(engine) { $0.undoLastPick(showing: shown, preference) }
            }
        }
    }
}

struct StudyOption: View {
    let title: String
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: selected ? "checkmark.circle.fill" : "circle")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(ReaderButton(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct StudySubmission: View {
    let request: DecisionRequest
    let session: DraftSession
    let correcting: Bool
    let completion: Completion
    @Binding var feedback: String
    let complete: AnswerPayload?
    let partial: AnswerPayload?
    let offer: (AnswerPayload?) -> Void
    let submit: (AnswerPayload) -> Void
    @State private var early: Bool?
    @Environment(\.palette) private var palette

    private var stopped: Bool {
        guard case let .answered(record) = request.outcome else { return false }
        switch record.submission.answer {
        case let .rank(answer):
            if case .earlyStop = answer.result {
                return true
            }
        case let .rate(answer):
            if case .earlyStop = answer.result {
                return true
            }
        default: break
        }
        return false
    }

    var body: some View {
        let stopping = correcting && (early ?? stopped)
        let title = DecisionActionPresenter(request).primary
        let answer = accepted(stopping ? partial : complete)
        VStack(alignment: .leading, spacing: 12) {
            if completion == .allowEarlyStop {
                if correcting {
                    Toggle("Stop early with feedback", isOn: Binding(
                        get: { stopping }, set: { early = $0 }
                    ))
                }
                if stopping || !correcting {
                    TextField("Feedback", text: $feedback,
                              prompt: Text("Feedback").foregroundStyle(palette.detail),
                              axis: .vertical)
                        .returnAddsLine()
                        .draftField()
                }
            }
            action(correcting ? "Update answer" : title, answer)
                .buttonStyle(ReaderButton(primary: true))
                .onChange(of: answer, initial: true) { offer($1) }
            if !correcting, completion == .allowEarlyStop {
                action("Stop early with feedback", accepted(partial))
                    .buttonStyle(ReaderButton(tinted: true)).optionSurface()
            }
        }
        .insetOptionSurface()
    }

    private func accepted(_ answer: AnswerPayload?) -> AnswerPayload? {
        guard let answer, InboxActionController.issues(
            for: answer, request: request, correcting: correcting
        ).isEmpty else { return nil }
        return answer
    }

    private func action(_ title: String, _ answer: AnswerPayload?) -> some View {
        Button(title) {
            guard let answer else { return }
            Task {
                await session.flush()
                submit(answer)
            }
        }.disabled(answer == nil)
    }
}
