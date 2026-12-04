import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

// The native playback engine: MKVDemuxer → VideoDecodePipeline (VideoToolbox)
// + AudioPipeline (AVSampleBufferAudioRenderer), clocked by an
// AVSampleBufferRenderSynchronizer whose timebase the audio device disciplines.
// The renderer's draw(in:) stays a pull-by-timestamp consumer, exactly like
// the AVPlayer path it replaces: it converts the display link's target host
// time to media time and takes the newest decoded frame at or before it.
//
// Threads:
//   control queue — start/seek/track-switch/shutdown (serialized)
//   demux thread  — sequential cluster reads, routes packets
//   video thread  — compressed packet queue → VT session
//   audio pump    — inside AudioPipeline (requestMediaDataWhenReady)
//   VT callbacks  — reorder heap → FrameQueue (bounded, blocking = backpressure)

// Bounded blocking queue for compressed video packets: demux → decode thread.
final class BoundedPacketQueue {
    enum Entry {
        case packet(MKVPacket)
        case loopBoundary
    }
    private let condition = NSCondition()
    private var items: [Entry] = []
    private var closed = false
    private var eof = false
    private let capacity: Int

    init(capacity: Int) {
        self.capacity = capacity
    }

    // Blocks while full; false once closed.
    func push(_ item: Entry) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while items.count >= capacity && !closed {
            condition.wait()
        }
        if closed { return false }
        items.append(item)
        condition.signal()
        return true
    }

    // Blocks while empty; nil once closed, or drained after EOF.
    func pop() -> Entry? {
        condition.lock()
        defer { condition.unlock() }
        while items.isEmpty && !closed && !eof {
            condition.wait()
        }
        if items.isEmpty { return nil }
        let item = items.removeFirst()
        condition.signal()
        return item
    }

    func markEOF() {
        condition.lock()
        eof = true
        condition.broadcast()
        condition.unlock()
    }

    func close() {
        condition.lock()
        closed = true
        items.removeAll()
        condition.broadcast()
        condition.unlock()
    }

    func reset() {
        condition.lock()
        closed = false
        eof = false
        items.removeAll()
        condition.unlock()
    }
}

struct SubtitleCue {
    let startNs: Int64
    let endNs: Int64
    let text: String
}

// The demuxer surface the engine consumes — MKVDemuxer (Matroska) and
// MP4Demuxer (ISO-BMFF via AVAssetReader) both provide it. The packet/track
// vocabulary stays the MKV structs; the MP4 side translates into them.
protocol MediaDemuxer: AnyObject {
    var tracks: [MKVTrack] { get }
    var durationSeconds: Double? { get }
    var hasCues: Bool { get }
    var containerLabel: String { get }   // "MKV"/"WebM"/"MP4" for the info overlay
    func track(number: UInt64) -> MKVTrack?
    @discardableResult
    func seek(toNs target: Int64) -> Int64
    func readNextPacket() throws -> MKVPacket?
}

extension MKVDemuxer: MediaDemuxer {
    var containerLabel: String { isWebM ? "WebM" : "MKV" }
}

final class PlaybackEngine {
    // Immutable after init.
    private let demuxer: any MediaDemuxer
    let videoTrack: MKVTrack
    let audioTracks: [MKVTrack]
    let subtitleTracks: [MKVTrack]
    let durationSeconds: Double
    var usingHardwareDecode: Bool { videoPipeline.usingHardware }
    var contentFPS: Double? {
        videoTrack.defaultDurationNs.map { 1e9 / Double($0) }
    }
    var displayAspect: Double? { videoTrack.displayAspect }
    var containerLabel: String { demuxer.containerLabel }
    var contentLightInfo: ContentLightInfo { videoPipeline.contentLightInfo }

    private let videoPipeline: VideoDecodePipeline
    private let audioPipeline = AudioPipeline()
    private var synchronizer: AVSampleBufferRenderSynchronizer { audioPipeline.synchronizer }

    private let controlQueue = DispatchQueue(label: "metalframe.engine.control")
    private let videoQueue = BoundedPacketQueue(capacity: 64)

