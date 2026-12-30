import Foundation
import AppKit
import AVFoundation
import CoreMedia
import CoreGraphics
import ScreenCaptureKit
import CoreAudio

public enum AudioCaptureError: Error, Equatable {
    case permissionDenied(MatchSourceMode)
    case noInputDevice
    case engineUnavailable
    case insufficientAudio
    case streamFailed(String)
}


/// 在触碰 `AVAudioEngine.inputNode.inputFormat` 前用纯 CoreAudio HAL 预检默认输入硬件。
/// 实测在无输入设备的 Mac Studio 上调用 `inputFormat(forBus: 0)` 会直接触发 AVFAudio 段错误（SIGSEGV）。
public enum MicrophoneHardware {
    public static var defaultInputDeviceID: AudioDeviceID {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil, &size, &device
        )
        return device
    }

    public static var inputChannelCount: Int {
        let device = defaultInputDeviceID
        guard device != 0 else { return 0 }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    public static var hasInputHardware: Bool {
        inputChannelCount > 0
    }
}

public protocol AudioCapturing: AnyObject {
    /// 采集指定秒数（仅支持 3 或 6）的 8kHz 单声道 Float32 样本。
    /// onLevel 回调在主线程触发，给 0...1 附近的 RMS 电平供 UI 电平条显示，频率约 30Hz 节流。
    func capture(durationSeconds: Int, onLevel: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Float]
    func cancel()
}

public enum MicrophonePermission {
    public static var status: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public static var isAuthorized: Bool {
        status == .authorized
    }

    public static func requestAccess() async -> Bool {
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            return granted && status == .authorized
        default:
            return false
        }
    }

    @discardableResult
    public static func openSystemSettings() -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }
}

public enum ScreenAudioPermission {
    public static var isAuthorized: Bool {
        CGPreflightScreenCaptureAccess()
    }

    public static func requestAccess() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    @discardableResult
    public static func openSystemSettings() -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }
}

private final class CaptureSessionCore {
    private let lock = NSLock()
    private let targetCount: Int
    private let onLevel: (@MainActor @Sendable (Double) -> Void)?
    private var continuation: CheckedContinuation<[Float], Error>?
    private var storedResult: Result<[Float], Error>?
    private var samples: [Float] = []
    private var lastLevelTime: TimeInterval = 0
    private var levelCallbackCount = 0
    private var cleanup: (() -> Void)?

    init(targetCount: Int, onLevel: (@MainActor @Sendable (Double) -> Void)?) {
        self.targetCount = targetCount
        self.onLevel = onLevel
        self.samples.reserveCapacity(targetCount + 8192)
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storedResult != nil
    }

    func setCleanup(_ fn: @escaping () -> Void) {
        lock.lock()
        if storedResult != nil {
            lock.unlock()
            fn()
            return
        }
        cleanup = fn
        lock.unlock()
    }

    func attachContinuation(_ cont: CheckedContinuation<[Float], Error>) {
        lock.lock()
        if let result = storedResult {
            lock.unlock()
            cont.resume(with: result)
            return
        }
        continuation = cont
        lock.unlock()
    }

    func append(_ chunk: [Float]) {
        guard !chunk.isEmpty else { return }
        var sumSq = 0.0
        for v in chunk { sumSq += Double(v) * Double(v) }
        let rms = (sumSq / Double(chunk.count)).squareRoot()

        var completedSamples: [Float]? = nil
        var levelToReport: Double? = nil

        lock.lock()
        if storedResult != nil {
            lock.unlock()
            return
        }
        samples.append(contentsOf: chunk)
        let now = ProcessInfo.processInfo.systemUptime
        if levelCallbackCount == 0 || now - lastLevelTime >= (1.0 / 30.0) {
            lastLevelTime = now
            levelCallbackCount += 1
            levelToReport = min(1.0, max(0.0, rms * 4.0))
        }
        if samples.count >= targetCount {
            completedSamples = Array(samples.prefix(targetCount))
        }
        let cont: CheckedContinuation<[Float], Error>?
        let cleanupFn: (() -> Void)?
        if let completedSamples {
            storedResult = .success(completedSamples)
            cont = continuation
            continuation = nil
            cleanupFn = cleanup
            cleanup = nil
        } else {
            cont = nil
            cleanupFn = nil
        }
        lock.unlock()

        if let levelToReport, let onLevel {
            Task { @MainActor in onLevel(levelToReport) }
        }
        if let completedSamples {
            cleanupFn?()
            cont?.resume(returning: completedSamples)
        }
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    func fail(_ error: Error) {
        finish(.failure(error))
    }

    private func finish(_ result: Result<[Float], Error>) {
        lock.lock()
        if storedResult != nil {
            lock.unlock()
            return
        }
        storedResult = result
        let cont = continuation
        continuation = nil
        let cleanupFn = cleanup
        cleanup = nil
        lock.unlock()

        cleanupFn?()
        cont?.resume(with: result)
    }
}

public final class MicrophoneCapture: AudioCapturing {
    private let stateLock = NSLock()
    private var activeCore: CaptureSessionCore?

