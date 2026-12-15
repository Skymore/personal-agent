import AVFoundation

extension Library {
    func export(_ meeting: Meeting, to url: URL) async throws {
        try Task.checkCancellation()
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "mp3", "m4a", "mp4":
            let files = try mediaFiles(meeting.id)
            let videos = ext == "mp4" ? files.compactMap(VideoPart.init(url:)) : []
            try await Playback.export(files.compactMap(Clip.init(url:)), to: url, videos: videos, duration: meeting.duration)
        case "md", "srt", "vtt":
            let content = ext == "md" ? meeting.markdown() : meeting.subtitles(vtt: ext == "vtt")
            try Task.checkCancellation()
            try content.write(to: url, atomically: true, encoding: .utf8)
        default: throw RecordingError.format
        }
    }
}

struct PlaybackFiles {
    let clips: [Clip]
    let videos: [VideoPart]

    static func load(_ id: UUID, library: Library) async throws -> PlaybackFiles {
        try Task.checkCancellation()
        let files = try library.mediaFiles(id)
        try Task.checkCancellation()
        return PlaybackFiles(clips: files.compactMap(Clip.init(url:)),
                             videos: files.compactMap(VideoPart.init(url:)).sorted { $0.time < $1.time })
    }

    func recoveredVideoEnd() async throws -> Double? {
        for part in videos.reversed() {
            try Task.checkCancellation()
            if let duration = try? await AVURLAsset(url: part.url).load(.duration),
               duration.isNumeric, duration > .zero { return part.time + duration.seconds }
        }
        return nil
    }

    static let textFormats = ["md", "srt", "vtt"]
    var playable: Bool { !clips.isEmpty || !videos.isEmpty }

    var formats: [String] {
        var formats = Self.textFormats
        if !clips.isEmpty { formats += ["m4a", "mp3"] }
        if !videos.isEmpty { formats.append("mp4") }
        return formats
    }
}

extension VideoPart {
    func poster() async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.maximumSize = CGSize(width: 800, height: 450)
        generator.appliesPreferredTrackTransform = true
        return try await generator.image(at: .zero).image
    }
}

enum Playback {
    @MainActor
    static func item(for files: PlaybackFiles, duration: Double) async throws -> (AVPlayerItem, Int) {
        try Task.checkCancellation()
        let (asset, layout, skipped) = try await mix(files.clips, videos: files.videos, duration: duration)
        let item = AVPlayerItem(asset: asset)
        item.videoComposition = layout
        return (item, skipped)
    }

