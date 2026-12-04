import Foundation
import CoreVideo
import CoreMedia

// Seeks take two shortcuts: frames before the target that nothing references
// are not decoded, and frames leave the reorder buffer as early as the stream
// allows. Neither may change a pixel or the order of what is shown: for each
// target, decode keyframe → target both ways and compare the frames.
//   seek-verify <file.mkv> <seconds,seconds,…>

func fingerprint(_ buffer: CVPixelBuffer) -> UInt64 {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        // Hash the picture, not the row padding: both planes are as wide in
        // bytes as the luma plane has samples, times the sample size.
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0) * stride / CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
            for x in 0..<min(width, stride) { hash = (hash ^ UInt64(base[y * stride + x])) &* 0x100_0000_01b3 }
        }
    }
    return hash
}

// The frame a seek to `target` shows, a fingerprint of it and the twelve
// frames after it, and whether everything came out in presentation order.
func shown(_ url: URL, target: Int64, shortcuts: Bool) throws -> (pts: Int64, hash: UInt64, ordered: Bool) {
    let demuxer = try MKVDemuxer(url: url)
    let video = demuxer.tracks.first { $0.type == .video }!
    let pipeline = try VideoDecodePipeline(track: video, fullReorderWindow: !shortcuts)
    demuxer.seek(toNs: target)
    if shortcuts { pipeline.dropBeforeNs = target }
    final class Sink: @unchecked Sendable { var frames: [DecodedFrame] = []; var done = false }
    let sink = Sink()
    Thread.detachNewThread {
        while !sink.done {
            if let frame = pipeline.frameQueue.takeFirst() { sink.frames.append(frame) } else { usleep(200) }
        }
    }
    let frameNs = Int64(video.defaultDurationNs ?? 41_708_333)
    while let packet = try demuxer.readNextPacket() {
        guard packet.trackNumber == video.number else { continue }
        pipeline.decode(packet)
        if packet.ptsNs > target + 40 * frameNs { break }
    }
    pipeline.finish()
    usleep(30_000)
    sink.done = true
    usleep(5_000)
    let ordered = zip(sink.frames, sink.frames.dropFirst()).allSatisfy { $0.ptsNs < $1.ptsNs }
    guard let index = sink.frames.firstIndex(where: { $0.ptsNs + max($0.durationNs, 1) > target }) else {
        return (-1, 0, ordered)
    }
    let hash = sink.frames[index...].prefix(13).reduce(UInt64(0)) { $0 &* 31 ^ fingerprint($1.buffer) }
    return (sink.frames[index].ptsNs, hash, ordered)
}

let url = URL(fileURLWithPath: CommandLine.arguments[1])
let structure = StreamStructure(track: try MKVDemuxer(url: url).tracks.first { $0.type == .video }!)
var failures = 0
for target in CommandLine.arguments[2].split(separator: ",").map({ Int64(Double($0)! * 1e9) }) {
    let full = try shown(url, target: target, shortcuts: false)
    let fast = try shown(url, target: target, shortcuts: true)
    if full.pts < 0 || full.pts != fast.pts || full.hash != fast.hash || !fast.ordered || !full.ordered {
        failures += 1
        print(String(format: "  MISMATCH at %.3f s: full %lld/%llx, seek %lld/%llx, ordered %@", Double(target) / 1e9,
                     full.pts, full.hash, fast.pts, fast.hash, "\(fast.ordered)"))
    }
}
print("reorder \(structure.reorderDepth), skips unreferenced frames: \(structure.nalLengthSize > 0)  \(failures == 0 ? "PASS" : "FAIL")")
exit(failures == 0 ? 0 : 1)
