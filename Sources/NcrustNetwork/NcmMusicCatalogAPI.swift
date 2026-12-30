import Foundation
import NcrustCrypto
import NcrustCore

public enum SongJSONParser {
    public static func parsePrivilege(_ dict: [String: Any]) -> SongPrivilege {
        SongPrivilege(
            st: jInt(dict["st"], default: 0),
            pl: jInt64(dict["pl"]),
            fee: jInt(dict["fee"])
        )
    }

    public static func privilegesById(_ array: Any?) -> [Int64: SongPrivilege] {
        guard let list = array as? [[String: Any]] else { return [:] }
        var result: [Int64: SongPrivilege] = [:]
        for item in list {
            let id = jInt64(item["id"], default: 0) ?? 0
            if id > 0 {
                result[id] = parsePrivilege(item)
            }
        }
        return result
    }

    public static func parseTrack(_ dict: [String: Any], privilege: SongPrivilege? = nil) -> Song {
        let id = jInt64(dict["id"], default: 0) ?? 0
        let name = jString(dict["name"]) ?? ""

        let arArray = (dict["ar"] as? [[String: Any]]) ?? (dict["artists"] as? [[String: Any]])
        let artists: [ArtistItem]? = arArray.map { arr in
            arr.map { a in
                let aid = jInt64(a["id"])
                return ArtistItem(id: (aid ?? 0) != 0 ? aid : nil, name: jString(a["name"]) ?? "")
            }
        }

        let alDict = (dict["al"] as? [String: Any]) ?? (dict["album"] as? [String: Any])
        let album: AlbumItem? = alDict.map { al in
            let alid = jInt64(al["id"])
            return AlbumItem(
                id: (alid ?? 0) != 0 ? alid : nil,
                name: jString(al["name"]),
                picUrl: jString(al["picUrl"])
            )
        }

        let duration = jInt64(dict["dt"]) ?? jInt64(dict["duration"]) ?? 0
        let trackNumber = jInt(dict["no"])

        return Song(
            id: id,
            name: name,
            artists: artists,
            album: album,
            durationMs: duration,
            privilege: privilege,
            trackNumber: trackNumber
        )
    }
}

public struct SearchResultBundle: Equatable {
    public var songs: [Song]
    public var albums: [AlbumSummary]
    public var artists: [ArtistSummary]
    public var playlists: [PlaylistSummary]

    public init(songs: [Song] = [], albums: [AlbumSummary] = [], artists: [ArtistSummary] = [], playlists: [PlaylistSummary] = []) {
        self.songs = songs
        self.albums = albums
        self.artists = artists
        self.playlists = playlists
    }
}

public struct AlbumDetailData: Equatable {
    public var id: Int64
    public var name: String
    public var coverUrl: String?
    public var description: String
    public var publishTime: Int64?
    public var artistName: String
    public var artistId: Int64?
    public var songs: [Song]
}

public struct ArtistDetailData: Equatable {
    public var artist: ArtistSummary
    public var hotSongs: [Song]
    public var albums: [AlbumSummary]
}

public struct PlaylistDetailData: Equatable {
    public var id: Int64
    public var name: String
    public var coverUrl: String
    public var description: String
    public var creatorName: String
    public var creatorUserId: Int64
    public var trackCount: Int
    public var declaredTrackIds: [Int64]
    public var songs: [Song]
    public var isCompleteIDSnapshot: Bool
    public var isTrackMetadataComplete: Bool
    public var specialType: Int = 0
    public var subscribed: Bool = false
    public var privacy: Int = 0
}

public struct SongURLResult: Equatable {
    public var url: String?
    public var actualLevel: String?
    public var requestedLevel: String
    public var item: PlaybackItem?
    public var privilege: SongPrivilege?
    public var isLocal: Bool
    public var localFileURL: URL?

    public var isTrial: Bool { item?.freeTrialInfo != nil }

    public var remoteURL: URL? {
        guard let url, !url.isEmpty, url != "null" else { return nil }
        return URL(string: url)
    }

    public var preferredAVPlayerURL: URL? {
        if let localFileURL { return localFileURL }
        if let local = localPathURL { return local }
        return remoteURL
    }

    private var localPathURL: URL? {
        guard isLocal, let url else { return nil }
        if url.hasPrefix("file://") { return URL(string: url) }
        if url.hasPrefix("/") { return URL(fileURLWithPath: url) }
        return nil
    }
}

