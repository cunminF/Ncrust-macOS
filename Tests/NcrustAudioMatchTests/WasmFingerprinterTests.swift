import XCTest
import Foundation
import AppKit
@testable import NcrustAudioMatch

private struct AMTestTimeoutError: Error {}

private func amWithTimeout<T>(seconds: TimeInterval, _ operation: @escaping @MainActor () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { @MainActor in
            try await operation()
        }
        group.addTask { @MainActor in
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw AMTestTimeoutError()
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw AMTestTimeoutError() }
        return first
    }
}

private final class TerminationFlag {
    private let lock = NSLock()
    private var done = false
    func mark() {
        lock.lock()
        done = true
        lock.unlock()
    }
    var isDone: Bool {
        lock.lock()
        defer { lock.unlock() }
        return done
    }
}

private func runProcessAsync(_ executable: String, arguments: [String], timeoutSeconds: TimeInterval = 30) async throws -> (status: Int32, stdout: String, stderr: String) {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("am-proc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let outURL = tempDir.appendingPathComponent("stdout.txt")
    let errURL = tempDir.appendingPathComponent("stderr.txt")
    FileManager.default.createFile(atPath: outURL.path, contents: Data())
    FileManager.default.createFile(atPath: errURL.path, contents: Data())
    let outHandle = try FileHandle(forWritingTo: outURL)
    let errHandle = try FileHandle(forWritingTo: errURL)
    defer {
        try? outHandle.close()
        try? errHandle.close()
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = outHandle
    process.standardError = errHandle

    let flag = TerminationFlag()
    process.terminationHandler = { _ in flag.mark() }
    try process.run()

    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while !flag.isDone {
        if Date() > deadline {
            process.terminate()
            throw AMTestTimeoutError()
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        try Task.checkCancellation()
    }
    try? outHandle.synchronize()
    try? errHandle.synchronize()
    let outData = (try? Data(contentsOf: outURL)) ?? Data()
    let errData = (try? Data(contentsOf: errURL)) ?? Data()
    return (process.terminationStatus, String(data: outData, encoding: .utf8) ?? "", String(data: errData, encoding: .utf8) ?? "")
}

private func makeFloat32LEData(_ samples: [Float]) -> Data {
    var data = Data()
    data.reserveCapacity(samples.count * 4)
    for s in samples {
        var bits = s.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }
    return data
}

@MainActor
final class WasmFingerprinterTests: XCTestCase {
    // Node 参考宿主（afp.js + afp.wasm.js）对下方 signalA / signalB 计算的固定指纹。
    // 已验证 Swift `sin` 生成的 Float32 小端字节与 Node `Math.sin` 逐字节一致（SHA-256 一致）。
    static let goldenFP_A = "uLsYcabnjbmgFsxqyv/mkZoFEdC1Xl9UO2/XY36Uegs5egD0O+MISDgXeaAa8Np8tRR/dUz9d4cs6nlyM82+hnFzvz/46oSfgY9CgQd9gfpojkCGkDGmIWXTj/u5qcF/IvrxMM2xPGTFJ+m6XBePNDHsKvI8ICCddu5cusOO5UjbjAFOlMoSjZC10GVIRIFo"
    static let goldenFP_B = "BPBgAIhNI/UCi+BVkYdmCYqYmCR6bRvFITGKghlO+nk0sm3sIbhPNzSu9qwZ4/cu7qnAzZjyEJr5ENMZHJe0vIn1wvTTIYMA5uAhhSjJWYTfpoLATIjxFNwlKo3dElOvsgBS2eqtoj/N38cJ1NgfX2HfsxL/dnbW6eB0UKwvibPbWoL6f1NIV4NVZNqa/G0k6MD5lj9M9Aewk3nuHTBEr4bDHzKIUw8EQlnHq7irSgVSZekWFOhdmTbCsjRlYRK6pYolS8uAhBJhvDnzKU9QHaG21Cv8DSqIw8Vs1foGbDIOiTfJlfy4KmcUiV+TUX6KRR3ITYkm5SpH9PO+1JsjesXKjaCSl1eoquF7SAE7e6u1qPsvEorPO+M6SDZwP20QeCx03UfP/8DoxW61EeNfCBEtbuNhZ6xqHPiRDWjfv9ATZb+aXFdTGi+jtkzyRqwMFL/gNnq9v6gRI1UI4bGs0NTN5S9mAjuGFH9cdFhHTFid5JZ0KbEeX8rQCEINaGxuZDjbJfU51zWiacZOxM8We7vLIH60HLW6C6qf5fjs0mezrS2i2r4wA+UDawweZSFjNWunW9jkEgAtXPMTIgAYHNM63By8icYEWYCoBX8hnpI="

    static var assetDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // NcrustAudioMatchTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // macos
            .appendingPathComponent("Sources/NcrustApp/Resources/audio_match", isDirectory: true)
    }

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
    }

    static func signalA() -> [Float] {
        (0..<24000).map { i in
            let t = Double(i) / 8000.0
            let env = 0.6 + 0.4 * sin(2 * Double.pi * 1.5 * t + 0.2)
            return Float((0.3 * sin(2 * Double.pi * 440 * t)
                + 0.2 * sin(2 * Double.pi * 880 * t + 0.3)
                + 0.12 * sin(2 * Double.pi * 1320 * t + 0.7 * sin(2 * Double.pi * 3 * t))) * env)
        }
    }

    static func signalB() -> [Float] {
        let notes: [Double] = [261.63, 329.63, 392.0, 523.25, 440.0, 329.63, 293.66, 392.0]
        return (0..<48000).map { i in
            let t = Double(i) / 8000.0
            let noteIdx = Int(floor(t / 0.25)) % notes.count
            let f = notes[noteIdx]
            let s = sin(2 * Double.pi * 2 * t)
            let env = 0.5 + 0.5 * (s * s)
            return Float((0.32 * sin(2 * Double.pi * f * t)
                + 0.13 * sin(4 * Double.pi * f * t + 0.4)
                + 0.09 * sin(2 * Double.pi * (f * 1.5) * t + 0.9)) * env)
        }
    }

    func testAssetDirectoryAndDefaultLookup() throws {
        for file in ["index.html", "afp.js", "afp.wasm.js"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: Self.assetDir.appendingPathComponent(file).path), "缺少 \(file)")
        }
        XCTAssertNotNil(WasmFingerprinter.defaultAssetDirectory())

        // 验证真实 dist/Ncrust.app 打包布局（NcrustMacOS_NcrustApp.bundle/Contents/Resources/audio_match）也能被找到
        let repoMacDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appURL = repoMacDir.appendingPathComponent("dist/Ncrust.app", isDirectory: true)
        if FileManager.default.fileExists(atPath: appURL.path), let bundle = Bundle(path: appURL.path) {
            let found = WasmFingerprinter.defaultAssetDirectory(bundle: bundle)
            XCTAssertNotNil(found, "应能在 Ncrust.app/Contents/Resources 下找到 NcrustMacOS_NcrustApp.bundle 内的 audio_match")
            XCTAssertTrue(found?.path.hasSuffix("NcrustMacOS_NcrustApp.bundle/Contents/Resources/audio_match") ?? false)
        }
    }

    func testInvalidSampleCountThrowsWithoutTruncation() async throws {
        let fp = WasmFingerprinter(assetDirectory: Self.assetDir)
        defer { fp.shutdown() }
        for badCount in [0, 1, 8000, 16000, 23999, 24001, 47999, 48001, 96000] {
            do {
                _ = try await fp.generate(samples: [Float](repeating: 0.1, count: badCount))
                XCTFail("样本数 \(badCount) 应抛错，不应截断或补齐")
            } catch let error as WasmFingerprintError {
                XCTAssertEqual(error, .invalidSampleCount(badCount))
            }
        }
    }

    func testGoldenFingerprintsReuseAndFreshInstanceConsistency() async throws {
        let fpA = Self.signalA()
        let fpB = Self.signalB()
        XCTAssertEqual(fpA.count, 24000)
        XCTAssertEqual(fpB.count, 48000)

        let shared = WasmFingerprinter(assetDirectory: Self.assetDir)
        defer { shared.shutdown() }

        let firstA = try await amWithTimeout(seconds: 30) {
            try await shared.generate(samples: fpA)
        }
        let firstB = try await amWithTimeout(seconds: 30) {
            try await shared.generate(samples: fpB)
        }
        let secondA = try await amWithTimeout(seconds: 30) {
            try await shared.generate(samples: fpA)
        }
        let secondB = try await amWithTimeout(seconds: 30) {
            try await shared.generate(samples: fpB)
        }

        XCTAssertEqual(firstA, Self.goldenFP_A)
        XCTAssertEqual(firstB, Self.goldenFP_B)
        XCTAssertEqual(secondA, firstA, "同一 WebView 实例重跑同一信号必须完全一致")
        XCTAssertEqual(secondB, firstB, "跑过其他信号后再跑 6 秒信号也必须一致（无状态污染）")
        XCTAssertNotEqual(firstA, firstB)

        let fresh1 = WasmFingerprinter(assetDirectory: Self.assetDir)
        defer { fresh1.shutdown() }
        let freshA = try await amWithTimeout(seconds: 30) {
            try await fresh1.generate(samples: fpA)
        }
        let freshB = try await amWithTimeout(seconds: 30) {
            try await fresh1.generate(samples: fpB)
        }
        let freshA2 = try await amWithTimeout(seconds: 30) {
            try await fresh1.generate(samples: fpA)
        }
        XCTAssertEqual(freshA, firstA, "全新实例结果必须与复用实例完全一致")
        XCTAssertEqual(freshB, firstB)
        XCTAssertEqual(freshA2, firstA)

        // shutdown 后同一实例仍可重新初始化跑通
        shared.shutdown()
        let afterShutdown = try await amWithTimeout(seconds: 30) {
            try await shared.generate(samples: fpA)
        }
        XCTAssertEqual(afterShutdown, Self.goldenFP_A)
    }

    func testConcurrentGenerateSerializedCorrectly() async throws {
        let shared = WasmFingerprinter(assetDirectory: Self.assetDir)
        defer { shared.shutdown() }
        let a = Self.signalA()
        let b = Self.signalB()

        let t1 = Task { @MainActor in try await shared.generate(samples: a) }
        let t2 = Task { @MainActor in try await shared.generate(samples: b) }
        let t3 = Task { @MainActor in try await shared.generate(samples: a) }
        let t4 = Task { @MainActor in try await shared.generate(samples: b) }
        let results = try await amWithTimeout(seconds: 45) {
            try await [t1.value, t2.value, t3.value, t4.value]
        }
        XCTAssertEqual(results[0], Self.goldenFP_A)
        XCTAssertEqual(results[1], Self.goldenFP_B)
        XCTAssertEqual(results[2], Self.goldenFP_A)
        XCTAssertEqual(results[3], Self.goldenFP_B)
    }

    func testNodeReferenceCrossValidationByteExact() async throws {
        let nodePath = "/opt/homebrew/bin/node"
        guard FileManager.default.fileExists(atPath: nodePath) else {
            throw XCTSkip("未找到 \(nodePath)，跳过 Node 交叉验证")
        }

        let wk = WasmFingerprinter(assetDirectory: Self.assetDir)
        defer { wk.shutdown() }
        let pcmA = Self.signalA()
        let pcmB = Self.signalB()
        let wkFP_A = try await amWithTimeout(seconds: 30) { try await wk.generate(samples: pcmA) }
        let wkFP_B = try await amWithTimeout(seconds: 30) { try await wk.generate(samples: pcmB) }

        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("ncrust-am-node-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let scriptURL = workDir.appendingPathComponent("run_fp.js")
        let script = """
        'use strict';
        const fs = require('fs');
        const path = require('path');
        const assetDir = process.argv[2];
        const pcmPath = process.argv[3];
        const { GenerateFP } = require(path.join(assetDir, 'afp.js'));
        const raw = fs.readFileSync(pcmPath);
        const arr = new Float32Array(raw.buffer, raw.byteOffset, raw.byteLength / 4);
        GenerateFP(arr).then(fp => {
          process.stdout.write('\\nNCRUST_FP=' + fp + '\\n');
        }).catch(err => {
          process.stderr.write('NCRUST_FP_ERR=' + String(err) + '\\n');
          process.exit(2);
        });
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)

        func nodeFingerprint(_ samples: [Float], label: String) async throws -> String {
            let pcmURL = workDir.appendingPathComponent("\(label).f32")
            try makeFloat32LEData(samples).write(to: pcmURL, options: .atomic)
            let result = try await amWithTimeout(seconds: 30) {
                try await runProcessAsync(nodePath, arguments: [scriptURL.path, Self.assetDir.path, pcmURL.path], timeoutSeconds: 25)
            }
            XCTAssertEqual(result.status, 0, "Node 退出码非 0，stderr: \(result.stderr)")
            for line in result.stdout.split(separator: "\n") where line.hasPrefix("NCRUST_FP=") {
                return String(line.dropFirst("NCRUST_FP=".count))
            }
            XCTFail("Node stdout 未包含 NCRUST_FP= 行：\(result.stdout)，stderr: \(result.stderr)")
            return ""
        }

        let nodeFP_A = try await nodeFingerprint(pcmA, label: "a")
        let nodeFP_B = try await nodeFingerprint(pcmB, label: "b")

        print("NODE_XCHECK_A_EQUAL=\(nodeFP_A == wkFP_A) len=\(nodeFP_A.count)")
        print("NODE_XCHECK_B_EQUAL=\(nodeFP_B == wkFP_B) len=\(nodeFP_B.count)")
        XCTAssertFalse(nodeFP_A.isEmpty)
        XCTAssertFalse(nodeFP_B.isEmpty)
        XCTAssertEqual(nodeFP_A.utf8.count, wkFP_A.utf8.count)
        XCTAssertEqual(nodeFP_B.utf8.count, wkFP_B.utf8.count)
        XCTAssertEqual(nodeFP_A, wkFP_A, "WKWebView 与 Node 对 3 秒信号的指纹必须逐字节一致")
        XCTAssertEqual(nodeFP_B, wkFP_B, "WKWebView 与 Node 对 6 秒信号的指纹必须逐字节一致")
        XCTAssertEqual(nodeFP_A, Self.goldenFP_A)
        XCTAssertEqual(nodeFP_B, Self.goldenFP_B)
    }
}
