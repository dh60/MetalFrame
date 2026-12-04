import Foundation
import AVFoundation
import CoreMedia
import AudioToolbox

// Audio half of the playback engine, and the playback clock. One
// AVSampleBufferAudioRenderer attached to an AVSampleBufferRenderSynchronizer:
// the audio device disciplines the timebase, video is pulled against it.
// Samples go in through the renderer's receiver (macOS 27): enqueue suspends
// until the renderer wants more, which is all the flow control there is.
// Compressed packets pass straight through — AC3/E-AC-3 (JOC Atmos rides the
// same ID), AAC, FLAC, and Opus all decode in the OS renderer (cookie shapes
// verified by spike: AAC = ESDS-wrapped AudioSpecificConfig, FLAC = bare
// 34-byte STREAMINFO, Opus = OpusHead).

func isPassthroughAudioCodec(_ codecID: String) -> Bool {
    switch codecID {
    case "A_AC3", "A_EAC3", "A_AAC", "A_FLAC", "A_OPUS":
        return true
    case let s where s.hasPrefix("A_AAC/"):
        return true
    default:
        return false
    }
}

// Codecs macOS can't decode, handled by our own decoders into PCM: DTS (incl.
// the core of DTS-HD) and Dolby TrueHD (incl. the 7.1 bed of TrueHD Atmos).
func isOwnDecodedAudioCodec(_ codecID: String) -> Bool {
    codecID == "A_DTS" || codecID == "A_TRUEHD"
}

// Everything we can play.
func isDecodableAudioCodec(_ codecID: String) -> Bool {
    isPassthroughAudioCodec(codecID) || isOwnDecodedAudioCodec(codecID)
}

// Human label for the status overlay, including codecs we know but can't
// decode yet (phase-gated own decoders).
func audioCodecLabel(_ codecID: String) -> String {
    switch codecID {
    case "A_AC3": return "AC-3"
    case "A_EAC3": return "E-AC-3"
    case "A_FLAC": return "FLAC"
    case "A_OPUS": return "Opus"
    case "A_DTS": return "DTS"
    case "A_TRUEHD": return "TrueHD"
    case "A_MLP": return "MLP"
    case let s where s.hasPrefix("A_AAC"): return "AAC"
    case let s where s.hasPrefix("A_PCM"): return "PCM"
    default: return codecID
    }
}

// The AAC magic cookie CoreAudio expects is an MPEG-4 ES_Descriptor (the
// body of an MP4 'esds' box), not the bare AudioSpecificConfig MKV/MP4 carry.
// A bare ASC happens to work for mono/stereo (the decoder falls back to its
// defaults), but on macOS 27 multichannel AAC with a bare-ASC cookie is
// accepted by AVSampleBufferAudioRenderer and then silently never renders —
// the timebase never moves, so 5.1 AAC files sat frozen at 0:00. Same shape
// AVFoundation builds for MP4 tracks.
func aacESDSCookie(audioSpecificConfig asc: Data) -> Data {
    func descriptor(_ tag: UInt8, _ body: Data) -> Data {
        let n = body.count
        return Data([tag, UInt8(0x80 | ((n >> 21) & 0x7F)), UInt8(0x80 | ((n >> 14) & 0x7F)),
                     UInt8(0x80 | ((n >> 7) & 0x7F)), UInt8(n & 0x7F)]) + body
    }
    // DecoderConfigDescriptor: objectTypeIndication 0x40 (MPEG-4 audio),
    // streamType 5 (audio) << 2 | 1 (reserved), then zero buffer/bitrates.
    let decoderConfig = descriptor(0x04, Data([0x40, 0x15] + [UInt8](repeating: 0, count: 11))
                                   + descriptor(0x05, asc))
    return descriptor(0x03, Data([0x00, 0x01, 0x00]) + decoderConfig + descriptor(0x06, Data([0x02])))
}

