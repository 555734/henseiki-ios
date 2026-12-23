import Foundation

/// MD5 in plain Swift (CryptoKit is not available on Linux). Only for FLAC's STREAMINFO checksum, as the format asks.
public struct MD5Hasher {
    private var state: [UInt32] = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476]
    private var pending = [UInt8]()
    private var total: UInt64 = 0

    private static let s: [UInt32] = [7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
                                      5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
                                      4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
                                      6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21]
    private static let k: [UInt32] = (0..<64).map { UInt32(truncatingIfNeeded: Int64(abs(sin(Double($0 + 1))) * 4294967296.0)) }

    public init() {}

    public mutating func update(_ bytes: UnsafeRawBufferPointer) {
        total += UInt64(bytes.count)
        pending.append(contentsOf: bytes)
        var offset = 0
        while pending.count - offset >= 64 {
            pending.withUnsafeBufferPointer { process($0.baseAddress! + offset) }
            offset += 64
        }
        if offset > 0 { pending.removeFirst(offset) }
    }

    public mutating func update(_ data: Data) { data.withUnsafeBytes { update($0) } }
    public mutating func update(_ bytes: [UInt8]) { bytes.withUnsafeBytes { update($0) } }

    public mutating func finalize() -> [UInt8] {
        let bitLength = total &* 8
        var tail = pending
        tail.append(0x80)
        while tail.count % 64 != 56 { tail.append(0) }
        for shift in stride(from: 0, through: 56, by: 8) { tail.append(UInt8((bitLength >> UInt64(shift)) & 0xff)) }
        tail.withUnsafeBufferPointer { buffer in
            var i = 0
            while i < buffer.count { process(buffer.baseAddress! + i); i += 64 }
        }
        var out = [UInt8]()
        for word in state { for shift in stride(from: 0, through: 24, by: 8) { out.append(UInt8((word >> UInt32(shift)) & 0xff)) } }
        return out
    }

    private mutating func process(_ block: UnsafePointer<UInt8>) {
        var m = [UInt32](repeating: 0, count: 16)
        for i in 0..<16 {
            m[i] = UInt32(block[i * 4]) | (UInt32(block[i * 4 + 1]) << 8) | (UInt32(block[i * 4 + 2]) << 16) | (UInt32(block[i * 4 + 3]) << 24)
        }
        var a = state[0], b = state[1], c = state[2], d = state[3]
        for i in 0..<64 {
            var f: UInt32
            var g: Int
            switch i {
            case 0..<16: f = (b & c) | (~b & d); g = i
            case 16..<32: f = (d & b) | (~d & c); g = (5 * i + 1) % 16
            case 32..<48: f = b ^ c ^ d; g = (3 * i + 5) % 16
            default: f = c ^ (b | ~d); g = (7 * i) % 16
            }
            f = f &+ a &+ MD5Hasher.k[i] &+ m[g]
            a = d; d = c; c = b
            b = b &+ ((f << MD5Hasher.s[i]) | (f >> (32 - MD5Hasher.s[i])))
        }
        state[0] = state[0] &+ a; state[1] = state[1] &+ b; state[2] = state[2] &+ c; state[3] = state[3] &+ d
    }

    public static func hex(of data: Data) -> String {
        var h = MD5Hasher(); h.update(data)
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
