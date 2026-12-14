import MeatboxCore
import PhotosUI
import SwiftUI

struct CheckScreenshotPickerView: View {
    @Binding var engine: DeviceCheckEngine
    let check: String
    let store: DraftFileStore
    let transport: HTTPInboxTransport
    let credentials: any CredentialStore
    @State private var selection: PhotosPickerItem?
    @State private var message: String?
    @State private var uploading = false

    var body: some View {
        let result = engine.result(for: check)
        VStack(alignment: .leading) {
            if let digest = result.screenshot {
                if let data = try? store.screenshot(digest), let image = UIImage(data: data) {
                    Image(uiImage: image)
                        .resizable().scaledToFit()
                        .accessibilityLabel("Screenshot")
                    if result.attachmentId == nil {
                        Button("Upload screenshot") { upload(digest) }.disabled(uploading)
                    }
                } else {
                    Text("Screenshot available on the original device")
                }
                Button("Remove screenshot", role: .destructive) {
                    engine.screenshot(nil, for: check)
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
            let build = engine.observedBuild
            do {
                guard let data = try await selection.loadTransferable(type: Data.self),
                      let bytes = UIImage(data: data)?.pngData()
                else { throw InboxError.invalidMedia }
                try Task.checkCancellation()
                guard build == engine.observedBuild else { return }
                try engine.screenshot(store.saveScreenshot(bytes), for: check)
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
        let build = engine.observedBuild
        uploading = true
        Task {
            defer { uploading = false }
            do {
                let id = try await transport.uploadScreenshot(digest, from: store,
                                                              credentials: credentials)
                engine.uploaded(id, digest: digest, build: build, check: check)
                message = nil
            } catch {
                message = "Couldn’t upload. The screenshot is still saved here."
            }
        }
    }
}
