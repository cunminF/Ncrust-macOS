import AppKit
import Foundation
import MediaPlayer
import NcrustCore

@MainActor
final class NowPlayingController {
    private weak var engine: PlayerEngine?
    private var artworkImage: NSImage?
    private var artworkKey: String = ""
    private var artworkLoadTask: Task<Void, Never>?
    private var artworkLocalURL: URL?
    private let urlSession: URLSession

    init(engine: PlayerEngine, urlSession: URLSession = .shared) {
        self.engine = engine
        self.urlSession = urlSession
        setupRemoteCommands()
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.play() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.pause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.togglePlayPause() }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.playNext(natural: false) }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.playPrevious() }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in
                self?.engine?.seek(toSeconds: positionEvent.positionTime)
            }
            return .success
        }

        center.likeCommand.isEnabled = true
        center.likeCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let song = self?.engine?.currentSong else { return }
                NotificationCenter.default.post(name: .ncrustToggleLikeFromMediaKey, object: song.id)
            }
            return .success
        }
    }

    func refresh(song: Song?, isPlaying: Bool, positionMs: Int64, durationMs: Int64, localCoverURL: URL?) {
        guard let song else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            artworkImage = nil
            artworkKey = ""
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.name,
            MPMediaItemPropertyArtist: song.artistsText.isEmpty ? "未知歌手" : song.artistsText,
            MPMediaItemPropertyPlaybackDuration: Double(max(durationMs, 0)) / 1000.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(max(positionMs, 0)) / 1000.0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if let albumName = song.album?.name, !albumName.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = albumName
        }
        if let art = artworkImage {
            info[MPMediaItemPropertyArtwork] = MPScaledArtwork(image: art)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        let localPath = localCoverURL?.path
        let remoteCover = song.coverUrl
        let key = localPath != nil ? "local:\(localPath!)" : "remote:\(remoteCover ?? "")"
        if key != artworkKey {
            artworkKey = key
            loadArtwork(key: key, localURL: localCoverURL, remoteURL: remoteCover.flatMap { URL(string: CoverUrls.large($0) ?? $0) })
        }
    }

    private func loadArtwork(key: String, localURL: URL?, remoteURL: URL?) {
        artworkLoadTask?.cancel()
        if let localURL, let image = NSImage(contentsOf: localURL) {
            artworkImage = image
            refreshArtworkOnly()
            return
        }
        guard let remoteURL else {
            artworkImage = nil
            return
        }
        let session = urlSession
        artworkLoadTask = Task { [weak self] in
            guard let (data, _) = try? await session.data(from: remoteURL),
                  !Task.isCancelled,
                  let image = NSImage(data: data) else { return }
            await MainActor.run {
                guard let self, self.artworkKey == key else { return }
                self.artworkImage = image
                self.refreshArtworkOnly()
            }
        }
    }

    private func refreshArtworkOnly() {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo, let artworkImage else { return }
        info[MPMediaItemPropertyArtwork] = MPScaledArtwork(image: artworkImage)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

private func MPScaledArtwork(image: NSImage) -> MPMediaItemArtwork {
    MPMediaItemArtwork(boundsSize: NSSize(width: 512, height: 512)) { _ in image }
}

extension Notification.Name {
    static let ncrustToggleLikeFromMediaKey = Notification.Name("ncrustToggleLikeFromMediaKey")
}