private func parseAudioSpecificConfig(_ asc: Data) -> (sampleRate: Double, channels: Int?)? {
    guard asc.count >= 2 else { return nil }
    let b = [UInt8](asc)
    var bitPos = 0
    func bits(_ n: Int) -> Int {
        var v = 0
        for _ in 0..<n {
            guard bitPos / 8 < b.count else { return v }
            v = (v << 1) | Int((b[bitPos / 8] >> (7 - bitPos % 8)) & 1)
            bitPos += 1
        }
        return v
    }
    var aot = bits(5)
    if aot == 31 { aot = 32 + bits(6) }
    let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000,
                           24000, 22050, 16000, 12000, 11025, 8000, 7350, 0, 0, 0]
    let freqIdx = bits(4)
    var rate = freqIdx == 15 ? Double(bits(24)) : rates[freqIdx]
    let chanConfig = bits(4)
    // HE-AAC explicit signaling carries the output (extension) sample rate.
    if aot == 5 || aot == 29 {
        let extIdx = bits(4)
        rate = extIdx == 15 ? Double(bits(24)) : rates[extIdx]
    }
    // channelConfiguration 0 = a program_config_element carries the layout;
    // nil lets the caller keep the container's channel count.
    let channels: Int? = chanConfig == 0 ? nil : (chanConfig == 7 ? 8 : chanConfig)
    guard rate > 0 else { return nil }
    return (rate, channels)
}

func makeAudioFormatDescription(track: MKVTrack) throws -> CMAudioFormatDescription {
    var asbd = AudioStreamBasicDescription()
    asbd.mSampleRate = track.effectiveSampleRate
    asbd.mChannelsPerFrame = UInt32(clamping: max(track.channels, 1))
    var cookie: Data?

    switch track.codecID {
    case "A_AC3":
        asbd.mFormatID = kAudioFormatAC3
        asbd.mFramesPerPacket = 1536
    case "A_EAC3":
        asbd.mFormatID = kAudioFormatEnhancedAC3
        asbd.mFramesPerPacket = 1536
    case let s where s == "A_AAC" || s.hasPrefix("A_AAC/"):
        asbd.mFormatID = kAudioFormatMPEG4AAC
        asbd.mFramesPerPacket = 1024
        if let asc = track.codecPrivate, let cfg = parseAudioSpecificConfig(asc) {
            asbd.mSampleRate = cfg.sampleRate
            if let ch = cfg.channels { asbd.mChannelsPerFrame = UInt32(ch) }
        }
        cookie = track.codecPrivate.map { aacESDSCookie(audioSpecificConfig: $0) }
    case "A_FLAC":
        asbd.mFormatID = kAudioFormatFLAC
        // CodecPrivate = "fLaC" magic + metadata blocks; STREAMINFO is the
        // first block (4-byte magic + 4-byte block header + 34 bytes). The OS
        // decoder wants the bare 34-byte STREAMINFO as its magic cookie.
        guard let priv = track.codecPrivate, priv.count >= 42 else {
            throw MKVError.corrupt("A_FLAC track missing STREAMINFO")
        }
        let si = priv.subdata(in: (priv.startIndex + 8)..<(priv.startIndex + 42))
        let minBlock = (Int(si[si.startIndex]) << 8) | Int(si[si.startIndex + 1])
        let maxBlock = (Int(si[si.startIndex + 2]) << 8) | Int(si[si.startIndex + 3])
        if minBlock == maxBlock { asbd.mFramesPerPacket = UInt32(maxBlock) }
        cookie = si
    case "A_OPUS":
        asbd.mFormatID = kAudioFormatOpus
        asbd.mSampleRate = 48000  // Opus always decodes at 48 kHz
        asbd.mFramesPerPacket = 960
        cookie = track.codecPrivate  // OpusHead
    default:
        throw MKVError.corrupt("audio codec \(track.codecID) is not supported")
    }

    var layout = AudioChannelLayout()
    let isAAC = asbd.mFormatID == kAudioFormatMPEG4AAC
    switch Int(asbd.mChannelsPerFrame) {
    // AAC's native channel orders (C first), as AVFoundation tags MP4 AAC.
    case 3 where isAAC: layout.mChannelLayoutTag = kAudioChannelLayoutTag_AAC_3_0
    case 4 where isAAC: layout.mChannelLayoutTag = kAudioChannelLayoutTag_AAC_4_0
    case 5 where isAAC: layout.mChannelLayoutTag = kAudioChannelLayoutTag_AAC_5_0
    case 6 where isAAC: layout.mChannelLayoutTag = kAudioChannelLayoutTag_AAC_5_1
    case 8 where isAAC: layout.mChannelLayoutTag = kAudioChannelLayoutTag_AAC_7_1
    case 1: layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
    case 2: layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
    case 3: layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_3_0_A
    case 4: layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_4_0_A
    case 5: layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_0_A
    case 6: layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_A
    case 7: layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_6_1_A
    case 8: layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_7_1_A
    default: break
    }
    let hasLayout = layout.mChannelLayoutTag != 0
    let cookieBytes = cookie ?? Data()

    var desc: CMAudioFormatDescription?
    let status = withUnsafePointer(to: layout) { lp -> OSStatus in
        cookieBytes.withUnsafeBytes { (cb: UnsafeRawBufferPointer) in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd,
                layoutSize: hasLayout ? MemoryLayout<AudioChannelLayout>.size : 0,
                layout: hasLayout ? lp : nil,
                magicCookieSize: cookieBytes.count,
                magicCookie: cookieBytes.isEmpty ? nil : cb.baseAddress,
                extensions: nil, formatDescriptionOut: &desc)
        }
    }
    guard status == noErr, let desc else {
        throw MKVError.corrupt("CMAudioFormatDescriptionCreate(\(track.codecID)) failed (\(status))")
    }
    return desc
}

