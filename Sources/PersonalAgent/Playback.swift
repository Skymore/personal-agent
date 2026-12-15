import AVFoundation

enum Playback {
    static func mix(_ clips: [Clip], videos: [VideoPart] = []) async throws -> AVMutableComposition {
        guard !clips.isEmpty else { throw RecordingError.empty }
        let result = AVMutableComposition()
        for source in Track.allCases {
            let parts = clips.filter { $0.track == source }.sorted { $0.time < $1.time }
            guard !parts.isEmpty, let track = result.addMutableTrack(withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            var end = CMTime.zero
            for clip in parts {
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
            for part in videos {
                let file = AVURLAsset(url: part.url)
                guard let source = try await file.loadTracks(withMediaType: .video).first else {
                    throw RecordingError.format
                }
                let range = try await source.load(.timeRange)
                let at = max(end, CMTime(seconds: part.time, preferredTimescale: 1000))
                try video.insertTimeRange(range, of: source, at: at)
                end = at + range.duration
            }
        }
        return result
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
            try await session.export(to: temporary, as: movie ? .mp4 : .m4a)
        }
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: url)
        }
    }
}