    // Cross-thread state.
    private let stateLock = NSLock()
    private var selectedAudioIndexValue = -1   // index into audioTracks; -1 = none
    private var selectedAudioTrackNumber: UInt64 = 0
    private var desiredPlaying = false
    private var demuxEOF = false
    private var videoDrained = false
    private var streamEndNs = Int64.max        // max(video end, audio end) once EOF seen
    private var endFired = false
    private var shutdownRequested = false
    private var looping = false
    private var started = false
    private var loopSpanNs: Int64 = 0
    // True from restart() entry until the new run's setRate re-anchors the
    // timebase. pullFrame returns nil during this window — otherwise draw()
    // keeps pulling against the STALE timebase (e.g. ~EOF time) and eats the
    // new run's first frames before the clock snaps back to the seek target.
    private var restarting = false
    // Seek requests not yet started. A burst (scrubbing, key repeat on the
    // arrow keys) collapses to the newest: superseded restarts are skipped
    // instead of each paying a thread teardown + priming round.
    private var seeksPending = 0
    // Set when a run starts: its first decoded frame goes to the renderer at
    // once, without waiting for audio to prime and the clock to reach it —
    // seeks show their picture early, and a scrub updates as it goes.
    private var awaitingFirstFrame = false
    // After a seek, audio packets ending before this are not fed: the seek
    // cluster can start several seconds before the target, and flooding the
    // renderer with pre-target audio stalls priming (it stops accepting
    // before the target is even buffered). Video still decodes from the
    // keyframe — dropBeforeNs handles display-side accuracy.
    private var audioSkipBeforeNs = Int64.min

    // Active run (demux + decode threads). Replaced wholesale on seeks.
    private final class RunToken {
        let group = DispatchGroup()
        private let lock = NSLock()
        private var stoppedValue = false
        var stopped: Bool {
            get { lock.withLock { stoppedValue } }
            set { lock.withLock { stoppedValue = newValue } }
        }
    }
    private var currentRun: RunToken?

    // Subtitle cue store, indexed like subtitleTracks. Cleared on seeks and
    // repopulated from the demux position (packets stream in ahead of the
    // playhead, so cues exist before they're due).
    private let subtitleLock = NSLock()
    private var subtitleCues: [[SubtitleCue]]

    // Callbacks (set before start; invoked on the main queue).
    var onEnded: (() -> Void)?
    var onStatus: ((String) -> Void)?

    var selectedAudioIndex: Int { stateLock.withLock { selectedAudioIndexValue } }
    var isPlaying: Bool { synchronizer.rate > 0 }
    var volume: Float {
        get { audioPipeline.volume }
        set { audioPipeline.volume = newValue }
    }

    init(demuxer: any MediaDemuxer) throws {
        self.demuxer = demuxer
        guard let video = demuxer.tracks.first(where: { $0.type == .video }) else {
            throw MKVError.corrupt("no video track")
        }
        videoTrack = video
        audioTracks = demuxer.tracks.filter { $0.type == .audio }
        subtitleTracks = demuxer.tracks.filter {
            $0.type == .subtitle && ($0.codecID == "S_TEXT/UTF8" || $0.codecID == "S_TEXT/ASS"
                                     || $0.codecID == "S_TEXT/SSA" || $0.codecID == "S_TEXT/SRT")
        }
        durationSeconds = demuxer.durationSeconds ?? 0
        subtitleCues = Array(repeating: [], count: subtitleTracks.count)
        videoPipeline = try VideoDecodePipeline(track: video)
        // Output-device change: the OS drops the renderer's queue but keeps
        // the timebase running. Re-prime from where the clock is now.
        audioPipeline.onAutomaticFlush = { [weak self] in
            guard let self else { return }
            self.controlQueue.async {
                guard !self.stateLock.withLock({ self.shutdownRequested }) else { return }
                self.restart(atNs: Int64(self.currentTimeSeconds() * 1e9), reconfigureAudio: nil)
            }
        }
    }

