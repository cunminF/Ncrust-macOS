import Foundation
import AVFoundation
import NcrustCore
import NcrustNetwork
import NcrustAudioMatch

enum AudioMatchPhase: String, Equatable {
    case recording
    case fingerprinting
    case matching

    var label: String {
        switch self {
        case .recording: return "正在采集声音…"
        case .fingerprinting: return "正在生成音频指纹…"
        case .matching: return "正在联网识别…"
        }
    }
}

@MainActor
@Observable
final class AudioMatchSessionModel {
    let client: NcmAPIClient

    var sourceMode: MatchSourceMode = .systemAudio
    var durationSeconds: Int = 3
    var excludeOwnAudio: Bool = false

    var phase: AudioMatchPhase?
    var inputLevel: Double = 0
    var results: [MatchedTrack] = []
    var errorKind: MatchErrorKind?
    var statusMessage: String?
    var lastFingerprintSummary: String?

    var micAuthorized: Bool = MicrophonePermission.isAuthorized
    var screenAuthorized: Bool = ScreenAudioPermission.isAuthorized
    var micHardwareAvailable: Bool = MicrophoneHardware.hasInputHardware

    var isRunning: Bool { phase != nil }

    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var activeCapture: (any AudioCapturing)?
    @ObservationIgnored private var fingerprinter: WasmFingerprinter?

    init(client: NcmAPIClient) {
        self.client = client
    }

    func refreshPermissionStatus() {
        micAuthorized = MicrophonePermission.isAuthorized
        screenAuthorized = ScreenAudioPermission.isAuthorized
        micHardwareAvailable = MicrophoneHardware.hasInputHardware
    }