// Split an MKV block that carries several AC-3 / E-AC-3 syncframes into
// individual packets (CoreAudio expects one access unit per packet). Frame
// sizes come from the headers, not from scanning for sync words. An E-AC-3
// dependent substream (strmtyp 1 — the extra channels of 7.1 / some Atmos
// streams) is not decodable on its own: it stays glued to the independent
// syncframe it extends.
func splitDolbySyncframes(codecID: String, data: Data) -> [Data] {
    let bytes = [UInt8](data)
    guard bytes.count > 6, bytes[0] == 0x0B, bytes[1] == 0x77 else { return [data] }

    func isDependent(at off: Int) -> Bool {
        codecID == "A_EAC3" && off + 2 < bytes.count && (bytes[off + 2] >> 6) == 1
    }

    func frameSize(at off: Int) -> Int? {
        guard off + 6 <= bytes.count, bytes[off] == 0x0B, bytes[off + 1] == 0x77 else { return nil }
        if codecID == "A_EAC3" {
            let frmsiz = (Int(bytes[off + 2] & 0x07) << 8) | Int(bytes[off + 3])
            return (frmsiz + 1) * 2
        }
        // AC-3: fscod (2 bits) + frmsizecod (6 bits) at byte 4.
        let fscod = Int(bytes[off + 4] >> 6)
        let frmsizecod = Int(bytes[off + 4] & 0x3F)
        let bitrates = [32, 40, 48, 56, 64, 80, 96, 112, 128,
                        160, 192, 224, 256, 320, 384, 448, 512, 576, 640]
        guard frmsizecod / 2 < bitrates.count else { return nil }
        let kbps = bitrates[frmsizecod / 2]
        switch fscod {
        case 0: return kbps * 4                                            // 48 kHz
        case 1: return 2 * (Int(Double(kbps) * 96000.0 / 44100.0) + (frmsizecod & 1))  // 44.1 kHz
        case 2: return kbps * 6                                            // 32 kHz
        default: return nil
        }
    }

    guard let first = frameSize(at: 0), first < bytes.count else { return [data] }
    var out: [Data] = []
    var off = 0
    var pieceStart = 0
    while off < bytes.count {
        guard let size = frameSize(at: off), size > 0, off + size <= bytes.count else {
            // Header didn't parse — keep the remainder as one packet rather
            // than dropping audio.
            break
        }
        let next = off + size
        // Close the piece unless the following syncframe is a dependent
        // substream that belongs to it.
        if next >= bytes.count || !isDependent(at: next) {
            out.append(data.subdata(in: (data.startIndex + pieceStart)..<(data.startIndex + next)))
            pieceStart = next
        }
        off = next
    }
    if pieceStart < bytes.count {
        out.append(data.subdata(in: (data.startIndex + pieceStart)..<data.endIndex))
    }
    return out.isEmpty ? [data] : out
}

