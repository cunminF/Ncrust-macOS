import Foundation
import NcrustNetwork

/// 歌单 pending 命令与写前快照备份的磁盘存储。
/// 显式 JSON 键与安卓 PlaylistManager.persist / backup 对齐，绝不写入 Cookie；文件权限 0600。
public struct PlaylistFileStore: Sendable {
    public let baseDirectory: URL

    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
    }

    public var pendingDirectory: URL {
        baseDirectory.appendingPathComponent("playlist_pending", isDirectory: true)
    }

    public var backupsDirectory: URL {
        baseDirectory.appendingPathComponent("playlist-backups", isDirectory: true)
    }

    public func pendingFileURL(uid: Int64) -> URL {
        pendingDirectory.appendingPathComponent("playlist_pending_\(uid).json")
    }

    /// 写前落盘 pending 命令并做 fsync 与重读比对；任何一步失败都会抛错，调用方因此不会发出写请求。
    public func persistPending(uid: Int64, command: PlaylistCommand) throws {
        guard uid > 0 else { throw PlaylistRequestError(problem: .invalid) }
        AppPaths.ensureDirectory(pendingDirectory, mode: 0o700)
        let object: [String: Any] = [
            "action": command.action.rawValue,
            "id": NSNumber(value: command.playlistId),
            "songs": command.songIds.map { NSNumber(value: $0) },
            "name": command.draft.map { $0.name as Any } ?? NSNull(),
            "description": command.draft.map { $0.description as Any } ?? NSNull(),
            "privacy": command.draft.map { NSNumber(value: $0.privacy) as Any } ?? NSNull()
        ]
        guard JSONSerialization.isValidJSONObject(object) else {
            throw PlaylistRequestError(problem: .invalid)
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let url = pendingFileURL(uid: uid)
        try writeAndVerify(data: data, expectedObject: object, to: url)
    }

    public func restorePending(uid: Int64) -> PlaylistCommand? {
        guard uid > 0, let data = try? Data(contentsOf: pendingFileURL(uid: uid)),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let actionStr = root["action"] as? String,
              let action = PlaylistAction(rawValue: actionStr) else {
            return nil
        }
        let id = plInt64(root["id"], fallback: 0)
        var songIds: [Int64] = []
        if let arr = root["songs"] as? [Any] {
            for entry in arr {
                let v = plInt64(entry, fallback: 0)
                guard v > 0 else { return nil }
                songIds.append(v)
            }
        }
        var draft: PlaylistDraft?
        if let nameVal = root["name"], !(nameVal is NSNull) {
            guard let name = nameVal as? String else { return nil }
            draft = PlaylistDraft(
                name: name,
                description: plString(root["description"]) ?? "",
                privacy: plInt(root["privacy"], fallback: -1)
            )
        }
        return PlaylistCommand(action: action, playlistId: id, draft: draft, songIds: songIds)
    }

    public func clearPending(uid: Int64) {
        guard uid > 0 else { return }
        try? FileManager.default.removeItem(at: pendingFileURL(uid: uid))
    }

    /// 删除或整表排序前备份名称、简介、可见性与全部曲目 ID；落盘 fsync 并重读比对后才算成功。
    @discardableResult
    public func backup(uid: Int64, snapshot: PlaylistSnapshot) throws -> URL {
        guard uid > 0, snapshot.info.id > 0, snapshot.idsComplete else {
            throw PlaylistRequestError(problem: .incomplete)
        }
        AppPaths.ensureDirectory(backupsDirectory, mode: 0o700)
        let timestampMs = Int64(Date().timeIntervalSince1970 * 1000)
        let suffix = String(UUID().uuidString.prefix(8))
        let fileURL = backupsDirectory.appendingPathComponent("\(snapshot.info.id)-\(timestampMs)-\(suffix).json")
        let object: [String: Any] = [
            "version": NSNumber(value: 1),
            "owner": NSNumber(value: uid),
            "id": NSNumber(value: snapshot.info.id),
            "name": snapshot.info.name,
            "description": snapshot.description,
            "privacy": NSNumber(value: snapshot.info.privacy),
            "tracks": snapshot.trackIds.map { NSNumber(value: $0) }
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try writeAndVerify(data: data, expectedObject: object, to: fileURL)
        return fileURL
    }

    private func writeAndVerify(data: Data, expectedObject: [String: Any], to url: URL) throws {
        do {
            try data.write(to: url, options: .atomic)
            if let handle = try? FileHandle(forWritingTo: url) {
                try handle.synchronize()
                try? handle.close()
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let reread = try Data(contentsOf: url)
            guard !reread.isEmpty,
                  let parsed = (try? JSONSerialization.jsonObject(with: reread)) as? [String: Any],
                  NSDictionary(dictionary: parsed).isEqual(to: expectedObject) else {
                throw PlaylistRequestError(problem: .network)
            }
        } catch let error as PlaylistRequestError {
            throw error
        } catch {
            throw PlaylistRequestError(problem: .network)
        }
    }
}
