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
    let select: (NormalizedPoint) -> Void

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
    }
}
