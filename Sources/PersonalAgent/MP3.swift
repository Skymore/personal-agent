import AVFoundation

enum MP3 {
    static var executable: URL {
        Bundle.main.executableURL!.deletingLastPathComponent().appending(path: "lame")
    }

    // Feed the mixed timeline to LAME in small buffers; even long recordings
    // need no intermediate uncompressed audio file.
    static func encode(_ playback: Playback, to destination: URL, encoder: URL = executable) async throws {
        let asset = playback.asset
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.audioMix = playback.audioMix()
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? RecordingError.format }
        let task = Process()
        let pipe = Pipe()
        task.executableURL = encoder
        task.arguments = ["--silent", "-r", "--signed", "--little-endian", "--bitwidth", "16",
                          "-s", "16", "-m", "m", "-b", "64", "-", destination.path]
        task.standardInput = pipe
        task.standardError = FileHandle.nullDevice
        try task.run()
        do {
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let block = sample.dataBuffer else { throw RecordingError.format }
                var data = Data(count: block.dataLength)
                let status = data.withUnsafeMutableBytes { bytes in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
                }
                guard status == noErr else { throw RecordingError.format }
                try pipe.fileHandleForWriting.write(contentsOf: data)
            }
            try pipe.fileHandleForWriting.close()
            task.waitUntilExit()
            guard task.terminationStatus == 0, reader.status == .completed else {
                throw reader.error ?? RecordingError.format
            }
        } catch {
            reader.cancelReading()
            try? pipe.fileHandleForWriting.close()
            if task.isRunning { task.terminate() }
            throw error
        }
    }
}