    public init() {}

    public func cancel() {
        currentActiveCore()?.cancel()
    }

    private func currentActiveCore() -> CaptureSessionCore? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeCore
    }

    private func replaceActiveCore(_ core: CaptureSessionCore) {
        stateLock.lock()
        activeCore?.cancel()
        activeCore = core
        stateLock.unlock()
    }

    private func clearActiveCore(_ core: CaptureSessionCore) {
        stateLock.lock()
        if activeCore === core { activeCore = nil }
        stateLock.unlock()
    }

    public func capture(durationSeconds: Int, onLevel: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Float] {
        let target = try AudioMatchProtocol.expectedSampleCount(durationSeconds)

        // 硬件预检必须先于权限申请与任何 AVAudioEngine.inputNode 访问
        guard MicrophoneHardware.hasInputHardware else {
            throw AudioCaptureError.noInputDevice
        }

        var status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            status = AVCaptureDevice.authorizationStatus(for: .audio)
        }
        guard status == .authorized else {
            throw AudioCaptureError.permissionDenied(.microphone)
        }
        guard MicrophoneHardware.hasInputHardware else {
            throw AudioCaptureError.noInputDevice
        }
        try Task.checkCancellation()

        let core = CaptureSessionCore(targetCount: target, onLevel: onLevel)
        replaceActiveCore(core)

        defer {
            clearActiveCore(core)
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(matchSampleRate), channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw AudioCaptureError.engineUnavailable
        }

        core.setCleanup { [weak engine] in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let engine else { return }
                engine.inputNode.removeTap(onBus: 0)
                if engine.isRunning { engine.stop() }
                engine.reset()
            }
        }

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            guard !core.isFinished else { return }
            let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * Double(matchSampleRate) / inputFormat.sampleRate) + 1024
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: max(outCapacity, 256)) else { return }
            var conversionError: NSError?
            var suppliedInput = false
            let status = converter.convert(to: outBuffer, error: &conversionError) { _, outStatus in
                if suppliedInput {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                suppliedInput = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, conversionError == nil,
                  let channelData = outBuffer.floatChannelData else { return }
            let frameCount = Int(outBuffer.frameLength)
            guard frameCount > 0 else { return }
            let chunk = Array(UnsafeBufferPointer(start: channelData[0], count: frameCount))
            core.append(chunk)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw AudioCaptureError.engineUnavailable
        }

        if core.isFinished {
            core.cancel()
        }
        try Task.checkCancellation()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[Float], Error>) in
                core.attachContinuation(cont)
            }
        } onCancel: {
            core.cancel()
        }
    }
}

public final class SystemAudioCapture: NSObject, AudioCapturing {
    public static var isScreenCaptureAuthorized: Bool {
        CGPreflightScreenCaptureAccess()
    }

    public static func requestScreenCapturePermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public let excludeCurrentProcessAudio: Bool
    private let sampleQueue = DispatchQueue(label: "ncrust.systemaudio.capture")
    private let stateLock = NSLock()
    private var activeCore: CaptureSessionCore?
    private var resampler = LinearResampler(srcRate: 48000)

    public init(excludeCurrentProcessAudio: Bool = false) {
        self.excludeCurrentProcessAudio = excludeCurrentProcessAudio
        super.init()
    }

