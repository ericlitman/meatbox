import AVFoundation
import MeatboxCore
import SwiftUI

struct ReviewPersistence<Value: ReviewProgress>: ViewModifier {
    let draft: ReviewDraft
    @Binding var value: Value
    @State private var error: String?

    func body(content: Content) -> some View {
        content
            .onChange(of: value) { old, new in
                do {
                    let merged = try draft.save(new, from: old)
                    if merged != new {
                        value = merged
                    }
                    error = nil
                    Task {
                        do {
                            try await draft.synchronize()
                            if let latest = try draft.latest(Value.self), latest != value {
                                value = latest
                            }
                        } catch { self.error = "Saved on this device. Sync unavailable." }
                    }
                } catch { self.error = "Couldn’t save progress." }
            }
            .safeAreaInset(edge: .bottom) {
                if let error {
                    Text(error).foregroundStyle(.red)
                }
            }
    }
}

private struct TranscriptKey: Equatable {
    let attachment: AttachmentId
    let digest: ContentDigest
}

private struct LoadedTranscript {
    let source: TranscriptKey
    let text: String
}

private struct SampleKey: Equatable {
    let attachment: AttachmentId?
    let digest: ContentDigest?
    let blind: Bool
    let attempt: Int
}

struct ReviewSample: View {
    let item: StudyItem
    let blind: Bool
    let title: String
    let evidence: Evidence
    let store: AttachmentStore
    @Binding var review: MediaReviewEngine
    @State private var content: String?
    @State private var transcript: LoadedTranscript?
    @State private var failed = false
    @State private var ready = false
    @State private var anchor: PlayheadAnchor?
    @State private var note = ""
    @State private var attempt = 0
    @State private var received: Int64 = 0
    #if os(iOS)
        @State private var controller = IOSMediaPlayerController()
    #else
        @State private var controller = MacMediaPlayerController()
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let attachment = item.attachment(in: evidence, blind: blind) {
                if review.changed(item) {
                    Text("Replaced media · Previous review saved")
                }
                if failed || controller.failure {
                    Button("Retry loading") { attempt += 1 }
                } else if let content {
                    Text(verbatim: content)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if ready {
                    controls(attachment)
                } else if case let .present(media) = attachment.availability {
                    ProgressView("Loading sample", value: Double(received),
                                 total: Double(media.byteSize.value))
                }
                if let transcript, transcript.source == transcriptSource?.key {
                    DisclosureGroup("Transcript") {
                        Text(verbatim: transcript.text).textSelection(.enabled)
                    }
                }
                if ready || content != nil {
                    notes
                }
            } else {
                Text("Sample unavailable")
            }
        }
        .task(id: sampleKey) { await load() }
        .onChange(of: sampleKey) { _, key in
            if key.attachment == nil {
                controller.stop()
                ready = false
                content = nil
            }
        }
        .task(id: transcriptSource?.key) {
            transcript = nil
            guard let target = transcriptSource,
                  let url = try? await store.file(for: target.media),
                  !Task.isCancelled, transcriptSource?.key == target.key,
                  let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            transcript = LoadedTranscript(source: target.key, text: text)
        }
        .onChange(of: controller.state) { _, state in
            let saved = review.restore(item).playheadMs
            if ready, !state.isPlaying || abs(state.playheadMs - saved) >= 2000 {
                review.remember(state, for: item)
            }
        }
        .onDisappear {
            if ready {
                controller.pause()
                review.remember(controller.state, for: item)
            }
            controller.stop()
        }
    }

    private var sampleKey: SampleKey {
        let attachment = item.attachment(in: evidence, blind: blind)
        var digest: ContentDigest?
        if case let .present(media) = attachment?.availability {
            digest = media.digest
        }
        return SampleKey(attachment: attachment?.id, digest: digest, blind: blind,
                         attempt: attempt)
    }

    private var transcriptSource: (key: TranscriptKey, media: PresentMedia)? {
        guard let id = item.attachment(in: evidence, blind: blind)?.transcriptAttachmentId,
              let text = evidence.attachments.first(where: { $0.id == id }),
              !blind || text.blindSafe,
              case let .present(source) = text.availability else { return nil }
        return (TranscriptKey(attachment: id, digest: source.digest), source)
    }

    private func load() async {
        if ready {
            review.remember(controller.state, for: item)
        }
        controller.stop()
        ready = false
        content = nil
        failed = false
        controller.failure = false
        guard let attachment = item.attachment(in: evidence, blind: blind),
              case let .present(media) = attachment.availability else { return }
        do {
            received = 0
            let file = try await store.file(for: media) { count in
                Task { @MainActor in received = count }
            }
            try Task.checkCancellation()
            if BlindMetadataSanitizer.mimeType(attachment.mediaType).hasPrefix("text/") {
                content = try String(contentsOf: file, encoding: .utf8)
                return
            }
            let asset = try await MediaPlayerController.asset(file: file, media: media,
                                                              type: attachment.mediaType,
                                                              blind: blind)
            try Task.checkCancellation()
            try await controller.load(
                asset,
                title: title,
                blind: blind,
                restoring: review.restore(item)
            )
            ready = true
        } catch {
            if !Task.isCancelled {
                failed = true
            }
        }
    }

    @ViewBuilder private func controls(_ attachment: Attachment) -> some View {
        if BlindMetadataSanitizer.mimeType(attachment.mediaType).hasPrefix("video/") {
            VideoSurface(player: controller.player) { point in
                guard anchor == nil, !controller.state.isPlaying else { return }
                capture(point)
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .accessibilityLabel(title)
        }
        if let duration = controller.state.durationMs, duration > 0 {
            timeline(duration: duration, peaks: attachment.peaks)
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
                review.remember(controller.state, for: item)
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
            controller.seek(Int64($0))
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
        anchor = review.capturePlayheadAnchor(for: item,
                                              playheadMs: ready ? controller.instant : nil,
                                              point: point)
        if ready {
            controller.pause()
        }
    }

    @ViewBuilder private var notes: some View {
        let saved = review.notes(for: [item])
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
                review.addNote(note, at: anchor)
                note = ""
                self.anchor = nil
            }
            .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel") {
                note = ""
                self.anchor = nil
            }
        } else {
            Button(ready ? "Note at playhead" : "Add note") { capture() }
        }
    }
}

