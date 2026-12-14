import AVFoundation
import MeatboxCore
import SwiftUI

private struct LoadedTranscript {
    let source: SampleTranscript
    let text: String
}

private struct SampleLoad: Equatable {
    let sample: Sample?
    let attempt: Int
}

struct ReviewSample: View {
    let item: StudyItem
    let sample: Sample?
    let title: String
    let store: AttachmentStore?
    let session: DraftSession
    let writable: Bool
    @AppStorage("playbackRate") private var rate = 1.0
    @State private var content: TextPreview?
    @State private var still: Image?
    @State private var transcript: LoadedTranscript?
    @State private var failed = false
    @State private var ready = false
    @State private var anchor: PlayheadAnchor?
    @State private var note = ""
    @State private var attempt = 0
    @State private var received: Int64 = 0
    @State private var savedAt = Date.distantPast
    #if os(iOS)
        @State private var controller = IOSMediaPlayerController()
    #else
        @State private var controller = MacMediaPlayerController()
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let sample, store != nil {
                if failed || controller.failure {
                    Button("Retry loading") { attempt += 1 }
                } else if let still {
                    still.resizable().scaledToFit()
                } else if let content {
                    Text(verbatim: content.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if content.truncated {
                        Text("Showing the first \(TextPreview.byteLimit / 1024) KB")
                            .foregroundStyle(.secondary)
                    }
                } else if ready {
                    controls(sample)
                } else {
                    ProgressView("Loading sample", value: Double(received),
                                 total: Double(sample.media.byteSize.value))
                }
                if let transcript, transcript.source == sample.transcript {
                    DisclosureGroup("Transcript") {
                        Text(verbatim: transcript.text).textSelection(.enabled)
                    }
                }
                if ready || content != nil || still != nil {
                    notes
                }
            } else {
                Text("Sample unavailable")
            }
        }
        .task(id: SampleLoad(sample: sample, attempt: attempt)) { await load() }
        .onChange(of: controller.state) { _, state in
            guard ready, state.moved, state.playheadMs != session.document.playheadMs(for: item),
                  !state.isPlaying || Date().timeIntervalSince(savedAt) >= 2 else { return }
            remember(state.playheadMs)
        }
        .onDisappear {
            if ready {
                controller.pause()
                if controller.state.moved {
                    remember(controller.state.playheadMs)
                }
            }
            controller.stop()
        }
    }

    private func remember(_ playheadMs: Int64) {
        guard writable else { return }
        let item = item
        savedAt = Date()
        session.update { $0.remember(playheadMs: playheadMs, for: item) }
        controller.state.saved()
    }

    private func load() async {
        if ready, controller.state.moved {
            remember(controller.state.playheadMs)
        }
        controller.stop()
        ready = false
        content = nil
        still = nil
        transcript = nil
        failed = false
        controller.failure = false
        guard let sample, let store else { return }
        do {
            received = 0
            let report: @Sendable (Int64) -> Void = { count in
                Task { @MainActor in received = count }
            }
            let (text, image) = try await fetch(sample, from: store, progress: report)
            try Task.checkCancellation()
            var loaded: LoadedTranscript?
            if let source = sample.transcript {
                loaded = await read(source)
            }
            try Task.checkCancellation()
            transcript = loaded
            content = text
            still = image
            guard text == nil, image == nil else { return }
            let playback = try await MediaPlayerController.playback(sample, store: store,
                                                                    refresh: attempt > 0)
            try Task.checkCancellation()
            let restoring = MediaPlaybackState(playheadMs: session.document.playheadMs(for: item),
                                               rate: Float(rate))
            try await controller.load(playback, title: title, blind: sample.blind,
                                      restoring: restoring)
            ready = true
        } catch {
            if !Task.isCancelled {
                failed = true
            }
        }
    }

    private func fetch(
        _ sample: Sample, from store: AttachmentStore,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws -> (TextPreview?, Image?) {
        switch sample.presentation {
        case .text:
            guard let text = try await store.preview(for: sample.media, progress: progress)
            else { throw InboxError.invalidMedia }
            return (text, nil)
        case .image:
            let limit = Int(VerifiedImageCache<VerifiedImage>.maxPixelSize)
            let image = try await VerifiedImage.load(sample.media, maxPixelSize: limit, from: store)
            return (nil, Image(image.pixels, scale: 1, orientation: .up, label: Text(title)))
        case .playback:
            _ = try await store.file(for: sample.media, progress: progress)
            return (nil, nil)
        }
    }

    private func read(_ source: SampleTranscript) async -> LoadedTranscript? {
        guard let preview = try? await store?.preview(for: source.media) else { return nil }
        return LoadedTranscript(source: source, text: preview.text)
    }

    @ViewBuilder private func controls(_ sample: Sample) -> some View {
        if BlindMetadataSanitizer.mimeType(sample.mediaType).hasPrefix("video/") {
            VideoSurface(player: controller.player) { point in
                guard writable, anchor == nil, !controller.state.isPlaying else { return }
                capture(point)
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .accessibilityLabel(title)
        }
        if let duration = controller.state.durationMs, duration > 0 {
            timeline(duration: duration, peaks: sample.peaks)
        }
        HStack {
            Button("Back 10 seconds", systemImage: "gobackward.10") {
                controller.skip(forward: false)
            }
            let playing = controller.state.isPlaying
            Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
                if controller.state.isPlaying {
                    controller.pause()
                } else {
                    controller.play()
                }
            }
            Button("Forward 10 seconds", systemImage: "goforward.10") {
                controller.skip(forward: true)
            }
            Picker("Speed", selection: Binding(get: { controller.state.selectedRate }, set: {
                controller.rate($0)
                rate = Double(controller.state.selectedRate)
            })) {
                ForEach(MediaPlaybackState.rates, id: \.self) { rate in
                    Text("\(rate.formatted())×").tag(rate)
                }
            }.pickerStyle(.menu)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    @ViewBuilder private func timeline(duration: Int64, peaks: [UInt8]?) -> some View {
        if let peaks, !peaks.isEmpty {
            Canvas { context, size in
                let width = size.width / CGFloat(peaks.count)
                for (index, value) in peaks.enumerated() {
                    let height = CGFloat(value) / 255 * size.height
                    let rect = CGRect(x: CGFloat(index) * width, y: (size.height - height) / 2,
                                      width: width, height: height)
                    context.fill(Path(rect), with: .color(.accentColor))
                }
            }
            .frame(height: 42)
            .accessibilityHidden(true)
        }
        Slider(value: Binding(get: { Double(controller.state.playheadMs) }, set: {
            controller.scrub(Int64($0))
        }), in: 0 ... Double(duration)) { Text("Seek") }
        HStack {
            Text(timestamp(controller.state.playheadMs))
            Spacer()
            Text(timestamp(duration))
        }.monospacedDigit()
    }

    private func timestamp(_ time: Int64) -> String {
        String(format: "%lld:%02lld", time / 60000, time / 1000 % 60)
    }

    private func capture(_ point: NormalizedPoint? = nil) {
        anchor = PlayheadAnchor(item: item, playheadMs: ready ? controller.instant : nil,
                                point: point)
        if ready {
            controller.pause()
        }
    }

    @ViewBuilder private var notes: some View {
        let saved = session.document.notes(for: [item])
        ForEach(saved.indices, id: \.self) { index in
            let entry = saved[index]
            Text((entry.playheadMs.map { timestamp(Int64($0.value)) + " · " } ?? "") + entry.text)
        }
        if let anchor {
            if let time = anchor.playheadMs {
                Text(timestamp(Int64(time.value))).monospacedDigit()
            }
            TextField("Note", text: $note, axis: .vertical)
            Button("Save note") {
                guard writable else { return }
                let text = note
                session.update { $0.addNote(text, at: anchor) }
                note = ""
                self.anchor = nil
            }
            .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel") {
                note = ""
                self.anchor = nil
            }
        } else if writable {
            Button(ready ? "Note at playhead" : "Add note") { capture() }
        }
    }
}

struct MediaReviewView: View {
    let request: DecisionRequest
    let store: AttachmentStore?
    let session: DraftSession
    let writable: Bool
    let correcting: Bool
    let submit: (AnswerPayload) -> Void
    var offer: (AnswerPayload?) -> Void = { _ in }
    @State private var position = 0
    @State private var reason = ""
    @Environment(\.scenePhase) private var phase

    var body: some View {
        if case let .rate(spec) = request.interaction {
            review(MediaReviewEngine(spec: spec, document: session.document))
        }
    }

    private func review(_ engine: MediaReviewEngine) -> some View {
        let spec = engine.spec
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Picker("Sample", selection: $position) {
                    ForEach(spec.items.indices, id: \.self) { index in
                        Text(label(spec, index)).tag(index)
                    }
                }.pickerStyle(.menu)
                if spec.items.indices.contains(position) {
                    let item = spec.items[position]
                    ReviewSample(item: item, sample: request.sample(for: item),
                                 title: label(spec, position), store: store, session: session,
                                 writable: writable)
                        .id(SampleIdentity(item))
                    ratings(item, engine).disabled(!writable)
                }
                Group {
                    let complete = engine.answer()
                    Button("Submit ratings") { send(complete) }.disabled(!accepts(complete))
                        .onChange(of: accepts(complete) ? complete : nil, initial: true) {
                            offer($1.map(AnswerPayload.rate))
                        }
                    if spec.completion == .allowEarlyStop {
                        TextField("Feedback", text: Binding(get: { engine.feedback }, set: { text in
                            change(spec) { $0.setFeedback(text) }
                        }), axis: .vertical)
                        let early = engine.answer(earlyStop: engine.feedback)
                        Button("Stop early with feedback") { send(early) }
                            .disabled(!accepts(early))
                    }
                }.disabled(!writable)
            }.padding()
        }
        .safeAreaInset(edge: .bottom) {
            if let status = session.status {
                Text(status).foregroundStyle(.red)
            }
        }
        .onChange(of: position) { _, _ in
            reason = ""
            Task { await session.flush() }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background {
                Task { await session.flush() }
            }
        }
        .onDisappear { Task { await session.flush() } }
    }

    private func change(_ spec: RateSpec, _ edit: @escaping (inout MediaReviewEngine) -> Void) {
        guard writable else { return }
        session.update { document in
            var engine = MediaReviewEngine(spec: spec, document: document)
            edit(&engine)
            document = engine.document
        }
    }

    private func accepts(_ answer: RateAnswer?) -> Bool {
        answer.map {
            InboxActionController.issues(for: .rate($0), request: request,
                                         correcting: correcting).isEmpty
        } ?? false
    }

    private func send(_ answer: RateAnswer?) {
        guard writable, let answer, accepts(answer) else { return }
        Task {
            await session.flush()
            submit(.rate(answer))
        }
    }

    private func label(_ spec: RateSpec, _ index: Int) -> String {
        BlindMetadataSanitizer.label(for: spec.items[index], blind: spec.blind, index: index)
    }

    @ViewBuilder private func ratings(_ item: StudyItem, _ engine: MediaReviewEngine) -> some View {
        let spec = engine.spec
        let verdict = engine.verdict(for: item)
        ForEach(spec.scale, id: \.id) { value in
            Button(value.label) { change(spec) { $0.rate(item, value: value) } }
                .accessibilityHint(value.meaning)
        }
        if spec.allowNegativeSkip {
            Button("Skip as negative") { change(spec) { $0.evaluate(item, as: .skippedNegative) } }
        }
        if spec.permittedExceptions.contains("broken") {
            TextField("What’s broken?", text: $reason)
            Button("Report broken sample") {
                let reason = reason
                change(spec) { $0.evaluate(item, as: .broken(reason)) }
            }
        }
        switch verdict {
        case .unrated: Text("Unrated")
        case let .rated(score): Text(spec.scale.first { $0.id == score.valueId }?.label ?? "Rated")
        case .skippedNegative: Text("Skipped as negative")
        case let .broken(reason): Text("Broken · \(reason)")
        }
        if verdict != .unrated {
            Button("Clear rating") { change(spec) { $0.evaluate(item, as: .unrated) } }
        }
    }
}
