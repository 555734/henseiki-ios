import Foundation

/// Lossless storage of readings for the library (the Android app's `Flac`, build 122): the app's 16-bit mono WAV
/// ([WavFileWriter], [AudioDsp.sampleRate]) as FLAC and back, every sample the same.
///
/// The encoder writes the FLAC subset any decoder reads (AVAudioPlayer plays it): fixed blocks of [block] samples, each a
/// CONSTANT, VERBATIM or FIXED (orders 0 to 4, partitioned Rice residuals) subframe, whichever is smallest, the stream's
/// MD5 in STREAMINFO and a SEEKTABLE every [seekSeconds] seconds. The decoder reads what the encoder writes and checks
/// every frame's CRC-16 and the MD5. The bytes are the same as the Android app's for the same WAV.
public enum Flac {
    public static let block = 4096
    static let seekSeconds = 10
    static let seekTableAt = 42
    static let seekPoint = 18
    static let maxPartitionOrder = 6

    public struct Info: Equatable {
        public let sampleRate: Int
        public let samples: Int64
        public var durationMs: Int { Int(samples * 1000 / Int64(max(sampleRate, 1))) }
    }

    public static func isFlac(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = handle.readData(ofLength: 43)
        return head.count > 42 && Array(head.prefix(4)) == Array("fLaC".utf8)
    }

    /// Samples in [url]: a FLAC stream's from STREAMINFO, a WAV's from its length; nil when unreadable.
    public static func samples(_ url: URL) -> Int64? {
        if isFlac(url) { return try? info(url).samples }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? -1
        return size >= 44 ? (size - 44) / 2 : nil
    }

    /// Whether the app can play [url]: a complete WAV of its own format, or a FLAC stream.
    public static func playable(_ url: URL) -> Bool { SynthesisCache.isCompleteWave(url) || isFlac(url) }

    public static func info(_ url: URL) throws -> Info {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let head = [UInt8](handle.readData(ofLength: 42))
        guard head.count == 42, Array(head.prefix(4)) == Array("fLaC".utf8), head[4] & 0x7f == 0 else { throw EngineError.message("FLAC ではありません") }
        let r = BitReader(bytes: Array(head[18...]))
        let rate = try r.bits(20); _ = try r.bits(3); _ = try r.bits(5)
        let high = try r.bits(4), low = try r.bits(32)
        let samples = (Int64(high) << 32) | Int64(low)
        return Info(sampleRate: rate, samples: samples)
    }

    // MARK: - encoding

