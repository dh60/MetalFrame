import Foundation
import CoreAudioTypes

// Dolby TrueHD decoder, written from scratch — no third-party code. The format
// (Meridian Lossless Packing) has no public specification; this follows its
// publicly documented structure: access units → substreams → blocks of
// Huffman-coded residuals → FIR/IIR prediction → lossless matrixing.
//
// A stream nests up to four presentations: stereo, 5.1, 7.1, and (Atmos) a
// 16-channel object bed whose renderer is proprietary. We decode the highest
// channel-based one. Output is bit-exact and self-verifying: every restart
// interval carries a check word over the PCM it must have produced.

private struct Bits {
    let base: UnsafePointer<UInt8>  // access unit, readable 8 bytes past its end
    var pos: Int                    // bit cursor
    var end: Int                    // bit limit of the region being read
    var overrun = false

    @inline(__always) func peek(_ n: Int) -> UInt32 {
        let word = UnsafeRawPointer(base).loadUnaligned(fromByteOffset: pos >> 3, as: UInt64.self).bigEndian
        return UInt32(truncatingIfNeeded: (word << UInt64(pos & 7)) >> UInt64(64 - n))
    }

    @inline(__always) mutating func skip(_ n: Int) {
        pos += n
        if pos > end { pos = end; overrun = true }
    }

    @inline(__always) mutating func read(_ n: Int) -> UInt32 {
        guard n > 0 else { return 0 }
        let value = peek(n)
        skip(n)
        return overrun ? 0 : value
    }

    mutating func flag() -> Bool { read(1) == 1 }

    mutating func signed(_ n: Int) -> Int32 {
        guard n > 0 else { return 0 }
        return Int32(bitPattern: read(n) << UInt32(32 - n)) >> Int32(32 - n)
    }
}

private struct Channel {
    var firOrder = 0, iirOrder = 0, firShift = 0, iirShift = 0
    var coeff = [Int32](repeating: 0, count: 12)    // FIR 0..<8, IIR 8..<12
    var state = [Int32](repeating: 0, count: 12)    // same split, newest first
    var huffOffset = 0, codebook = 0, huffLSBs = 24
}

private final class Substream {
    var restartSeen = false
    var tableNoise = false                          // 7.1-capable noise mode
    var minChannel = 0, maxChannel = 0, maxMatrixChannel = 0
    var noiseShift = 0
    var noiseSeed: UInt32 = 0
    var dataCheck = false
    var losslessCheck: UInt32?                      // nil until a restart header anchors it
    var outputChannel = [Int](repeating: 0, count: 8)
    var presence = 0xFF, blockSize = 8, blockPos = 0
    var matrixCount = 0
    var matrixOut = [Int](repeating: 0, count: 8)
    var matrixNoiseShift = [Int](repeating: 0, count: 8)
    var lsbBypass = [Bool](repeating: false, count: 8)
    var matrixCoeff = [Int32](repeating: 0, count: 8 * TrueHDDecoder.columns)
    var outputShift = [Int32](repeating: 0, count: 8)
    var quantStep = [Int](repeating: 0, count: 8)
    var channels = [Channel](repeating: Channel(), count: 8)
}

final class TrueHDDecoder {
    // Stream facts, valid once decode() has returned samples.
    private(set) var sampleRate = 0
    private(set) var channelLabels: [AudioChannelLabel] = []    // interleave order of the PCM
    // Integrity: restart intervals whose PCM matched / missed the stream's
    // lossless check word, and access units rejected as damaged.
    private(set) var verifiedIntervals = 0
    private(set) var failedIntervals = 0
    private(set) var damagedUnits = 0

    fileprivate static let columns = 10             // 8 channels + 2 generated noise channels
    private var substreamCount = 0                  // 0 = waiting for a major sync
    private var decodedCount = 0
    private var majorSyncSize = 0
    private var unitSamples = 0
    private var substreams = (0..<3).map { _ in Substream() }
    private var samples = [Int32](repeating: 0, count: 160 * columns)
    private var bypassed = [Int32](repeating: 0, count: 160 * 8)
    private var noise = [Int8](repeating: 0, count: 256)
    private var unit = [UInt8](repeating: 0, count: 0x2000 + 8)    // current access unit + padding