    // MARK: - Public control surface

    func start(playing: Bool) {
        stateLock.withLock { desiredPlaying = playing; started = true }
        controlQueue.async { [self] in
            let status = selectInitialAudioTrack()
            if let status {
                DispatchQueue.main.async { self.onStatus?(status) }
            }
            launchRun(fromNs: 0, initialStart: true)
        }
    }

    // Returns the new playing state immediately; the rate change is applied
    // directly (the synchronizer is thread-safe for rate).
    func togglePlayPause() -> Bool {
        let playing = stateLock.withLock {
            desiredPlaying.toggle()
            return desiredPlaying
        }
        synchronizer.rate = playing ? 1 : 0
        return playing
    }

    func setPlaying(_ playing: Bool) {
        stateLock.withLock { desiredPlaying = playing }
        synchronizer.rate = playing ? 1 : 0
    }

    func setLooping(_ enabled: Bool) {
        let reprime = stateLock.withLock { () -> Bool in
            guard looping != enabled else { return false }
            looping = enabled
            // Drop already-prefetched repetitions when disabling, or reopen
            // a drained demuxer when looping is enabled near EOF.
            return started && (demuxEOF || loopSpanNs > 0)
        }
        if reprime {
            controlQueue.async { [self] in
                restart(atNs: Int64(currentTimeSeconds() * 1e9), reconfigureAudio: nil)
            }
        }
    }

