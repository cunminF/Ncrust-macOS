import Foundation
import NcrustCore
import NcrustNetwork

public enum AudioMatchHTTPError: Error, Equatable {
    case nonHTTPResponse
    case httpStatus(Int)
    case emptyBody
}

public struct AudioMatchRepository {
    private let client: NcmAPIClient
    private let session: URLSession

    public init(client: NcmAPIClient, session: URLSession? = nil) {
        self.client = client
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 25
            config.timeoutIntervalForResource = 25
            config.httpCookieStorage = nil
            config.httpCookieAcceptPolicy = .never
            self.session = URLSession(configuration: config)
        }
    }

    public func matchFingerprint(fingerprint: String, durationSeconds: Int) async throws -> [RawAudioMatch] {
        let url = try AudioMatchProtocol.buildMatchURL(fingerprint: fingerprint, durationSeconds: durationSeconds)
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("*/*", forHTTPHeaderField: "Accept-Encoding")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AudioMatchHTTPError.nonHTTPResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AudioMatchHTTPError.httpStatus(http.statusCode)
        }
        guard let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AudioMatchHTTPError.emptyBody
        }
        return try AudioMatchProtocol.parseMatchResponse(text)
    }

    public func hydrateTracks(raw: [RawAudioMatch]) async -> [MatchedTrack] {
        guard !raw.isEmpty else { return [] }
        let detailed = (try? await client.getSongsByIds(raw.map { $0.songId })) ?? []
        var byId: [Int64: Song] = [:]
        for song in detailed where byId[song.id] == nil {
            byId[song.id] = song
        }

        return raw.map { item in
            let song: Song
            if let hit = byId[item.songId] {
                song = hit
            } else {
                let names = item.artistText
                    .split(separator: "、", omittingEmptySubsequences: true)
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .map { ArtistItem(name: $0) }
                song = Song(
                    id: item.songId,
                    name: item.title.isEmpty ? String(item.songId) : item.title,
                    artists: names.isEmpty ? nil : names,
                    album: AlbumItem(id: nil, name: item.albumText, picUrl: nil),
                    durationMs: 0
                )
            }
            return MatchedTrack(song: song, startTimeMs: item.startTimeMs)
        }
    }
}
