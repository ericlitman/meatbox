import MeatboxCore
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
    import PhotosUI
#endif

@MainActor @Observable
final class ReplyFileState {
    var problems = [String]()

    init() {
        let arguments = CommandLine.arguments
        if arguments.contains("--demo-fixtures"), arguments.contains("--demo-oversized-reply") {
            let demo = ReplyFileError.tooLarge("Screen recording.mov", 142_000_000)
            problems = [demo.localizedDescription]
        }
    }

    var importing = 0
    var available = Set<ContentDigest>()
    private(set) var generation = 0

    func cancelImports() {
        generation += 1
        importing = 0
    }

    func clearProblems() {
        problems = []
    }

    func report(_ message: String) {
        if !problems.contains(message) {
            problems.append(message)
        }
        AccessibilityNotification.Announcement(message).post()
    }

    func ready(_ draft: DraftDocument, for request: DecisionRequest) -> Bool {
        let submitted = request.recordedAnswer?.submission.answer.replyAttachments ?? []
        return importing == 0 && draft.replyAttachments.allSatisfy {
            available.contains($0.digest) || submitted.contains($0)
        }
    }
}

struct ReplyAttachmentsShelf: View {
    @Binding var attachments: [ReplyAttachment]
    let requestId: RequestId
    let engine: SyncEngine
    let files: AttachmentStore?
    let state: ReplyFileState
    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var enabled
    @State private var choosing = false
    #if os(iOS)
        @State private var photos = [PhotosPickerItem]()
        @State private var picking = false
    #else
        @State private var targeted = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                picker
                if state.importing > 0 {
                    ProgressView().controlSize(.small)
                }
            }
            ForEach(attachments, id: \.digest) { file in
                HStack(spacing: 8) {
                    ReplyFileLabel(file: file, files: files, drafts: engine.drafts,
                                   requestId: requestId, state: state)
                    Button { remove(file) } label: {
                        Image(systemName: "xmark.circle").foregroundStyle(palette.detail)
                    }
                    .buttonStyle(ReaderButton(row: true))
                    .accessibilityLabel("Remove \(file.filename)")
                }
                .padding(.leading, 8)
                .background(palette.well, in: .rect(cornerRadius: Appearance.radius))
            }
            ForEach(state.problems, id: \.self) { problem in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(palette.problem)
                    Text(verbatim: problem).foregroundStyle(palette.text)
                }
                .font(Appearance.metadata)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDisappear(perform: state.cancelImports)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data],
                      allowsMultipleSelection: true, onCompletion: picked)
        #if os(macOS)
            .contentShape(Rectangle())
            .onDrop(of: [.fileURL, .image], isTargeted: $targeted, perform: drop)
            .overlay {
                if targeted, enabled {
                    RoundedRectangle(cornerRadius: Appearance.radius).strokeBorder(Color.meatbox)
                        .allowsHitTesting(false)
                }
            }
        #endif
    }

    private func remove(_ file: ReplyAttachment) {
        attachments.removeAll { $0.digest == file.digest }
        state.clearProblems()
        prune(file.digest)
    }

    private func prune(_ digest: ContentDigest) {
        Task { [engine, requestId] in await engine.pruneReplyFiles([digest], for: requestId) }
    }

    private func picked(_ result: Result<[URL], Error>) {
        state.clearProblems()
        switch result {
        case let .success(urls):
            for url in urls {
                add { url }
            }
        case .failure: state.report(ReplyFileError.unreadable(nil).localizedDescription)
        }
    }

    private var label: some View {
        Label("Attach files", systemImage: "paperclip").font(Appearance.section)
            .foregroundStyle(Color.meatbox).frame(minHeight: Appearance.target)
    }

    private var picker: some View {
        #if os(iOS)
            Menu {
                Button("Photos & Videos", systemImage: "photo.on.rectangle") { picking = true }
                Button("Choose Files", systemImage: "folder") { choosing = true }
            } label: { label }
                .photosPicker(isPresented: $picking, selection: $photos,
                              matching: .any(of: [.images, .videos]))
                .onChange(of: photos) { _, selected in
                    guard !selected.isEmpty else { return }
                    state.clearProblems()
                    photos = []
                    for item in selected {
                        add(temporary: true) {
                            guard let photo = try await item.loadTransferable(type: PickedFile.self)
                            else { throw ReplyFileError.unreadable(nil) }
                            return photo.url
                        }
                    }
                }
        #else
            Button { choosing = true } label: { label }.buttonStyle(ReaderButton(link: true))
                .cardFocusButton(.attach).id(MacCardFocus.attach)
                .onKeyPress(keys: [.space, .return], phases: .down) { _ in
                    choosing = true
                    return .handled
                }
        #endif
    }

    func add(temporary: Bool = false, source: @escaping @MainActor () async throws -> URL) {
        state.importing += 1
        let generation = state.generation
        Task {
            defer {
                if state.generation == generation {
                    state.importing -= 1
                }
            }
            do {
                let url = try await source()
                defer {
                    if temporary {
                        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    }
                }
                let drafts = engine.drafts
                let (file, hold) = try await Task.detached { [requestId] in
                    try drafts.importReplyFile(url, for: requestId)
                }.value
                defer { drafts.setReplyFileReferences([], for: requestId, token: hold) }
                guard state.generation == generation else {
                    drafts.setReplyFileReferences([], for: requestId, token: hold)
                    prune(file.digest)
                    return
                }
                guard !attachments.contains(where: { $0.digest == file.digest }) else {
                    throw ReplyFileError.duplicate(file.filename)
                }
                attachments.append(file)
                guard attachments.contains(where: { $0.digest == file.digest }) else {
                    drafts.setReplyFileReferences([], for: requestId, token: hold)
                    prune(file.digest)
                    return
                }
                state.available.insert(file.digest)
            } catch {
                guard state.generation == generation else { return }
                let failure = error as? ReplyFileError ?? .unreadable(nil)
                state.report(failure.localizedDescription)
            }
        }
    }
}