    public func cancel() {
        currentCore()?.cancel()
    }

    private func replaceActiveCore(_ core: CaptureSessionCore) {
        stateLock.lock()
        activeCore?.cancel()
        activeCore = core
        resampler.reset(srcRate: 48000)
        stateLock.unlock()
    }

    private func clearActiveCore(_ core: CaptureSessionCore) {
        stateLock.lock()
        if activeCore === core { activeCore = nil }
        stateLock.unlock()
    }

    private func resample(_ chunk: [Float], sourceRate: Double) -> [Float] {
        stateLock.lock()
        defer { stateLock.unlock() }
        resampler.setSourceRate(sourceRate)
        return resampler.process(chunk)
    }

    public func capture(durationSeconds: Int, onLevel: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Float] {
        let target = try AudioMatchProtocol.expectedSampleCount(durationSeconds)

        guard CGPreflightScreenCaptureAccess() else {
            throw AudioCaptureError.permissionDenied(.systemAudio)
        }
        try Task.checkCancellation()

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw AudioCaptureError.streamFailed(error.localizedDescription)
        }
        try Task.checkCancellation()

        let displays = content.displays
        guard !displays.isEmpty else {
            throw AudioCaptureError.streamFailed("SCShareableContent 未返回可用显示器")
        }

        var mainDisplayID = CGMainDisplayID()
        if let screen = NSScreen.main,
           let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            mainDisplayID = CGDirectDisplayID(num.uint32Value)
        }
        let targetDisplay = displays.first(where: { $0.displayID == mainDisplayID }) ?? displays.first!

        let filter = SCContentFilter(display: targetDisplay, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.sampleRate = matchSampleRate
        config.channelCount = 1
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.queueDepth = 3
        config.showsCursor = false
        config.excludesCurrentProcessAudio = excludeCurrentProcessAudio

        let core = CaptureSessionCore(targetCount: target, onLevel: onLevel)
        replaceActiveCore(core)

        defer {
            clearActiveCore(core)
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
            core.setCleanup { [weak stream] in
                guard let stream else { return }
                Task.detached {
                    try? await stream.stopCapture()
                }
            }
            try await stream.startCapture()
        } catch {
            core.fail(AudioCaptureError.streamFailed(error.localizedDescription))
            throw AudioCaptureError.streamFailed(error.localizedDescription)
        }

        if core.isFinished {
            try? await stream.stopCapture()
            core.cancel()
        }
        try Task.checkCancellation()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[Float], Error>) in
                core.attachContinuation(cont)
            }
        } onCancel: {
            core.cancel()
        }
    }

    private func currentCore() -> CaptureSessionCore? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeCore
    }

    private func handleAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let core = currentCore(), !core.isFinished else { return }
        guard let extracted = SystemAudioCapture.extractMonoFloat(from: sampleBuffer) else { return }
        let resampled = resample(extracted.samples, sourceRate: extracted.sampleRate)
        core.append(resampled)
    }
}