// MARK: - Pipeline

// PCM time advances by whole samples, not by rounded container timestamps.
// Re-anchor only for a real discontinuity (or a rate change), preserving gaps
// from missing packets while removing Matroska's millisecond rounding jitter.
struct PCMTimeline {
    private var nextPTS = CMTime.invalid

    mutating func reset() { nextPTS = .invalid }

    mutating func timestamp(packetPTS: CMTime, sampleRate: Int,
                            sampleCount: Int, resolutionNs: Int64) -> CMTime {
        let rate = CMTimeScale(sampleRate)
        let sampleNs = Int64(ceil(1e9 / Double(sampleRate)))
        let tolerance = Double(max(resolutionNs, 1) + sampleNs) / 1e9
        if !nextPTS.isNumeric || nextPTS.timescale != rate
            || abs(CMTimeSubtract(packetPTS, nextPTS).seconds) > tolerance {
            nextPTS = packetPTS.convertScale(rate, method: .default)
        }
        let pts = nextPTS
        nextPTS = CMTimeAdd(pts, CMTime(value: Int64(sampleCount), timescale: rate))
        return pts
    }
}

// The receiver and the decoders are confined to this actor.
@globalActor actor AudioFeed {
    static let shared = AudioFeed()
}

final class AudioPipeline: @unchecked Sendable {
    let synchronizer = AVSampleBufferRenderSynchronizer()
    private let renderer = AVSampleBufferAudioRenderer()
    private let receiver: AVSampleBufferAudioRenderer.Receiver
    // Work on the receiver is a chain of tasks, each starting when the one
    // before it has ended: feed loop → flush → next run's feed loop → …
    private var tail: Task<Void, Never>?
    private var wake: AsyncStream<Void>.Continuation?

    private let lock = NSCondition()
    private var fifo: [(packet: MKVPacket, startingLoop: Bool)] = []
    private var closed = false
    private var eof = false
    private static let fifoCapacity = 256

    private var format: CMAudioFormatDescription?
    private var track: MKVTrack?
    // DTS / TrueHD: our own decoders feed PCM buffers; the format description
    // is built from the decoded audio (rate/layout come from the bitstream).
    private var dtsDecoder: DTSDecoder?
    private var trueHDDecoder: TrueHDDecoder?
    private var pcmFormatKey: [UInt32] = []
    private var pcmTimeline = PCMTimeline()
    // Trim bookkeeping: the first buffer after a configure/flush gets
    // TrimDurationAtStart for codec delay (Opus pre-skip) and seek alignment.
    private var pendingStartTrimNs: Int64 = 0
    private var firstBufferPending = true
    private var lastEnqueuedEndNsValue: Int64 = Int64.min
    private var flushesPending = 0
    private var failure: Error?
    var lastEnqueuedEndNs: Int64 {
        lock.withLock { flushesPending > 0 ? Int64.min : lastEnqueuedEndNsValue }
    }
    var rendererError: Error? { lock.withLock { failure } }
    var volume: Float {
        get { renderer.volume }
        set { renderer.volume = max(0, min(1, newValue)) }
    }
    // Fired when the OS flushed the renderer on its own — an output-device
    // change — and everything queued is gone. The engine re-primes from the
    // current time.
    var onAutomaticFlush: (() -> Void)?