    // Channel groups in the order the major sync's arrangement bits name them.
    private static let channelGroups: [[AudioChannelLabel]] = [
        [kAudioChannelLabel_Left, kAudioChannelLabel_Right],
        [kAudioChannelLabel_Center],
        [kAudioChannelLabel_LFEScreen],
        [kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround],
        [kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightRight],
        [kAudioChannelLabel_LeftCenter, kAudioChannelLabel_RightCenter],
        [kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight],
        [kAudioChannelLabel_CenterSurround],
        [kAudioChannelLabel_TopCenterSurround],
        [kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_RightSurroundDirect],
        [kAudioChannelLabel_LeftWide, kAudioChannelLabel_RightWide],
        [kAudioChannelLabel_VerticalHeightCenter],
        [kAudioChannelLabel_LFE2],
    ]

    // The three entropy codebooks share one shape: seven "0…01" codes, a
    // centre group of 4/2/1 codes starting with 1, seven "010…01" codes.
    // huffman[book << 9 | next 9 bits] = symbol << 4 | code length (0 = invalid).
    private static let huffman: [UInt16] = (0..<3).flatMap { book -> [UInt16] in
        let centre = 4 >> book
        var codes: [(code: Int, length: Int)] = (0..<7).map { (1, 9 - $0) }
        codes += (0..<centre).map { (centre + $0, 3 - book) }
        codes += (0..<7).map { (2 << $0 | 1, 3 + $0) }
        var lut = [UInt16](repeating: 0, count: 512)
        for (symbol, c) in codes.enumerated() {
            for i in 0..<(1 << (9 - c.length)) {
                lut[c.code << (9 - c.length) + i] = UInt16(symbol << 4 | c.length)
            }
        }
        return lut
    }

    private static let crc8: [UInt8] = (0..<256).map {
        (0..<8).reduce(UInt8($0)) { c, _ in c & 0x80 != 0 ? c << 1 ^ 0x63 : c << 1 }
    }

    // Dither values for the table-noise mode (interoperability constants).
    private static let noiseTable: [Int8] = [
         30,  51,  22,  54,   3,   7,  -4,  38,  14,  55,  46,  81,  22,  58,  -3,   2,
         52,  31,  -7,  51,  15,  44,  74,  30,  85, -17,  10,  33,  18,  80,  28,  62,
         10,  32,  23,  69,  72,  26,  35,  17,  73,  60,   8,  56,   2,   6,  -2,  -5,
         51,   4,  11,  50,  66,  76,  21,  44,  33,  47,   1,  26,  64,  48,  57,  40,
         38,  16, -10, -28,  92,  22, -18,  29, -10,   5, -13,  49,  19,  24,  70,  34,
         61,  48,  30,  14,  -6,  25,  58,  33,  42,  60,  67,  17,  54,  17,  22,  30,
         67,  44,  -9,  50, -11,  43,  40,  32,  59,  82,  13,  49, -14,  55,  60,  36,
         48,  49,  31,  47,  15,  12,   4,  65,   1,  23,  29,  39,  45,  -2,  84,  69,
          0,  72,  37,  57,  27,  41, -15, -16,  35,  31,  14,  61,  24,   0,  27,  24,
         16,  41,  55,  34,  53,   9,  56,  12,  25,  29,  53,   5,  20, -20,  -8,  20,
         13,  28,  -3,  78,  38,  16,  11,  62,  46,  29,  21,  24,  46,  65,  43, -23,
         89,  18,  74,  21,  38, -12,  19,  12, -19,   8,  15,  33,   4,  57,   9,  -8,
         36,  35,  26,  28,   7,  83,  63,  79,  75,  11,   3,  87,  37,  47,  34,  40,
         39,  19,  20,  42,  27,  34,  39,  77,  13,  42,  59,  64,  45,  -1,  32,  37,
         45,  -5,  53,  -6,   7,  36,  50,  23,   6,  32,   9, -21,  18,  71,  27,  52,
        -25,  31,  35,  42,  -1,  68,  63,  52,  26,  43,  66,  37,  41,  25,  40,  70,
    ]

    // After a seek: wait for the next major sync, forget all history.
    func reset() {
        substreamCount = 0
        substreams = (0..<3).map { _ in Substream() }
    }