#if os(macOS)
    typealias MediaReviewMacView = MediaReviewView
#endif

struct MediaReviewView: View {
    let request: DecisionRequest
    let spec: RateSpec
    let store: AttachmentStore
    let draft: ReviewDraft
    let submit: (AnswerPayload) -> Void
    @State var review: MediaReviewEngine
    @State private var position = 0
    @State private var reason = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Picker("Sample", selection: $position) {
                    ForEach(spec.items.indices, id: \.self) { index in
                        Text(label(index)).tag(index)
                    }
                }.pickerStyle(.menu)
                if spec.items.indices.contains(position) {
                    let item = spec.items[position]
                    ReviewSample(item: item, blind: spec.blind, title: label(position),
                                 evidence: request.evidence, store: store, review: $review)
                        .id(position)
                        .id(item.attachmentDigest)
                    ratings(item)
                }
                Button("Submit ratings") {
                    if let answer = submittable(review.answer(for: spec)) {
                        submit(answer)
                    }
                }.disabled(submittable(review.answer(for: spec)) == nil)
                if spec.completion == .allowEarlyStop {
                    TextField("Feedback", text: $review.feedback, axis: .vertical)
                    let early = review.answer(for: spec, earlyStop: review.feedback)
                    Button("Stop early with feedback") {
                        if let answer = submittable(early) {
                            submit(answer)
                        }
                    }.disabled(submittable(early) == nil)
                }
            }.padding()
        }
        .modifier(ReviewPersistence(draft: draft, value: $review))
        .onChange(of: position) { _, _ in reason = "" }
    }

    private func submittable(_ answer: RateAnswer?) -> AnswerPayload? {
        answer.flatMap { try? AnswerSubmission.checked(.rate($0), for: request).answer }
    }

    private func label(_ index: Int) -> String {
        BlindMetadataSanitizer.label(for: spec.items[index], blind: spec.blind, index: index)
    }

    @ViewBuilder private func ratings(_ item: StudyItem) -> some View {
        let verdict = review.verdict(for: item)
        ForEach(spec.scale, id: \.id) { value in
            Button(value.label) { review.rate(item, value: value, spec: spec) }
                .accessibilityHint(value.meaning)
        }
        if spec.allowNegativeSkip {
            Button("Skip as negative") { review.evaluate(item, as: .skippedNegative, spec: spec) }
        }
        if spec.permittedExceptions.contains("broken") {
            TextField("What’s broken?", text: $reason)
            Button("Report broken sample") {
                review.evaluate(item, as: .broken(reason), spec: spec)
            }
        }
        switch verdict {
        case .unrated: Text("Unrated")
        case let .rated(score): Text(spec.scale.first { $0.id == score.valueId }?.label ?? "Rated")
        case .skippedNegative: Text("Skipped as negative")
        case let .broken(reason): Text("Broken · \(reason)")
        }
        if verdict != .unrated {
            Button("Clear rating") { review.evaluate(item, as: .unrated, spec: spec) }
        }
    }
}
