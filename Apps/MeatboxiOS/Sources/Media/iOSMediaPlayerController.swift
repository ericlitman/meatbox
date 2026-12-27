import AVKit
import MeatboxCore
import SwiftUI

@MainActor
final class IOSMediaPlayerController: MediaPlayerController {
    override func prepare(_ item: AVPlayerItem, blind: Bool) {
        super.prepare(item, blind: blind)
        guard blind else { return }
        item.externalMetadata = [
            metadata(.commonIdentifierTitle, title as NSString),
            metadata(.commonIdentifierArtist, "" as NSString),
            metadata(.commonIdentifierAlbumName, "" as NSString),
            metadata(.commonIdentifierArtwork, NSData()),
        ]
    }

    private func metadata(
        _ key: AVMetadataIdentifier,
        _ value: NSCopying & NSObjectProtocol
    ) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = key
        item.value = value
        item.extendedLanguageTag = "und"
        return item
    }
}

struct VideoSurface: UIViewRepresentable {
    let player: AVPlayer
    var select: ((NormalizedPoint) -> Void)?

    final class Surface: UIView {
        override static var layerClass: AnyClass {
            AVPlayerLayer.self
        }

        var select: ((NormalizedPoint) -> Void)?

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let video = layer as? AVPlayerLayer,
                  let point = video.normalized(gesture.location(in: self)) else { return }
            select?(point)
        }
    }

    func makeUIView(context _: Context) -> Surface {
        let surface = Surface()
        surface.addGestureRecognizer(UITapGestureRecognizer(target: surface,
                                                            action: #selector(Surface.tapped)))
        return surface
    }

    func updateUIView(_ surface: Surface, context _: Context) {
        if let video = surface.layer as? AVPlayerLayer {
            video.videoGravity = .resizeAspect
            video.player = player
        }
        surface.select = select
        surface.gestureRecognizers?.forEach { $0.isEnabled = select != nil }
    }
}

struct SpeedMenu<Choices: View>: View, Equatable {
    let controller: MediaPlayerController
    let current: Float
    let picker: Choices

    nonisolated static func == (left: Self, right: Self) -> Bool {
        left.controller === right.controller && left.current == right.current
    }

    var body: some View {
        let rate = "\(current.formatted())×"
        Menu { picker.pickerStyle(.inline).labelsHidden() } label: {
            HStack(spacing: 4) {
                Text(rate)
                Image(systemName: "chevron.up.chevron.down").imageScale(.small)
            }.font(.body).padding(.horizontal, 12)
        }.menuOrder(.fixed).buttonStyle(ReaderButton(link: true))
            .accessibilityLabel("Speed, \(rate)")
    }
}

private struct VideoBar: ViewModifier {
    let placement: InspectorHeader
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let stacked = placement == .stacked, hidden = placement == .hidden
        let palette = stacked ? palette : ReaderPalette(tokens: DesignTokens(
            .attached, increasedContrast: contrast == .increased
        ))
        content
            .foregroundStyle(palette.text)
            .background(Color.black.opacity(stacked ? 0 : 0.75))
            .environment(\.palette, palette)
            .environment(\.colorScheme, stacked ? scheme : .dark)
            .opacity(hidden ? 0 : 1)
            .animation(.easeInOut(duration: 0.2), value: hidden)
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
    }
}

extension View {
    func videoBar(_ placement: InspectorHeader) -> some View {
        modifier(VideoBar(placement: placement))
    }
}