    // One Matroska block holds one or more access units. Returns interleaved
    // PCM, 24-bit samples left-justified in Int32 — empty until a major sync.
    func decode(packet: Data) -> [Int32] {
        var out: [Int32] = []
        packet.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset + 4 <= bytes.count {
                let length = ((Int(bytes[offset]) << 8 | Int(bytes[offset + 1])) & 0xFFF) * 2
                guard length >= 4, offset + length <= bytes.count else { break }
                let decoded = unit.withUnsafeMutableBytes { scratch -> Bool in
                    scratch.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + length]))
                    scratch[length..<length + 8].initializeMemory(as: UInt8.self, repeating: 0)
                    return decodeUnit(scratch.baseAddress!.assumingMemoryBound(to: UInt8.self), length, into: &out)
                }
                if !decoded {
                    damagedUnits += 1
                    reset()
                }
                offset += length
            }
        }
        return out
    }

    private func decodeUnit(_ unit: UnsafePointer<UInt8>, _ length: Int, into out: inout [Int32]) -> Bool {
        var br = Bits(base: unit, pos: 32, end: length * 8)
        var header = 4                              // bytes before the substream directory
        if length >= 32, br.peek(32) == 0xF872_6FBA {
            guard readMajorSync(unit, length) else { return false }
            header += majorSyncSize
        }
        guard substreamCount > 0 else { return true }

        br.pos = header * 8
        var directory: [(end: Int, checked: Bool)] = []
        for _ in 0..<substreamCount {
            let extraWord = br.flag()
            br.skip(1)
            let checked = br.flag()
            br.skip(1)
            directory.append((Int(br.read(12)) * 2, checked))
            if extraWord { br.skip(16) }
        }
        guard !br.overrun else { return false }
        // The header's check nibble makes the XOR of every header nibble 0xF.
        let dataStart = br.pos / 8
        var parity: UInt8 = 0
        for i in 0..<dataStart where i < 4 || i >= header { parity ^= unit[i] }
        guard (parity ^ parity >> 4) & 0xF == 0xF else { return false }

        var start = dataStart
        for (index, entry) in directory.prefix(decodedCount).enumerated() {
            let end = dataStart + entry.end
            guard end >= start, end <= length else { return false }
            br.pos = start * 8
            br.end = end * 8
            guard decodeSubstream(substreams[index], &br, unit: unit, start: start, checked: entry.checked,
                                  isTop: index == decodedCount - 1) else { return false }
            start = end
        }
        let top = substreams[decodedCount - 1]
        rematrix(top)
        emit(top, into: &out)
        return true
    }

    private func readMajorSync(_ unit: UnsafePointer<UInt8>, _ length: Int) -> Bool {
        func byte(_ i: Int) -> Int { Int(unit[4 + i]) }
        majorSyncSize = 28 + (byte(25) & 1 == 1 ? 2 + (byte(26) >> 4) * 2 : 0)
        let rate = byte(4) >> 4
        let count = byte(16) >> 4
        guard length >= 4 + majorSyncSize, rate & 7 <= 2, (1...4).contains(count) else { return false }
        sampleRate = (rate & 8 != 0 ? 44100 : 48000) << (rate & 7)
        unitSamples = 40 << (rate & 7)
        substreamCount = count
        decodedCount = min(count, 3)                // a 4th substream is Atmos object data
        // 5-bit arrangement of the ≤5.1 presentation, 13-bit of the ≤7.1 one.
        let arrangements = byte(5) << 16 | byte(6) << 8 | byte(7)
        let six = arrangements >> 15 & 0x1F, eight = arrangements & 0x1FFF
        let arrangement = decodedCount == 3 && eight != 0 ? eight : six
        channelLabels = Self.channelGroups.enumerated().flatMap { arrangement >> $0.offset & 1 == 1 ? $0.element : [] }
        for s in substreams { s.restartSeen = false }
        return true
    }

    private func decodeSubstream(_ s: Substream, _ br: inout Bits, unit: UnsafePointer<UInt8>, start: Int,
                                 checked: Bool, isTop: Bool) -> Bool {
        s.blockPos = 0
        repeat {
            if br.flag() {                          // decoding parameters change
                if br.flag() {
                    guard readRestartHeader(s, &br, isTop: isTop) else { return false }
                }
                guard s.restartSeen, readParameters(s, &br) else { return false }
            }
            guard s.restartSeen, readBlock(s, &br), br.pos < br.end else { return false }
        } while !br.flag()
        br.skip((start * 8 - br.pos) & 15)          // word-align

        if br.end - br.pos >= 32 {                  // end-of-stream marker, may trim the last unit
            guard br.read(16) == 0xD234 else { return false }
            let trim = Int(br.read(16))
            if trim & 0x2000 != 0 { s.blockPos -= min(trim & 0x1FFF, s.blockPos) }
        }
        if checked {                                // parity + CRC over the substream
            guard br.end - br.pos == 16 else { return false }
            let body = UnsafeBufferPointer(start: unit + start, count: br.end / 8 - 2 - start)
            guard let last = body.last else { return false }
            let crc = body.dropLast().reduce(0x3C) { Self.crc8[Int($0 ^ $1)] } ^ last
            guard UInt8(br.read(8)) ^ body.reduce(0, ^) == 0xA9, UInt8(br.read(8)) == crc else { return false }
        }
        return br.pos == br.end && !br.overrun
    }

    private func readRestartHeader(_ s: Substream, _ br: inout Bits, isTop: Bool) -> Bool {
        guard br.read(13) == 0x31EA >> 1 else { return false }
        s.tableNoise = br.flag()
        br.skip(16)                                 // output timestamp
        s.minChannel = Int(br.read(4))
        s.maxChannel = Int(br.read(4))
        s.maxMatrixChannel = Int(br.read(4))
        guard s.maxChannel <= 7, s.minChannel <= s.maxChannel + 1,
              s.maxMatrixChannel <= (s.tableNoise ? 7 : 5),
              !isTop || s.maxMatrixChannel + 1 == channelLabels.count else { return false }
        s.noiseShift = Int(br.read(4))
        s.noiseSeed = br.read(23)
        br.skip(19)
        s.dataCheck = br.flag()
        // Check word over everything this substream output since the last
        // restart header: proof the PCM we produced is the encoder's input.
        let check = br.read(8)
        if isTop, var folded = s.losslessCheck {
            folded ^= folded >> 16
            if (folded ^ folded >> 8) & 0xFF == check { verifiedIntervals += 1 } else { failedIntervals += 1 }
        }
        br.skip(16)
        for channel in 0...s.maxMatrixChannel {
            let slot = Int(br.read(6))
            guard slot <= s.maxMatrixChannel else { return false }
            s.outputChannel[slot] = channel
        }
        br.skip(8)                                  // header CRC (the substream CRC covers it)

        s.presence = 0xFF
        s.blockSize = 8
        s.matrixCount = 0
        s.losslessCheck = 0
        s.outputShift = [Int32](repeating: 0, count: 8)
        s.quantStep = [Int](repeating: 0, count: 8)
        for channel in s.minChannel..<(s.maxChannel + 1) {
            s.channels[channel] = Channel(state: s.channels[channel].state)
        }
        s.restartSeen = true
        return !br.overrun
    }

    private func readParameters(_ s: Substream, _ br: inout Bits) -> Bool {
        if s.presence & 0x01 != 0, br.flag() { s.presence = Int(br.read(8)) }
        if s.presence & 0x80 != 0, br.flag() {
            s.blockSize = Int(br.read(9))
            guard (8...unitSamples).contains(s.blockSize) else { return false }
        }
        if s.presence & 0x40 != 0, br.flag() {
            s.matrixCount = Int(br.read(4))
            guard s.matrixCount <= 8 else { return false }
            let inputs = s.maxMatrixChannel + (s.tableNoise ? 1 : 3)
            for m in 0..<s.matrixCount {
                s.matrixOut[m] = Int(br.read(4))
                let fraction = Int(br.read(4))
                s.lsbBypass[m] = br.flag()
                guard s.matrixOut[m] <= s.maxMatrixChannel, fraction <= 14 else { return false }
                for c in 0..<inputs {
                    s.matrixCoeff[m * Self.columns + c] = br.flag() ? br.signed(fraction + 2) << Int32(14 - fraction) : 0
                }
                s.matrixNoiseShift[m] = s.tableNoise ? Int(br.read(4)) : 0
            }
        }
        if s.presence & 0x20 != 0, br.flag() {
            for channel in 0...s.maxMatrixChannel { s.outputShift[channel] = max(0, br.signed(4)) }
        }
        if s.presence & 0x10 != 0, br.flag() {
            for channel in 0...s.maxChannel { s.quantStep[channel] = Int(br.read(4)) }
        }
        for channel in s.minChannel..<(s.maxChannel + 1) {
            guard br.flag() else { continue }
            var c = s.channels[channel]
            if s.presence & 0x08 != 0, br.flag() {
                guard readFilter(&c, iir: false, &br) else { return false }
            }
            if s.presence & 0x04 != 0, br.flag() {
                guard readFilter(&c, iir: true, &br) else { return false }
            }
            guard c.firOrder + c.iirOrder <= 8,
                  c.firOrder == 0 || c.iirOrder == 0 || c.firShift == c.iirShift else { return false }
            if s.presence & 0x02 != 0, br.flag() { c.huffOffset = Int(br.signed(15)) }
            c.codebook = Int(br.read(2))
            c.huffLSBs = Int(br.read(5))
            guard c.codebook == 0 || c.huffLSBs <= 24 else { return false }
            s.channels[channel] = c
        }
        return !br.overrun
    }

    private func readFilter(_ c: inout Channel, iir: Bool, _ br: inout Bits) -> Bool {
        let order = Int(br.read(4))
        guard order <= (iir ? 4 : 8) else { return false }
        if iir { c.iirOrder = order } else { c.firOrder = order }
        guard order > 0 else { return true }
        let shift = Int(br.read(4)), bits = Int(br.read(5)), scale = Int32(br.read(3))
        guard bits >= 1, bits + Int(scale) <= 16 else { return false }
        if iir { c.iirShift = shift } else { c.firShift = shift }
        let base = iir ? 8 : 0
        for k in 0..<order { c.coeff[base + k] = br.signed(bits) << scale }
        if br.flag() {                              // explicit filter state
            guard iir else { return false }
            let stateBits = Int(br.read(4)), stateShift = Int32(br.read(4))
            for k in 0..<order { c.state[base + k] = br.signed(stateBits) << stateShift }
        }
        return true
    }

    // One block: entropy-coded residuals for every sample of every channel
    // this substream adds, then the prediction filters turn them into samples.
    private func readBlock(_ s: Substream, _ br: inout Bits) -> Bool {
        let expectedEnd = s.dataCheck ? br.pos + Int(br.read(16)) : nil
        guard s.blockPos + s.blockSize <= unitSamples else { return false }
        let coded = s.minChannel..<(s.maxChannel + 1)
        var plan: [(book: Int, lsbs: Int, offset: Int32, quant: Int32)] = []
        for channel in coded {
            let c = s.channels[channel]
            let lsbs = c.huffLSBs - s.quantStep[channel]
            guard c.codebook == 0 || lsbs >= 0 else { return false }
            // Centre the code range on zero, then apply the signalled offset.
            let signShift = lsbs + (c.codebook > 0 ? 2 - c.codebook : -1)
            let offset = c.huffOffset - (c.codebook > 0 ? 7 << lsbs : 0) - (signShift >= 0 ? 1 << signShift : 0)
            plan.append((c.codebook, lsbs, Int32(truncatingIfNeeded: offset), Int32(s.quantStep[channel])))
        }
        let matrixCount = s.matrixCount, lsbBypass = s.lsbBypass, first = coded.lowerBound
        Self.huffman.withUnsafeBufferPointer { huffman in
            samples.withUnsafeMutableBufferPointer { samples in
                bypassed.withUnsafeMutableBufferPointer { bypassed in
                    for i in s.blockPos..<(s.blockPos + s.blockSize) {
                        for m in 0..<matrixCount { bypassed[i * 8 + m] = lsbBypass[m] ? Int32(br.read(1)) : 0 }
                        for (k, p) in plan.enumerated() {
                            var value: Int32 = 0
                            if p.book > 0 {
                                let entry = huffman[(p.book - 1) << 9 | Int(br.peek(9))]
                                if entry == 0 { br.overrun = true }     // not a code: the block is damaged
                                br.skip(Int(entry & 15))
                                value = Int32(entry >> 4)
                            }
                            if p.lsbs > 0 { value = value << Int32(p.lsbs) | Int32(bitPattern: br.read(p.lsbs)) }
                            samples[i * Self.columns + first + k] = (value &+ p.offset) << p.quant
                        }
                    }
                }
            }
        }
        for channel in coded { predict(s, channel) }
        s.blockPos += s.blockSize
        if let expectedEnd {
            guard br.pos == expectedEnd else { return false }
            br.skip(8)
        }
        return !br.overrun
    }

    // sample = residual + (FIR over past samples + IIR over past prediction
    // errors) >> shift, all in exact integer arithmetic.
    private func predict(_ s: Substream, _ channel: Int) {
        let c = s.channels[channel]
        let n = s.blockSize, firOrder = c.firOrder, iirOrder = c.iirOrder
        let mask = Int32(-1) << Int32(s.quantStep[channel])
        let shift = Int64(firOrder > 0 ? c.firShift : c.iirShift)
        let first = s.blockPos * Self.columns + channel
        // Histories are newest-first; new values are written downward in front.
        withUnsafeTemporaryAllocation(of: Int32.self, capacity: 2 * (n + 8)) { history in
            let fir = history.baseAddress!, iir = fir + n + 8
            for k in 0..<8 { fir[n + k] = c.state[k] }
            for k in 0..<4 { iir[n + k] = c.state[8 + k] }
            c.coeff.withUnsafeBufferPointer { coeff in
                samples.withUnsafeMutableBufferPointer { samples in
                    for i in 0..<n {
                        let newest = n - i
                        var sum: Int64 = 0
                        for k in 0..<firOrder { sum += Int64(fir[newest + k]) * Int64(coeff[k]) }
                        for k in 0..<iirOrder { sum += Int64(iir[newest + k]) * Int64(coeff[8 + k]) }
                        sum >>= shift
                        let index = first + i * Self.columns
                        let value = Int32(truncatingIfNeeded: sum + Int64(samples[index])) & mask
                        fir[newest - 1] = value
                        iir[newest - 1] = Int32(truncatingIfNeeded: Int64(value) - sum)
                        samples[index] = value
                    }
                }
            }
            for k in 0..<8 { s.channels[channel].state[k] = fir[k] }
            for k in 0..<4 { s.channels[channel].state[8 + k] = iir[k] }
        }
    }

    // Undo the encoder's lossless matrixing (a cascade of one-channel-at-a-time
    // integer matrices, with deterministic dither the encoder mixed in).
    private func rematrix(_ s: Substream) {
        var inputs = s.maxMatrixChannel + 1
        var seed = s.noiseSeed
        if s.tableNoise {
            for i in 0..<(unitSamples / 40 * 64) {
                let top = seed >> 15 & 0xFF
                noise[i] = Self.noiseTable[Int(top)]
                seed = seed << 8 ^ top ^ top << 5
            }
        } else {
            for i in 0..<s.blockPos {
                let mid = seed >> 7 & 0xFFFF
                samples[i * Self.columns + inputs] = Int32(Int8(truncatingIfNeeded: seed >> 15)) << Int32(s.noiseShift)
                samples[i * Self.columns + inputs + 1] = Int32(Int8(truncatingIfNeeded: mid)) << Int32(s.noiseShift)
                seed = seed << 16 ^ mid ^ mid << 5
            }
            inputs += 2
        }
        s.noiseSeed = seed

        let count = s.blockPos, noiseMask = unitSamples / 40 * 64 - 1
        s.matrixCoeff.withUnsafeBufferPointer { coeff in
            noise.withUnsafeBufferPointer { noise in
                bypassed.withUnsafeBufferPointer { bypassed in
                    samples.withUnsafeMutableBufferPointer { samples in
                        for m in 0..<s.matrixCount {
                            let dest = s.matrixOut[m]
                            let mask = Int64(-1) << Int64(s.quantStep[dest])
                            let noiseShift = Int64(s.matrixNoiseShift[m])
                            var noiseIndex = s.matrixCount - m
                            let noiseStep = 2 * noiseIndex + 1
                            let row = coeff.baseAddress! + m * Self.columns
                            for i in 0..<count {
                                let at = i * Self.columns
                                var sum: Int64 = 0
                                for c in 0..<inputs { sum += Int64(samples[at + c]) * Int64(row[c]) }
                                if noiseShift != 0 {
                                    noiseIndex &= noiseMask
                                    sum += Int64(noise[noiseIndex]) << (noiseShift + 7)
                                    noiseIndex += noiseStep
                                }
                                samples[at + dest] = Int32(truncatingIfNeeded: (sum >> 14 & mask) + Int64(bypassed[i * 8 + m]))
                            }
                        }
                    }
                }
            }
        }
    }

    private func emit(_ s: Substream, into out: inout [Int32]) {
        var check = s.losslessCheck ?? 0
        let channels = s.maxMatrixChannel + 1
        out.reserveCapacity(out.count + s.blockPos * channels)
        samples.withUnsafeBufferPointer { samples in
            for i in 0..<s.blockPos {
                for slot in 0..<channels {
                    let channel = s.outputChannel[slot]
                    let sample = samples[i * Self.columns + channel] << s.outputShift[channel]
                    check ^= (UInt32(bitPattern: sample) & 0xFF_FFFF) << UInt32(channel)
                    out.append(sample << 8)
                }
            }
        }
        s.losslessCheck = check
    }
}
