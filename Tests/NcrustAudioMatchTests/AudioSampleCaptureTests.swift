import XCTest
import Foundation
import AppKit
import CoreMedia
import AudioToolbox
@testable import NcrustAudioMatch

private final class LevelCounter {
    private let lock = NSLock()
    private var count = 0
    private var maxLevel = 0.0

    func record(_ level: Double) {
        lock.lock()
        count += 1
        maxLevel = max(maxLevel, level)
        lock.unlock()
    }

    var snapshot: (Int, Double) {
        lock.lock()
        defer { lock.unlock() }
        return (count, maxLevel)
    }
}

final class AudioSampleCaptureTests: XCTestCase {
    func testPublicTypesAndUnsupportedDurationWithoutTCCPrompts() async throws {
        let errorA: AudioCaptureError = .permissionDenied(.microphone)
        XCTAssertEqual(errorA, AudioCaptureError.permissionDenied(.microphone))
        XCTAssertNotEqual(errorA, AudioCaptureError.permissionDenied(.systemAudio))
        XCTAssertEqual(AudioCaptureError.engineUnavailable, AudioCaptureError.engineUnavailable)
        XCTAssertEqual(AudioCaptureError.insufficientAudio, AudioCaptureError.insufficientAudio)
        XCTAssertEqual(AudioCaptureError.streamFailed("x"), AudioCaptureError.streamFailed("x"))

        let mic: AudioCapturing = MicrophoneCapture()
        let sys: AudioCapturing = SystemAudioCapture()
        XCTAssertFalse(SystemAudioCapture(excludeCurrentProcessAudio: true).excludeCurrentProcessAudio == false)
        XCTAssertFalse(SystemAudioCapture().excludeCurrentProcessAudio)

        // 不触发系统权限弹窗的只读状态查询
        _ = MicrophonePermission.status
        _ = MicrophonePermission.isAuthorized
        _ = ScreenAudioPermission.isAuthorized
        _ = SystemAudioCapture.isScreenCaptureAuthorized

        // durationSeconds 校验在权限申请与引擎/流启动之前，所以 5 秒直接抛 MatchDurationError 而不弹 TCC
        do {
            _ = try await mic.capture(durationSeconds: 5, onLevel: nil)
            XCTFail("duration=5 应抛错")
        } catch let error as MatchDurationError {
            XCTAssertEqual(error, .unsupported(5))
        }
        do {
            _ = try await sys.capture(durationSeconds: 4, onLevel: nil)
            XCTFail("duration=4 应抛错")
        } catch let error as MatchDurationError {
            XCTAssertEqual(error, .unsupported(4))
        }
        // 无采集时调用 cancel 必须安全无副作用
        mic.cancel()
        sys.cancel()
    }

    func testExtractMonoFloatFromInterleavedStereoPCM() throws {
        // 4 帧立体声交错 Float32：L/R 平均后应得 [0, 0.5, 0, 0]
        let input: [Float] = [1.0, -1.0, 0.5, 0.5, 0.25, 0.75, -0.5, 0.5]
        let byteCount = input.count * MemoryLayout<Float>.size
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        defer { rawPtr.deallocate() }
        rawPtr.withMemoryRebound(to: Float.self, capacity: input.count) { dst in
            dst.initialize(from: input, count: input.count)
        }

        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: rawPtr,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorNull,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        XCTAssertEqual(status, noErr)
        let block = try XCTUnwrap(blockBuffer)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        XCTAssertEqual(status, noErr)
        let desc = try XCTUnwrap(formatDesc)

        var sampleBuffer: CMSampleBuffer?
        status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: desc,
            sampleCount: 4,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        XCTAssertEqual(status, noErr)
        let sb = try XCTUnwrap(sampleBuffer)

        let extracted = try XCTUnwrap(SystemAudioCapture.extractMonoFloat(from: sb))
        XCTAssertEqual(extracted.sampleRate, 48000, accuracy: 0.001)
        XCTAssertEqual(extracted.samples.count, 4)
        XCTAssertEqual(extracted.samples[0], 0.0, accuracy: 1e-5)
        XCTAssertEqual(extracted.samples[1], 0.5, accuracy: 1e-5)
        XCTAssertEqual(extracted.samples[2], 0.5, accuracy: 1e-5)
        XCTAssertEqual(extracted.samples[3], 0.0, accuracy: 1e-5)
    }