    /// Encodes the PCM16 mono WAV [wav] (44-byte header, as [WavFileWriter] writes it) to [flac].
    public static func encode(wav: URL, flac: URL, cancelled: () -> Bool = { false }) throws {
        guard SynthesisCache.isCompleteWave(wav) else { throw EngineError.message("未完了の音声は保存できません") }
        let input = try FileHandle(forReadingFrom: wav)
        defer { try? input.close() }
        let total = Int64(input.seekToEndOfFile() - 44) / 2
        input.seek(toFileOffset: 44)
        let perPoint = Int64(seekSeconds * AudioDsp.sampleRate)
        let points = max(1, Int((total + perPoint - 1) / perPoint))
        let firstFrame = seekTableAt + 4 + points * seekPoint
        FileManager.default.createFile(atPath: flac.path, contents: Data(count: firstFrame))
        let output = try FileHandle(forWritingTo: flac)
        defer { try? output.close() }
        output.seekToEndOfFile()
        var md5 = MD5Hasher()
        var offsets = [Int64]()
        var minFrame = Int.max, maxFrame = 0
        var samples = [Int](repeating: 0, count: block)
        let encoder = FrameEncoder()
        var done: Int64 = 0, frame: Int64 = 0, at: Int64 = 0
        var buffered = Data()
        while done < total {
            if cancelled() { throw EngineError.cancelled }
            let n = Int(min(Int64(block), total - done))
            let raw = input.readData(ofLength: n * 2)
            guard raw.count == n * 2 else { throw EngineError.message("音声を読み込めません") }
            md5.update(raw)
            raw.withUnsafeBytes { p in
                for i in 0..<n { samples[i] = Int(Int16(littleEndian: p.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) }
            }
            let bytes = encoder.frame(samples, n, frame)
            buffered.append(contentsOf: encoder.out.buf[0..<bytes])
            if buffered.count >= 1 << 16 { output.write(buffered); buffered.removeAll(keepingCapacity: true) }
            offsets.append(at); at += Int64(bytes)
            minFrame = min(minFrame, bytes); maxFrame = max(maxFrame, bytes)
            done += Int64(n); frame += 1
        }
        if !buffered.isEmpty { output.write(buffered) }
        let w = BitWriter(capacity: firstFrame)
        w.bytes(Array("fLaC".utf8))
        w.put(0, 1); w.put(0, 7); w.put(34, 24)               // STREAMINFO, not last
        w.put(block, 16); w.put(block, 16)
        w.put(offsets.isEmpty ? 0 : minFrame, 24); w.put(maxFrame, 24)
        w.put(AudioDsp.sampleRate, 20); w.put(0, 3); w.put(15, 5)
        w.put(Int(total >> 32), 4); w.put(Int(total & 0xffffffff), 32)
        w.bytes(md5.finalize())
        w.put(1, 1); w.put(3, 7); w.put(points * seekPoint, 24) // SEEKTABLE, the last metadata block
        for k in 0..<points {
            let index = Int(Int64(k) * perPoint / Int64(block))
            if index < offsets.count && (k == 0 || index > Int(Int64(k - 1) * perPoint / Int64(block))) {
                let start = Int64(index) * Int64(block)
                w.long(start); w.long(offsets[index]); w.put(Int(min(Int64(block), total - start)), 16)
            } else { w.long(-1); w.long(0); w.put(0, 16) } // a placeholder point
        }
        guard w.length == firstFrame else { throw EngineError.message("FLAC の見出しの長さが合いません") }
        output.seek(toFileOffset: 0)
        output.write(Data(w.buf[0..<w.length]))
        output.synchronizeFile()
    }

    final class BitWriter {
        var buf: [UInt8]
        var length = 0
        private var acc: UInt64 = 0
        private var pending = 0

        init(capacity: Int) { buf = [UInt8](repeating: 0, count: max(capacity, 16)) }
        func reset() { length = 0; acc = 0; pending = 0 }

        private func byte(_ v: UInt64) {
            if length == buf.count { buf += [UInt8](repeating: 0, count: buf.count) }
            buf[length] = UInt8(truncatingIfNeeded: v); length += 1
        }

        /// The low [n] bits of [value], most significant first; n <= 32.
        func put(_ value: Int, _ n: Int) {
            if n == 0 { return }
            acc = (acc << UInt64(n)) | (UInt64(truncatingIfNeeded: value) & ((1 << UInt64(n)) - 1))
            pending += n
            while pending >= 8 { pending -= 8; byte(acc >> UInt64(pending)) }
            acc &= (1 << UInt64(pending)) - 1
        }

        func long(_ v: Int64) { put(Int(truncatingIfNeeded: v >> 32), 32); put(Int(truncatingIfNeeded: v), 32) }
        func bytes(_ b: [UInt8]) { for x in b { put(Int(x), 8) } }
        func unary(_ q: Int) { var left = q; while left >= 31 { put(0, 31); left -= 31 }; put(1, left + 1) }
        func align() { if pending > 0 { put(0, 8 - pending) } }
    }

    final class FrameEncoder {
        let out = BitWriter(capacity: Flac.block * 3)
        private var residual = [Int](repeating: 0, count: Flac.block)
        private var zigzag = [UInt32](repeating: 0, count: Flac.block)
        private var params = [Int](repeating: 0, count: 1 << Flac.maxPartitionOrder)
        private var bestParams = [Int](repeating: 0, count: 1 << Flac.maxPartitionOrder)

        /// One frame of [n] samples into [out]; returns its length in bytes.
        func frame(_ s: [Int], _ n: Int, _ number: Int64) -> Int {
            out.reset()
            out.put(0x3ffe, 14); out.put(0, 1); out.put(0, 1)
            out.put(n == Flac.block ? 12 : 7, 4)   // 4096, or a 16-bit size at the end of the header
            out.put(0, 4)                          // the rate from STREAMINFO
            out.put(0, 4)                          // one channel
            out.put(4, 3); out.put(0, 1)           // 16 bits a sample
            utf8(number)
            if n != Flac.block { out.put(n - 1, 16) }
            out.put(Flac.crc8(out.buf, out.length), 8)
            subframe(s, n)
            out.align()
            out.put(Flac.crc16(out.buf, out.length), 16)
            return out.length
        }

        private func utf8(_ v: Int64) {
            precondition(v >= 0 && v < 0x8000_0000)
            if v < 0x80 { out.put(Int(v), 8); return }
            var extra = v < 0x800 ? 1 : v < 0x10000 ? 2 : v < 0x200000 ? 3 : v < 0x4000000 ? 4 : 5
            out.put(((0xff << (7 - extra)) & 0xff) | Int(v >> Int64(6 * extra)), 8)
            while extra > 0 { extra -= 1; out.put(0x80 | (Int(v >> Int64(6 * extra)) & 0x3f), 8) }
        }

        private func subframe(_ s: [Int], _ n: Int) {
            if (1..<max(n, 1)).allSatisfy({ s[$0] == s[0] }) { out.put(0, 8); out.put(s[0], 16); return } // CONSTANT
            var order = 0, smallest = Int.max
            for o in 0...min(4, n - 1) {
                var sum = 0
                for i in o..<n { sum += abs(Flac.predict(s, i, o)) }
                if sum < smallest { smallest = sum; order = o }
            }
            for i in order..<n { residual[i] = Flac.predict(s, i, order) }
            for i in order..<n { let r = Int32(truncatingIfNeeded: residual[i]); zigzag[i] = UInt32(bitPattern: (r << 1) ^ (r >> 31)) }
            // the partition order and Rice parameters of the smallest estimate
            var bestBits = Int64.max, bestOrder = 0
            for p in 0...Flac.maxPartitionOrder {
                if n % (1 << p) != 0 || (n >> p) <= order { break }
                let size = n >> p
                var bits: Int64 = 6
                for k in 0..<(1 << p) {
                    let from = k == 0 ? order : k * size
                    var sum: Int64 = 0
                    for i in from..<((k + 1) * size) { sum += Int64(zigzag[i]) }
                    let count = Int64((k + 1) * size - from)
                    var param = 0, paramBits = Int64.max
                    for c in 0...14 {
                        let b = count * Int64(c + 1) + (sum >> Int64(c))
                        if b < paramBits { paramBits = b; param = c }
                    }
                    params[k] = param
                    bits += 4 + paramBits
                }
                if bits < bestBits { bestBits = bits; bestOrder = p; for k in 0..<(1 << p) { bestParams[k] = params[k] } }
            }
            if 8 + 16 * Int64(order) + bestBits >= 8 + 16 * Int64(n) { // VERBATIM is smaller
                out.put(0b00000010, 8)
                for i in 0..<n { out.put(s[i], 16) }
                return
            }
            out.put(0, 1); out.put(0b001000 | order, 6); out.put(0, 1)
            for i in 0..<order { out.put(s[i], 16) }
            out.put(0, 2); out.put(bestOrder, 4)
            let size = n >> bestOrder
            for k in 0..<(1 << bestOrder) {
                let param = bestParams[k]
                out.put(param, 4)
                let from = k == 0 ? order : k * size
                for i in from..<((k + 1) * size) {
                    let u = zigzag[i]
                    out.unary(Int(u >> UInt32(param)))
                    if param > 0 { out.put(Int(u), param) }
                }
            }
        }
    }

    static func predict(_ s: [Int], _ i: Int, _ order: Int) -> Int {
        switch order {
        case 0: return s[i]
        case 1: return s[i] - s[i - 1]
        case 2: return s[i] - 2 * s[i - 1] + s[i - 2]
        case 3: return s[i] - 3 * s[i - 1] + 3 * s[i - 2] - s[i - 3]
        default: return s[i] - 4 * s[i - 1] + 6 * s[i - 2] - 4 * s[i - 3] + s[i - 4]
        }
    }

    static func crc8(_ b: [UInt8], _ n: Int) -> Int {
        var crc = 0
        for i in 0..<n {
            crc ^= Int(b[i])
            for _ in 0..<8 { crc = crc & 0x80 != 0 ? ((crc << 1) ^ 0x07) & 0xff : (crc << 1) & 0xff }
        }
        return crc
    }

    static let crc16Table: [Int] = (0..<256).map { v in
        var crc = v << 8
        for _ in 0..<8 { crc = crc & 0x8000 != 0 ? ((crc << 1) ^ 0x8005) & 0xffff : (crc << 1) & 0xffff }
        return crc
    }

    static func crc16(_ b: [UInt8], _ n: Int) -> Int {
        var crc = 0
        for i in 0..<n { crc = ((crc << 8) & 0xffff) ^ crc16Table[(crc >> 8) ^ Int(b[i])] }
        return crc
    }

    // MARK: - decoding

    /// Decodes [flac] block by block into [sink] (samples, count); checks every frame's CRC and the stream's MD5.
    public static func decode(_ flac: URL, cancelled: () -> Bool = { false }, sink: ([Int16], Int) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: flac)
        defer { try? handle.close() }
        let r = BitReader(handle: handle)
        guard try r.bits(32) == 0x664c6143 else { throw EngineError.message("FLAC ではありません") }
        var rate = 0, total: Int64 = 0, maxBlock = 0
        var expected = [UInt8](repeating: 0, count: 16)
        var last = false
        while !last {
            last = try r.bits(1) == 1
            let type = try r.bits(7), length = try r.bits(24)
            if type == 0 {
                _ = try r.bits(16); maxBlock = try r.bits(16); _ = try r.bits(24); _ = try r.bits(24)
                rate = try r.bits(20)
                let channels = try r.bits(3) + 1, depth = try r.bits(5) + 1
                guard channels == 1 && depth == 16 else { throw EngineError.message("このアプリの FLAC ではありません") }
                let high = try r.bits(4), low = try r.bits(32)
                total = (Int64(high) << 32) | Int64(low)
                for i in 0..<16 { expected[i] = UInt8(try r.bits(8)) }
                for _ in 0..<max(0, length - 34) { _ = try r.bits(8) }
            } else {
                for _ in 0..<length { _ = try r.bits(8) }
            }
        }
        guard rate == AudioDsp.sampleRate else { throw EngineError.message("このアプリの FLAC ではありません") }
        var digest = MD5Hasher()
        var samples = [Int](repeating: 0, count: max(maxBlock, 1))
        var out = [Int16](repeating: 0, count: samples.count)
        var bytes = [UInt8](repeating: 0, count: samples.count * 2)
        let decoder = FrameDecoder(r)
        var done: Int64 = 0
        while done < total {
            if cancelled() { throw EngineError.cancelled }
            let n = try decoder.frame(&samples)
            for i in 0..<n {
                let v = Int16(truncatingIfNeeded: samples[i])
                out[i] = v
                bytes[2 * i] = UInt8(truncatingIfNeeded: v); bytes[2 * i + 1] = UInt8(truncatingIfNeeded: v >> 8)
            }
            bytes.withUnsafeBytes { digest.update(UnsafeRawBufferPointer(rebasing: $0[0..<(n * 2)])) }
            try sink(out, n)
            done += Int64(n)
        }
        guard done == total else { throw EngineError.message("FLAC の長さが合いません") }
        let zero = expected.allSatisfy { $0 == 0 }
        guard zero || digest.finalize() == expected else { throw EngineError.message("FLAC の中身が壊れています（MD5 が一致しません）") }
    }

