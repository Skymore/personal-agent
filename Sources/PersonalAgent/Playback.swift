import AVFoundation

enum Playback {
    static func mix(_ clips: [Clip]) async throws -> AVMutableComposition {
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
        return result
    }

    static func export(_ clips: [Clip], to url: URL) async throws {
        let asset = try await mix(clips)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A)
        else { throw RecordingError.format }
        try await session.export(to: url, as: .m4a)
    }
}
