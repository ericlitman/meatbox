import MeatboxCore
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
    import PhotosUI
#endif

@MainActor @Observable
final class ReplyFileState {
    var problem: String?

    init() {
        let arguments = CommandLine.arguments
        if arguments.contains("--demo-fixtures"), arguments.contains("--demo-oversized-reply") {
            problem = ReplyFileError.tooLarge.localizedDescription
        }
    }

    var importing = 0
    var available = Set<ContentDigest>()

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
    let drafts: DraftFileStore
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
                    ReplyFileLabel(file: file, files: files, drafts: drafts, requestId: requestId,
                                   state: state)
                    Button {
                        attachments.removeAll { $0.digest == file.digest }
                        state.problem = nil
                    } label: {
                        Image(systemName: "xmark.circle").foregroundStyle(palette.detail)
                    }
                    .buttonStyle(ReaderButton(row: true))
                    .accessibilityLabel("Remove \(file.filename)")
                }
                .padding(.leading, 8)
                .background(palette.well, in: .rect(cornerRadius: Appearance.radius))
            }
            if let problem = state.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(palette.text).font(Appearance.metadata)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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

    private func picked(_ result: Result<[URL], Error>) {
        switch result {
        case let .success(urls):
            for url in urls {
                add { url }
            }
        case .failure: state.problem = ReplyFileError.unreadable.localizedDescription
        }
    }

    private var label: some View {
        Label("Attach files", systemImage: "paperclip").font(Appearance.section)
            .foregroundStyle(palette.detail).frame(minHeight: Appearance.target)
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
                    photos = []
                    for item in selected {
                        add(temporary: true) {
                            guard let photo = try await item.loadTransferable(type: PickedFile.self)
                            else { throw ReplyFileError.unreadable }
                            return photo.url
                        }
                    }
                }
        #else
            Button { choosing = true } label: { label }.buttonStyle(ReaderButton(link: true))
        #endif
    }

    func add(temporary: Bool = false, source: @escaping @MainActor () async throws -> URL) {
        state.importing += 1
        state.problem = nil
        Task {
            defer { state.importing -= 1 }
            do {
                let url = try await source()
                defer {
                    if temporary {
                        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    }
                }
                let file = try await Task.detached { [drafts, requestId] in
                    try drafts.importReplyFile(url, for: requestId)
                }.value
                guard !attachments.contains(where: { $0.digest == file.digest }) else {
                    throw ReplyFileError.duplicate
                }
                state.available.insert(file.digest)
                attachments.append(file)
            } catch {
                state.problem = (error as? ReplyFileError ?? .unreadable).localizedDescription
            }
        }
    }
}

private func temporaryFile(named name: String) throws -> URL {
    let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appending(component: name)
}

#if os(iOS)
    private struct PickedFile: Transferable {
        let url: URL

        static var transferRepresentation: some TransferRepresentation {
            FileRepresentation(importedContentType: .movie, importing: copy)
            FileRepresentation(importedContentType: .image, importing: copy)
        }

        private static func copy(_ received: ReceivedTransferredFile) throws -> Self {
            let source = received.file
            let url = try temporaryFile(named: source.lastPathComponent)
            try FileManager.default.copyItem(at: source, to: url)
            return Self(url: url)
        }
    }

    extension ReaderDraft {
        func shelf(files: AttachmentStore?) -> some View {
            ReplyAttachmentsShelf(
                attachments: Binding(get: { self.document.replyAttachments },
                                     set: { files in self.edit { $0.replyAttachments = files } }),
                requestId: document.requestId, drafts: store.engine.drafts,
                files: files, state: replyFiles
            )
        }
    }
#else
    extension NSPasteboard {
        var replyImage: Data? {
            if let png = data(forType: .png) {
                return png
            }
            guard let tiff = data(forType: .tiff) else { return nil }
            return NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        }
    }

    extension MacEditor {
        var shelf: ReplyAttachmentsShelf {
            ReplyAttachmentsShelf(attachments: field(\.replyAttachments), requestId: id,
                                  drafts: store.engine.drafts, files: surface.workspace.media,
                                  state: review.replyFiles)
        }
    }

    extension ReplyAttachmentsShelf {
        func paste(_ data: Data) {
            add(temporary: true) {
                let url = try temporaryFile(named: "pasted-image.png")
                try data.write(to: url)
                return url
            }
        }

        private func drop(_ providers: [NSItemProvider]) -> Bool {
            guard enabled else { return false }
            for provider in providers {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    add {
                        try await withCheckedThrowingContinuation { continuation in
                            _ = provider.loadDataRepresentation(for: .fileURL) { data, _ in
                                guard let data, let url = URL(dataRepresentation: data,
                                                              relativeTo: nil), url.isFileURL
                                else {
                                    continuation.resume(throwing: ReplyFileError.unreadable)
                                    return
                                }
                                continuation.resume(returning: url)
                            }
                        }
                    }
                } else {
                    add(temporary: true) {
                        try await withCheckedThrowingContinuation { continuation in
                            _ = provider.loadFileRepresentation(
                                for: .image, openInPlace: false
                            ) { url, _, _ in
                                do {
                                    guard let url else { throw ReplyFileError.unreadable }
                                    let copy = try temporaryFile(named: url.lastPathComponent)
                                    try FileManager.default.copyItem(at: url, to: copy)
                                    continuation.resume(returning: copy)
                                } catch { continuation.resume(throwing: error) }
                            }
                        }
                    }
                }
            }
            return true
        }
    }
#endif