    /// Decodes [flac] to a PCM16 WAV [wav] exactly as it was encoded.
    public static func toWav(_ flac: URL, _ wav: URL, cancelled: () -> Bool = { false }) throws {
        let part = URL(fileURLWithPath: wav.path + ".part")
        defer { try? FileManager.default.removeItem(at: part) }
        let writer = try WavFileWriter(url: part)
        var bytes = Data()
        try decode(flac, cancelled: cancelled) { samples, n in
            bytes.removeAll(keepingCapacity: true)
            for i in 0..<n { let v = UInt16(bitPattern: samples[i]); bytes.append(UInt8(v & 0xff)); bytes.append(UInt8(v >> 8)) }
            writer.appendPCM(bytes)
        }
        try writer.close()
        try? FileManager.default.removeItem(at: wav)
        try FileManager.default.moveItem(at: part, to: wav)
    }

    /// Bits, most significant first, from a byte array or a file; the bytes read update [crc8] and [crc16].
    final class BitReader {
        private var data: [UInt8]
        private var at = 0
        private let handle: FileHandle?
        private var acc: UInt64 = 0
        private var count = 0
        var crc8 = 0
        var crc16 = 0

        init(bytes: [UInt8]) { data = bytes; handle = nil }
        init(handle: FileHandle) { data = []; self.handle = handle }

