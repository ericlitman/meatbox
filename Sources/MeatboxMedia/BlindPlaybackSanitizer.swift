@preconcurrency import AVFoundation
import Foundation
import MeatboxCore

public enum BlindPlaybackSanitizer {
    private struct Lane {
        let output: AVAssetReaderTrackOutput
        let input: AVAssetWriterInput
        var pending: CMSampleBuffer?
    }

    public static func sanitize(source: URL, mimeType: String, to target: URL) async throws {
        let type = BlindMetadataSanitizer.mimeType(mimeType)
        let asset = AVURLAsset(url: source, options: [AVURLAssetOverrideMIMETypeKey: type])
        if type.hasPrefix("audio/") {
            try await decode(asset, to: target)
        } else if type.hasPrefix("video/") {
            try await remux(asset, to: target)
        } else {
            throw InboxError.invalidMedia
        }
    }

    private static func decode(_ asset: AVURLAsset, to target: URL) async throws {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first
        else { throw InboxError.invalidMedia }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = try await CMTimeRange(start: .zero, duration: asset.load(.duration))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? InboxError.invalidMedia }
        guard let first = output.copyNextSampleBuffer(), let format = first.formatDescription
        else { throw reader.error ?? InboxError.invalidMedia }
        let writer = try AVAssetWriter(outputURL: target, fileType: .caf)
        writer.metadata = []
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil,
                                       sourceFormatHint: format)
        input.metadata = []
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        try await write([Lane(output: output, input: input, pending: first)], reader: reader,
                        writer: writer, start: first.presentationTimeStamp)
    }

    private static func remux(_ asset: AVURLAsset, to target: URL) async throws {
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: target, fileType: .mov)
        writer.metadata = []
        var lanes: [Lane] = []
        let tracks = try await asset.load(.tracks)
            .filter { [.video, .audio].contains($0.mediaType) }
        for track in tracks {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            let input = try await AVAssetWriterInput(
                mediaType: track.mediaType, outputSettings: nil,
                sourceFormatHint: track.load(.formatDescriptions).first
            )
            input.metadata = []
            input.transform = try await track.load(.preferredTransform)
            input.expectsMediaDataInRealTime = false
            reader.add(output)
            writer.add(input)
            lanes.append(Lane(output: output, input: input))
        }
        guard lanes.contains(where: { $0.input.mediaType == .video }),
              reader.startReading() else { throw reader.error ?? InboxError.invalidMedia }
        try await write(lanes, reader: reader, writer: writer, start: .zero)
    }

    private static func write(
        _ lanes: [Lane],
        reader: AVAssetReader,
        writer: AVAssetWriter,
        start: CMTime
    ) async throws {
        guard writer.startWriting() else { throw writer.error ?? InboxError.invalidMedia }
        writer.startSession(atSourceTime: start)
        var open = lanes
        do {
            while !open.isEmpty {
                let ready = open.indices.filter { open[$0].input.isReadyForMoreMediaData }
                if ready.isEmpty {
                    guard writer.status == .writing, reader.status != .failed else {
                        throw writer.error ?? reader.error ?? InboxError.invalidMedia
                    }
                    try await Task.sleep(for: .milliseconds(1))
                }
                for index in ready.reversed() {
                    try advance(&open, at: index, reader: reader, writer: writer)
                }
            }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? InboxError.invalidMedia }
    }

    private static func advance(
        _ lanes: inout [Lane],
        at index: Int,
        reader: AVAssetReader,
        writer: AVAssetWriter
    ) throws {
        guard let buffer = lanes[index].pending ?? lanes[index].output.copyNextSampleBuffer() else {
            guard reader.status != .failed else { throw reader.error ?? InboxError.invalidMedia }
            lanes[index].input.markAsFinished()
            lanes.remove(at: index)
            return
        }
        lanes[index].pending = nil
        guard lanes[index].input.append(buffer) else {
            throw writer.error ?? InboxError.invalidMedia
        }
    }
}