public enum LikedIDsResult: Equatable {
    case success([Int64])
    case failure(String)
}

extension NcmAPIClient {
    // MARK: - 搜索

    public func search(keyword: String, type: Int = 1, limit: Int = 30) async throws -> SearchResultBundle {
        let response = try await restPostForm(
            path: "/api/cloudsearch/pc",
            fields: [("s", keyword), ("type", String(type)), ("limit", String(limit))]
        )
        guard response.isSuccess else {
            throw NcmAPIError.httpStatus(response.statusCode, "搜索失败")
        }
        let root = try NcmTransport.jsonObject(response.data)
        let code = jInt(root["code"], default: 200) ?? 200
        guard code == 200 else { throw NcmAPIError.businessCode(code, "搜索") }

        let result = root["result"] as? [String: Any] ?? [:]
        let songs = (result["songs"] as? [[String: Any]] ?? []).map { SongJSONParser.parseTrack($0) }
        let albums = (result["albums"] as? [[String: Any]] ?? []).map { a -> AlbumSummary in
            let artist = a["artist"] as? [String: Any]
            return AlbumSummary(
                id: jInt64(a["id"], default: 0) ?? 0,
                name: jString(a["name"]) ?? "",
                picUrl: jString(a["picUrl"]),
                artistName: jString(artist?["name"]),
                artistId: jInt64(artist?["id"]),
                publishTime: jInt64(a["publishTime"]),
                size: jInt(a["size"])
            )
        }
        let artists = (result["artists"] as? [[String: Any]] ?? []).map { a in
            ArtistSummary(
                id: jInt64(a["id"], default: 0) ?? 0,
                name: jString(a["name"]) ?? "",
                picUrl: jString(a["picUrl"]),
                albumSize: jInt(a["albumSize"]),
                musicSize: jInt(a["musicSize"])
            )
        }
        let playlists = (result["playlists"] as? [[String: Any]] ?? []).map { p in
            let creator = p["creator"] as? [String: Any]
            return PlaylistSummary(
                id: jInt64(p["id"], default: 0) ?? 0,
                name: jString(p["name"]) ?? "",
                coverUrl: jString(p["coverImgUrl"]) ?? "",
                trackCount: jInt(p["trackCount"], default: 0) ?? 0,
                creatorName: jString(creator?["nickname"])
            )
        }
        return SearchResultBundle(songs: songs, albums: albums, artists: artists, playlists: playlists)
    }

    // MARK: - 歌曲详情与歌词

    public func getSongsByIds(_ ids: [Int64]) async throws -> [Song] {
        guard !ids.isEmpty else { return [] }
        var all: [Song] = []
        let chunks = stride(from: 0, to: ids.count, by: 500).map {
            Array(ids[$0..<min($0 + 500, ids.count)])
        }
        for batch in chunks {
            let fetched = await fetchSongDetailsBatch(batch, credential: cookieSession.cookie)
            all.append(contentsOf: fetched)
        }
        return all
    }

