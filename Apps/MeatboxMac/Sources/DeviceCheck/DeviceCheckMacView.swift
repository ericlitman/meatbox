import CryptoKit
import MeatboxCore
import SwiftUI

struct DeviceCheckMacView: View {
    let engine: DeviceCheckEngine
    let transport: HTTPInboxTransport

    var body: some View {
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
                    if let digest = result.screenshot {
                        if result.attachmentId != nil {
                            CheckImage(digest: digest, transport: transport).id(digest)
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
    let digest: ContentDigest
    let transport: HTTPInboxTransport
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().accessibilityLabel("Screenshot")
            } else {
                Text("Screenshot unavailable")
            }
        }.task(id: digest) {
            guard let file = try? await transport.download(digest) else { return }
            defer { try? FileManager.default.removeItem(at: file) }
            guard let bytes = try? Data(contentsOf: file) else { return }
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard "sha256:" + hash == digest.stringValue else { return }
            image = NSImage(data: bytes)
        }
    }
}
