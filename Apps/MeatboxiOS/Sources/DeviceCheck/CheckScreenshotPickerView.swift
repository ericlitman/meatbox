import MeatboxCore
import PhotosUI
import SwiftUI

struct CheckScreenshotPickerView: View {
    let spec: BuildCheckSpec
    let check: String
    let session: DraftSession
    let store: DraftFileStore
    let transport: HTTPInboxTransport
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
                        .accessibilityLabel("Screenshot")
                    if result.attachmentId == nil {
                        Button("Upload screenshot") { upload(shot.digest) }
                            .disabled(uploading)
                    }
                } else {
                    Text("Screenshot available on the original device")
                }
                Button("Remove screenshot", role: .destructive) {
                    let check = check
                    session.check(spec) { $0.screenshot(nil, for: check) }
                    selection = nil
                    message = nil
                }.disabled(uploading)
            } else {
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
                session.check(spec) { engine in
                    if engine.observedBuild == build {
                        engine.screenshot(shot, for: check)
                    }
                }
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
        let (build, check) = (engine.observedBuild, check)
        uploading = true
        Task {
            defer { uploading = false }
            do {
                let id = try await transport.uploadScreenshot(digest, from: store)
                session.check(spec) {
                    $0.uploaded(id, digest: digest, build: build, check: check)
                }
                message = nil
            } catch {
                message = "Couldn’t upload. The screenshot is still saved here."
            }
        }
    }
}
