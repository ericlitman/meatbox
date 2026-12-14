import AVKit
import MeatboxCore
import SwiftUI
import UniformTypeIdentifiers

struct MacRankingView: View {
    let editor: MacEditor
    let spec: RankSpec

    var body: some View {
        ForEach(spec.sets.indices, id: \.self) { index in
            let group = spec.sets[index]
            let key = ExactStringKey(group.id)
            let selections = editor.review.displayedSelections
            let order = selections.orders[key] ?? []
            Divider()
            Text("Set \(index + 1) of \(spec.sets.count)").font(.headline)
            ForEach(group.variants.indices, id: \.self) { position in
                let item = group.variants[position]
                StudySample(editor: editor, item: item, index: position)
                if let place = order.firstIndex(of: ExactStringKey(item.id)) {
                    Label("Rank \(place + 1)", systemImage: "checkmark.circle")
                } else {
                    Button("Rank \(order.count + 1)") {
                        editor.change { $0.rank(item.id, in: group.id) }
                    }.disabled(!editor.writable)
                }
            }
            HStack {
                Button("Undo Last Pick") { editor.change { $0.undoRank(in: group.id) } }
                    .disabled(order.isEmpty)
                if spec.allowNoPreference {
                    Toggle("No preference", isOn: Binding(
                        get: { editor.review.displayedSelections.noPreference.contains(key) },
                        set: { active in editor.change { $0.preferNone(active, in: group.id) } }
                    ))
                }
                if spec.permittedExceptions.contains("broken") {
                    Toggle("Broken", isOn: Binding(
                        get: { editor.review.displayedSelections.broken.contains(key) },
                        set: { active in editor.change { $0.markBroken(active, in: group.id) } }
                    ))
                }
            }.disabled(!editor.writable)
            if selections.broken.contains(key) {
                TextField("Reason", text: editor.selections.reasons[key].text)
                    .disabled(!editor.writable)
            }
        }
        if spec.completion == .allowEarlyStop {
            EarlyStopView(editor: editor)
        }
    }
}

struct MacRatingView: View {
    let editor: MacEditor
    let spec: RateSpec

    var body: some View {
        ForEach(spec.items.indices, id: \.self) { index in
            let item = spec.items[index]
            let key = ExactStringKey(item.id)
            let evaluation = editor.selections.ratings[key]
            Divider()
            StudySample(editor: editor, item: item, index: index)
            Group {
                Picker("Rating", selection: evaluation) {
                    Text("Unrated").tag(MacSelections.RatingChoice?.none)
                    ForEach(spec.scale, id: \.id) { value in
                        Text("\(value.label) · \(value.meaning)")
                            .tag(MacSelections.RatingChoice.score(ExactStringKey(value.id)))
                    }
                    if spec.allowNegativeSkip {
                        Text("Skip as negative").tag(MacSelections.RatingChoice.negative)
                    }
                    if spec.permittedExceptions.contains("broken") {
                        Text("Broken").tag(MacSelections.RatingChoice.broken)
                    }
                }
                if evaluation.wrappedValue == .broken {
                    TextField("Reason", text: editor.selections.reasons[key].text)
                }
            }.disabled(!editor.writable)
        }
        if spec.completion == .allowEarlyStop {
            EarlyStopView(editor: editor)
        }
    }
}

private struct EarlyStopView: View {
    let editor: MacEditor

    var body: some View {
        Group {
            Toggle("Stop early with feedback", isOn: editor.selections.stopEarly)
            if editor.review.displayedSelections.stopEarly {
                TextField("Feedback", text: editor.selections.feedback, axis: .vertical)
            }
        }.disabled(!editor.writable)
    }
}

private struct StudySample: View {
    let editor: MacEditor
    let item: StudyItem
    let index: Int