    init() {
        renderer.allowedAudioSpatializationFormats = .monoStereoAndMultichannel
        // Apply rate changes immediately. The deferred default parks the
        // timebase near zero whenever the audio device is slow to spin up
        // (observed intermittently at launch) — playback then looks frozen.
        // A/V start alignment is handled by the engine's prime step instead,
        // and an audio underrun degrades to silence, not a stopped clock.
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        receiver = synchronizer.sampleBufferReceiver(adding: renderer)
    }

    // Appends work to the task chain, cancelling the link before it (a feed
    // loop suspended on a full renderer ends at once). Callers hold the lock.
    private func chain(_ work: @escaping @AudioFeed () async -> Void) {
        let previous = tail
        previous?.cancel()
        tail = Task { @AudioFeed in
            await previous?.value
            await work()
        }
    }

    // Select the track this pipeline feeds.
    func configure(track: MKVTrack) throws {
        let format = isOwnDecodedAudioCodec(track.codecID) ? nil : try makeAudioFormatDescription(track: track)
        waitForFlush()   // no feed loop is running past this point
        lock.lock()
        self.track = track
        self.format = format
        self.dtsDecoder = track.codecID == "A_DTS" ? DTSDecoder() : nil
        self.trueHDDecoder = track.codecID == "A_TRUEHD" ? TrueHDDecoder() : nil
        self.pcmFormatKey = []
        self.pcmTimeline.reset()
        fifo.removeAll()
        eof = false
        firstBufferPending = true
        pendingStartTrimNs = Int64(track.codecDelayNs)
        lastEnqueuedEndNsValue = Int64.min
        lock.unlock()
    }

    // Demux thread: bounded blocking push (the engine's audio backpressure).
    func enqueue(_ packet: MKVPacket, startingLoop: Bool = false) {
        lock.lock()
        while fifo.count >= Self.fifoCapacity && !closed {
            lock.wait()
        }
        if !closed {
            fifo.append((packet, startingLoop))
            wake?.yield()
        }
        lock.unlock()
    }

    func markEOF() {
        lock.lock()
        eof = true
        wake?.yield()
        lock.unlock()
    }

    var isEOFDrained: Bool {
        lock.withLock { eof && fifo.isEmpty }
    }

    // Seek: stop the clock and drop everything buffered on both sides. The
    // FIFO closes at once, so a feeder woken mid-flush can't sneak a stale
    // packet in — reopen() re-arms it once the old demux thread is provably
    // gone. Pausing and flushing the OS renderer is slow (~80 ms), so it runs
    // in the background while the caller restarts video: the next run's feed
    // loop is chained behind it. No start trim afterwards: codec delay
    // applies to the start of the stream only, and seek alignment is handled
    // by the renderer clipping to the synchronizer's timebase (we deliberately
    // feed from the seek cluster's start so lossy decoders re-converge before
    // the target — that's the seek pre-roll).
    func flush() {
        lock.lock()
        closed = true
        fifo.removeAll()
        flushesPending += 1
        chain { [self] in
            synchronizer.rate = 0
            receiver.flush()
            dtsDecoder?.reset()
            trueHDDecoder?.reset()
            pcmTimeline.reset()
            lock.withLock {
                firstBufferPending = false
                lastEnqueuedEndNsValue = Int64.min
                flushesPending -= 1
                lock.broadcast()
            }
        }
        lock.broadcast()
        lock.unlock()
    }

    // Returns once every flush requested so far has been applied.
    func waitForFlush() {
        lock.lock()
        while flushesPending > 0 { lock.wait() }
        lock.unlock()
    }

    // Starts feeding the next run.
    func reopen() {
        lock.lock()
        closed = false
        eof = false
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        chain { [self] in await feed(signals) }
        lock.unlock()
    }

    func shutdown() {
        lock.lock()
        closed = true
        fifo.removeAll()
        chain { [self] in receiver.flush() }
        lock.broadcast()
        lock.unlock()
    }

    // MARK: Feed loop (AudioFeed actor)

    private struct Job {
        let packet: MKVPacket
        let startingLoop: Bool
        let track: MKVTrack
        let format: CMAudioFormatDescription?
        let startTrimNs: Int64
    }