extension SystemAudioCapture: SCStreamOutput, SCStreamDelegate {
    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        handleAudioSampleBuffer(sampleBuffer)
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let core = currentCore()
        core?.fail(AudioCaptureError.streamFailed(error.localizedDescription))
    }

    static func extractMonoFloat(from sampleBuffer: CMSampleBuffer) -> (samples: [Float], sampleRate: Double)? {
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }

        let flags = asbd.mFormatFlags
        let isFloat = (flags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (flags & kAudioFormatFlagIsNonInterleaved) != 0
        let isSignedInt = (flags & kAudioFormatFlagIsSignedInteger) != 0
        let bitsPerChannel = Int(asbd.mBitsPerChannel)
        let bytesPerSample = bitsPerChannel / 8
        guard bytesPerSample == 2 || bytesPerSample == 4 else { return nil }

        var sizeNeeded = 0
        var status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &sizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: nil
        )
        guard status == noErr, sizeNeeded > 0 else { return nil }

        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded + 16, alignment: 16)
        defer { rawPtr.deallocate() }
        var blockBuffer: CMBlockBuffer?
        defer { _ = blockBuffer }

        status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: rawPtr.assumingMemoryBound(to: AudioBufferList.self),
            bufferListSize: sizeNeeded,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, blockBuffer != nil else { return nil }

        let abl = UnsafeMutableAudioBufferListPointer(rawPtr.assumingMemoryBound(to: AudioBufferList.self))
        guard abl.count > 0 else { return nil }

        func readSample(_ data: UnsafeMutableRawPointer, frameIndex: Int) -> Float {
            let byteOffset = frameIndex * bytesPerSample
            guard byteOffset >= 0 else { return 0 }
            let ptr = data + byteOffset
            if isFloat {
                if bytesPerSample == 4 {
                    return ptr.loadUnaligned(as: Float.self)
                }
                return 0
            }
            if bytesPerSample == 2 {
                let raw = ptr.loadUnaligned(as: Int16.self)
                return isSignedInt ? Float(raw) / 32768.0 : (Float(raw) - 32768.0) / 32768.0
            }
            return 0
        }

        var mono: [Float] = []
        let buffers = Array(abl)
        guard let firstData = buffers[0].mData else { return nil }

        if !isNonInterleaved {
            let channels = max(Int(buffers[0].mNumberChannels), 1)
            let frames = Int(buffers[0].mDataByteSize) / (bytesPerSample * channels)
            guard frames > 0 else { return nil }
            mono.reserveCapacity(frames)
            for i in 0..<frames {
                var sum: Float = 0
                for ch in 0..<channels {
                    sum += readSample(firstData, frameIndex: i * channels + ch)
                }
                mono.append(sum / Float(channels))
            }
        } else {
            var totalChannels = 0
            var channelPlan: [(ptr: UnsafeMutableRawPointer, stride: Int)] = []
            var minFrames = Int.max
            for b in buffers {
                guard let data = b.mData else { continue }
                let chCount = max(Int(b.mNumberChannels), 1)
                let frames = Int(b.mDataByteSize) / (bytesPerSample * chCount)
                minFrames = min(minFrames, frames)
                channelPlan.append((data, chCount))
                totalChannels += chCount
            }
            guard minFrames > 0, minFrames != Int.max, totalChannels > 0 else { return nil }
            mono.reserveCapacity(minFrames)
            for i in 0..<minFrames {
                var sum: Float = 0
                for plan in channelPlan {
                    for ch in 0..<plan.stride {
                        sum += readSample(plan.ptr, frameIndex: i * plan.stride + ch)
                    }
                }
                mono.append(sum / Float(totalChannels))
            }
        }

        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : Double(matchSampleRate)
        return (mono, sampleRate)
    }
}

struct LinearResampler {
    var srcRate: Double
    let dstRate: Double = 8000
    private var tail: [Float] = []
    private var phase: Double = 0

    init(srcRate: Double) {
        self.srcRate = srcRate
    }

    mutating func reset(srcRate: Double) {
        self.srcRate = srcRate
        tail.removeAll(keepingCapacity: true)
        phase = 0
    }

    mutating func setSourceRate(_ rate: Double) {
        let valid = rate > 1000 ? rate : srcRate
        if abs(valid - srcRate) > 0.5 {
            tail.removeAll(keepingCapacity: true)
            phase = 0
            srcRate = valid
        }
    }

    mutating func process(_ input: [Float]) -> [Float] {
        guard !input.isEmpty else { return [] }
        if abs(srcRate - dstRate) < 0.5 {
            return input
        }

        var combined = tail
        combined.append(contentsOf: input)
        let step = srcRate / dstRate
        var out: [Float] = []
        out.reserveCapacity(Int(Double(combined.count) / step) + 2)

        while phase + 1 < Double(combined.count) {
            let idx = Int(phase)
            let frac = Float(phase - Double(idx))
            let s = combined[idx] + (combined[idx + 1] - combined[idx]) * frac
            out.append(s)
            phase += step
        }

        let consumed = min(Int(phase), combined.count - 1)
        if consumed > 0 {
            tail = Array(combined[consumed...])
            phase -= Double(consumed)
        } else {
            tail = combined
        }
        return out
    }
}