        private func next() throws -> Int {
            if at == data.count {
                guard let handle else { throw EngineError.message("FLAC が途中で終わっています") }
                data = [UInt8](handle.readData(ofLength: 1 << 16)); at = 0
                if data.isEmpty { throw EngineError.message("FLAC が途中で終わっています") }
            }
            let b = Int(data[at]); at += 1
            var c = crc8 ^ b
            for _ in 0..<8 { c = c & 0x80 != 0 ? ((c << 1) ^ 0x07) & 0xff : (c << 1) & 0xff }
            crc8 = c
            crc16 = ((crc16 << 8) & 0xffff) ^ Flac.crc16Table[(crc16 >> 8) ^ b]
            return b
        }

        func bits(_ n: Int) throws -> Int {
            if n == 0 { return 0 }
            while count < n { acc = (acc << 8) | UInt64(try next()); count += 8 }
            count -= n
            let v = Int((acc >> UInt64(count)) & ((1 << UInt64(n)) - 1))
            acc &= (1 << UInt64(count)) - 1
            return v
        }

        func signed(_ n: Int) throws -> Int {
            let v = try bits(n)
            return v & (1 << (n - 1)) != 0 ? v - (1 << n) : v
        }

        func unary() throws -> Int { var q = 0; while try bits(1) == 0 { q += 1 }; return q }
        func align() { count -= count % 8; acc &= (1 << UInt64(count)) - 1 }
        var aligned: Bool { count % 8 == 0 }
    }