    var body: some View {
        let blind = editor.request.blinded
        let workspace = editor.surface.workspace
        let evidence = editor.request.studyEvidence(item)
        Text(blind ? "Sample \(index + 1)" : item.displayLabel).font(.headline)
        if let media = evidence.media {
            MacEvidenceView(item: media, workspace: workspace, blind: blind)
        } else {
            Label("Missing evidence", systemImage: "exclamationmark.triangle")
        }
        if let transcript = evidence.transcript {
            MacEvidenceView(item: transcript, workspace: workspace, blind: blind)
        }
    }
}

struct MacEvidenceView: View {
    let item: Attachment
    let workspace: MacWorkspace
    var blind = false
    @State private var file: URL?
    @State private var failure = false
    @State private var player: AVPlayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !blind {
                Text(item.label ?? item.accessibleDescription).font(.headline)
                if let date = item.asOf {
                    Text("As of \(date.local)").font(.caption)
                }
            }
            switch item.availability {
            case let .missing(reason):
                Label(
                    blind ? "Missing evidence" : reason.reason,
                    systemImage: "exclamationmark.triangle"
                )
            case let .present(content):
                if let file {
                    evidence(file)
                } else if failure || workspace.media == nil {
                    Label("Evidence unavailable", systemImage: "exclamationmark.triangle")
                    Button("Retry") { failure = false }
                } else {
                    ProgressView().task(id: content.digest) { await load(content) }
                }
            }
        }
        .onChange(of: workspace.manualRefreshes) { failure = false }
        .onDisappear { player?.pause() }
    }

    private func load(_ content: PresentMedia) async {
        do {
            let location = try await workspace.media?.file(for: content)
            try Task.checkCancellation()
            let type = item.mediaType
            if let location, type.hasPrefix("audio/") || type.hasPrefix("video/") {
                player = AVPlayer(url: location)
            }
            file = location
        } catch {
            if !Task.isCancelled {
                failure = true
            }
        }
    }

    @ViewBuilder private func evidence(_ file: URL) -> some View {
        if item.mediaType.hasPrefix("image/"), let image = NSImage(contentsOf: file) {
            Image(nsImage: image).resizable().scaledToFit()
                .accessibilityLabel(blind ? "Sample" : item.accessibleDescription)
        } else if item.mediaType.hasPrefix("text/"), let text = try? String(
            contentsOf: file,
            encoding: .utf8
        ) {
            Text(verbatim: text).textSelection(.enabled)
        } else if let player {
            if blind {
                if item.mediaType.hasPrefix("video/") {
                    BlindVideoView(player: player).frame(minHeight: 140)
                }
                HStack {
                    Button("Play") { replay(player) }
                    Button("Pause") { player.pause() }
                }
            } else {
                VideoPlayer(player: player).frame(minHeight: 140)
            }
        } else {
            HStack {
                Text("Preview unavailable")
                Button("Open file") { open(file) }
            }
        }
    }

    private func open(_ file: URL) {
        guard let suffix = UTType(mimeType: item.mediaType)?.preferredFilenameExtension else {
            NSWorkspace.shared.open(file)
            return
        }
        let typed = FileManager.default.temporaryDirectory
            .appending(component: file.lastPathComponent)
            .appendingPathExtension(suffix)
        do {
            try? FileManager.default.removeItem(at: typed)
            try FileManager.default.copyItem(at: file, to: typed)
            NSWorkspace.shared.open(typed)
        } catch {
            self.file = nil
            failure = true
        }
    }

    private func replay(_ player: AVPlayer) {
        let duration = player.currentItem?.duration ?? .invalid
        if duration.isNumeric, player.currentTime().seconds >= duration.seconds - 0.05 {
            player.seek(to: .zero)
        }
        player.play()
    }
}

private struct BlindVideoView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context _: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.showsFullScreenToggleButton = false
        view.allowsPictureInPicturePlayback = false
        view.updatesNowPlayingInfoCenter = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context _: Context) {
        view.player = player
    }
}
