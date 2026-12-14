import AVFoundation
import Foundation
import MeatboxMedia
import Testing

private let media = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "fixtures/synthetic/media")

@Test(arguments: [
    ("tone.mp3", "audio/mpeg"), ("tone.m4a", "audio/mp4"), ("tone.flac", "audio/flac"),
    ("tone.wav", "audio/wav"), ("clip.mp4", "video/mp4"),
])
func sanitizedCopiesDropProducerStrings(_ name: String, _ type: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appending(component: "source")
    try FileManager.default.copyItem(at: media.appending(component: name), to: source)
    let audio = type.hasPrefix("audio/")
    let target = folder.appending(component: audio ? "copy.caf" : "copy.mov")
    try await BlindPlaybackSanitizer.sanitize(source: source, mimeType: type, to: target)
    let bytes = try Data(contentsOf: target)
    let banned = ["MBX-PRODUCER-7f3a", "Lavf"] + (audio ? ["LAME", "Lavc"] : [])
    for text in banned {
        #expect(bytes.range(of: Data(text.utf8)) == nil, "\(name) \(text)")
    }
    let original = AVURLAsset(url: source, options: [AVURLAssetOverrideMIMETypeKey: type])
    let copy = AVURLAsset(url: target)
    #expect(try await copy.load(.isPlayable), "\(name)")
    let expected = try await original.load(.duration).seconds
    let actual = try await copy.load(.duration).seconds
    #expect(abs(actual - expected) < 0.010, "\(name) \(expected) \(actual)")
}
