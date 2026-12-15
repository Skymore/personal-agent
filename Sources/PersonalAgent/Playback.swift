import AVFoundation

enum Playback {
    @MainActor
    static func item(for id: UUID, library: Library) async throws -> AVPlayerItem {
        try Task.checkCancellation()
        let (clips, videos) = try await Task.detached(priority: .userInitiated) {
            let files = try library.mediaFiles(id)
            return (files.compactMap(Clip.init(url:)), files.compactMap(VideoPart.init(url:)))
        }.value
        let mix = try await mix(clips, videos: videos)
        let item = AVPlayerItem(asset: mix)
        if !videos.isEmpty { item.videoComposition = try await videoLayout(mix) }
        return item
    }

    static func mix(_ clips: [Clip], videos: [VideoPart] = []) async throws -> AVMutableComposition {
        guard !clips.isEmpty else { throw RecordingError.empty }
        let result = AVMutableComposition()
        for source in Track.allCases {
            let parts = clips.filter { $0.track == source }.sorted { $0.time < $1.time }
            guard !parts.isEmpty, let track = result.addMutableTrack(withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            var end = CMTime.zero
            for clip in parts {
                try Task.checkCancellation()
                let file = AVURLAsset(url: clip.url)
                guard let audio = try await file.loadTracks(withMediaType: .audio).first else {
                    throw RecordingError.format
                }
                let range = try await audio.load(.timeRange)
                let at = max(end, CMTime(seconds: clip.time, preferredTimescale: 16000))
                try track.insertTimeRange(range, of: audio, at: at)
                end = at + range.duration
            }
        }
        if !videos.isEmpty, let video = result.addMutableTrack(withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid) {
            var end = CMTime.zero
            for part in videos.sorted(by: { $0.time < $1.time }) {
                try Task.checkCancellation()
                let file = AVURLAsset(url: part.url)
                guard let source = try await file.loadTracks(withMediaType: .video).first else {
                    throw RecordingError.format
                }
                let range = try await source.load(.timeRange)
                let at = max(end, CMTime(seconds: part.time, preferredTimescale: 1000))
                try video.insertTimeRange(range, of: source, at: at)
                end = at + range.duration
            }
            // AVFoundation otherwise stops rendering when the final screen clip ends.
            let total = try await result.load(.duration)
            if total > end { video.insertEmptyTimeRange(CMTimeRange(start: end, end: total)) }
        }
        return result
    }

    static func videoLayout(_ asset: AVComposition) async throws -> AVVideoComposition {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw RecordingError.noVideo }
        let layout = AVMutableVideoComposition()
        layout.renderSize = try await track.load(.naturalSize)
        layout.frameDuration = CMTime(value: 1, timescale: 15)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
        instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        // An empty range can hold the previous frame, including after screen capture stops.
        let segments = try await track.load(.segments)
        for segment in segments {
            layer.setOpacity(segment.isEmpty ? 0 : 1, at: segment.timeMapping.target.start)
        }
        if let end = segments.last?.timeMapping.target.end, end < instruction.timeRange.end {
            layer.setOpacity(0, at: end)
        }
        instruction.layerInstructions = [layer]
        layout.instructions = [instruction]
        return layout
    }

    static func export(_ clips: [Clip], to url: URL, videos: [VideoPart] = [], encoder: URL = MP3.executable) async throws {
        let movie = url.pathExtension == "mp4"
        if movie && videos.isEmpty { throw RecordingError.noVideo }
        let asset = try await mix(clips, videos: videos)
        let fm = FileManager.default
        let temporary = url.deletingLastPathComponent().appending(path: "." + UUID().uuidString + "." + url.pathExtension)
        defer { try? fm.removeItem(at: temporary) }
        if url.pathExtension == "mp3" {
            try await MP3.encode(asset, to: temporary, encoder: encoder)
        } else {
            let preset = movie ? AVAssetExportPreset1920x1080 : AVAssetExportPresetAppleM4A
            guard let session = AVAssetExportSession(asset: asset, presetName: preset)
            else { throw RecordingError.format }
            if movie { session.videoComposition = try await videoLayout(asset) }
            try await session.export(to: temporary, as: movie ? .mp4 : .m4a)
        }
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: url)
        }
    }
}
