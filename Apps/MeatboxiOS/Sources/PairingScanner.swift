@preconcurrency import AVFoundation
import MeatboxCore
import SwiftUI

struct PairingScanner: View {
    enum Result {
        case found(String), unavailable, cancelled
    }

    let complete: (Result) -> Void
    @Environment(\.scenePhase) private var phase
    @State private var authorized = false

    var body: some View {
        NavigationStack {
            Group {
                if authorized {
                    CameraPreview(complete: complete).ignoresSafeArea(edges: .bottom)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Scan QR code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { complete(.cancelled) }
                }
            }
        }
        .onChange(of: phase) {
            if phase == .background {
                complete(.cancelled)
            }
        }
        .task {
            guard AVCaptureDevice.default(for: .video) != nil else {
                complete(.unavailable)
                return
            }
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled else { return }
            if allowed {
                authorized = true
            } else {
                complete(.unavailable)
            }
        }
    }
}

private struct CameraPreview: UIViewRepresentable {
    let complete: (PairingScanner.Result) -> Void

    func makeUIView(context _: Context) -> ScannerView {
        let view = ScannerView()
        view.start(complete)
        return view
    }

    func updateUIView(_: ScannerView, context _: Context) {}

    static func dismantleUIView(_ view: ScannerView, coordinator _: ()) {
        view.stop()
    }
}

private final class ScannerView: UIView, @preconcurrency AVCaptureMetadataOutputObjectsDelegate {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "meatbox.camera")
    private let preview = AVCaptureVideoPreviewLayer()
    private var complete: ((PairingScanner.Result) -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        preview.frame = bounds
    }

    func start(_ completion: @escaping (PairingScanner.Result) -> Void) {
        let output = AVCaptureMetadataOutput()
        guard let camera = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: camera),
              session.canAddInput(input), session.canAddOutput(output)
        else {
            Task { completion(.unavailable) }
            return
        }
        session.addInput(input)
        session.addOutput(output)
        guard output.availableMetadataObjectTypes.contains(.qr) else {
            Task { completion(.unavailable) }
            return
        }
        complete = completion
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        preview.session = session
        preview.videoGravity = .resizeAspectFill
        layer.addSublayer(preview)
        queue.async { [session] in session.startRunning() }
    }

    func stop() {
        complete = nil
        queue.async { [session] in session.stopRunning() }
    }

    func metadataOutput(
        _: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
        from _: AVCaptureConnection
    ) {
        guard let complete else { return }
        for case let code as AVMetadataMachineReadableCodeObject in objects {
            guard let value = code.stringValue, (try? PairingInvitation(value)) != nil
            else { continue }
            if let frame = preview.transformedMetadataObject(for: code)?.bounds {
                let outline = CALayer()
                outline.frame = frame
                outline.borderColor = UIColor.systemGreen.cgColor
                outline.borderWidth = 3
                layer.addSublayer(outline)
            }
            stop()
            complete(.found(value))
            return
        }
    }
}
