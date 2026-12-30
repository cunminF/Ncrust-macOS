import Darwin
import Foundation

struct DownloadFailure: Error {
    let kind: DownloadErrorKind
    let detail: String?
}

enum DownloadStorage {
    static func fileSize(of url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return 0
        }
        return size.int64Value
    }

    static func uriReadable(_ url: URL?) -> Bool {
        guard let url, url.isFileURL else { return false }
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        return exists && !isDir.boolValue && FileManager.default.isReadableFile(atPath: url.path)
    }

    static func writeToTarget(
        partFile: URL,
        desiredName: String,
        ext: String,
        songId: Int64,
        targetDir: URL,
        targetTreePath: String?,
        existingSameSongEntry: DownloadedEntry?,
        otherEntries: [DownloadedEntry]
    ) throws -> (url: URL, fileName: String, sizeBytes: Int64) {
        let fm = FileManager.default
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true, attributes: nil)

        if let existing = existingSameSongEntry,
           existing.tree == targetTreePath,
           let existingURL = existing.localFileURL,
           uriReadable(existingURL) {
            try atomicInstall(partFile: partFile, destination: existingURL, ext: ext)
            return (existingURL, existing.fileName, fileSize(of: existingURL))
        }

        var usedLower = Set(otherEntries.map { $0.fileName.lowercased() })
        for name in (try? fm.contentsOfDirectory(atPath: targetDir.path)) ?? [] where !name.hasPrefix(".ncrust_tmp_") {
            usedLower.insert(name.lowercased())
        }
        let finalName = DownloadFormatVerifier.resolveNonConflictingName(
            candidate: desiredName,
            ext: ext,
            songId: songId,
            usedNamesLower: usedLower
        )
        let targetURL = targetDir.appendingPathComponent(finalName)
        try atomicInstall(partFile: partFile, destination: targetURL, ext: ext)
        return (targetURL, finalName, fileSize(of: targetURL))
    }

    private static func atomicInstall(partFile: URL, destination: URL, ext: String) throws {
        let fm = FileManager.default
        let partSize = fileSize(of: partFile)
        let tempURL = destination.deletingLastPathComponent()
            .appendingPathComponent(".ncrust_tmp_\(UUID().uuidString).\(ext)")
        try fm.copyItem(at: partFile, to: tempURL)
        defer { try? fm.removeItem(at: tempURL) }

        guard partSize > 0, fileSize(of: tempURL) == partSize else {
            throw DownloadFailure(kind: .writeFailed, detail: "short write to target")
        }

        let srcPath = (tempURL.path as NSString).fileSystemRepresentation
        let dstPath = (destination.path as NSString).fileSystemRepresentation
        if Darwin.rename(srcPath, dstPath) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
        }
    }
}
