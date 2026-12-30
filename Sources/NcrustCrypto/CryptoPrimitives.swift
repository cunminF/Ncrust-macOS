import CommonCrypto
import Compression
import CryptoKit
import Foundation
import Security

enum CryptoPrimitiveError: Error {
    case invalidKeySize(Int)
    case invalidIVSize(Int)
    case cryptFailed(CCCryptorStatus)
    case invalidGzipData
}

func hexStringLowercase(_ data: Data) -> String {
    let table = Array("0123456789abcdef".utf8)
    var out = [UInt8]()
    out.reserveCapacity(data.count * 2)
    for byte in data {
        out.append(table[Int(byte >> 4)])
        out.append(table[Int(byte & 0x0f)])
    }
    return String(decoding: out, as: UTF8.self)
}

func dataFromHex(_ hex: String) -> Data? {
    let chars = Array(hex.utf8)
    guard chars.count % 2 == 0 else { return nil }
    var out = Data()
    out.reserveCapacity(chars.count / 2)
    func value(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 65 + 10
        case 97...102: return c - 97 + 10
        default: return nil
        }
    }
    var i = 0
    while i < chars.count {
        guard let hi = value(chars[i]), let lo = value(chars[i + 1]) else { return nil }
        out.append((hi << 4) | lo)
        i += 2
    }
    return out
}

func secureRandomData(count: Int) -> Data {
    var data = Data(count: count)
    let status = data.withUnsafeMutableBytes { buffer -> Int32 in
        guard let base = buffer.baseAddress, count > 0 else { return Int32(errSecSuccess) }
        return SecRandomCopyBytes(kSecRandomDefault, count, base)
    }
    precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
    return data
}

func md5HexLowercase(_ text: String) -> String {
    hexStringLowercase(Data(Insecure.MD5.hash(data: Data(text.utf8))))
}

func hmacSHA256(key: Data, message: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
}

func aesECBCrypt(data: Data, key: Data, encrypt: Bool) throws -> Data {
    guard key.count == 16 || key.count == 24 || key.count == 32 else {
        throw CryptoPrimitiveError.invalidKeySize(key.count)
    }
    if !encrypt, data.isEmpty || data.count % kCCBlockSizeAES128 != 0 {
        throw CryptoPrimitiveError.cryptFailed(CCCryptorStatus(kCCDecodeError))
    }
    let bufferCapacity = data.count + kCCBlockSizeAES128
    let options = encrypt ? CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding) : CCOptions(kCCOptionECBMode)
    var out = Data(count: bufferCapacity)
    var moved = 0
    let status: CCCryptorStatus = out.withUnsafeMutableBytes { outBuf in
        data.withUnsafeBytes { inBuf in
            key.withUnsafeBytes { keyBuf in
                CCCrypt(
                    CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    options,
                    keyBuf.baseAddress,
                    key.count,
                    nil,
                    inBuf.baseAddress,
                    data.count,
                    outBuf.baseAddress,
                    bufferCapacity,
                    &moved
                )
            }
        }
    }
    guard status == kCCSuccess else { throw CryptoPrimitiveError.cryptFailed(status) }
    out.count = moved
    if !encrypt {
        // CommonCrypto 一次性解密不严格校验 PKCS#7 填充，这里按 Java PKCS5Padding 语义严格校验。
        guard let last = out.last, last >= 1, Int(last) <= kCCBlockSizeAES128, Int(last) <= out.count else {
            throw CryptoPrimitiveError.cryptFailed(CCCryptorStatus(kCCDecodeError))
        }
        let padLength = Int(last)
        let startIndex = out.count - padLength
        for i in startIndex..<out.count where out[i] != last {
            throw CryptoPrimitiveError.cryptFailed(CCCryptorStatus(kCCDecodeError))
        }
        out.removeLast(padLength)
    }
    return out
}