    func fetchSongDetailsBatch(_ ids: [Int64], credential: String?) async -> [Song] {
        guard !ids.isEmpty else { return [] }
        let cJSON = OrderedJSON.array(ids.map { .object([("id", .int64($0))]) }).toJSONString()
        let identityCookie = ClientIdentity.withIdentity(userCookie: credential, deviceId: cookieSession.deviceId)

        for attempt in 0..<2 {
            do {
                let response = try await eapiPost(
                    path: "/eapi/v3/song/detail",
                    fields: [("c", cJSON)],
                    cookieOverride: identityCookie
                )
                guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "song/detail") }
                let root = try NcmTransport.jsonObject(response.data)
                if credential == cookieSession.cookie, jInt(root["code"], default: -1) == 301 {
                    _ = reportApiCode(301)
                }
                guard let songs = root["songs"] as? [[String: Any]] else {
                    throw NcmAPIError.invalidResponse("song/detail 缺少 songs")
                }
                let privs = SongJSONParser.privilegesById(root["privileges"])
                return songs.map { s in
                    let sid = jInt64(s["id"], default: 0) ?? 0
                    return SongJSONParser.parseTrack(s, privilege: privs[sid])
                }
            } catch {
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
        }
        return []
    }

    public func getLyric(songId: Int64) async throws -> (lrc: String, tlyric: String) {
        let response = try await restPostForm(
            path: "/api/song/lyric",
            fields: [
                ("id", String(songId)),
                ("cp", "false"),
                ("tv", "-1"),
                ("lv", "-1"),
                ("rv", "0"),
                ("kv", "0"),
                ("yv", "0"),
                ("ytv", "0"),
                ("yrv", "0")
            ]
        )
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "歌词") }
        let root = try NcmTransport.jsonObject(response.data)
        let lrcObj = root["lrc"] as? [String: Any]
        let tObj = root["tlyric"] as? [String: Any]
        return (jString(lrcObj?["lyric"]) ?? "", jString(tObj?["lyric"]) ?? "")
    }

    // MARK: - 专辑与艺人

    public func getAlbumDetail(id: Int64) async throws -> AlbumDetailData {
        let response = try await restGet(pathAndQuery: "/api/v1/album/\(id)")
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "专辑详情") }
        let root = try NcmTransport.jsonObject(response.data)
        guard let album = root["album"] as? [String: Any] else {
            throw NcmAPIError.invalidResponse("专辑详情缺少 album")
        }
        let picUrl = jString(album["picUrl"])
        let albumName = jString(album["name"])
        let songs = (root["songs"] as? [[String: Any]] ?? []).map { s -> Song in
            var song = SongJSONParser.parseTrack(s)
            if song.album?.picUrl == nil {
                song.album = AlbumItem(id: song.album?.id ?? id, name: song.album?.name ?? albumName, picUrl: picUrl)
            }
            return song
        }
        let artist = album["artist"] as? [String: Any]
        return AlbumDetailData(
            id: id,
            name: albumName ?? "",
            coverUrl: picUrl,
            description: jString(album["description"]) ?? "",
            publishTime: jInt64(album["publishTime"]),
            artistName: jString(artist?["name"]) ?? "",
            artistId: jInt64(artist?["id"]),
            songs: songs
        )
    }

    /// 对齐 Android `ArtistDetailScreen`：`api/artist/detail/{id}` 已 404，实际用 `api/artist/albums/{id}`
    /// 拿 artist 与专辑列表，再用艺人名搜索（type=1）并按歌手名过滤出热门歌曲。
    public func getArtistDetail(id: Int64) async throws -> ArtistDetailData {
        let albums = try await getArtistAlbums(id: id, limit: 50, offset: 0)
        let response = try await restGet(pathAndQuery: "/api/artist/albums/\(id)?limit=50&offset=0")
        let root = (try? NcmTransport.jsonObject(response.data)) ?? [:]
        let artistDict = root["artist"] as? [String: Any] ?? [:]
        let artistName = jString(artistDict["name"]) ?? ""
        let artist = ArtistSummary(
            id: jInt64(artistDict["id"], default: id) ?? id,
            name: artistName,
            picUrl: jString(artistDict["picUrl"]) ?? jString(artistDict["cover"]),
            albumSize: jInt(artistDict["albumSize"]),
            musicSize: jInt(artistDict["musicSize"])
        )

        var hotSongs: [Song] = []
        if !artistName.isEmpty, let searchResult = try? await search(keyword: artistName, type: 1, limit: 30) {
            hotSongs = searchResult.songs.filter { song in
                (song.artists ?? []).contains { $0.name == artistName }
            }
        }
        return ArtistDetailData(artist: artist, hotSongs: hotSongs, albums: albums)
    }

    public func getArtistAlbums(id: Int64, limit: Int = 50, offset: Int = 0) async throws -> [AlbumSummary] {
        let response = try await restGet(pathAndQuery: "/api/artist/albums/\(id)?limit=\(limit)&offset=\(offset)")
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "艺人专辑") }
        let root = try NcmTransport.jsonObject(response.data)
        let list = (root["hotAlbums"] as? [[String: Any]]) ?? []
        return list.map { a in
            let artist = a["artist"] as? [String: Any]
            return AlbumSummary(
                id: jInt64(a["id"], default: 0) ?? 0,
                name: jString(a["name"]) ?? "",
                picUrl: jString(a["picUrl"]),
                artistName: jString(artist?["name"]),
                artistId: jInt64(artist?["id"]),
                publishTime: jInt64(a["publishTime"]),
                size: jInt(a["size"])
            )
        }
    }

    // MARK: - 用户歌单与收藏

    func userPlaylistsRawArray(uid: Int64, limit: Int, offset: Int) async throws -> ([[String: Any]], Bool, Int) {
        let response = try await eapiPost(
            path: "/eapi/user/playlist",
            fields: [
                ("uid", String(uid)),
                ("limit", String(limit)),
                ("offset", String(offset)),
                ("includeVideo", "false")
            ]
        )
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "用户歌单") }
        let root = try NcmTransport.jsonObject(response.data)
        let code = jInt(root["code"], default: -1) ?? -1
        if code == 301 { _ = reportApiCode(301) }
        guard code == 200 else { throw NcmAPIError.businessCode(code, "用户歌单") }
        let arr = root["playlist"] as? [[String: Any]] ?? []
        return (arr, jBool(root["more"], default: false) ?? false, jInt(root["total"], default: 0) ?? 0)
    }

    static func playlistSummary(from item: [String: Any]) -> PlaylistSummary {
        let creator = item["creator"] as? [String: Any]
        return PlaylistSummary(
            id: jInt64(item["id"], default: 0) ?? 0,
            name: jString(item["name"]) ?? "",
            coverUrl: jString(item["coverImgUrl"]) ?? "",
            trackCount: jInt(item["trackCount"], default: 0) ?? 0,
            creatorName: jString(creator?["nickname"]),
            creatorUserId: jInt64(creator?["userId"], default: 0) ?? 0,
            specialType: jInt(item["specialType"], default: 0) ?? 0,
            privacy: jInt(item["privacy"], default: 0) ?? 0,
            subscribed: jBool(item["subscribed"], default: false) ?? false,
            playCount: jInt64(item["playCount"], default: 0) ?? 0,
            description: jString(item["description"]) ?? ""
        )
    }

    /// 用户歌单完整列表（含「我喜欢的音乐」等特殊歌单，带 specialType 供 UI 区分；分页有界去重）。
    public func getUserPlaylistsComplete(uid: Int64, pageLimit: Int = 100, maxPages: Int = 50) async throws -> (playlists: [PlaylistSummary], isComplete: Bool) {
        var result: [PlaylistSummary] = []
        var seen = Set<Int64>()
        var offset = 0
        for _ in 0..<maxPages {
            let (arr, more, _) = try await userPlaylistsRawArray(uid: uid, limit: pageLimit, offset: offset)
            if arr.isEmpty { return (result, true) }
            var newCount = 0
            for item in arr {
                let summary = Self.playlistSummary(from: item)
                if summary.id > 0, !seen.contains(summary.id) {
                    seen.insert(summary.id)
                    result.append(summary)
                    newCount += 1
                }
            }
            offset += pageLimit
            if !more { return (result, true) }
            if newCount == 0 { return (result, false) }
        }
        return (result, false)
    }

    /// 红心歌单定位优先 `specialType == 5`（官方特殊类型），避免误命中名字带「喜欢的音乐」的普通歌单。
    public func getLikedPlaylistId(uid: Int64) async -> Int64? {
        guard let (arr, _, _) = try? await userPlaylistsRawArray(uid: uid, limit: 200, offset: 0) else { return nil }
        for item in arr where jInt(item["specialType"], default: 0) == 5 {
            if let id = jInt64(item["id"], default: nil), id > 0 { return id }
        }
        for item in arr where (jString(item["name"]) ?? "") == "我喜欢的音乐" {
            if let id = jInt64(item["id"], default: nil), id > 0 { return id }
        }
        for item in arr {
            let name = jString(item["name"]) ?? ""
            if name.contains("喜欢的音乐") {
                if let id = jInt64(item["id"], default: nil), id > 0 { return id }
            }
        }
        for item in arr where jInt(item["specialType"], default: 0) != 0 {
            if let id = jInt64(item["id"], default: nil), id > 0 { return id }
        }
        return nil
    }

    func fetchLikedTrackIdsOrThrow(uid: Int64) async throws -> [Int64] {
        guard let playlistId = await getLikedPlaylistId(uid: uid) else {
            throw NcmAPIError.invalidResponse("未找到我喜欢的歌单")
        }
        let response = try await eapiPost(
            path: "/eapi/v6/playlist/detail",
            fields: [("id", String(playlistId)), ("n", "1000"), ("s", "0")]
        )
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "红心歌单") }
        let root = try NcmTransport.jsonObject(response.data)
        let code = jInt(root["code"], default: -1) ?? -1
        if code == 301 { _ = reportApiCode(301) }
        guard code == 200 else { throw NcmAPIError.businessCode(code, "红心歌单") }
        guard let playlist = root["playlist"] as? [String: Any],
              let trackIds = playlist["trackIds"] as? [[String: Any]] else {
            throw NcmAPIError.invalidResponse("红心歌单缺少 trackIds")
        }
        return trackIds.map { jInt64($0["id"], default: 0) ?? 0 }.filter { $0 > 0 }
    }

    /// 失败返回 `.failure` 而不是空数组，防止一次网络抖动清空本地收藏缓存。
    public func getLikedTrackIds(uid: Int64) async -> LikedIDsResult {
        do {
            return .success(try await fetchLikedTrackIdsOrThrow(uid: uid))
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    public func getPlaylistDetail(playlistId: Int64, cookieOverride: String? = nil) async throws -> PlaylistDetailData {
        let credential = cookieOverride ?? cookieSession.cookie ?? ""
        let identityCookie = ClientIdentity.withIdentity(userCookie: credential, deviceId: cookieSession.deviceId)
        let response = try await eapiPost(
            path: "/eapi/v6/playlist/detail",
            fields: [("id", String(playlistId)), ("n", "1000"), ("s", "0")],
            cookieOverride: identityCookie
        )
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "歌单详情") }
        let root = try NcmTransport.jsonObject(response.data)
        let code = jInt(root["code"], default: -1) ?? -1
        if code == 301 { _ = reportApiCode(301) }
        guard code == 200 else { throw NcmAPIError.businessCode(code, "歌单详情") }
        guard let playlist = root["playlist"] as? [String: Any] else {
            throw NcmAPIError.invalidResponse("歌单响应缺少 playlist")
        }

        let privs = SongJSONParser.privilegesById(playlist["privileges"])
        var tracksMap: [Int64: Song] = [:]
        var tracksOrderIDs: [Int64] = []
        for t in (playlist["tracks"] as? [[String: Any]]) ?? [] {
            let sid = jInt64(t["id"], default: 0) ?? 0
            if sid > 0 {
                if tracksMap[sid] == nil { tracksOrderIDs.append(sid) }
                tracksMap[sid] = SongJSONParser.parseTrack(t, privilege: privs[sid])
            }
        }

        var declaredIDs: [Int64] = []
        let hasTrackIdsArray = playlist["trackIds"] is [Any]
        if let rawIds = playlist["trackIds"] as? [Any] {
            for entry in rawIds {
                if let d = entry as? [String: Any] {
                    declaredIDs.append(jInt64(d["id"], default: 0) ?? 0)
                } else {
                    declaredIDs.append(jInt64(entry, default: 0) ?? 0)
                }
            }
        }

        let declaredCount = jInt(playlist["trackCount"])
        let idsPositiveUnique = declaredIDs.allSatisfy { $0 > 0 } && Set(declaredIDs).count == declaredIDs.count
        let isCompleteIDSnapshot: Bool
        if hasTrackIdsArray {
            isCompleteIDSnapshot = idsPositiveUnique && (declaredCount ?? -1) >= 0 && declaredCount == declaredIDs.count
        } else {
            isCompleteIDSnapshot = false
        }

        if !hasTrackIdsArray || declaredIDs.isEmpty {
            return PlaylistDetailData(
                id: playlistId,
                name: jString(playlist["name"]) ?? "",
                coverUrl: jString(playlist["coverImgUrl"]) ?? "",
                description: jString(playlist["description"]) ?? "",
                creatorName: jString((playlist["creator"] as? [String: Any])?["nickname"]) ?? "",
                creatorUserId: jInt64((playlist["creator"] as? [String: Any])?["userId"], default: 0) ?? 0,
                trackCount: declaredCount ?? tracksMap.count,
                declaredTrackIds: hasTrackIdsArray ? declaredIDs : tracksOrderIDs,
                songs: hasTrackIdsArray ? declaredIDs.compactMap { tracksMap[$0] } : tracksOrderIDs.compactMap { tracksMap[$0] },
                isCompleteIDSnapshot: isCompleteIDSnapshot,
                isTrackMetadataComplete: false,
                specialType: jInt(playlist["specialType"], default: 0) ?? 0,
                subscribed: jBool(playlist["subscribed"], default: false) ?? false,
                privacy: jInt(playlist["privacy"], default: 0) ?? 0
            )
        }

        let missing = declaredIDs.filter { tracksMap[$0] == nil }
        for start in stride(from: 0, to: missing.count, by: 500) {
            let batch = Array(missing[start..<min(start + 500, missing.count)])
            for s in await fetchSongDetailsBatch(batch, credential: credential) {
                tracksMap[s.id] = s
            }
        }

        let orderedSongs = declaredIDs.compactMap { tracksMap[$0] }
        let creator = playlist["creator"] as? [String: Any]
        return PlaylistDetailData(
            id: playlistId,
            name: jString(playlist["name"]) ?? "",
            coverUrl: jString(playlist["coverImgUrl"]) ?? "",
            description: jString(playlist["description"]) ?? "",
            creatorName: jString(creator?["nickname"]) ?? "",
            creatorUserId: jInt64(creator?["userId"], default: 0) ?? 0,
            trackCount: declaredCount ?? declaredIDs.count,
            declaredTrackIds: declaredIDs,
            songs: orderedSongs,
            isCompleteIDSnapshot: isCompleteIDSnapshot,
            isTrackMetadataComplete: declaredIDs.isEmpty || orderedSongs.count == declaredIDs.count,
            specialType: jInt(playlist["specialType"], default: 0) ?? 0,
            subscribed: jBool(playlist["subscribed"], default: false) ?? false,
            privacy: jInt(playlist["privacy"], default: 0) ?? 0
        )
    }

    // MARK: - 首页与发现

    @available(*, deprecated, message: "/api/personalized 2026-12 实测已 404，安卓首页实际使用 getRecommendPlaylists")
    public func getPersonalizedPlaylists(limit: Int = 30) async throws -> [PlaylistSummary] {
        let response = try await restGet(pathAndQuery: "/api/personalized?limit=\(limit)")
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "推荐歌单") }
        let root = try NcmTransport.jsonObject(response.data)
        return (root["result"] as? [[String: Any]] ?? []).map { item in
            PlaylistSummary(
                id: jInt64(item["id"], default: 0) ?? 0,
                name: jString(item["name"]) ?? "",
                coverUrl: jString(item["picUrl"]) ?? "",
                trackCount: jInt(item["trackCount"], default: 0) ?? 0,
                playCount: jInt64(item["playCount"], default: 0) ?? 0
            )
        }
    }

    public func getRecommendPlaylists() async throws -> [PlaylistSummary] {
        let response = try await eapiPost(path: "/eapi/v1/discovery/recommend/resource", fields: [])
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "推荐资源") }
        let root = try NcmTransport.jsonObject(response.data)
        let arr = (root["recommend"] as? [[String: Any]] ?? []).prefix(10)
        return arr.map { item in
            let name = jString(item["name"]) ?? ""
            return PlaylistSummary(
                id: jInt64(item["id"], default: 0) ?? 0,
                name: name,
                coverUrl: jString(item["picUrl"]) ?? "",
                trackCount: name == "私人雷达" ? 35 : (jInt(item["trackCount"], default: 0) ?? 0),
                playCount: jInt64(item["playCount"], default: 0) ?? 0
            )
        }
    }

    public func getDailyRecommendSongs() async throws -> [Song] {
        let response = try await eapiPost(path: "/eapi/v2/discovery/recommend/songs", fields: [])
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "每日推荐") }
        let root = try NcmTransport.jsonObject(response.data)
        let code = jInt(root["code"], default: -1) ?? -1
        if code == 301 { _ = reportApiCode(301) }
        guard code == 200 else { return [] }
        let arr = (root["recommend"] as? [[String: Any]]) ?? (root["data"] as? [[String: Any]]) ?? []
        return arr.map { SongJSONParser.parseTrack($0) }
    }

    public func getNewSongs(limit: Int = 30, offset: Int = 0) async throws -> [Song] {
        let response = try await restGet(pathAndQuery: "/api/v1/discovery/new/songs?limit=\(limit)&offset=\(offset)")
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "新歌速递") }
        let root = try NcmTransport.jsonObject(response.data)
        let arr = (root["data"] as? [[String: Any]]) ?? (root["songs"] as? [[String: Any]]) ?? []
        return arr.map { item -> Song in
            if let wrapped = item["song"] as? [String: Any], jInt64(item["id"], default: 0) == 0 {
                return SongJSONParser.parseTrack(wrapped)
            }
            return SongJSONParser.parseTrack(item)
        }
    }

    public func getNewAlbums(limit: Int = 10, offset: Int = 0) async throws -> [AlbumSummary] {
        let response = try await restGet(pathAndQuery: "/api/album/new?area=0&limit=\(limit)&offset=\(offset)")
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "新碟上架") }
        let root = try NcmTransport.jsonObject(response.data)
        return (root["albums"] as? [[String: Any]] ?? []).map { a in
            let artist = a["artist"] as? [String: Any]
            return AlbumSummary(
                id: jInt64(a["id"], default: 0) ?? 0,
                name: jString(a["name"]) ?? "",
                picUrl: jString(a["picUrl"]),
                artistName: jString(artist?["name"]),
                artistId: jInt64(artist?["id"]),
                publishTime: jInt64(a["publishTime"]),
                size: jInt(a["size"])
            )
        }
    }

    public func getPersonalFm() async throws -> [Song] {
        let response = try await eapiPost(path: "/eapi/v1/radio/get", fields: [])
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "私人 FM") }
        let root = try NcmTransport.jsonObject(response.data)
        let arr = root["data"] as? [[String: Any]] ?? []
        return arr.map { item in
            let songObj = (item["song"] as? [String: Any]) ?? item
            return SongJSONParser.parseTrack(songObj)
        }
    }

    public func fmTrash(songId: Int64) async -> Bool {
        guard let response = try? await eapiPost(
            path: "/eapi/radio/trash/add",
            fields: [("songId", String(songId)), ("alg", "itembased"), ("time", "25")]
        ), let root = try? NcmTransport.jsonObject(response.data) else { return false }
        return jInt(root["code"], default: -1) == 200
    }

    public func getSimilarSongs(songId: Int64, limit: Int = 20) async -> [Song] {
        if let response = try? await eapiPost(
            path: "/eapi/v1/discovery/similarSong",
            fields: [("songid", String(songId)), ("limit", String(limit)), ("offset", "0")]
        ), response.isSuccess, let root = try? NcmTransport.jsonObject(response.data),
           let songs = root["songs"] as? [[String: Any]], !songs.isEmpty {
            return songs.map { SongJSONParser.parseTrack($0) }
        }
        let payload = OrderedJSON.object([
            ("songid", .string(String(songId))),
            ("limit", .string(String(limit))),
            ("offset", .string("0"))
        ]).toJSONString()
        if let response = try? await weapiPost(path: "/api/discovery/simiSong", payloadJson: payload),
           response.isSuccess, let root = try? NcmTransport.jsonObject(response.data),
           let songs = root["songs"] as? [[String: Any]] {
            return songs.map { SongJSONParser.parseTrack($0) }
        }
        return []
    }

    // MARK: - 账号与 VIP 原始响应

    public func getAccountRaw() async throws -> [String: Any] {
        let response = try await eapiPost(path: "/eapi/w/nuser/account/get", fields: [])
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "account/get") }
        return try NcmTransport.jsonObject(response.data)
    }

    public func getUserProfile() async throws -> UserProfileInfo {
        let root = try await getAccountRaw()
        if jInt(root["code"], default: -1) == 301 { _ = reportApiCode(301) }
        let account = root["account"] as? [String: Any]
        let profile = root["profile"] as? [String: Any]
        let uid = jInt64(profile?["userId"]) ?? jInt64(account?["id"], default: 0) ?? 0
        guard uid != 0 else { throw NcmAPIError.businessCode(jInt(root["code"], default: -1) ?? -1, "当前未登录") }
        let nickname = jString(profile?["nickname"]).flatMap { $0.isEmpty ? nil : $0 }
            ?? jString(account?["userName"]).flatMap { $0.isEmpty ? nil : $0 }
            ?? "用户"
        let avatar = jString(profile?["avatarUrl"]) ?? jString(account?["avatarUrl"]) ?? ""
        return UserProfileInfo(userId: uid, nickname: nickname, avatarUrl: avatar)
    }

    public func getVipInfoRaw(userId: Int64) async throws -> [String: Any] {
        let payload = OrderedJSON.object([("userId", .int64(userId))]).toJSONString()
        let response = try await weapiPost(path: "/api/music-vip-membership/client/vip/info", payloadJson: payload)
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "vip/info") }
        let root = try NcmTransport.jsonObject(response.data)
        if jInt(root["code"], default: -1) == 301 { _ = reportApiCode(301) }
        return root
    }

    // MARK: - 收藏专辑

    public func getSubscribedAlbums(limit: Int = 100, offset: Int = 0) async throws -> [AlbumSummary] {
        let response = try await eapiPost(
            path: "/eapi/album/sublist",
            fields: [("limit", String(limit)), ("offset", String(offset)), ("total", "true")]
        )
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "收藏专辑") }
        let root = try NcmTransport.jsonObject(response.data)
        let dataArr = root["data"] as? [[String: Any]]
        let nestedArr = (root["data"] as? [String: Any])?["albums"] as? [[String: Any]]
        guard let arr = dataArr ?? nestedArr else { return [] }
        return arr.map { a in
            let firstArtist = (a["artists"] as? [[String: Any]])?.first
            let singleArtist = a["artist"] as? [String: Any]
            return AlbumSummary(
                id: jInt64(a["id"], default: 0) ?? 0,
                name: jString(a["name"]) ?? "",
                picUrl: jString(a["picUrl"]),
                artistName: jString(firstArtist?["name"]) ?? jString(singleArtist?["name"]),
                artistId: jInt64(firstArtist?["id"]),
                publishTime: nil,
                size: jInt(a["size"])
            )
        }
    }

    public func getAllSubscribedAlbums(pageSize: Int = 100, maxPages: Int = 30) async throws -> [AlbumSummary] {
        var all: [AlbumSummary] = []
        var offset = 0
        for _ in 0..<maxPages {
            let page = try await getSubscribedAlbums(limit: pageSize, offset: offset)
            all.append(contentsOf: page)
            if page.count < pageSize { break }
            offset += page.count
        }
        return all
    }

    public func subAlbum(albumId: Int64, sub: Bool) async throws -> Bool {
        let action = sub ? "sub" : "unsub"
        let response = try await eapiPost(path: "/eapi/album/\(action)", fields: [("id", String(albumId))])
        guard response.isSuccess else { throw NcmAPIError.httpStatus(response.statusCode, "收藏专辑操作") }
        return NcmAPIClient.subAlbumResultCode(response.bodyText) == 200
    }

    // MARK: - 播放取链（对齐 SongUrlFetcher，FLAC 在 Mac 原生可解码）

    public func fetchSongURL(
        songId: Int64,
        level: String = "lossless",
        privilege: SongPrivilege? = nil
    ) async -> SongURLResult {
        if let provider = localPlaybackProvider, let localURL = await provider(songId) {
            return SongURLResult(
                url: localURL.absoluteString,
                actualLevel: nil,
                requestedLevel: level,
                item: nil,
                privilege: privilege,
                isLocal: true,
                localFileURL: localURL
            )
        }

        let fallbackLevels = QualityLadder.ladder(level: level, supportsFlac: true)
        let requestedLevel = fallbackLevels.first ?? level
        var lastItem: PlaybackItem? = nil

        for tryLevel in fallbackLevels {
            let requestId = String(Int.random(in: 20_000_000...30_000_000))
            let configHeader = OrderedJSON.object([
                ("os", .string("pc")),
                ("appver", .string("")),
                ("osver", .string("")),
                ("deviceId", .string("pyncm!")),
                ("requestId", .string(requestId))
            ]).toJSONString()

            do {
                let response = try await eapiPost(
                    path: "/eapi/song/enhance/player/url/v1",
                    fields: [
                        ("ids", "[\(songId)]"),
                        ("level", tryLevel),
                        ("header", configHeader),
                        ("encodeType", tryLevel == "dolby" ? "mp4" : "flac")
                    ],
                    useInterface: true
                )
                guard response.isSuccess, let root = try? NcmTransport.jsonObject(response.data),
                      let data = root["data"] as? [[String: Any]], let first = data.first else {
                    continue
                }
                let item = PlaybackItem(dictionary: first)
                lastItem = item
                guard (item.code ?? 200) == 200 else { continue }
                if let url = item.url, !url.isEmpty, url != "null" {
                    return SongURLResult(
                        url: url,
                        actualLevel: item.level ?? tryLevel,
                        requestedLevel: requestedLevel,
                        item: item,
                        privilege: privilege,
                        isLocal: false,
                        localFileURL: nil
                    )
                }
            } catch {
                continue
            }
        }

        return SongURLResult(
            url: nil,
            actualLevel: nil,
            requestedLevel: requestedLevel,
            item: lastItem,
            privilege: privilege,
            isLocal: false,
            localFileURL: nil
        )
    }
}