    // The next packet to feed, or nil when none is waiting — `ended` if
    // none ever will be.
    private func next() -> (job: Job?, ended: Bool) {
        lock.withLock {
            guard !closed, let track else { return (nil, false) }
            guard !fifo.isEmpty else { return (nil, eof) }
            let entry = fifo.removeFirst()
            let isFirst = firstBufferPending || entry.startingLoop
            let startTrim = entry.startingLoop ? Int64(track.codecDelayNs) : pendingStartTrimNs
            firstBufferPending = false
            lock.broadcast()
            return (Job(packet: entry.packet, startingLoop: entry.startingLoop, track: track,
                        format: format, startTrimNs: isFirst ? startTrim : 0), false)
        }
    }

    // One run's feeding: woken per pushed packet, suspended inside the
    // receiver while it is full, ended by cancellation (flush or shutdown).
    @AudioFeed private func feed(_ signals: AsyncStream<Void>) async {
        for await _ in signals {
            while true {
                let (job, ended) = next()
                guard let job else {
                    if ended { await watchAfterEnd() }
                    break
                }
                // Reset codec history at the file boundary without flushing the
                // renderer or disturbing the continuous PCM presentation clock.
                if job.startingLoop { dtsDecoder?.reset(); trueHDDecoder?.reset() }
                let fed: Bool
                if isOwnDecodedAudioCodec(job.track.codecID) {
                    fed = await enqueueDecoded(packet: job.packet, startTrimNs: job.startTrimNs)
                } else if let format = job.format {
                    fed = await enqueueCompressed(packet: job.packet, track: job.track, format: format,
                                                  startTrimNs: job.startTrimNs)
                } else {
                    fed = true
                }
                guard fed else { return }
            }
        }
    }

    // Everything is enqueued: the tail still plays out, and an output-device
    // change during it still needs the engine to re-prime.
    @AudioFeed private func watchAfterEnd() async {
        for await event in receiver.renderingEventsAfterFinishedEnqueuing {
            switch event {
            case .wasFlushedAutomatically: onAutomaticFlush?()
            case .failed(let error): lock.withLock { failure = error }
            default: break
            }
        }
    }

    // Hands one buffer to the renderer, suspending while it is full. False
    // ends the feed loop: it was cancelled, or the renderer is unusable.
    @AudioFeed private func send(_ sb: CMSampleBuffer, endNs: Int64) async -> Bool {
        do {
            switch try await receiver.enqueue(CMReadySampleBuffer(unsafeBuffer: sb)) {
            case .enqueued:
                break
            case .enqueuedWithSuggestedFlush(let reasons):
                for case .wasFlushedAutomatically in reasons { onAutomaticFlush?() }
            case .cancelledDueToFlush:
                // Ours when the task was cancelled; otherwise the OS flushed.
                if !Task.isCancelled { onAutomaticFlush?() }
                return false
            case .cancelledDueToError(let error):
                lock.withLock { failure = error }
                return false
            @unknown default:
                break
            }
        } catch {
            if !(error is CancellationError) { lock.withLock { failure = error } }
            return false
        }
        lock.withLock { lastEnqueuedEndNsValue = max(lastEnqueuedEndNsValue, endNs) }
        return true
    }

    private func attachTrim(_ sb: CMSampleBuffer, key: CFString, ns: Int64) {
        guard ns > 0 else { return }
        let trim = CMTime(value: ns, timescale: 1_000_000_000)
        CMSetAttachment(sb, key: key, value: CMTimeCopyAsDictionary(trim, allocator: kCFAllocatorDefault),
                        attachmentMode: kCMAttachmentMode_ShouldPropagate)
    }

