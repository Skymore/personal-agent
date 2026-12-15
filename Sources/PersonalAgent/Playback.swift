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
    let dualAudio: Bool

    static func load(_ id: UUID, library: Library) async throws -> PlaybackFiles {
        try Task.checkCancellation()
        let files = try library.mediaFiles(id)
        try Task.checkCancellation()
        let clips = files.compactMap(Clip.init(url:))
        return PlaybackFiles(clips: clips,
                             videos: files.compactMap(VideoPart.init(url:)).sorted { $0.time < $1.time },
                             dualAudio: clips.contains { $0.track != clips.first?.track })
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

// Keep the asset alive until its track is inserted. AVAssetTrack holds a weak reference.
private struct AudioSource {
    let asset: AVURLAsset
    let track: AVAssetTrack
    let range: CMTimeRange
    let frame: Int64

    static func load(_ clips: ArraySlice<Clip>) async -> [AudioSource] {
        await withTaskGroup(of: AudioSource?.self) { group in
            for clip in clips {
                group.addTask {
                    guard (try? clip.storedFrames()) != nil else { return nil }
                    let file = AVURLAsset(url: clip.url)
                    guard let track = try? await file.loadTracks(withMediaType: .audio).first,
                          let range = try? await track.load(.timeRange), range.duration > .zero else { return nil }
                    return AudioSource(asset: file, track: track, range: range, frame: clip.frame)
                }
            }
            var ready: [AudioSource] = []
            for await source in group {
                if let source { ready.append(source) }
            }
            return ready.sorted { $0.frame < $1.frame }
        }
    }
}

struct Playback {
    let asset = AVMutableComposition()
    private(set) var layout: AVVideoComposition?
    private(set) var skipped = 0
    private var audio: [Track: AVMutableCompositionTrack] = [:]

    var dualAudio: Bool { audio.count == 2 }

    func audioMix(solo: Track? = nil) -> AVAudioMix? {
        guard dualAudio else { return nil }
        let mix = AVMutableAudioMix()
        // Leave headroom for simultaneous full-scale speakers. Solo uses the original level.
        mix.inputParameters = audio.map { source, track in
            let input = AVMutableAudioMixInputParameters(track: track)
            input.setVolume(solo == nil ? 0.5 : (source == solo ? 1 : 0), at: .zero)
            return input
        }
        return mix
    }

    @MainActor
    func item(solo: Track? = nil) -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        item.videoComposition = layout
        item.audioMix = audioMix(solo: solo)
        return item
    }

    static func mix(_ clips: [Clip], videos: [VideoPart] = [], duration: Double = 0) async throws -> Playback {
        guard !clips.isEmpty || !videos.isEmpty else { throw RecordingError.empty }
        var playback = Playback()
        let result = playback.asset
        var longest: AVMutableCompositionTrack?
        var audioEnd = CMTime.zero
        for source in Track.allCases {
            let parts = clips.filter { $0.track == source }.sorted { $0.time < $1.time }
            guard !parts.isEmpty, let track = result.addMutableTrack(withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            var end = CMTime.zero
            // Open a bounded batch concurrently, then mutate the composition in capture order.
            let batchSize = 32
            for i in stride(from: 0, to: parts.count, by: batchSize) {
                try Task.checkCancellation()
                let batch = parts[i...].prefix(batchSize)
                let ready = await AudioSource.load(batch)
                try Task.checkCancellation()
                playback.skipped += batch.count - ready.count
                for part in ready {
                    let at = max(end, CMTime(value: part.frame, timescale: 16000))
                    try track.insertTimeRange(part.range, of: part.track, at: at)
                    end = at + part.range.duration
                }
            }
            if end == .zero { result.removeTrack(track); continue }
            playback.audio[source] = track
            if end > audioEnd { longest = track; audioEnd = end }
        }
        guard longest != nil || !videos.isEmpty else { throw RecordingError.unreadableMedia }

        // AVFoundation drops a trailing empty time range. Anchor it with one silent sample.
        let target = CMTime(value: Int64((duration * 16000).rounded()), timescale: 16000)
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
        guard !videos.isEmpty else { return playback }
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
                playback.skipped += 1
                continue
            }
            // Container time rounding can make a clip run past the next capture timestamp.
            // Trim that tail instead of pushing every following frame later.
            let at = CMTime(value: part.milliseconds, timescale: 1000)
            if at < end { video.removeTimeRange(CMTimeRange(start: at, end: end)) }
            try video.insertTimeRange(range, of: source, at: at)
            canvas.width = max(canvas.width, size.width)
            canvas.height = max(canvas.height, size.height)
            frames.append((at, size))
            end = at + range.duration
        }
        if frames.isEmpty {
            guard longest != nil else { throw RecordingError.unreadableMedia }
            result.removeTrack(video)
            return playback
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
        playback.layout = layout
        return playback
    }

    static func export(_ clips: [Clip], to url: URL, videos: [VideoPart] = [],
                       duration: Double = 0, encoder: URL = MP3.executable) async throws {
        let movie = url.pathExtension.lowercased() == "mp4"
        if movie && videos.isEmpty { throw RecordingError.noVideo }
        let playback = try await mix(clips, videos: videos, duration: duration)
        guard playback.skipped == 0 else { throw RecordingError.incompleteExport }
        let fm = FileManager.default
        let temporary = url.deletingLastPathComponent().appending(path: "." + UUID().uuidString + "." + url.pathExtension)
        defer { try? fm.removeItem(at: temporary) }
        if url.pathExtension.lowercased() == "mp3" {
            try await MP3.encode(playback, to: temporary, encoder: encoder)
        } else {
            let preset = movie ? AVAssetExportPreset1920x1080 : AVAssetExportPresetAppleM4A
            guard let session = AVAssetExportSession(asset: playback.asset, presetName: preset)
            else { throw RecordingError.format }
            session.audioMix = playback.audioMix()
            if movie { session.videoComposition = playback.layout }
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
