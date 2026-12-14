import MeatboxCore
import SwiftUI

struct DeviceCheckMacView: View {
    let request: DecisionRequest
    let session: DraftSession
    let store: AttachmentStore

    var body: some View {
        if case let .buildCheck(spec) = request.interaction {
            checks(DeviceCheckEngine(spec: spec, document: session.document))
        }
    }

    private func checks(_ engine: DeviceCheckEngine) -> some View {
        List {
            Section("Required build \(engine.spec.requiredBuild)") {
                Label("Hand off to iPhone", systemImage: "iphone")
                if !engine.observedBuild.isEmpty {
                    Text("Observed build \(engine.observedBuild)")
                }
                ForEach(engine.previousLater, id: \.self) { build in
                    Text("Unresolved checks from build \(build)")
                }
            }
            ForEach(engine.spec.checks, id: \.id) { check in
                let result = engine.result(for: check.id)
                Section(check.label) {
                    Text(result.status.rawValue.capitalized)
                    if !result.note.isEmpty {
                        Text(result.note).textSelection(.enabled)
                    }
                    if let screenshot = result.screenshot {
                        if result.attachmentId != nil {
                            CheckImage(media: screenshot, store: store).id(screenshot.digest)
                        } else {
                            Text("Screenshot pending upload on iPhone")
                        }
                    }
                }
            }
        }
    }
}

private struct CheckImage: View {
    let media: PresentMedia
    let store: AttachmentStore
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().accessibilityLabel("Screenshot")
            } else {
                Text("Screenshot unavailable")
            }
        }.task(id: media) {
            guard let file = try? await store.file(for: media),
                  let bytes = try? Data(contentsOf: file) else { return }
            image = NSImage(data: bytes)
        }
    }
}