private func temporaryFile(named name: String) throws -> URL {
    let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appending(component: name)
}

private func temporaryCopy(of source: URL) throws -> URL {
    let size = try Int64(source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    guard size <= ReplyAttachment.maxBytes else {
        throw ReplyFileError.tooLarge(source.lastPathComponent, size)
    }
    let url = try temporaryFile(named: source.lastPathComponent)
    try FileManager.default.copyItem(at: source, to: url)
    return url
}

#if os(iOS)
    private struct PickedFile: Transferable {
        let url: URL

        static var transferRepresentation: some TransferRepresentation {
            FileRepresentation(importedContentType: .movie, importing: copy)
            FileRepresentation(importedContentType: .image, importing: copy)
        }

        private static func copy(_ received: ReceivedTransferredFile) throws -> Self {
            try Self(url: temporaryCopy(of: received.file))
        }
    }

    extension ReaderDraft {
        func shelf(files: AttachmentStore?) -> some View {
            ReplyAttachmentsShelf(
                attachments: Binding(get: { self.document.replyAttachments },
                                     set: { files in self.edit { $0.replyAttachments = files } }),
                requestId: document.requestId, engine: store.engine,
                files: files, state: replyFiles
            )
        }
    }
#else
    extension MacEditor {
        var shelf: ReplyAttachmentsShelf {
            ReplyAttachmentsShelf(attachments: field(\.replyAttachments), requestId: id,
                                  engine: store.engine, files: surface.workspace.media,
                                  state: review.replyFiles)
        }
    }

    extension ReplyAttachmentsShelf {
        func paste(_ data: Data) {
            state.clearProblems()
            add(temporary: true) {
                guard Int64(data.count) <= ReplyAttachment.maxBytes else {
                    throw ReplyFileError.tooLarge("pasted-image.png", Int64(data.count))
                }
                let url = try temporaryFile(named: "pasted-image.png")
                try data.write(to: url)
                return url
            }
        }

        private func drop(_ providers: [NSItemProvider]) -> Bool {
            guard enabled else { return false }
            state.clearProblems()
            for provider in providers {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    add { finish in
                        _ = provider.loadDataRepresentation(for: .fileURL) { data, _ in
                            finish(Result {
                                guard let data, let url = URL(dataRepresentation: data,
                                                              relativeTo: nil), url.isFileURL
                                else { throw ReplyFileError.unreadable(nil) }
                                return url
                            })
                        }
                    }
                } else {
                    add(temporary: true) { finish in
                        _ = provider.loadFileRepresentation(
                            for: .image, openInPlace: false
                        ) { url, _, _ in
                            finish(Result {
                                guard let url else { throw ReplyFileError.unreadable(nil) }
                                return try temporaryCopy(of: url)
                            })
                        }
                    }
                }
            }
            return true
        }

        private func add(
            temporary: Bool = false,
            loading start: (@escaping @Sendable (Result<URL, any Error>) -> Void) -> Void
        ) {
            let (loaded, sink) = AsyncThrowingStream<URL, any Error>.makeStream()
            start { result in
                sink.yield(with: result)
                sink.finish()
            }
            add(temporary: temporary) {
                for try await url in loaded {
                    return url
                }
                throw ReplyFileError.unreadable(nil)
            }
        }
    }
#endif
