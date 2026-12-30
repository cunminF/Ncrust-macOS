import Foundation
import NcrustCore
import NcrustNetwork

@MainActor
@Observable
final class HomeModel {
    var isLoading = false
    var recommendPlaylists: [PlaylistSummary] = []
    var dailySongs: [Song] = []
    var newSongs: [Song] = []
    var newAlbums: [AlbumSummary] = []
    var errorText: String?

    @ObservationIgnored private var lastLoadedAt: Date?
    @ObservationIgnored private var loadGeneration = 0

    func loadIfNeeded(app: AppModel) {
        Task { [weak self] in
            await self?.load(app: app, force: false)
        }
    }

    func load(app: AppModel, force: Bool) async {
        if !force, let last = lastLoadedAt, Date().timeIntervalSince(last) < 15 {
            return
        }
        loadGeneration += 1
        let myGen = loadGeneration
        isLoading = true
        defer {
            if myGen == loadGeneration { isLoading = false }
        }

        let loggedIn = app.sessionState.isValid
        async let ns: [Song] = (try? await app.client.getNewSongs(limit: 30)) ?? []
        async let na: [AlbumSummary] = (try? await app.client.getNewAlbums(limit: 12)) ?? []
        async let rec: [PlaylistSummary] = loggedIn ? ((try? await app.client.getRecommendPlaylists()) ?? []) : []
        async let daily: [Song] = loggedIn ? ((try? await app.client.getDailyRecommendSongs()) ?? []) : []

        let (nSongs, nAlbums, rPlaylists, dSongs) = await (ns, na, rec, daily)
        guard myGen == loadGeneration, loggedIn == app.sessionState.isValid else { return }
        newSongs = nSongs
        newAlbums = nAlbums
        recommendPlaylists = rPlaylists
        dailySongs = dSongs
        lastLoadedAt = Date()
        if nSongs.isEmpty && nAlbums.isEmpty && rPlaylists.isEmpty {
            errorText = "暂时未能加载首页内容，请检查网络后刷新"
        } else {
            errorText = nil
        }
    }
}

@MainActor
@Observable
final class SearchModel {
    static let types: [(value: Int, title: String)] = [
        (1, "单曲"),
        (10, "专辑"),
        (100, "歌手"),
        (1000, "歌单")
    ]

    var keyword: String = "" {
        didSet {
            if keyword != oldValue {
                scheduleDebouncedSearch()
            }
        }
    }

    var selectedType: Int = 1 {
        didSet {
            if selectedType != oldValue, !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                submitImmediate()
            }
        }
    }

    var results = SearchResultBundle()
    var isSearching = false
    var errorText: String?
    var hasSearchedOnce = false
    var history: [String] = []

    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var client: NcmAPIClient?
    @ObservationIgnored private var persistence: AppPersistence?

    func configure(client: NcmAPIClient, persistence: AppPersistence) {
        self.client = client
        self.persistence = persistence
        self.history = persistence.loadSearchHistory()
    }

    private func scheduleDebouncedSearch() {
        debounceTask?.cancel()
        searchTask?.cancel()
        generation += 1
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            results = SearchResultBundle()
            errorText = nil
            isSearching = false
            hasSearchedOnce = false
            return
        }
        isSearching = true
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            await self?.runSearch(saveHistory: false)
        }
    }

    func submitImmediate() {
        debounceTask?.cancel()
        searchTask?.cancel()
        generation += 1
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            results = SearchResultBundle()
            isSearching = false
            return
        }
        searchTask = Task { [weak self] in
            await self?.runSearch(saveHistory: true)
        }
    }

    func searchHistoryItem(_ item: String) {
        keyword = item
        submitImmediate()
    }

    func clearHistory() {
        persistence?.clearSearchHistory()
        history = []
    }

    private func runSearch(saveHistory: Bool) async {
        guard let client else { return }
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        let type = selectedType
        let myGen = generation

        isSearching = true
        errorText = nil
        do {
            let result = try await client.search(keyword: query, type: type, limit: 30)
            guard myGen == generation, !Task.isCancelled else { return }
            results = result
            isSearching = false
            hasSearchedOnce = true
            if (saveHistory || !result.songs.isEmpty || !result.playlists.isEmpty || !result.albums.isEmpty) {
                persistence?.addSearchHistory(query)
                history = persistence?.loadSearchHistory() ?? history
            }
        } catch {
            guard myGen == generation else { return }
            isSearching = false
            errorText = error.localizedDescription
        }
    }
}