    final class FrameDecoder {
        private let r: BitReader
        init(_ r: BitReader) { self.r = r }

        func frame(_ s: inout [Int]) throws -> Int {
            let bad = EngineError.message("このアプリの FLAC ではありません")
            guard r.aligned else { throw bad }
            r.crc8 = 0; r.crc16 = 0
            guard try r.bits(14) == 0x3ffe else { throw EngineError.message("FLAC のフレームが見つかりません") }
            _ = try r.bits(1); _ = try r.bits(1)
            let sizeCode = try r.bits(4)
            let rateCode = try r.bits(4), channels = try r.bits(4), depth = try r.bits(3); _ = try r.bits(1)
            guard rateCode == 0 && channels == 0 && (depth == 4 || depth == 0) else { throw bad }
            let first = try r.bits(8)
            var extra = 0
            while extra < 8 && first & (0x80 >> extra) != 0 { extra += 1 }
            for _ in 0..<max(0, extra - 1) { _ = try r.bits(8) }
            let n: Int
            switch sizeCode {
            case 12: n = Flac.block
            case 6: n = try r.bits(8) + 1
            case 7: n = try r.bits(16) + 1
            case 1: n = 192
            case 2...5: n = 576 << (sizeCode - 2)
            case 8...15: n = 256 << (sizeCode - 8)
            default: throw bad
            }
            if n > s.count { s += [Int](repeating: 0, count: n - s.count) }
            let headerCrc = r.crc8
            guard try r.bits(8) == headerCrc else { throw EngineError.message("FLAC のフレームが壊れています") }
            _ = try r.bits(1)
            let type = try r.bits(6)
            guard try r.bits(1) == 0 else { throw bad }
            switch type {
            case 0:
                let v = try r.signed(16); for i in 0..<n { s[i] = v }
            case 1:
                for i in 0..<n { s[i] = try r.signed(16) }
            case 8...12:
                let order = type - 8
                for i in 0..<order { s[i] = try r.signed(16) }
                guard try r.bits(2) == 0 else { throw bad }
                let p = try r.bits(4)
                let size = n >> p
                for k in 0..<(1 << p) {
                    let param = try r.bits(4)
                    let from = k == 0 ? order : k * size
                    if param == 15 {
                        let width = try r.bits(5)
                        for i in from..<((k + 1) * size) { s[i] = try (width == 0 ? 0 : r.signed(width)) }
                    } else {
                        for i in from..<((k + 1) * size) {
                            let q = try r.unary(), low = try r.bits(param)
                            let u = (q << param) | low
                            s[i] = (u >> 1) ^ -(u & 1)
                        }
                    }
                }
                if order > 0 {
                    for i in order..<n {
                        switch order {
                        case 1: s[i] += s[i - 1]
                        case 2: s[i] += 2 * s[i - 1] - s[i - 2]
                        case 3: s[i] += 3 * s[i - 1] - 3 * s[i - 2] + s[i - 3]
                        default: s[i] += 4 * s[i - 1] - 6 * s[i - 2] + 4 * s[i - 3] - s[i - 4]
                        }
                    }
                }
            default:
                throw bad
            }
            r.align()
            let frameCrc = r.crc16
            guard try r.bits(16) == frameCrc else { throw EngineError.message("FLAC のフレームが壊れています（CRC が一致しません）") }
            return n
        }
    }
}