    func requestCurrentPermission() async {
        if sourceMode == .microphone {
            _ = await MicrophonePermission.requestAccess()
        } else {
            _ = ScreenAudioPermission.requestAccess()
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        refreshPermissionStatus()
    }

    func openPermissionSettings() {
        if sourceMode == .microphone {
            _ = MicrophonePermission.openSystemSettings()
        } else {
            _ = ScreenAudioPermission.openSystemSettings()
        }
    }

    private func getFingerprinter() -> WasmFingerprinter {
        if let existing = fingerprinter { return existing }
        let fp: WasmFingerprinter
        if let dir = WasmFingerprinter.defaultAssetDirectory(bundle: Bundle.main) {
            fp = WasmFingerprinter(assetDirectory: dir)
        } else {
            fp = WasmFingerprinter()
        }
        fingerprinter = fp
        return fp
    }

    func startMatch(app: AppModel) {
        guard !isRunning else { return }
        refreshPermissionStatus()
        results = []
        errorKind = nil
        statusMessage = nil

        runTask = Task { [weak self] in
            guard let self else { return }
            await self.runFlow(app: app)
        }
    }

    private func runFlow(app: AppModel) async {
        let mode = sourceMode
        let duration = durationSeconds

        // 权限前置检查（内录权限不自动弹窗，显式调用请求再读状态）
        if mode == .microphone {
            refreshPermissionStatus()
            guard MicrophoneHardware.hasInputHardware else {
                setError(.microphone, "当前未检测到麦克风输入设备：这台 Mac 没有可用的麦克风（Mac Studio 无内置麦克风，可外接 USB 麦克风后使用）。若要识别 Mac 本机正在播放的音乐，请直接切到「系统内录」，无需麦克风。")
                return
            }
            if !MicrophonePermission.isAuthorized {
                _ = await MicrophonePermission.requestAccess()
            }
            refreshPermissionStatus()
            guard MicrophonePermission.isAuthorized else {
                setError(.noPermission, "麦克风权限未授予。点击「打开系统设置」勾选 Ncrust 后重试。")
                return
            }
        } else {
            if !ScreenAudioPermission.isAuthorized {
                _ = ScreenAudioPermission.requestAccess()
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
            refreshPermissionStatus()
            guard ScreenAudioPermission.isAuthorized else {
                setError(.noPermission, "尚未获得「屏幕与系统录音」权限。点击「授权」后在系统设置中勾选 Ncrust（可能需要重启 App 生效），然后重新开始。")
                return
            }
        }

        guard !Task.isCancelled else { return }

        let capture: any AudioCapturing
        if mode == .microphone {
            capture = MicrophoneCapture()
        } else {
            capture = SystemAudioCapture(excludeCurrentProcessAudio: excludeOwnAudio)
        }
        activeCapture = capture

        var pausedOwnMusic = false
        if mode == .microphone, app.player.isPlaying {
            pausedOwnMusic = true
            app.player.pause()
        }

        let samples: [Float]
        phase = .recording
        do {
            samples = try await capture.capture(
                durationSeconds: duration,
                onLevel: { [weak self] level in
                    self?.inputLevel = level
                }
            )
        } catch {
            if pausedOwnMusic { app.player.play() }
            activeCapture = nil
            inputLevel = 0
            handleError(error, cancelledMessage: "已取消本次识别")
            return
        }

        activeCapture = nil
        inputLevel = 0

        // 麦克风录完立即恢复刚才被暂停的本机播放（识别不等人）
        if pausedOwnMusic {
            app.player.play()
        }

        guard !Task.isCancelled else {
            phase = nil
            return
        }

        // 静音检测（与安卓一致：低于阈值不发网络请求）
        if AudioMatchProtocol.isSilentInput(samples) {
            setError(.silentInput, mode == .microphone
                ? "没有听到足够大的声音。请靠近外放音源或调大音量后再试。"
                : "内录没有采到声音。请确认 Mac 正在播放音乐且音量未静音（内录不采集纯静音）。")
            return
        }

        do {
            phase = .fingerprinting
            let fp = getFingerprinter()
            let fingerprint = try await fp.generate(samples: samples)
            guard !Task.isCancelled else {
                phase = nil
                return
            }
            lastFingerprintSummary = "Base64 长度 \(fingerprint.count)"

            phase = .matching
            let repo = AudioMatchRepository(client: client)
            let raw = try await repo.matchFingerprint(fingerprint: fingerprint, durationSeconds: duration)
            guard !Task.isCancelled else {
                phase = nil
                return
            }
            if raw.isEmpty {
                phase = nil
                results = []
                statusMessage = "没有识别到匹配的曲目。可以换一段旋律清晰的副歌再试。"
                return
            }
            let hydrated = await repo.hydrateTracks(raw: raw)
            guard !Task.isCancelled else {
                phase = nil
                return
            }
            results = hydrated
            phase = nil
        } catch {
            phase = nil
            handleError(error, cancelledMessage: "已取消识别")
        }
    }

    func cancelMatch() {
        runTask?.cancel()
        runTask = nil
        activeCapture?.cancel()
        activeCapture = nil
        phase = nil
        inputLevel = 0
        if statusMessage == nil {
            statusMessage = "已取消本次识别"
        }
    }

    private func setError(_ kind: MatchErrorKind, _ message: String) {
        phase = nil
        errorKind = kind
        statusMessage = message
    }

    private func handleError(_ error: Error, cancelledMessage: String) {
        if Task.isCancelled || error is CancellationError {
            statusMessage = cancelledMessage
            return
        }
        if let captureErr = error as? AudioCaptureError {
            switch captureErr {
            case .noInputDevice:
                setError(.microphone, "未检测到可用的麦克风输入设备，请外接麦克风或改用「系统内录」。")
            case .permissionDenied(let mode):
                setError(.noPermission, "\(mode.displayName)缺少系统权限，请授权后重试。")
            default:
                setError(.microphone, "音频采集失败：\(captureErr)")
            }
            return
        }
        if let svc = error as? AudioMatchServiceError {
            setError(.service, "网易云识曲服务返回错误码 \(svc.serviceCode)")
            return
        }
        if error is WasmFingerprintError {
            setError(.fingerprint, "本地指纹计算失败：\(error.localizedDescription)")
            return
        }
        setError(.network, "网络请求失败：\(error.localizedDescription)")
    }
}