func aesCBCEncrypt(data: Data, key: Data, iv: Data) throws -> Data {
    guard key.count == 16 || key.count == 24 || key.count == 32 else {
        throw CryptoPrimitiveError.invalidKeySize(key.count)
    }
    guard iv.count == kCCBlockSizeAES128 else {
        throw CryptoPrimitiveError.invalidIVSize(iv.count)
    }
    let bufferCapacity = data.count + kCCBlockSizeAES128
    var out = Data(count: bufferCapacity)
    var moved = 0
    let status: CCCryptorStatus = out.withUnsafeMutableBytes { outBuf in
        data.withUnsafeBytes { inBuf in
            key.withUnsafeBytes { keyBuf in
                iv.withUnsafeBytes { ivBuf in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyBuf.baseAddress,
                        key.count,
                        ivBuf.baseAddress,
                        inBuf.baseAddress,
                        data.count,
                        outBuf.baseAddress,
                        bufferCapacity,
                        &moved
                    )
                }
            }
        }
    }
    guard status == kCCSuccess else { throw CryptoPrimitiveError.cryptFailed(status) }
    out.count = moved
    return out
}

func gunzipData(_ data: Data) throws -> Data {
    let bytes = [UInt8](data)
    guard bytes.count >= 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else {
        throw CryptoPrimitiveError.invalidGzipData
    }
    let flags = bytes[3]
    var pos = 10

    if flags & 0x04 != 0 {
        guard pos + 2 <= bytes.count else { throw CryptoPrimitiveError.invalidGzipData }
        let xlen = Int(bytes[pos]) | (Int(bytes[pos + 1]) << 8)
        pos += 2 + xlen
        guard pos <= bytes.count else { throw CryptoPrimitiveError.invalidGzipData }
    }
    if flags & 0x08 != 0 {
        while pos < bytes.count && bytes[pos] != 0 { pos += 1 }
        guard pos < bytes.count else { throw CryptoPrimitiveError.invalidGzipData }
        pos += 1
    }
    if flags & 0x10 != 0 {
        while pos < bytes.count && bytes[pos] != 0 { pos += 1 }
        guard pos < bytes.count else { throw CryptoPrimitiveError.invalidGzipData }
        pos += 1
    }
    if flags & 0x02 != 0 {
        pos += 2
    }
    guard pos <= bytes.count - 8 else { throw CryptoPrimitiveError.invalidGzipData }

    let srcCount = bytes.count - 8 - pos
    let expectedCRC = UInt32(bytes[bytes.count - 8])
        | (UInt32(bytes[bytes.count - 7]) << 8)
        | (UInt32(bytes[bytes.count - 6]) << 16)
        | (UInt32(bytes[bytes.count - 5]) << 24)
    let isize = Int(
        UInt32(bytes[bytes.count - 4])
            | (UInt32(bytes[bytes.count - 3]) << 8)
            | (UInt32(bytes[bytes.count - 2]) << 16)
            | (UInt32(bytes[bytes.count - 1]) << 24)
    )
    var capacity = max(isize + 64, 1024)
    let maxCapacity = 512 * 1024 * 1024

    while capacity <= maxCapacity {
        var out = [UInt8](repeating: 0, count: capacity)
        let written = bytes.withUnsafeBufferPointer { srcPtr -> Int in
            out.withUnsafeMutableBufferPointer { dstPtr -> Int in
                compression_decode_buffer(
                    dstPtr.baseAddress!,
                    capacity,
                    srcPtr.baseAddress! + pos,
                    srcCount,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        if written > 0 && written < capacity {
            let result = Data(out[0..<written])
            guard UInt32(truncatingIfNeeded: result.count) == UInt32(truncatingIfNeeded: isize),
                  crc32IEEE(result) == expectedCRC else {
                throw CryptoPrimitiveError.invalidGzipData
            }
            return result
        }
        if written == 0 && isize == 0 && expectedCRC == 0 {
            let deflateBytes = Array(bytes[pos..<(pos + srcCount)])
            let emptyFixedBlock = deflateBytes == [0x03, 0x00]
            let emptyStoredBlock = deflateBytes == [0x01, 0x00, 0x00, 0xff, 0xff]
            if emptyFixedBlock || emptyStoredBlock {
                return Data()
            }
            throw CryptoPrimitiveError.invalidGzipData
        }
        capacity *= 2
    }
    throw CryptoPrimitiveError.invalidGzipData
}

private let crc32Table: [UInt32] = (0..<256).map { i -> UInt32 in
    var c = UInt32(i)
    for _ in 0..<8 {
        c = (c & 1) != 0 ? (0xedb88320 ^ (c >> 1)) : (c >> 1)
    }
    return c
}

private func crc32IEEE(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xffffffff
    for byte in data {
        crc = crc32Table[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8)
    }
    return crc ^ 0xffffffff
}

enum BigIntModPow {
    static func modPow(baseBigEndian: Data, exponentBigEndian: Data, modulusBigEndian: Data) -> Data {
        let modulus = stripLeadingZeros(modulusBigEndian)
        let mLen = modulus.count
        let limbCount = mLen + 1

        let m = toLE(modulus, count: limbCount)
        var base = toLE(stripLeadingZeros(baseBigEndian), count: limbCount)
        while compareLE(base, m) >= 0 {
            base = subLE(base, m)
        }
        var result = [UInt8](repeating: 0, count: limbCount)
        result[0] = 1

        for byte in exponentBigEndian {
            for shift in stride(from: 7, through: 0, by: -1) {
                result = mulModLE(result, result, m)
                if (byte >> shift) & 1 != 0 {
                    result = mulModLE(result, base, m)
                }
            }
        }
        return fromLE(result, byteCount: mLen)
    }

    private static func stripLeadingZeros(_ data: Data) -> Data {
        var slice = data[...]
        while slice.count > 1 && slice.first == 0 {
            slice = slice.dropFirst()
        }
        return Data(slice)
    }

    private static func toLE(_ bigEndian: Data, count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        let bytes = Array(bigEndian)
        let n = Swift.min(bytes.count, count)
        for i in 0..<n {
            out[i] = bytes[bytes.count - 1 - i]
        }
        return out
    }

    private static func fromLE(_ le: [UInt8], byteCount: Int) -> Data {
        var out = [UInt8](repeating: 0, count: byteCount)
        for i in 0..<byteCount {
            out[i] = le[byteCount - 1 - i]
        }
        return Data(out)
    }

    private static func compareLE(_ a: [UInt8], _ b: [UInt8]) -> Int {
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            if a[i] != b[i] {
                return a[i] < b[i] ? -1 : 1
            }
        }
        return 0
    }

    private static func addLE(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: a.count)
        var carry: UInt16 = 0
        for i in 0..<a.count {
            let sum = UInt16(a[i]) + UInt16(b[i]) + carry
            out[i] = UInt8(sum & 0xff)
            carry = sum >> 8
        }
        return out
    }

    private static func subLE(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: a.count)
        var borrow: Int = 0
        for i in 0..<a.count {
            let diff = Int(a[i]) - Int(b[i]) - borrow
            if diff < 0 {
                out[i] = UInt8(diff + 256)
                borrow = 1
            } else {
                out[i] = UInt8(diff)
                borrow = 0
            }
        }
        return out
    }

    private static func addModLE(_ a: [UInt8], _ b: [UInt8], _ m: [UInt8]) -> [UInt8] {
        let sum = addLE(a, b)
        if compareLE(sum, m) >= 0 {
            return subLE(sum, m)
        }
        return sum
    }

    private static func mulModLE(_ a: [UInt8], _ b: [UInt8], _ m: [UInt8]) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: a.count)
        var addend = a
        for i in 0..<(b.count * 8) {
            if (b[i >> 3] >> (i & 7)) & 1 != 0 {
                result = addModLE(result, addend, m)
            }
            addend = addModLE(addend, addend, m)
        }
        return result
    }
}
