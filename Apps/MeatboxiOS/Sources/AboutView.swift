import CoreMotion
import SwiftUI
import WebKit

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var office = Office()
    @State private var closing = false

    var body: some View {
        OfficeView(office: office)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
                Button("Close", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(office.lit ? .black : .white)
                    .frame(width: Appearance.target, height: Appearance.target)
                    .contentShape(Rectangle())
                    .padding(8)
                    .opacity(closing ? 0 : 1)
            }
            .statusBarHidden()
            .onChange(of: reduceMotion, initial: true) { _, still in
                office.feelsMotion(!still)
            }
            .onDisappear { office.feelsMotion(false) }
            .accessibilityAction(.escape, close)
    }

    private func close() {
        guard !closing else { return }
        guard office.lit, !reduceMotion else { return dismiss() }
        closing = true
        office.room.turnLightsOut(in: office.view)
        Task {
            try? await Task.sleep(for: AboutRoom.lightsOut)
            dismiss()
        }
    }
}

@MainActor
@Observable
private final class Office {
    private(set) var lit = false
    @ObservationIgnored let view = WKWebView(frame: .zero, configuration: AboutRoom.configuration())
    @ObservationIgnored private(set) lazy var room = AboutRoom(
        show: { [weak self] in $0 ? self?.awaitLights() : self?.goDark() },
        visit: { UIApplication.shared.open($0) }
    )
    @ObservationIgnored private let motion = CMMotionManager()

    func enter() {
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        room.open(in: view)
    }

    private func goDark() {
        lit = false
    }

    private func awaitLights() {
        Task {
            let lights = try? await view.callAsyncJavaScript(
                """
                await new Promise(resolve => {
                    const { body } = document
                    const check = () => body.classList.contains('lit') && resolve()
                    new MutationObserver(check).observe(body, { attributeFilter: ['class'] })
                    check()
                })
                return true
                """,
                contentWorld: .defaultClient
            )
            lit = lights as? Bool == true
        }
    }

    func feelsMotion(_ feels: Bool) {
        guard feels, motion.isDeviceMotionAvailable else {
            motion.stopDeviceMotionUpdates()
            return
        }
        motion.deviceMotionUpdateInterval = 1 / 60
        motion.startDeviceMotionUpdates(to: .main) { [weak self] sample, _ in
            guard let force = sample?.userAcceleration else { return }
            MainActor.assumeIsolated { self?.shove(force) }
        }
    }

    private func shove(_ force: CMAcceleration) {
        guard room.loaded else { return }
        let (rightward, upward) = switch view.window?.windowScene?.interfaceOrientation {
        case .landscapeLeft: (force.y, -force.x)
        case .landscapeRight: (-force.y, force.x)
        case .portraitUpsideDown: (-force.x, -force.y)
        default: (force.x, force.y)
        }
        let gravity = -9.81
        view.evaluateJavaScript(
            "window.meatboxRoom?.shove(\(gravity * rightward), \(gravity * (force.z - upward)))",
            completionHandler: nil
        )
    }
}

private struct OfficeView: UIViewRepresentable {
    let office: Office

    func makeUIView(context _: Context) -> WKWebView {
        office.enter()
        return office.view
    }

    func updateUIView(_: WKWebView, context _: Context) {}
}