    func testLinearResamplerDownsamples48kTo8k() {
        var resampler = LinearResampler(srcRate: 48000)
        let inputCount = 48000
        let src: [Float] = (0..<inputCount).map { i in
            Float(0.5 * sin(2 * Double.pi * 1000 * Double(i) / 48000.0))
        }
        var out: [Float] = []
        let chunkSize = 1024
        for start in stride(from: 0, to: src.count, by: chunkSize) {
            let end = min(start + chunkSize, src.count)
            out.append(contentsOf: resampler.process(Array(src[start..<end])))
        }
        XCTAssertEqual(out.count, 8000, accuracy: 16, "1 秒 48kHz 重采样到 8kHz 应得约 8000 样本")
        XCTAssertFalse(out.isEmpty)
        let inRMS = AudioMatchProtocol.rms(src)
        let outRMS = AudioMatchProtocol.rms(out)
        XCTAssertEqual(outRMS, inRMS, accuracy: inRMS * 0.05, "1kHz 正弦重采样后 RMS 应基本保持")
    }

    func testRealMicrophoneCaptureWhenDeviceFlagSet() async throws {
        guard ProcessInfo.processInfo.environment["NCRUST_AM_DEVICE"] == "1" else {
            throw XCTSkip("设置 NCRUST_AM_DEVICE=1 且授予麦克风权限后运行真实麦克风采集测试")
        }
        guard MicrophoneHardware.hasInputHardware else {
            throw XCTSkip("当前机器无音频输入硬件（无麦克风），跳过真实麦克风采集测试")
        }
        let mic = MicrophoneCapture()
        let counter = LevelCounter()
        let samples = try await mic.capture(durationSeconds: 3) { level in
            counter.record(level)
        }
        XCTAssertEqual(samples.count, 24000)
        let snap = counter.snapshot
        print("MIC_DEVICE_TEST samples=\(samples.count) rms=\(AudioMatchProtocol.rms(samples)) levelCallbacks=\(snap.0) maxLevel=\(snap.1)")
        XCTAssertGreaterThan(snap.0, 5)

        // 验证 cancel 立即终止
        let mic2 = MicrophoneCapture()
        let task = Task { try await mic2.capture(durationSeconds: 6, onLevel: nil) }
        try await Task.sleep(nanoseconds: 300_000_000)
        mic2.cancel()
        do {
            _ = try await task.value
            XCTFail("cancel 后采集不应正常返回样本")
        } catch is CancellationError {
            // 预期
        }
    }

    func testRealSystemAudioCaptureWhenDeviceFlagSet() async throws {
        guard ProcessInfo.processInfo.environment["NCRUST_AM_DEVICE"] == "1" else {
            throw XCTSkip("设置 NCRUST_AM_DEVICE=1 且授予屏幕录制权限后运行系统内录测试")
        }
        let sys = SystemAudioCapture(excludeCurrentProcessAudio: false)
        let counter = LevelCounter()
        let samples = try await sys.capture(durationSeconds: 3) { level in
            counter.record(level)
        }
        XCTAssertEqual(samples.count, 24000)
        let snap = counter.snapshot
        print("SYS_DEVICE_TEST samples=\(samples.count) rms=\(AudioMatchProtocol.rms(samples)) levelCallbacks=\(snap.0) maxLevel=\(snap.1)")
        XCTAssertGreaterThan(snap.0, 5)
    }

    func testMicrophoneWithoutInputHardwareThrowsCleanlyOrHardwarePresent() async throws {
        if !MicrophoneHardware.hasInputHardware {
            let mic = MicrophoneCapture()
            do {
                _ = try await mic.capture(durationSeconds: 3, onLevel: nil)
                XCTFail("无输入硬件时麦克风采集应抛 noInputDevice，绝不能崩溃或返回成功")
            } catch AudioCaptureError.noInputDevice {
                // 预期：安全抛错而非访问 AVAudioEngine.inputNode.inputFormat 崩溃
            } catch {
                XCTFail("无输入硬件时应抛 AudioCaptureError.noInputDevice，实际：\(error)")
            }
        } else {
            XCTAssertTrue(MicrophoneHardware.inputChannelCount > 0)
        }
    }
}
