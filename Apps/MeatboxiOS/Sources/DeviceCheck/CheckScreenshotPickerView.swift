import MeatboxCore
import PhotosUI
import SwiftUI

struct CheckScreenshotPickerView: View {
    let spec: BuildCheckSpec
    let check: String
    let project: ProjectId
    let session: DraftSession
    let store: DraftFileStore
    let transport: (any ScreenshotTransport)?
    let writable: Bool
    @State private var selection: PhotosPickerItem?
    @State private var message: String?
    @State private var uploading = false

    private var engine: DeviceCheckEngine {
        DeviceCheckEngine(spec: spec, document: session.document)
    }

    var body: some View {
        let result = engine.result(for: check)
        VStack(alignment: .leading) {
            if let shot = result.screenshot {
                if let data = try? store.screenshot(shot.digest), let image = UIImage(data: data) {
                    Image(uiImage: image)
                        .resizable().scaledToFit()
                        .opensImage("Screenshot", source: .data(data))
                    if result.attachmentId == nil, transport != nil {
                        Button("Upload screenshot") { upload(shot.digest) }
                            .disabled(uploading || !writable)
                    }
                } else {
                    Text("Screenshot available on the original device")
                }
                Button("Remove screenshot", role: .destructive) {
                    let (build, check, digest) = (engine.observedBuild, check, shot.digest)
                    record(spec) { $0.removeScreenshot(digest, for: check, on: build) }
                    selection = nil
                    message = nil
                }.disabled(uploading || !writable)
            } else if writable, transport != nil {
                PhotosPicker("Add screenshot", selection: $selection, matching: .images)
            }
            if let message {
                Text(message).foregroundStyle(.red)
            }
        }
        .task(id: selection) {
            guard let selection else { return }
            let (build, check) = (engine.observedBuild, check)
            do {
                guard let data = try await selection.loadTransferable(type: Data.self),
                      let bytes = UIImage(data: data)?.pngData()
                else { throw InboxError.invalidMedia }
                try Task.checkCancellation()
                let shot = try store.saveScreenshot(bytes)
                record(spec) { $0.screenshot(shot, for: check, on: build) }
                message = nil
            } catch {
                if !Task.isCancelled {
                    message = "Couldn’t import screenshot."
                    self.selection = nil
                }
            }
        }
    }

    private func upload(_ digest: ContentDigest) {
        guard writable, let transport else { return }
        let (build, check) = (engine.observedBuild, check)
        uploading = true
        Task {
            defer { uploading = false }
            do {
                let id = try await transport.uploadScreenshot(digest, project: project, from: store)
                record(spec) {
                    $0.uploaded(id, digest: digest, build: build, check: check)
                }
                message = nil
                await session.flush()
            } catch {
                message = "Couldn’t upload. The screenshot is still saved here."
            }
        }
    }

    private func record(
        _ spec: BuildCheckSpec, _ edit: @escaping (inout DeviceCheckEngine) -> Void
    ) {
        guard writable else { return }
        session.check(spec, edit)
    }
}