    func seek(toSeconds target: Double, completion: (() -> Void)? = nil) {
        // A container without a Duration reports 0; only clamp when known.
        let upper = durationSeconds > 0 ? durationSeconds : Double.infinity
        let clamped = max(0, min(target.isFinite ? target : 0, upper))
        let clampedNs = Int64(min(clamped, 9e9) * 1e9)
        stateLock.withLock { seeksPending += 1 }
        controlQueue.async { [self] in
            let newest = stateLock.withLock { () -> Bool in
                seeksPending -= 1
                return seeksPending == 0
            }
            if newest {
                restart(atNs: clampedNs, reconfigureAudio: nil)
            }
            if let completion {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }

    // Cycle to the next audio track (mirrors the subtitle-cycling UX).
    // Returns the status label for the overlay immediately.
    func cycleAudioTrack() -> String {
        guard !audioTracks.isEmpty else { return "Audio: None" }
        let (nextIndex, label) = stateLock.withLock { () -> (Int, String) in
            let next = (selectedAudioIndexValue + 1) % audioTracks.count
            selectedAudioIndexValue = next   // optimistic: the restart below applies it
            return (next, audioTrackLabel(index: next))
        }
        controlQueue.async { [self] in
            let nowNs = Int64(currentTimeSeconds() * 1e9)
            restart(atNs: nowNs, reconfigureAudio: nextIndex)
        }
        return label
    }

    func audioTrackLabel(index: Int) -> String {
        guard index >= 0, index < audioTracks.count else { return "Audio: None" }
        let prefix = audioTracks.count > 1 ? "Audio \(index + 1)/\(audioTracks.count): " : "Audio: "
        return prefix + audioTrackDescription(index)
    }

    private func audioTrackDescription(_ index: Int) -> String {
        let t = audioTracks[index]
        return "\(t.language) \(audioCodecLabel(t.codecID)) \(t.channels)ch"
            + (isDecodableAudioCodec(t.codecID) ? "" : " — not decodable yet (silent)")
    }

    func shutdown() {
        stateLock.withLock { shutdownRequested = true }
        controlQueue.sync { [self] in
            synchronizer.rate = 0
            audioPipeline.shutdown()    // also releases a demux thread blocked on the audio FIFO
            stopRun()
            videoPipeline.invalidate()
        }
    }

    // MARK: - Renderer-facing pull surface (main/render thread)

    // Display-link target host time → media time on the synchronizer timebase.
    func mediaTimeNs(forHostSeconds host: Double) -> Int64 {
        let hostTime = CMTime(seconds: host, preferredTimescale: 1_000_000_000)
        let media = CMSyncConvertTime(hostTime, from: CMClockGetHostTimeClock(), to: synchronizer.timebase)
        guard media.isNumeric else { return 0 }
        return media.convertScale(1_000_000_000, method: .default).value
    }

    func currentTimeSeconds() -> Double {
        let t = CMTimebaseGetTime(synchronizer.timebase)
        let span = stateLock.withLock { loopSpanNs }
        let seconds = t.isNumeric ? t.seconds : 0
        return span > 0 ? max(0, seconds).truncatingRemainder(dividingBy: Double(span) / 1e9) : seconds
    }

    private func currentTimeNs() -> Int64 {
        let t = CMTimebaseGetTime(synchronizer.timebase)
        return t.isNumeric ? t.convertScale(1_000_000_000, method: .default).value : 0
    }

    // Newest decoded frame due at or before the given media time. Nil means
    // keep showing the previous frame.
    func pullFrame(atMediaTimeNs t: Int64) -> DecodedFrame? {
        let (hold, first) = stateLock.withLock { (restarting || seeksPending > 0, awaitingFirstFrame) }
        if first {
            guard let frame = videoPipeline.frameQueue.takeFirst() else { return nil }
            stateLock.withLock { awaitingFirstFrame = false }
            return frame
        }
        if hold { return nil }
        let frame = videoPipeline.frameQueue.take(atOrBefore: t)
        checkForEnd(mediaTimeNs: t)
        return frame
    }

    // All cues active at the given time on the given subtitle track.
    func subtitleText(atMediaTimeNs t: Int64, trackIndex: Int) -> String {
        guard trackIndex >= 0 else { return "" }
        subtitleLock.lock()
        defer { subtitleLock.unlock() }
        guard trackIndex < subtitleCues.count else { return "" }
        let active = subtitleCues[trackIndex].filter { $0.startNs <= t && t < $0.endNs }
        return active.map(\.text).joined(separator: "\n")
    }

    // MARK: - Run lifecycle (control queue only)

    private func selectInitialAudioTrack() -> String? {
        guard !audioTracks.isEmpty else { return nil }
        // Default = first FlagDefault track; fall forward to the first track
        // we can actually decode, surfacing the substitution.
        let preferredIndex = audioTracks.firstIndex(where: { $0.flagDefault }) ?? 0
        var chosen = preferredIndex
        var note: String?
        if !isDecodableAudioCodec(audioTracks[preferredIndex].codecID) {
            if let fallback = audioTracks.firstIndex(where: { isDecodableAudioCodec($0.codecID) }) {
                chosen = fallback
                let skipped = audioCodecLabel(audioTracks[preferredIndex].codecID)
                note = "Audio: \(skipped) not decodable yet — using \(audioTrackDescription(fallback))"
            } else {
                let codec = audioCodecLabel(audioTracks[preferredIndex].codecID)
                note = "Audio: \(codec) decoder coming in a later phase — playing silent"
            }
        }
        applyAudioSelection(index: chosen)
        return note
    }

    private func applyAudioSelection(index: Int) {
        let track = (index >= 0 && index < audioTracks.count) ? audioTracks[index] : nil
        var configured = false
        if let track, isDecodableAudioCodec(track.codecID) {
            do {
                try audioPipeline.configure(track: track)
                configured = true
            } catch {
                let codec = audioCodecLabel(track.codecID)
                DispatchQueue.main.async { self.onStatus?("Audio: \(codec) track rejected — playing silent (\(error))") }
            }
        }
        if configured, let track {
            stateLock.withLock {
                selectedAudioIndexValue = index
                selectedAudioTrackNumber = track.number
            }
        } else {
            stateLock.withLock {
                selectedAudioIndexValue = index      // may point at a not-yet-decodable track
                selectedAudioTrackNumber = 0         // 0 = feed nothing
            }
        }
    }

    private func restart(atNs targetNs: Int64, reconfigureAudio: Int?) {
        // A seek queued behind shutdown() must not resurrect the run.
        let proceed = stateLock.withLock { () -> Bool in
            guard !shutdownRequested else { return false }
            restarting = true
            awaitingFirstFrame = false
            return true
        }
        guard proceed else { return }
        audioPipeline.flush()   // background: stops the clock; releases a demux thread blocked on the audio FIFO
        stopRun()
        videoPipeline.flush()
        if let index = reconfigureAudio {
            applyAudioSelection(index: index)
            if index >= 0, index < audioTracks.count,
               !isDecodableAudioCodec(audioTracks[index].codecID) {
                let label = audioTrackLabel(index: index)
                DispatchQueue.main.async { self.onStatus?(label) }
            }
        }
        subtitleLock.withLock {
            subtitleCues = Array(repeating: [], count: subtitleTracks.count)
        }
        demuxer.seek(toNs: targetNs)
        let preRoll = stateLock.withLock { () -> Int64 in
            let idx = selectedAudioIndexValue
            guard idx >= 0, idx < audioTracks.count else { return 0 }
            let track = audioTracks[idx]
            // DTS core prediction and synthesis history need warming after
            // reset even when the container does not declare SeekPreRoll;
            // TrueHD can only start at a major sync (at most 128 access
            // units, 107 ms, apart).
            let decoderPreRoll: Int64 = isOwnDecodedAudioCodec(track.codecID) ? 110_000_000 : 0
            return max(Int64(clamping: track.seekPreRollNs), decoderPreRoll)
        }
        // desiredPlaying is deliberately NOT restored from a snapshot here: a
        // Space press that landed during the teardown above must win, and
        // launchRun reads the live value.
        stateLock.withLock {
            demuxEOF = false
            videoDrained = false
            streamEndNs = Int64.max
            endFired = false
            audioSkipBeforeNs = targetNs - preRoll
            loopSpanNs = 0
        }
        launchRun(fromNs: targetNs, initialStart: false)
    }

    private func stopRun() {
        guard let run = currentRun else { return }
        run.stopped = true
        videoQueue.close()
        videoPipeline.frameQueue.beginFlush()   // release producers blocked on a full queue
        run.group.wait()
        currentRun = nil
    }

    private func launchRun(fromNs startNs: Int64, initialStart: Bool) {
        let run = RunToken()
        currentRun = run
        videoQueue.reset()
        audioPipeline.reopen()
        videoPipeline.frameQueue.endFlush()
        stateLock.withLock { awaitingFirstFrame = true }
        // Frame-accurate seek: decode from the keyframe, surface only frames
        // that still cover the target.
        videoPipeline.dropBeforeNs = initialStart ? Int64.min : startNs

        run.group.enter()
        Thread.detachNewThread { [self] in
            demuxLoop(run: run)
            run.group.leave()
        }
        run.group.enter()
        Thread.detachNewThread { [self] in
            videoDecodeLoop(run: run)
            run.group.leave()
        }

        // Prime: first video frame decoded and ~200 ms of audio enqueued
        // (or audio EOF) before the clock starts — the A/V start alignment.
        let audioActive = stateLock.withLock { selectedAudioTrackNumber != 0 }
        let deadline = Date(timeIntervalSinceNow: 3.0)
        // Initial startup keeps a deeper audio cushion. After a seek, a short
        // cushion is enough to avoid waiting on 200 ms of audio before the
        // playhead can move again.
        let audioPrimeNs: Int64 = initialStart ? 200_000_000 : 40_000_000
        var reportedAudioError = false
        while Date() < deadline {
            // shutdown() is waiting on this queue: stop priming immediately
            // (restarting stays set — the engine is being discarded).
            if run.stopped || stateLock.withLock({ shutdownRequested }) { return }
            let videoReady = videoPipeline.frameQueue.firstPtsNs != nil
            // A renderer that has errored never accepts data again; don't burn
            // the full deadline on every seek waiting for it.
            let audioError = audioPipeline.rendererError
            if let audioError, !reportedAudioError {
                reportedAudioError = true
                let message = "Audio: renderer failed — \(audioError.localizedDescription)"
                DispatchQueue.main.async { self.onStatus?(message) }
            }
            let audioReady = !audioActive
                || audioError != nil
                || audioPipeline.lastEnqueuedEndNs >= startNs + audioPrimeNs
                || audioPipeline.isEOFDrained
            let videoDone = stateLock.withLock { videoDrained }
            if (videoReady || videoDone) && audioReady { break }
            usleep(10_000)
        }
        audioPipeline.waitForFlush()   // the flush's clock stop must not land after the start below
        // With another seek already queued, land paused: no blip of audio
        // from a position that is about to be left.
        let playing = stateLock.withLock { desiredPlaying && seeksPending == 0 }
        // A cue can land where no keyframe reaches back to the target (mid-GOP
        // landing): the first displayable frame is then later than requested,
        // and starting the clock at the target would play audio over a frozen
        // frame until the clock catches up — up to a full GOP. Anchor the
        // timeline on the first frame video can actually show; the renderer
        // clips audio before it, so picture and sound start together.
        var clockStartNs = startNs
        if let firstPts = videoPipeline.frameQueue.firstPtsNs, firstPts > startNs {
            clockStartNs = firstPts
        }
        // setRate updates the timebase asynchronously. Keep the seek in flight
        // until the time jump is applied, so its completion cannot expose the
        // old clock to the progress bar or resume pulling against stale time.
        let timeJump = DispatchSemaphore(value: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(kCMTimebaseNotification_TimeJumped as String),
            object: synchronizer.timebase, queue: nil
        ) { _ in timeJump.signal() }
        let needsJump = currentTimeNs() != clockStartNs
        synchronizer.setRate(playing ? 1 : 0, time: CMTime(value: clockStartNs, timescale: 1_000_000_000))
        if needsJump { _ = timeJump.wait(timeout: .now() + 0.5) }
        NotificationCenter.default.removeObserver(observer)
        stateLock.withLock { restarting = false }
    }

    // MARK: - Worker loops

    private func demuxLoop(run: RunToken) {
        var maxVideoEndNs: Int64 = 0
        var maxAudioEndNs: Int64 = 0
        var offsetNs: Int64 = 0
        var sawVideo = false
        var firstLoopAudio = false
        while !run.stopped {
            let packet: MKVPacket?
            do {
                packet = try demuxer.readNextPacket()
            } catch {
                // A corrupt tail shouldn't kill playback of what we have.
                NSLog("MetalFrame demux error: %@", "\(error)")
                packet = nil
            }
            guard let packet else {
                let span = max(maxVideoEndNs, maxAudioEndNs)
                let repeatFile = stateLock.withLock { () -> Bool in
                    guard looping, sawVideo, span > 0, !run.stopped else { return false }
                    loopSpanNs = span
                    return true
                }
                if repeatFile {
                    // Keep audio, decoded frames, and the clock running. The
                    // next pass is decoded ahead with monotonically rising PTS.
                    guard videoQueue.push(.loopBoundary) else { return }
                    offsetNs += span
                    demuxer.seek(toNs: 0)
                    sawVideo = false
                    firstLoopAudio = true
                    continue
                }
                stateLock.withLock {
                    demuxEOF = true
                    streamEndNs = offsetNs + span
                }
                videoQueue.markEOF()
                audioPipeline.markEOF()
                return
            }
            guard let track = demuxer.track(number: packet.trackNumber) else { continue }
            let shifted = MKVPacket(trackNumber: packet.trackNumber, ptsNs: packet.ptsNs + offsetNs,
                                    durationNs: packet.durationNs, keyframe: packet.keyframe,
                                    discardPaddingNs: packet.discardPaddingNs, data: packet.data,
                                    timestampResolutionNs: packet.timestampResolutionNs)
            switch track.type {
            case .video where track.number == videoTrack.number:
                sawVideo = true
                let frameDuration = packet.durationNs ?? track.defaultDurationNs.flatMap { Int64(exactly: $0) }
                    ?? 41_666_667
                maxVideoEndNs = max(maxVideoEndNs, packet.ptsNs + frameDuration)
                if !videoQueue.push(.packet(shifted)) { return }
            case .audio:
                let (selected, skipBefore) = stateLock.withLock { (selectedAudioTrackNumber, audioSkipBeforeNs) }
                if track.number == selected {
                    let endNs = packet.ptsNs + (packet.durationNs ?? 0)
                    maxAudioEndNs = max(maxAudioEndNs, endNs - max(0, packet.discardPaddingNs))
                    if endNs + offsetNs >= skipBefore {
                        audioPipeline.enqueue(shifted, startingLoop: firstLoopAudio)
                        firstLoopAudio = false
                    }
                }
            case .subtitle:
                handleSubtitlePacket(shifted, track: track)
            default:
                break
            }
        }
    }

    private func videoDecodeLoop(run: RunToken) {
        while !run.stopped, let entry = videoQueue.pop() {
            switch entry {
            case .packet(let packet): videoPipeline.decode(packet)
            case .loopBoundary: videoPipeline.finish()
            }
        }
        if !run.stopped {
            // EOF: drain in-flight VT frames + the reorder tail.
            videoPipeline.finish()
            stateLock.withLock { videoDrained = true }
        }
    }

    // MARK: - Subtitles

    private func handleSubtitlePacket(_ packet: MKVPacket, track: MKVTrack) {
        guard let index = subtitleTracks.firstIndex(where: { $0.number == track.number }) else { return }
        guard let raw = String(data: packet.data, encoding: .utf8), !raw.isEmpty else { return }
        let durationNs = packet.durationNs ?? 3_000_000_000
        let text: String
        if track.codecID == "S_TEXT/ASS" || track.codecID == "S_TEXT/SSA" {
            text = Self.parseASSDialogue(raw)
        } else {
            text = Self.stripAngleTags(raw)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let cue = SubtitleCue(startNs: packet.ptsNs, endNs: packet.ptsNs + durationNs, text: trimmed)
        subtitleLock.withLock {
            subtitleCues[index].append(cue)
            // Keep memory bounded on very long streams.
            if subtitleCues[index].count > 4096 {
                subtitleCues[index].removeFirst(1024)
            }
        }
    }

    // MKV ASS block payload: "ReadOrder,Layer,Style,Name,MarginL,MarginR,
    // MarginV,Effect,Text" — text is the 9th field and may itself contain
    // commas. Strip {\...} override tags; \N and \n are line breaks, \h is a
    // non-breaking space.
    static func parseASSDialogue(_ payload: String) -> String {
        let fields = payload.split(separator: ",", maxSplits: 8,
                                   omittingEmptySubsequences: false)
        guard fields.count == 9 else { return payload }
        var text = String(fields[8])
        while let open = text.range(of: "{\\"), let close = text.range(of: "}", range: open.upperBound..<text.endIndex) {
            text.removeSubrange(open.lowerBound..<close.upperBound)
        }
        text = text.replacingOccurrences(of: "\\N", with: "\n")
        text = text.replacingOccurrences(of: "\\n", with: "\n")
        text = text.replacingOccurrences(of: "\\h", with: "\u{00A0}")
        return text
    }

    // SRT-in-MKV cue text is plain UTF-8, but tags like <i> ride along.
    static func stripAngleTags(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var inTag = false
        for ch in s {
            if ch == "<" { inTag = true; continue }
            if ch == ">" { inTag = false; continue }
            if !inTag { out.append(ch) }
        }
        return out
    }

    // MARK: - EOF

    private func checkForEnd(mediaTimeNs t: Int64) {
        let shouldFire: Bool = stateLock.withLock {
            guard demuxEOF, videoDrained, !endFired, desiredPlaying else { return false }
            guard videoPipeline.frameQueue.isEmpty else { return false }
            guard audioPipeline.isEOFDrained || selectedAudioTrackNumber == 0 else { return false }
            guard streamEndNs != Int64.max, t >= streamEndNs else { return false }
            endFired = true
            return true
        }
        if shouldFire {
            DispatchQueue.main.async { self.onEnded?() }
        }
    }
}