    static func mix(_ clips: [Clip], videos: [VideoPart] = [], duration: Double = 0) async throws
        -> (asset: AVMutableComposition, layout: AVVideoComposition?, skipped: Int) {
        guard !clips.isEmpty || !videos.isEmpty else { throw RecordingError.empty }
        let result = AVMutableComposition()
        var skipped = 0
        var longest: AVMutableCompositionTrack?
        var audioEnd = CMTime.zero
        for source in Track.allCases {
            let parts = clips.filter { $0.track == source }.sorted { $0.time < $1.time }
            guard !parts.isEmpty, let track = result.addMutableTrack(withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            var end = CMTime.zero
            for clip in parts {
                try Task.checkCancellation()
                let file = AVURLAsset(url: clip.url)
                // Place each readable segment by its capture time, leaving gaps on this track only.
                guard let audio = try? await file.loadTracks(withMediaType: .audio).first,
                      let range = try? await audio.load(.timeRange), range.duration > .zero else {
                    try Task.checkCancellation()
                    skipped += 1
                    continue
                }
                let at = max(end, CMTime(seconds: clip.time, preferredTimescale: 16000))
                try track.insertTimeRange(range, of: audio, at: at)
                end = at + range.duration
            }
            if end == .zero { result.removeTrack(track) }
            if end > audioEnd { longest = track; audioEnd = end }
        }
        guard longest != nil || !videos.isEmpty else { throw RecordingError.unreadableMedia }

        // AVFoundation drops a trailing empty time range. Anchor it with one silent sample.
        let target = CMTime(seconds: duration, preferredTimescale: 16000)
        if target > audioEnd {
            // A screen recording can survive an interruption before either WAV was closed.
            guard let destination = longest ?? result.addMutableTrack(withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { throw RecordingError.format }
            let url = FileManager.default.temporaryDirectory.appending(path: "PersonalAgent-silence-16k.wav")
            if !FileManager.default.fileExists(atPath: url.path) {
                try AudioChunk.wav(Array(repeating: 0, count: 160)).write(to: url, options: .atomic)
            }
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw RecordingError.format }
            let frame = CMTime(value: 1, timescale: 16000)
            try destination.insertTimeRange(CMTimeRange(start: .zero, duration: frame), of: track, at: target - frame)
        }
        guard !videos.isEmpty else { return (result, nil, skipped) }
        guard let video = result.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw RecordingError.video }
        var frames: [(time: CMTime, size: CGSize)] = []
        var canvas = CGSize.zero
        var end = CMTime.zero
        for part in videos.sorted(by: { $0.time < $1.time }) {
            try Task.checkCancellation()
            let file = AVURLAsset(url: part.url)
            guard let source = try? await file.loadTracks(withMediaType: .video).first,
                  let range = try? await source.load(.timeRange), range.duration > .zero,
                  let size = try? await source.load(.naturalSize), size.width > 0, size.height > 0 else {
                try Task.checkCancellation()
                skipped += 1
                continue
            }
            let at = max(end, CMTime(seconds: part.time, preferredTimescale: 1000))
            try video.insertTimeRange(range, of: source, at: at)
            canvas.width = max(canvas.width, size.width)
            canvas.height = max(canvas.height, size.height)
            frames.append((at, size))
            end = at + range.duration
        }
        if frames.isEmpty {
            guard longest != nil else { throw RecordingError.unreadableMedia }
            result.removeTrack(video)
            return (result, nil, skipped)
        }
        // AVFoundation otherwise stops rendering when the final screen clip ends.
        let total = try await result.load(.duration)
        if total > end { video.insertEmptyTimeRange(CMTimeRange(start: end, end: total)) }
        let layout = AVMutableVideoComposition()
        layout.renderSize = canvas
        layout.frameDuration = CMTime(value: 1, timescale: 15)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: total)
        instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: video)
        for (time, size) in frames {
            let scale = min(canvas.width / size.width, canvas.height / size.height)
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                              tx: (canvas.width - size.width * scale) / 2,
                                              ty: (canvas.height - size.height * scale) / 2)
            layer.setTransform(transform, at: time)
        }
        // An empty range can hold the previous frame, including after screen capture stops.
        let segments = try await video.load(.segments)
        for segment in segments {
            layer.setOpacity(segment.isEmpty ? 0 : 1, at: segment.timeMapping.target.start)
        }
        if let end = segments.last?.timeMapping.target.end, end < instruction.timeRange.end {
            layer.setOpacity(0, at: end)
        }
        instruction.layerInstructions = [layer]
        layout.instructions = [instruction]
        return (result, layout, skipped)
    }

    static func export(_ clips: [Clip], to url: URL, videos: [VideoPart] = [],
                       duration: Double = 0, encoder: URL = MP3.executable) async throws {
        let movie = url.pathExtension.lowercased() == "mp4"
        if movie && videos.isEmpty { throw RecordingError.noVideo }
        let (asset, layout, skipped) = try await mix(clips, videos: videos, duration: duration)
        guard skipped == 0 else { throw RecordingError.incompleteExport }
        let fm = FileManager.default
        let temporary = url.deletingLastPathComponent().appending(path: "." + UUID().uuidString + "." + url.pathExtension)
        defer { try? fm.removeItem(at: temporary) }
        if url.pathExtension.lowercased() == "mp3" {
            try await MP3.encode(asset, to: temporary, encoder: encoder)
        } else {
            let preset = movie ? AVAssetExportPreset1920x1080 : AVAssetExportPresetAppleM4A
            guard let session = AVAssetExportSession(asset: asset, presetName: preset)
            else { throw RecordingError.format }
            if movie { session.videoComposition = layout }
            try await session.export(to: temporary, as: movie ? .mp4 : .m4a)
        }
        try Task.checkCancellation()
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: url)
        }
    }
}