    // Codecs the OS decodes: packets pass straight through.
    @AudioFeed private func enqueueCompressed(packet: MKVPacket, track: MKVTrack, format: CMAudioFormatDescription,
                                              startTrimNs: Int64) async -> Bool {
        // One MKV block can hold several Dolby syncframes; CoreAudio wants
        // one per sample. Other codecs are one frame per block already.
        let pieces: [Data]
        if track.codecID == "A_AC3" || track.codecID == "A_EAC3" {
            pieces = splitDolbySyncframes(codecID: track.codecID, data: packet.data)
        } else {
            pieces = [packet.data]
        }
        let pieceDurNs = packet.durationNs.map { $0 / Int64(pieces.count) }
        for (i, piece) in pieces.enumerated() {
            let ptsNs = packet.ptsNs + Int64(i) * (pieceDurNs ?? 0)
            guard let sb = try? makeCompressedSampleBuffer(
                data: piece, format: format, ptsNs: ptsNs, durationNs: pieceDurNs) else { continue }
            if i == 0 { attachTrim(sb, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, ns: startTrimNs) }
            if i == pieces.count - 1 {
                attachTrim(sb, key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd, ns: packet.discardPaddingNs)
            }
            guard await send(sb, endNs: ptsNs + (pieceDurNs ?? 0)) else { return false }
        }
        return true
    }

    // MARK: Own-decoder path

    private func dtsLayoutTag(_ f: DTSDecodedFrame) -> AudioChannelLayoutTag? {
        switch (f.channelCount, f.amode, f.hasLFE) {
        case (1, _, false): return kAudioChannelLayoutTag_Mono
        case (2, _, false): return kAudioChannelLayoutTag_Stereo
        case (3, 5, false): return kAudioChannelLayoutTag_MPEG_3_0_A   // L R C
        case (3, 6, false): return kAudioChannelLayoutTag_ITU_2_1      // L R Cs
        case (3, _, true):  return kAudioChannelLayoutTag_DVD_4        // L R LFE
        case (4, 7, false): return kAudioChannelLayoutTag_MPEG_4_0_A   // L R C Cs
        case (4, 8, false): return kAudioChannelLayoutTag_Quadraphonic // L R Ls Rs
        case (5, 9, false): return kAudioChannelLayoutTag_MPEG_5_0_A   // L R C Ls Rs
        case (6, 9, true):  return kAudioChannelLayoutTag_MPEG_5_1_A   // L R C LFE Ls Rs
        default: return nil
        }
    }

