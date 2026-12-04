import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

// Video half of the playback engine: compressed MKV packets → VideoToolbox →
// PTS-ordered CVImageBuffers in a bounded FrameQueue that draw(in:) pulls from
// by media time. Mirrors the destination-buffer negotiation the AVPlayer path
// used, so the Metal intake pass downstream is unchanged.

// MARK: - Format description

// VT does NOT parse colorimetry out of a plain avcC/hvcC extension atom, but
// CMVideoFormatDescriptionCreateFrom*ParameterSets does — so when the container
// carries no Colour element we build a scratch description from the parameter
// sets and merge the VUI-derived color extensions (verified: an untagged-
// container HDR10 WEB-DL then classifies as BT.2100 PQ, exactly like its MP4
// remux did).
func makeVideoFormatDescription(track: MKVTrack) throws -> CMVideoFormatDescription {
    let codecType: CMVideoCodecType
    let atomKey: String
    switch track.codecID {
    case "V_MPEG4/ISO/AVC":  codecType = kCMVideoCodecType_H264; atomKey = "avcC"
    case "V_MPEGH/ISO/HEVC": codecType = kCMVideoCodecType_HEVC; atomKey = "hvcC"
    case "V_AV1":            codecType = kCMVideoCodecType_AV1;  atomKey = "av1C"
    default:
        throw MKVError.corrupt("video codec \(track.codecID) is not supported")
    }
    guard let priv = track.codecPrivate, !priv.isEmpty else {
        throw MKVError.corrupt("\(track.codecID) track missing CodecPrivate")
    }

    var ext: [CFString: Any] = [
        kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [atomKey: priv],
    ]

    if let c = track.colour {
        switch c.primaries {
        case 1:    ext[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
        case 9:    ext[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
        case 11:   ext[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_DCI_P3
        case 12:   ext[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_P3_D65
        case 5, 6: ext[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_SMPTE_C
        case 4:    ext[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_EBU_3213
        default: break
        }
        switch c.transferCharacteristics {
        case 1, 6, 14, 15: ext[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_709_2
        case 16: ext[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
        case 18: ext[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
        case 13: ext[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_sRGB
        case 8:  ext[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_Linear
        default: break
        }
        switch c.matrixCoefficients {
        case 1:     ext[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        case 9, 10: ext[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        case 5, 6:  ext[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4
        case 7:     ext[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995
        default: break
        }
        if let range = c.range {
            ext[kCMFormatDescriptionExtension_FullRangeVideo] = (range == 2)
        }
        // HDR10 static metadata → SEI-shaped payloads (G,B,R order; 0.00002
        // chromaticity units; 0.0001 cd/m² luminance units) that VT propagates
        // onto output pixel buffers.
        if let m = c.mastering,
           let rx = m.primaryRX, let ry = m.primaryRY,
           let gx = m.primaryGX, let gy = m.primaryGY,
           let bx = m.primaryBX, let by = m.primaryBY,
           let wx = m.whitePointX, let wy = m.whitePointY,
           let lmax = m.luminanceMax, let lmin = m.luminanceMin {
            var payload = Data()
            func u16(_ v: Double, scale: Double) {
                let x = UInt16(max(0, min(65535, (v * scale).rounded())))
                payload.append(UInt8(x >> 8)); payload.append(UInt8(x & 0xFF))
            }
            func u32(_ v: Double, scale: Double) {
                let x = UInt32(max(0, min(4_294_967_295, (v * scale).rounded())))
                payload.append(UInt8((x >> 24) & 0xFF)); payload.append(UInt8((x >> 16) & 0xFF))
                payload.append(UInt8((x >> 8) & 0xFF)); payload.append(UInt8(x & 0xFF))
            }
            for (x, y) in [(gx, gy), (bx, by), (rx, ry)] { u16(x, scale: 50000); u16(y, scale: 50000) }
            u16(wx, scale: 50000); u16(wy, scale: 50000)
            u32(lmax, scale: 10000); u32(lmin, scale: 10000)
            ext[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] = payload
        }
        if let maxCLL = c.maxCLL, let maxFALL = c.maxFALL {
            var payload = Data()
            for v in [maxCLL, maxFALL] {
                payload.append(UInt8((v >> 8) & 0xFF)); payload.append(UInt8(v & 0xFF))
            }
            ext[kCMFormatDescriptionExtension_ContentLightLevelInfo] = payload
        }
    }

    // A partial Colour element (e.g. primaries + matrix but no transfer) is
    // common from remuxers; the SPS VUI fills whatever the container left out.
    if ext[kCMFormatDescriptionExtension_ColorPrimaries] == nil
        || ext[kCMFormatDescriptionExtension_TransferFunction] == nil
        || ext[kCMFormatDescriptionExtension_YCbCrMatrix] == nil,
       let vuiExt = vuiColorExtensions(codecID: track.codecID, codecPrivate: priv) {
        for (k, v) in vuiExt where ext[k] == nil { ext[k] = v }
    }

    // Container-supplied dimensions feed a trapping Int32 conversion below;
    // reject nonsense before it can crash the open.
    guard (1...32768).contains(track.pixelWidth), (1...32768).contains(track.pixelHeight) else {
        throw MKVError.corrupt("video dimensions \(track.pixelWidth)x\(track.pixelHeight) out of range")
    }
    var desc: CMVideoFormatDescription?
    let status = CMVideoFormatDescriptionCreate(
        allocator: kCFAllocatorDefault,
        codecType: codecType,
        width: Int32(track.pixelWidth), height: Int32(track.pixelHeight),
        extensions: ext as CFDictionary,
        formatDescriptionOut: &desc)
    guard status == noErr, let desc else {
        throw MKVError.corrupt("CMVideoFormatDescriptionCreate failed (\(status))")
    }
    return desc
}

// Extract SPS/PPS(/VPS) from avcC/hvcC, let CoreMedia parse the VUI, and
// return the colorimetry extensions it derived. AV1 has no equivalent API;
// AV1-in-MKV relies on the container Colour element (present in practice).
private func vuiColorExtensions(codecID: String, codecPrivate priv: Data) -> [CFString: Any]? {
    let p = [UInt8](priv)
    var nalus: [[UInt8]] = []
    var scratch: CMVideoFormatDescription?

    if codecID == "V_MPEG4/ISO/AVC" {
        guard p.count > 6 else { return nil }
        var off = 5
        let numSPS = Int(p[off] & 0x1F); off += 1
        for _ in 0..<numSPS {
            guard off + 2 <= p.count else { return nil }
            let len = (Int(p[off]) << 8) | Int(p[off + 1]); off += 2
            guard off + len <= p.count else { return nil }
            nalus.append(Array(p[off..<off + len])); off += len
        }
        guard off < p.count else { return nil }
        let numPPS = Int(p[off]); off += 1
        for _ in 0..<numPPS {
            guard off + 2 <= p.count else { return nil }
            let len = (Int(p[off]) << 8) | Int(p[off + 1]); off += 2
            guard off + len <= p.count else { return nil }
            nalus.append(Array(p[off..<off + len])); off += len
        }
        guard nalus.count >= 2, nalus.count <= 32 else { return nil }
        let status = withNALPointers(nalus) { ptrs, sizes in
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: ptrs.count,
                parameterSetPointers: ptrs,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: &scratch)
        }
        guard status == noErr else { return nil }
    } else if codecID == "V_MPEGH/ISO/HEVC" {
        guard p.count > 23 else { return nil }
        var off = 22
        let numArrays = Int(p[off]); off += 1
        for _ in 0..<numArrays {
            guard off + 3 <= p.count else { return nil }
            let nalType = Int(p[off] & 0x3F); off += 1  // array_completeness + NAL_unit_type
            let numNALs = (Int(p[off]) << 8) | Int(p[off + 1]); off += 2
            for _ in 0..<numNALs {
                guard off + 2 <= p.count else { return nil }
                let len = (Int(p[off]) << 8) | Int(p[off + 1]); off += 2
                guard off + len <= p.count else { return nil }
                // hvcC arrays may also carry SEI NALs (39/40); the parameter-set
                // API only accepts VPS/SPS/PPS (32/33/34).
                if (32...34).contains(nalType) { nalus.append(Array(p[off..<off + len])) }
                off += len
            }
        }
        guard nalus.count >= 3, nalus.count <= 32 else { return nil }
        let status = withNALPointers(nalus) { ptrs, sizes in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: ptrs.count,
                parameterSetPointers: ptrs,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &scratch)
        }
        guard status == noErr else { return nil }
    } else {
        return nil
    }

    guard let scratch,
          let all = CMFormatDescriptionGetExtensions(scratch) as? [CFString: Any] else { return nil }
    var out: [CFString: Any] = [:]
    for key in [kCMFormatDescriptionExtension_ColorPrimaries,
                kCMFormatDescriptionExtension_TransferFunction,
                kCMFormatDescriptionExtension_YCbCrMatrix,
                kCMFormatDescriptionExtension_FullRangeVideo,
                kCMFormatDescriptionExtension_MasteringDisplayColorVolume,
                kCMFormatDescriptionExtension_ContentLightLevelInfo] {
        if let v = all[key] { out[key] = v }
    }
    return out.isEmpty ? nil : out
}

private func withNALPointers(_ nalus: [[UInt8]],
                             _ body: ([UnsafePointer<UInt8>], [Int]) -> OSStatus) -> OSStatus {
    let sizes = nalus.map(\.count)
    func recurse(_ idx: Int, _ acc: inout [UnsafePointer<UInt8>]) -> OSStatus {
        if idx == nalus.count { return body(acc, sizes) }
        return nalus[idx].withUnsafeBufferPointer { buf in
            acc.append(buf.baseAddress!)
            defer { acc.removeLast() }
            return recurse(idx + 1, &acc)
        }
    }
    var acc: [UnsafePointer<UInt8>] = []
    return recurse(0, &acc)
}

// MARK: - Stream structure (what makes seeks fast)

// How the decode loop may shortcut a seek: how many frames must be held back
// to emit in presentation order, and how to spot frames nothing references.
struct StreamStructure {
    var reorderDepth = 8            // H.264 buries it in the VUI: a ceiling that covers real streams
    var nalLengthSize = 0           // 0 = no NAL framing (AV1)
    var isHEVC = false
    var topTemporalLayer = 0

    init(track: MKVTrack) {
        let p = [UInt8](track.codecPrivate ?? Data())
        switch track.codecID {
        case "V_AV1":
            reorderDepth = 0        // temporal units arrive in presentation order
        case "V_MPEG4/ISO/AVC" where p.count > 4:
            nalLengthSize = Int(p[4] & 3) + 1
        case "V_MPEGH/ISO/HEVC" where p.count > 23:
            isHEVC = true
            nalLengthSize = Int(p[21] & 3) + 1
            if let sps = Self.hevcSPS(hvcC: p), let (reorder, layers) = Self.parse(hevcSPS: sps) {
                reorderDepth = reorder
                topTemporalLayer = layers
            } else {
                nalLengthSize = 0   // unknown layering: never skip a frame
            }
        default:
            break
        }
    }

    private static func hevcSPS(hvcC p: [UInt8]) -> [UInt8]? {
        var off = 23
        for _ in 0..<Int(p[22]) {
            guard off + 3 <= p.count else { return nil }
            let type = Int(p[off] & 0x3F), count = Int(p[off + 1]) << 8 | Int(p[off + 2])
            off += 3
            for _ in 0..<count {
                guard off + 2 <= p.count else { return nil }
                let length = Int(p[off]) << 8 | Int(p[off + 1])
                off += 2
                guard off + length <= p.count else { return nil }
                if type == 33, length > 2 { return deEscapeRBSP(p[(off + 2)..<(off + length)]) }
                off += length
            }
        }
        return nil
    }

    // sps_max_num_reorder_pics of the highest sub-layer, and that layer's id.
    private static func parse(hevcSPS rbsp: [UInt8]) -> (reorder: Int, layers: Int)? {
        var r = RBSPBitReader(rbsp)
        // vps id, max_sub_layers_minus1, nesting flag, general profile/tier/level
        guard r.skip(4), let layers = r.read(3).map(Int.init), r.skip(1 + 96) else { return nil }
        var subLayerBits = 0
        for _ in 0..<layers {
            guard let profile = r.read(1), let level = r.read(1) else { return nil }
            subLayerBits += Int(profile) * 88 + Int(level) * 8
        }
        guard r.skip((layers > 0 ? 2 * (8 - layers) : 0) + subLayerBits),
              r.readUE() != nil, let chroma = r.readUE(), r.skip(chroma == 3 ? 1 : 0),
              r.readUE() != nil, r.readUE() != nil, let cropped = r.read(1) else { return nil }
        for _ in 0..<(cropped == 1 ? 4 : 0) { guard r.readUE() != nil else { return nil } }
        // bit depths, POC bits, then (dpb size, reorder, latency) per signalled sub-layer
        guard r.readUE() != nil, r.readUE() != nil, r.readUE() != nil, let perLayer = r.read(1) else { return nil }
        var reorder: UInt32 = 0
        for _ in (perLayer == 1 ? 0 : layers)...layers {
            guard r.readUE() != nil, let n = r.readUE(), r.readUE() != nil else { return nil }
            reorder = n
        }
        return reorder <= 16 ? (Int(reorder), layers) : nil
    }

    // True for a frame no other frame is predicted from: before a seek target
    // it can be skipped without decoding.
    func isDisposable(_ sample: Data) -> Bool {
        guard nalLengthSize > 0 else { return false }
        return sample.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            var off = 0
            while off + nalLengthSize + 2 <= b.count {
                var length = 0
                for i in 0..<nalLengthSize { length = length << 8 | Int(b[off + i]) }
                off += nalLengthSize
                if isHEVC {
                    // First slice NAL: a sub-layer non-reference picture (even
                    // type ≤ 8) on the top temporal layer.
                    let type = Int(b[off] >> 1) & 0x3F
                    if type < 32 { return type <= 8 && type % 2 == 0 && Int(b[off + 1] & 7) - 1 == topTemporalLayer }
                } else if (1...5).contains(b[off] & 0x1F) {
                    return b[off] & 0x60 == 0   // nal_ref_idc 0
                }
                off += length
            }
            return false
        }
    }
}

// MARK: - HDR static metadata (content peak for the info overlay)

// MaxCLL/MaxFALL and the mastering display peak, wherever they were found:
// container-level (format-description extensions) or in-band SEI NALs.
struct ContentLightInfo {
    var maxCLL = 0               // nits; 0 = unknown
    var maxFALL = 0
    var masteringMaxNits = 0.0   // nits; 0 = unknown
    var isEmpty: Bool { maxCLL == 0 && masteringMaxNits == 0 }
}

// Both payloads are SEI-shaped whether they come from a CMFormatDescription
// extension, an MKV Colour element (the engine re-encodes it to this shape),
// or the bitstream itself.
func parseCLLPayload(_ d: Data) -> (maxCLL: Int, maxFALL: Int)? {
    let b = [UInt8](d)
    guard b.count >= 4 else { return nil }
    let cll = Int(b[0]) << 8 | Int(b[1])
    let fall = Int(b[2]) << 8 | Int(b[3])
    guard cll > 0 else { return nil }
    return (cll, fall)
}

// mastering_display_colour_volume: 8×u16 chromaticities, then max/min
// luminance as u32 in 0.0001 cd/m² units — only the max matters here.
func parseMDCVMaxNits(_ d: Data) -> Double? {
    let b = [UInt8](d)
    guard b.count >= 24 else { return nil }
    let maxL = UInt32(b[16]) << 24 | UInt32(b[17]) << 16 | UInt32(b[18]) << 8 | UInt32(b[19])
    let nits = Double(maxL) / 10000.0
    return nits > 0 ? nits : nil
}

// MARK: - Sample buffer packaging (shared with the audio pipeline)

func makeCompressedSampleBuffer(data: Data, format: CMFormatDescription,
                                ptsNs: Int64, durationNs: Int64?) throws -> CMSampleBuffer {
    var blockBuffer: CMBlockBuffer?
    var status = CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
        blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
        offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &blockBuffer)
    guard status == kCMBlockBufferNoErr, let blockBuffer else {
        throw MKVError.io("CMBlockBufferCreate failed (\(status))")
    }
    _ = data.withUnsafeBytes { buf in
        CMBlockBufferReplaceDataBytes(with: buf.baseAddress!, blockBuffer: blockBuffer,
                                      offsetIntoDestination: 0, dataLength: data.count)
    }
    var timing = CMSampleTimingInfo(
        duration: durationNs.map { CMTime(value: $0, timescale: 1_000_000_000) } ?? .invalid,
        presentationTimeStamp: CMTime(value: ptsNs, timescale: 1_000_000_000),
        decodeTimeStamp: .invalid)
    var sampleSize = data.count
    var sampleBuffer: CMSampleBuffer?
    status = CMSampleBufferCreate(
        allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, dataReady: true,
        makeDataReadyCallback: nil, refcon: nil,
        formatDescription: format, sampleCount: 1,
        sampleTimingEntryCount: 1, sampleTimingArray: &timing,
        sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
        sampleBufferOut: &sampleBuffer)
    guard status == noErr, let sampleBuffer else {
        throw MKVError.io("CMSampleBufferCreate failed (\(status))")
    }
    return sampleBuffer
}

// MARK: - Frame queue

struct DecodedFrame {
    let ptsNs: Int64
    let durationNs: Int64
    let buffer: CVImageBuffer
    var sceneLight: SceneLightInfo? = nil   // per-scene HDR stats (HDR10+/DoVi L1)
}

// Bounded queue of display-ordered decoded frames. The producer (VT output
// path) blocks while full — that's the engine's decode backpressure. The
// consumer (draw(in:) on the render thread) never blocks.
final class FrameQueue {
    private let condition = NSCondition()
    private var frames: [DecodedFrame] = []
    private var flushing = false
    private let capacity: Int
    // PTS of the newest frame handed to the consumer; anything older that
    // arrives late (reorder window too shallow for the stream) is discarded
    // rather than shown as a backwards step.
    private var lastTakenPtsNs = Int64.min
    // PTS of the earliest frame queued since the last flush; stays set after
    // that frame is taken.
    private var firstPtsNsValue: Int64?

    init(capacity: Int = 6) {
        self.capacity = capacity
    }

    // Blocks while full. Returns false if the frame was rejected by a flush.
    @discardableResult
    func append(_ frame: DecodedFrame) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while frames.count >= capacity && !flushing {
            condition.wait()
        }
        if flushing { return false }
        if frame.ptsNs < lastTakenPtsNs { return true }   // late: superseded
        // Sorted insert keeps take()'s "first is oldest" scan valid even when
        // the producer emits slightly out of order.
        let at = frames.lastIndex(where: { $0.ptsNs <= frame.ptsNs }).map { $0 + 1 } ?? 0
        frames.insert(frame, at: at)
        firstPtsNsValue = min(firstPtsNsValue ?? frame.ptsNs, frame.ptsNs)
        return true
    }

    // The earliest queued frame, whatever the clock says: after a seek the
    // picture changes the moment its target frame is decoded.
    func takeFirst() -> DecodedFrame? {
        condition.lock()
        defer { condition.unlock() }
        guard !frames.isEmpty else { return nil }
        let frame = frames.removeFirst()
        lastTakenPtsNs = frame.ptsNs
        condition.broadcast()
        return frame
    }

    // Newest frame with pts ≤ time; older frames are discarded. Nil when no
    // frame is due yet (caller keeps showing the previous frame).
    func take(atOrBefore timeNs: Int64) -> DecodedFrame? {
        condition.lock()
        defer { condition.unlock() }
        var picked: DecodedFrame?
        while let first = frames.first, first.ptsNs <= timeNs {
            picked = first
            frames.removeFirst()
        }
        if let picked {
            lastTakenPtsNs = picked.ptsNs
            condition.broadcast()
        }
        return picked
    }

    var isEmpty: Bool {
        condition.lock()
        defer { condition.unlock() }
        return frames.isEmpty
    }

    var firstPtsNs: Int64? {
        condition.lock()
        defer { condition.unlock() }
        return firstPtsNsValue
    }

    // Flush mode rejects producers instead of blocking them, so a seek can
    // drain VT's async callbacks without deadlocking on a full queue.
    func beginFlush() {
        condition.lock()
        flushing = true
        frames.removeAll()
        lastTakenPtsNs = Int64.min
        firstPtsNsValue = nil
        condition.broadcast()
        condition.unlock()
    }

    func endFlush() {
        condition.lock()
        flushing = false
        condition.unlock()
    }
}

// MARK: - Decode pipeline

final class VideoDecodePipeline {
    let track: MKVTrack
    let formatDescription: CMVideoFormatDescription
    let frameQueue = FrameQueue()
    private(set) var usingHardware = false

    private var session: VTDecompressionSession?
    // Decode-order → presentation-order reorder buffer: min-heap by PTS, popped
    // once deeper than the stream's reorder window.
    private let reorderLock = NSLock()
    private var reorderHeap: [DecodedFrame] = []
    let structure: StreamStructure
    // Seek support: decoded frames before this PTS are reference-only — drop
    // them instead of queueing (frame-accurate seek).
    private var dropBeforeNsValue: Int64 = Int64.min
    var dropBeforeNs: Int64 {
        get { reorderLock.withLock { dropBeforeNsValue } }
        set { reorderLock.withLock { dropBeforeNsValue = newValue } }
    }

    // Content-peak metadata: seeded from the format description, else scanned
    // out of keyframe SEIs (decode thread writes, renderer reads).
    private let lightLock = NSLock()
    private var lightInfoValue = ContentLightInfo()
    private var seiKeyframesScanned = 0
    var contentLightInfo: ContentLightInfo { lightLock.withLock { lightInfoValue } }

    // Dynamic (per-frame) HDR metadata parsed at submit time, keyed by PTS so
    // it survives decode reorder, and attached to the frame on output.
    private var pendingSceneLight: [Int64: SceneLightInfo] = [:]
    // HDR10+/DoVi metadata rides on every frame or on none: after this many
    // consecutive frames without any, stop walking NALs (decode thread only).
    private var framesWithoutSceneLight = 0
    private var scanSceneLight = true
    private static let sceneLightGiveUpAfter = 600

    // fullReorderWindow: hold frames back as long as any stream could need
    // (the reference the seek regression test compares against).
    init(track: MKVTrack, fullReorderWindow: Bool = false) throws {
        self.track = track
        var structure = StreamStructure(track: track)
        if fullReorderWindow { structure.reorderDepth = 16 }
        self.structure = structure
        formatDescription = try makeVideoFormatDescription(track: track)
        if let ext = CMFormatDescriptionGetExtensions(formatDescription) as? [CFString: Any] {
            if let d = ext[kCMFormatDescriptionExtension_ContentLightLevelInfo] as? Data,
               let cll = parseCLLPayload(d) {
                lightInfoValue.maxCLL = cll.maxCLL
                lightInfoValue.maxFALL = cll.maxFALL
            }
            if let d = ext[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] as? Data,
               let nits = parseMDCVMaxNits(d) {
                lightInfoValue.masteringMaxNits = nits
            }
        }

        // Mirror the pixel formats the AVPlayer path negotiated — the Metal
        // intake shader handles exactly these four.
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: [
                Int(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
                Int(kCVPixelFormatType_420YpCbCr10BiPlanarFullRange),
                Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
            ],
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]
        // Prefer hardware; VT falls back to software for H.264/HEVC where
        // needed (AV1 has no software decoder on macOS).
        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
        ]

        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refcon, _, status, infoFlags, imageBuffer, pts, duration in
                guard let refcon else { return }
                let pipeline = Unmanaged<VideoDecodePipeline>.fromOpaque(refcon).takeUnretainedValue()
                pipeline.handleDecodedFrame(status: status, infoFlags: infoFlags,
                                            imageBuffer: imageBuffer, pts: pts, duration: duration)
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())

        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: &callback,
            decompressionSessionOut: &newSession)
        guard status == noErr, let newSession else {
            throw MKVError.corrupt("VTDecompressionSessionCreate failed (\(status)) for \(track.codecID)")
        }
        session = newSession
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        let hwOut = UnsafeMutablePointer<CFTypeRef?>.allocate(capacity: 1)
        hwOut.initialize(to: nil)
        defer { hwOut.deallocate() }
        if VTSessionCopyProperty(newSession, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                 allocator: nil, valueOut: hwOut) == noErr {
            usingHardware = (hwOut.pointee as? Bool) ?? false
        }
    }

    // Tear the session down while self is still fully alive — the VT callback
    // refcon is unretained, so this must not be left to deinit racing a late
    // callback. Producers are put in flush mode first so a callback parked on
    // a full queue can't block the drain. Called from the engine's shutdown;
    // deinit is only the safety net.
    func invalidate() {
        frameQueue.beginFlush()
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
    }

    deinit { invalidate() }

    // Called on the engine's video decode thread. Blocks (via FrameQueue)
    // when playback is far enough ahead — that's the backpressure that keeps
    // decode ~6 frames in front of the display.
    func decode(_ packet: MKVPacket) {
        guard let session else { return }
        if packet.keyframe { scanKeyframeSEI(packet.data) }
        if scanSceneLight {
            if let scene = extractSceneLight(sampleData: packet.data, codecID: track.codecID,
                                             codecPrivate: track.codecPrivate) {
                framesWithoutSceneLight = 0
                lightLock.withLock {
                    if pendingSceneLight.count > 256 { pendingSceneLight.removeAll() }  // leak guard
                    pendingSceneLight[packet.ptsNs] = scene
                }
            } else {
                framesWithoutSceneLight += 1
                if framesWithoutSceneLight >= Self.sceneLightGiveUpAfter { scanSceneLight = false }
            }
        }
        let duration = packet.durationNs ?? track.defaultDurationNs.flatMap { Int64(exactly: $0) }
        // Seeking: a frame before the target that nothing references needs
        // no decoding at all.
        if packet.ptsNs + max(duration ?? 0, 1) <= dropBeforeNs, structure.isDisposable(packet.data) { return }
        guard let sampleBuffer = try? makeCompressedSampleBuffer(
            data: packet.data, format: formatDescription,
            ptsNs: packet.ptsNs, durationNs: duration) else { return }
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: nil, infoFlagsOut: nil)
        // A rejected frame never stalls the pipeline: VT reports it through the
        // callback (or not at all) and playback simply continues.
        _ = status
    }

    private func handleDecodedFrame(status: OSStatus, infoFlags: VTDecodeInfoFlags,
                                    imageBuffer: CVImageBuffer?, pts: CMTime, duration: CMTime) {
        guard pts.isNumeric else { return }
        let framePtsNs = pts.convertScale(1_000_000_000, method: .default).value
        let scene = lightLock.withLock { pendingSceneLight.removeValue(forKey: framePtsNs) }
        guard status == noErr, let imageBuffer, !infoFlags.contains(.frameDropped) else { return }
        let frame = DecodedFrame(
            ptsNs: framePtsNs,
            durationNs: duration.isNumeric ? duration.convertScale(1_000_000_000, method: .default).value : 0,
            buffer: imageBuffer,
            sceneLight: scene)

        // Push in decode order, emit in presentation order once the heap is
        // deeper than the reorder window.
        var emit: [DecodedFrame] = []
        reorderLock.lock()
        heapPush(frame)
        while reorderHeap.count > structure.reorderDepth {
            emit.append(heapPop())
        }
        let dropBefore = dropBeforeNsValue
        reorderLock.unlock()

        for f in emit {
            if f.ptsNs + max(f.durationNs, 1) <= dropBefore { continue }  // seek pre-target frame
            frameQueue.append(f)
        }
    }

    // Drain everything still in flight (EOF): finish async decodes, then flush
    // the reorder heap into the queue in presentation order.
    func finish() {
        if let session {
            VTDecompressionSessionFinishDelayedFrames(session)
            VTDecompressionSessionWaitForAsynchronousFrames(session)
        }
        var remaining: [DecodedFrame] = []
        reorderLock.lock()
        while !reorderHeap.isEmpty { remaining.append(heapPop()) }
        let dropBefore = dropBeforeNsValue
        reorderLock.unlock()
        for f in remaining {
            if f.ptsNs + max(f.durationNs, 1) <= dropBefore { continue }
            frameQueue.append(f)
        }
    }

    // Seek: reject producers, drain VT, clear all buffered frames.
    func flush() {
        lightLock.withLock { pendingSceneLight.removeAll() }
        frameQueue.beginFlush()
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
        }
        reorderLock.lock()
        reorderHeap.removeAll()
        reorderLock.unlock()
        frameQueue.beginFlush()  // clear anything appended during the drain
        frameQueue.endFlush()
    }

    // MARK: HDR static-metadata SEI scan (decode thread)

    // WEB-DLs often carry MaxCLL/mastering ONLY as bitstream SEIs — no
    // container boxes, and VT does not lift SEI metadata onto output buffers
    // (verified empirically) — so we read the NALs ourselves. Keyframes only,
    // and we stop once found or after enough fruitless tries.
    private func scanKeyframeSEI(_ data: Data) {
        lightLock.lock()
        let done = !lightInfoValue.isEmpty || seiKeyframesScanned >= 32
        if !done { seiKeyframesScanned += 1 }
        lightLock.unlock()
        guard !done else { return }
        guard let found = Self.parseHDRStaticSEI(sampleData: data, codecID: track.codecID,
                                                 codecPrivate: track.codecPrivate) else { return }
        lightLock.withLock {
            if lightInfoValue.maxCLL == 0 {
                lightInfoValue.maxCLL = found.maxCLL
                lightInfoValue.maxFALL = found.maxFALL
            }
            if lightInfoValue.masteringMaxNits == 0 {
                lightInfoValue.masteringMaxNits = found.masteringMaxNits
            }
        }
    }

    // Walk the length-prefixed NALs of one sample for SEI payloads 137
    // (mastering_display_colour_volume) and 144 (content_light_level_info).
    static func parseHDRStaticSEI(sampleData: Data, codecID: String,
                                  codecPrivate: Data?) -> ContentLightInfo? {
        let isHEVC = codecID == "V_MPEGH/ISO/HEVC"
        guard isHEVC || codecID == "V_MPEG4/ISO/AVC" else { return nil }
        // NAL length-prefix size from the config atom (avcC byte 4 / hvcC
        // byte 21, low two bits); 4 is the overwhelming default.
        var lengthSize = 4
        if let p = codecPrivate {
            let b = [UInt8](p)
            if isHEVC, b.count > 21 { lengthSize = Int(b[21] & 0x3) + 1 }
            if !isHEVC, b.count > 4 { lengthSize = Int(b[4] & 0x3) + 1 }
        }
        let bytes = [UInt8](sampleData)
        var info = ContentLightInfo()
        var off = 0
        while off + lengthSize <= bytes.count {
            var nalLen = 0
            for i in 0..<lengthSize { nalLen = (nalLen << 8) | Int(bytes[off + i]) }
            off += lengthSize
            guard nalLen > 0, off + nalLen <= bytes.count else { break }
            let headerLen = isHEVC ? 2 : 1
            let nalType = isHEVC ? Int(bytes[off] >> 1) & 0x3F : Int(bytes[off]) & 0x1F
            let isSEI = isHEVC ? (nalType == 39 || nalType == 40) : (nalType == 6)
            if isSEI, nalLen > headerLen {
                let rbsp = deEscapeRBSP(bytes[(off + headerLen)..<(off + nalLen)])
                var p = 0
                while p + 1 < rbsp.count, rbsp[p] != 0x80 {
                    var type = 0
                    while p < rbsp.count, rbsp[p] == 0xFF { type += 255; p += 1 }
                    guard p < rbsp.count else { break }
                    type += Int(rbsp[p]); p += 1
                    var size = 0
                    while p < rbsp.count, rbsp[p] == 0xFF { size += 255; p += 1 }
                    guard p < rbsp.count else { break }
                    size += Int(rbsp[p]); p += 1
                    guard p + size <= rbsp.count else { break }
                    let payload = Data(rbsp[p..<p + size])
                    if type == 144, let cll = parseCLLPayload(payload) {
                        info.maxCLL = cll.maxCLL
                        info.maxFALL = cll.maxFALL
                    } else if type == 137, let nits = parseMDCVMaxNits(payload) {
                        info.masteringMaxNits = nits
                    }
                    p += size
                }
            }
            off += nalLen
        }
        return info.isEmpty ? nil : info
    }

    // MARK: min-heap by PTS (callers hold reorderLock)

    private func heapPush(_ f: DecodedFrame) {
        reorderHeap.append(f)
        var i = reorderHeap.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            guard reorderHeap[i].ptsNs < reorderHeap[parent].ptsNs else { break }
            reorderHeap.swapAt(i, parent)
            i = parent
        }
    }

    private func heapPop() -> DecodedFrame {
        let top = reorderHeap[0]
        let last = reorderHeap.removeLast()
        if !reorderHeap.isEmpty {
            reorderHeap[0] = last
            var i = 0
            while true {
                let l = 2 * i + 1, r = 2 * i + 2
                var smallest = i
                if l < reorderHeap.count, reorderHeap[l].ptsNs < reorderHeap[smallest].ptsNs { smallest = l }
                if r < reorderHeap.count, reorderHeap[r].ptsNs < reorderHeap[smallest].ptsNs { smallest = r }
                if smallest == i { break }
                reorderHeap.swapAt(i, smallest)
                i = smallest
            }
        }
        return top
    }
}
