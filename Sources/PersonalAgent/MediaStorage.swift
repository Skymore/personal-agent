import Foundation

struct MediaBatch: Identifiable {
    let id: UUID
    let created: Date
    let files: [URL]
    let bytes: Int64

    static func scan(_ meetings: [Meeting], library: Library) async throws -> [MediaBatch] {
        let fm = FileManager.default
        return try meetings.filter { $0.finished && $0.mediaRemovedAt == nil }.map { meeting in
            let urls = try fm.contentsOfDirectory(at: library.folder(meeting.id), includingPropertiesForKeys:
                [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
            var files: [URL] = []
            var total: Int64 = 0
            for url in urls where Clip(url: url) != nil || VideoPart(url: url) != nil {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true && values.isSymbolicLink != true else { continue }
                files.append(url)
                total += Int64(values.fileSize ?? 0)
            }
            return MediaBatch(id: meeting.id, created: meeting.created, files: files, bytes: total)
        }.filter { $0.bytes > 0 }.sorted { $0.created < $1.created }
    }

    static func excess(_ batches: [MediaBatch], limit: Int64) -> [MediaBatch] {
        guard limit > 0 else { return [] }
        var total = batches.reduce(Int64(0)) { $0 + $1.bytes }
        var result: [MediaBatch] = []
        for batch in batches {
            if total <= limit { break }
            result.append(batch)
            total -= batch.bytes
        }
        return result
    }

    func removeFiles() async throws {
        for file in files { try FileManager.default.removeItem(at: file) }
    }
}

extension Library {
    func discard(_ id: UUID) throws {
        let fm = FileManager.default
        let directory = folder(id)
        var trashed: NSURL?
        if fm.fileExists(atPath: directory.path) {
            try fm.trashItem(at: directory, resultingItemURL: &trashed)
        }
        do {
            try catalog.remove(id)
        } catch {
            if let trashed { try fm.moveItem(at: trashed as URL, to: directory) }
            throw error
        }
    }
}