    // Interleaved 32-bit PCM (Float32 from DTS, Int32 from TrueHD). The layout
    // is a tag, or per-channel labels when the tag is UseChannelDescriptions.
    private func makePCMFormat(sampleRate: Int, channels: Int, isFloat: Bool,
                               layoutTag: AudioChannelLayoutTag?,
                               labels: [AudioChannelLabel]) throws -> CMAudioFormatDescription {
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = Double(sampleRate)
        asbd.mFormatID = kAudioFormatLinearPCM
        asbd.mFormatFlags = (isFloat ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger)
            | kAudioFormatFlagIsPacked
        asbd.mChannelsPerFrame = UInt32(channels)
        asbd.mBitsPerChannel = 32
        asbd.mBytesPerFrame = UInt32(4 * channels)
        asbd.mFramesPerPacket = 1
        asbd.mBytesPerPacket = asbd.mBytesPerFrame
        // AudioChannelLayout ends in a variable-length array of descriptions.
        let descriptions = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
        let stride = MemoryLayout<AudioChannelDescription>.stride
        var layout = Data(count: max(MemoryLayout<AudioChannelLayout>.size, descriptions + labels.count * stride))
        layout.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: layoutTag ?? 0, as: AudioChannelLayoutTag.self)
            raw.storeBytes(of: UInt32(labels.count), toByteOffset: descriptions - 4, as: UInt32.self)
            for (i, label) in labels.enumerated() {
                raw.storeBytes(of: label, toByteOffset: descriptions + i * stride, as: AudioChannelLabel.self)
            }
        }
        var desc: CMAudioFormatDescription?
        let status = layout.withUnsafeBytes { raw in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd,
                layoutSize: layoutTag == nil ? 0 : raw.count,
                layout: layoutTag == nil ? nil : raw.baseAddress!.assumingMemoryBound(to: AudioChannelLayout.self),
                magicCookieSize: 0, magicCookie: nil,
                extensions: nil, formatDescriptionOut: &desc)
        }
        guard status == noErr, let desc else {
            throw MKVError.io("PCM format description failed (\(status))")
        }
        return desc
    }

    private func makePCMSampleBuffer<Sample>(pcm: [Sample], format: CMAudioFormatDescription,
                                             frameCount: Int, pts: CMTime) throws -> CMSampleBuffer {
        let byteCount = pcm.count * MemoryLayout<Sample>.size
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &blockBuffer)
        guard status == kCMBlockBufferNoErr, let blockBuffer else {
            throw MKVError.io("CMBlockBufferCreate failed (\(status))")
        }
        pcm.withUnsafeBytes { buf in
            _ = CMBlockBufferReplaceDataBytes(with: buf.baseAddress!, blockBuffer: blockBuffer,
                                              offsetIntoDestination: 0, dataLength: byteCount)
        }
        var sb: CMSampleBuffer?
        status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer,
            formatDescription: format, sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil, sampleBufferOut: &sb)
        guard status == noErr, let sb else {
            throw MKVError.io("PCM CMSampleBuffer failed (\(status))")
        }
        return sb
    }

    @AudioFeed private func enqueueDecoded(packet: MKVPacket, startTrimNs: Int64) async -> Bool {
        if let dtsDecoder {
            var offsetNs: Int64 = 0
            for (i, f) in dtsDecoder.decode(packet: packet.data).enumerated() {
                guard await enqueuePCM(f.pcm, sampleRate: f.sampleRate, channels: f.channelCount,
                                       layoutTag: dtsLayoutTag(f), labels: [], packet: packet,
                                       offsetNs: offsetNs, startTrimNs: i == 0 ? startTrimNs : 0) else { return false }
                offsetNs += Int64(f.samplesPerChannel) * 1_000_000_000 / Int64(f.sampleRate)
            }
        } else if let trueHDDecoder {
            let pcm = trueHDDecoder.decode(packet: packet.data)
            return await enqueuePCM(pcm, sampleRate: trueHDDecoder.sampleRate,
                                    channels: trueHDDecoder.channelLabels.count,
                                    layoutTag: kAudioChannelLayoutTag_UseChannelDescriptions,
                                    labels: trueHDDecoder.channelLabels, packet: packet,
                                    offsetNs: 0, startTrimNs: startTrimNs)
        }
        return true
    }

    @AudioFeed private func enqueuePCM<Sample>(_ pcm: [Sample], sampleRate: Int, channels: Int,
                                               layoutTag: AudioChannelLayoutTag?, labels: [AudioChannelLabel],
                                               packet: MKVPacket, offsetNs: Int64, startTrimNs: Int64) async -> Bool {
        guard !pcm.isEmpty, channels > 0, sampleRate > 0 else { return true }
        let isFloat = Sample.self == Float.self
        let key = [UInt32(sampleRate), UInt32(channels), isFloat ? 1 : 0, layoutTag ?? 0] + labels
        if key != pcmFormatKey {
            guard let fmt = try? makePCMFormat(sampleRate: sampleRate, channels: channels, isFloat: isFloat,
                                               layoutTag: layoutTag, labels: labels) else { return true }
            format = fmt
            pcmFormatKey = key
        }
        guard let format else { return true }
        let frameCount = pcm.count / channels
        let pts = pcmTimeline.timestamp(
            packetPTS: CMTime(value: packet.ptsNs + offsetNs, timescale: 1_000_000_000),
            sampleRate: sampleRate, sampleCount: frameCount,
            resolutionNs: packet.timestampResolutionNs)
        guard let sb = try? makePCMSampleBuffer(pcm: pcm, format: format,
                                                frameCount: frameCount, pts: pts) else { return true }
        attachTrim(sb, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, ns: startTrimNs)
        let end = CMTimeAdd(pts, CMTime(value: Int64(frameCount), timescale: CMTimeScale(sampleRate)))
        return await send(sb, endNs: end.convertScale(1_000_000_000, method: .default).value)
    }
}
