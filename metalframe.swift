import SwiftUI
import Observation
import Metal
import MetalKit
import MetalFX
import AVFoundation
import CoreVideo
import CoreMedia
import UniformTypeIdentifiers
import simd

extension Notification.Name {
    static let openFileRequested = Notification.Name("MetalFrame.openFileRequested")
    static let openFolderRequested = Notification.Name("MetalFrame.openFolderRequested")
    static let addFilesRequested = Notification.Name("MetalFrame.addFilesRequested")
}

@main
struct MetalFrame: App {
    @State private var renderer = Renderer()

    init() {
        // The first audio renderer in a process costs ~35 ms of framework
        // loading: pay it during launch, not when the first file opens.
        Task.detached(priority: .userInitiated) { _ = AudioPipeline() }
    }

    var body: some Scene {
        @Bindable var playlist = renderer.playlist
        Window("MetalFrame", id: "main") {
            MetalView(renderer: renderer)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") {
                    NotificationCenter.default.post(name: .openFileRequested, object: nil)
                }
                .keyboardShortcut("o")
                Button("Open Folder…") {
                    NotificationCenter.default.post(name: .openFolderRequested, object: nil)
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Add to Playlist…") {
                    NotificationCenter.default.post(name: .addFilesRequested, object: nil)
                }
                .keyboardShortcut("o", modifiers: [.command, .option])
                Button("Save Playlist…") { renderer.savePlaylist() }
                    .disabled(playlist.files.isEmpty)
            }
            CommandMenu("Playback") {
                Button("Previous File") { renderer.previousFile() }
                    .keyboardShortcut("q", modifiers: [])
                    .disabled(!playlist.canGoPrevious)
                Button("Next File") { renderer.nextFile() }
                    .keyboardShortcut("w", modifiers: [])
                    .disabled(!playlist.canGoNext)
                Divider()
                Picker("Loop", selection: $playlist.loopMode) {
                    ForEach(LoopMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Toggle("Shuffle", isOn: $playlist.shuffle)
                Button("Show Playlist") { renderer.showPlaylist.toggle() }
                    .keyboardShortcut("p", modifiers: [])
            }
        }
    }
}

struct MetalView: View {
    @State var renderer: Renderer
    @State private var mouseHideTimer: Timer?
    @State private var showProgressBar = false
    @State private var showStatusOverlay = false
    @State private var statusTimer: Timer?
    @State private var isImporting = false
    @State private var didReceiveURL = false
    @State private var importFolder = false
    @State private var appendFiles = false
    @State private var deleteHeld = false

    private var importTypes: [UTType] {
        if importFolder { return [.folder] }
        return [.movie, .folder] + ["mkv", "webm", "m3u", "m3u8"].compactMap {
            UTType(filenameExtension: $0)
        }
    }

    func flashStatusOverlay() {
        withAnimation { showStatusOverlay = true }
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { _ in
            withAnimation { showStatusOverlay = false }
        }
    }

    var body: some View {
        @Bindable var renderer = renderer
        ZStack(alignment: .topLeading) {
            MetalViewRepresentable(renderer: renderer)
            if renderer.duration > 0 {
                VStack {
                    Spacer()
                    PlaylistControls(renderer: renderer)
                        .opacity(showProgressBar || renderer.showPlaylist ? 1 : 0)
                        .allowsHitTesting(showProgressBar || renderer.showPlaylist)
                    ProgressBar(currentTime: $renderer.currentTime, duration: renderer.duration, onSeek: { time in
                        renderer.seek(to: time)
                    }, isVisible: $showProgressBar)
                    .frame(height: 20)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)
                }
            }
            if showStatusOverlay {
                Text(renderer.statusLabel)
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(in: .capsule)
                    .padding()
                    .transition(.blurReplace)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if renderer.selectedSubtitleIndex >= 0 && !renderer.subtitleText.isEmpty {
                GeometryReader { geo in
                    VStack {
                        Spacer()
                        Text(renderer.subtitleText)
                            .font(.system(size: 36, weight: .medium, design: .serif))
                            .tracking(1.2)
                            .foregroundStyle(.white)
                            .shadow(color: .black, radius: 0, x: 1.5, y: 1.5)
                            .shadow(color: .black, radius: 1, x: 0, y: 0)
                            .shadow(color: .black.opacity(0.4), radius: 3, x: 0, y: 1)
                            .padding(.horizontal, 40)
                            .padding(.bottom, 60 + geo.size.height * 0.05)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            if renderer.showInfo {
                VStack(alignment: .leading) {
                    Text(renderer.info)
                    ScaleModePicker(selection: $renderer.scaleMode)
                }
                .fixedSize(horizontal: true, vertical: true)
                .padding()
                .glassEffect(in: .rect(cornerRadius: 30))
                .padding()
            }
            if renderer.showPlaylist {
                HStack {
                    Spacer()
                    PlaylistPanel(renderer: renderer)
                        .frame(width: 340, height: 420)
                        .padding()
                }
            }
            if let error = renderer.errorMessage {
                VStack {
                    Text(error)
                        .font(.system(size: 14, weight: .medium, design: .rounded))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .glassEffect(in: .rect(cornerRadius: 14))
                        .onTapGesture { renderer.errorMessage = nil }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.blurReplace)
            }
        }
        .onChange(of: renderer.playlist.loopMode) { renderer.updateLooping() }
        .onChange(of: renderer.playlist.files) { renderer.updateLooping() }
        .onContinuousHover { phase in
            switch phase {
            case .active:
                NSCursor.unhide()
                showProgressBar = true
                mouseHideTimer?.invalidate()
                mouseHideTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { _ in
                    guard !renderer.showPlaylist else { return }
                    NSCursor.hide()
                    showProgressBar = false
                }
            case .ended:
                mouseHideTimer?.invalidate()
                NSCursor.unhide()
                showProgressBar = false
            }
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: importTypes,
            allowsMultipleSelection: !importFolder
        ) { result in
            switch result {
            case .success(let urls):
                renderer.loadPlaylist(urls: urls, appending: appendFiles)
            case .failure(let error):
                renderer.errorMessage = "Open failed: \(error.localizedDescription)"
            }
        }
        .onOpenURL { url in
            didReceiveURL = true
            isImporting = false
            renderer.open(url: url)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openFileRequested)) { _ in
            importFolder = false
            appendFiles = false
            isImporting = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .openFolderRequested)) { _ in
            importFolder = true
            appendFiles = false
            isImporting = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .addFilesRequested)) { _ in
            importFolder = false
            appendFiles = true
            isImporting = true
        }
        .task {
            // Give onOpenURL (Finder double-click / `open` from Terminal) a chance
            // to fire before falling back to the file picker. Without this delay
            // the picker would briefly appear and then dismiss when the URL arrives.
            try? await Task.sleep(for: .milliseconds(200))
            if !didReceiveURL { isImporting = true }
        }
        .focusable()
        .focusEffectDisabled()
        .onMoveCommand { direction in
            switch direction {
            case .left: renderer.seek(by: -10)
            case .right: renderer.seek(by: 10)
            case .up:
                renderer.adjustVolume(by: 10)
                flashStatusOverlay()
            case .down:
                renderer.adjustVolume(by: -10)
                flashStatusOverlay()
            default: break
            }
        }
        .onKeyPress(.space) { renderer.togglePlayback(); return .handled }
        .onExitCommand { NSApplication.shared.terminate(nil) }
        .onKeyPress("i") { renderer.showInfo.toggle(); return .handled }
        .onKeyPress("s") {
            renderer.cycleSubtitles()
            flashStatusOverlay()
            return .handled
        }
        .onKeyPress("a") {
            renderer.cycleAudio()
            flashStatusOverlay()
            return .handled
        }
        // A/B the HDR tone mapper (only affects PQ content that exceeds the
        // panel's current EDR headroom; off = the old clip-to-EDR behavior).
        .onKeyPress("t") {
            renderer.toneMapEnabled.toggle()
            renderer.statusLabel = renderer.toneMapEnabled
                ? "Tone mapping: on (BT.2390)"
                : "Tone mapping: off (clip to panel)"
            flashStatusOverlay()
            return .handled
        }
        // Engine-initiated status messages (audio fallback notes, track
        // switches it performs on its own) flash the same overlay the
        // keyboard shortcuts use.
        .onChange(of: renderer.statusLabel) {
            if !renderer.statusLabel.isEmpty { flashStatusOverlay() }
        }
        .onKeyPress("f") { NSApplication.shared.keyWindow?.toggleFullScreen(nil); return .handled }
        .onKeyPress("c") {
            renderer.autoCrop.toggle()
            renderer.statusLabel = renderer.autoCrop ? "Black bar crop: auto" : "Black bar crop: off"
            flashStatusOverlay()
            return .handled
        }
        // Delete+Return trashes the current file: hold Delete, then press
        // Return. Requiring the chord keeps a stray keypress from deleting.
        // The Mac Delete key reports U+007F; KeyEquivalent.delete is U+0008
        // and never matches it.
        .onKeyPress(KeyEquivalent("\u{7F}"), phases: .all) { press in
            deleteHeld = press.phase != .up
            return .handled
        }
        .onKeyPress(.return) {
            guard deleteHeld else { return .ignored }
            renderer.trashCurrentFile()
            return .handled
        }
        // A Delete key-up sent to another app never reaches us; don't leave
        // the chord armed after switching away.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            deleteHeld = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            // Native fullscreen already hides the menu bar / Dock via auto-hide, which
            // reveals them on mouse-to-edge. Force the hide so we get a closer-to-
            // exclusive feel — nothing about the OS chrome can come back without an
            // explicit toggle out of fullscreen.
            NSApp.presentationOptions = [.fullScreen, .hideMenuBar, .hideDock]
            NSApp.activate(ignoringOtherApps: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
            NSApp.presentationOptions = []
        }
    }
}

struct ScaleModePicker: View {
    @Binding var selection: ScaleMode

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ScaleMode.allCases, id: \.self) { mode in
                Button { selection = mode } label: {
                    Text(mode.rawValue)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .foregroundStyle(selection == mode ? Color.white : .primary)
                        .background(selection == mode ? Color.purple : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Scale: \(mode.rawValue)")
                .accessibilityAddTraits(selection == mode ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct PlaylistControls: View {
    let renderer: Renderer

    var body: some View {
        @Bindable var playlist = renderer.playlist
        HStack(spacing: 16) {
            Button { renderer.previousFile() } label: {
                Image(systemName: "backward.end.fill")
            }
            .disabled(!playlist.canGoPrevious)
            .help("Previous file (Q)")
            Button { renderer.nextFile() } label: {
                Image(systemName: "forward.end.fill")
            }
            .disabled(!playlist.canGoNext)
            .help("Next file (W)")
            Picker("Loop", selection: $playlist.loopMode) {
                ForEach(LoopMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .fixedSize()
            .help("Repeat the current file or the whole playlist")
            Button { playlist.shuffle.toggle() } label: {
                Image(systemName: "shuffle")
                    .foregroundStyle(playlist.shuffle ? Color.accentColor : .primary)
            }
            .help(playlist.shuffle ? "Shuffle on" : "Shuffle off")
            Button { renderer.showPlaylist.toggle() } label: {
                Label("\((playlist.currentIndex ?? 0) + 1) / \(playlist.files.count)",
                      systemImage: "list.bullet")
            }
            .help("Show playlist (P)")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glassEffect(in: .capsule)
    }
}

struct PlaylistPanel: View {
    let renderer: Renderer

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Playlist · \(renderer.playlist.files.count)").font(.headline)
                Spacer()
                Button { renderer.showPlaylist = false } label: {
                    Image(systemName: "xmark")
                }
                .help("Close playlist")
            }
            HStack {
                Button("Add…") {
                    NotificationCenter.default.post(name: .addFilesRequested, object: nil)
                }
                Button("Folder…") {
                    NotificationCenter.default.post(name: .openFolderRequested, object: nil)
                }
                Button("Save…") { renderer.savePlaylist() }
                    .disabled(renderer.playlist.files.isEmpty)
            }
            if renderer.playlist.files.isEmpty {
                Text("Open videos or a folder to build a playlist.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(renderer.playlist.files, id: \.self) { url in
                                HStack {
                                    Button { renderer.playFile(url) } label: {
                                        HStack {
                                            Image(systemName: renderer.playlist.currentURL == url
                                                  ? "play.fill" : "film")
                                            Text(url.lastPathComponent)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                            Spacer(minLength: 0)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .help(url.path)
                                    Button { renderer.removeFile(url) } label: {
                                        Image(systemName: "minus.circle")
                                    }
                                    .help("Remove from playlist")
                                }
                                .buttonStyle(.plain)
                                .padding(8)
                                .background(renderer.playlist.currentURL == url
                                            ? Color.accentColor.opacity(0.2) : .clear,
                                            in: RoundedRectangle(cornerRadius: 8))
                                .id(url)
                            }
                        }
                    }
                    .onChange(of: renderer.playlist.currentURL, initial: true) {
                        if let url = renderer.playlist.currentURL { proxy.scrollTo(url) }
                    }
                }
            }
            Text("Q Previous · W Next · P Playlist · Delete+Return Trash")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .glassEffect(in: .rect(cornerRadius: 20))
    }
}

// The played portion of the track: the full track's capsule clipped to the
// fill width, so the fill hugs the pill's rounded caps at either end instead
// of poking square corners past them.
struct ProgressFillShape: Shape {
    var trackWidth: CGFloat

    func path(in rect: CGRect) -> Path {
        let track = CGRect(x: rect.minX, y: rect.minY, width: trackWidth, height: rect.height)
        return Path(roundedRect: track, cornerRadius: rect.height / 2)
            .intersection(Path(rect))
    }
}

struct ProgressBar: View {
    @Binding var currentTime: Double
    let duration: Double
    let onSeek: (Double) -> Void
    @Binding var isVisible: Bool
    @State private var isDragging = false
    @State private var dragTime: Double = 0

    func formatTime(_ seconds: Double) -> String {
        let hours = Int(seconds) / 3600
        let minutes = Int(seconds) / 60 % 60
        let secs = Int(seconds) % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        } else {
            return String(format: "%d:%02d", minutes, secs)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Color.clear
                    .frame(width: geometry.size.width)
                    .glassEffect()
                    .opacity(isVisible ? 1 : 0)

                Color.clear
                    .frame(width: geometry.size.width * CGFloat((isDragging ? dragTime : currentTime) / duration))
                    .glassEffect(.regular.tint(.purple.opacity(0.1)), in: ProgressFillShape(trackWidth: geometry.size.width))
                    .opacity(isVisible ? 1 : 0)

                if isVisible {
                    HStack {
                        Text(formatTime(isDragging ? dragTime : currentTime))
                        Spacer()
                        Text(formatTime(duration))
                    }
                    .padding(.horizontal, 8)
                }

                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isDragging = true
                        dragTime = max(0, min(duration, Double(value.location.x / geometry.size.width) * duration))
                    }
                    .onEnded { value in
                        isDragging = false
                        let newTime = max(0, min(duration, Double(value.location.x / geometry.size.width) * duration))
                        onSeek(newTime)
                    }
            )
        }
    }
}

struct MetalViewRepresentable: NSViewRepresentable {
    let renderer: Renderer

    func makeCoordinator() -> Renderer { renderer }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.colorPixelFormat = .rgba16Float
        view.delegate = context.coordinator
        // Drive draws ourselves from a NSScreen-bound CADisplayLink so we can use
        // its targetTimestamp for both AVPlayerItemVideoOutput.itemTime(forHostTime:)
        // and CAMetalDrawable.present(atTime:) — vsync-aligned frame pull and
        // presentation. MTKView's built-in display loop only exposes a coarse
        // preferredFramesPerSecond knob.
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        context.coordinator.view = view
        // A launch-by-document URL can arrive before this view exists; open
        // it now that it does (deferred so the view is in its window first).
        if let url = context.coordinator.pendingOpenURL {
            context.coordinator.pendingOpenURL = nil
            let renderer = context.coordinator
            DispatchQueue.main.async { renderer.setupVideo(url: url, view: view) }
        }

        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {}
}

enum ScaleMode: String, CaseIterable {
    case off = "Off"
    case fit = "Fit"
    case fill = "Fill"
}

// Identifies the EOTF / OETF the source content is encoded with — used by the
// EWA shader to round-trip through linear light. PQ and HLG share the file's
// `linear` branch (no conversion) only when content is already pre-linearized,
// which AVFoundation does NOT do unless `AVVideoTransferFunction_Linear` is
// explicitly requested, so HDR sources land on `.pq` or `.hlg`.
enum TransferFunction: Int32 {
    case linear = 0
    case sRGB = 1
    case pq = 2
    case hlg = 3
}

@Observable
class Renderer: NSObject, MTKViewDelegate, AVPlayerItemLegibleOutputPushDelegate {
    let playlist = Playlist()
    var showPlaylist = false
    private var playlistLoadGeneration = 0
    private var playlistLoadTask: Task<Void, Never>?
    private var accessedURLs: [URL] = []
    private var failedPlaylistFiles = Set<URL>()
    var device: MTLDevice!
    var queue: MTL4CommandQueue!
    var renderPipelineIntake: MTLRenderPipelineState?
    var renderPipelineBilinear: MTLRenderPipelineState?
    var renderPipelineEWA: MTLRenderPipelineState?
    var allocator: MTL4CommandAllocator!
    var argumentTable: MTL4ArgumentTable!
    var residencySet: MTLResidencySet!
    var uniformsBuffer: MTLBuffer!
    var intakeUniformsBuffer: MTLBuffer!
    var compiler: MTL4Compiler!
    var scaler: (MTL4FXSpatialScaler, MTLTexture)?
    var intakeFence: MTLFence!
    var kernelLUT: MTLTexture!
    var transferFunction: TransferFunction = .sRGB
    var isHDR: Bool = false
    // Content-peak metadata for the info overlay. Engine files refresh this
    // from the decode pipeline (SEI scan can land after the first frames);
    // AVPlayer files fill it once from the track's format description.
    var contentLight = ContentLightInfo()
    // Dynamic per-scene stats riding on engine frames (HDR10+/DoVi L1); the
    // last seen value holds until the next frame that carries one.
    var currentSceneLight: SceneLightInfo?
    // Tone-map state actually applied this frame (for the overlay).
    var tmActive = false
    var tmSourceNits = 0.0
    var tmPanelNits = 0.0
    // 't' key A/B toggle. Re-renders the held frame immediately when paused —
    // the needsRedraw path re-runs the full pipeline (intake → scale → tone
    // map → encode) on the retained textures, so a paused toggle shows exactly
    // what playback would show.
    var toneMapEnabled = true {
        didSet { needsRedraw = true }
    }
    var ycbcrMatrix: simd_float3x3 = matrix_identity_float3x3
    // Display-side orientation derived from the source track's preferredTransform.
    // rotationQuadrant ∈ {0, 1, 2, 3} = {0°, 90° CW, 180°, 270° CW}. rotation maps
    // display-space texCoord (centered at 0.5) back into source space, so the
    // intake pass samples the unrotated source planes while writing a display-
    // oriented intermediate. displayAspect bakes in both rotation and pixel
    // aspect ratio for the final fit/fill quad; 0 = not yet known (track metadata
    // loads async), in which case draw() falls back to the texture's own aspect.
    var rotationQuadrant: Int = 0
    var rotation: simd_float2x2 = matrix_identity_float2x2
    var displayAspect: CGFloat = 0
    var commandBuffer: MTL4CommandBuffer!
    var frameEvent: MTLSharedEvent!
    var pendingFrameValue: UInt64 = 0
    var player: AVPlayer?
    private var playerItemObservation: NSKeyValueObservation?
    var playerItem: AVPlayerItem?
    var videoOutput: AVPlayerItemVideoOutput?
    var textureCache: CVMetalTextureCache!
    var yTexture: MTLTexture?
    var cbcrTexture: MTLTexture?
    var linearTexture: MTLTexture?
    var lastPixelFormat: OSType = 0
    // Cached strong refs to the CVMetalTextures backing yTexture / cbcrTexture for
    // the current frame — if these go out of scope, the MTLTextures stop being
    // valid views into the underlying IOSurface.
    var ySource: CVMetalTexture?
    var cbcrSource: CVMetalTexture?
    weak var view: MTKView?
    var activity: NSObjectProtocol?
    // Native playback engine — owns demux/decode for MKV. When non-nil it is
    // the frame producer; otherwise the AVPlayer path (MP4/MOV) is.
    var engine: PlaybackEngine?
    var currentSetupTask: Task<Void, Never>?
    // Bumped per setupVideo; async continuations (AVPlayer metadata loads,
    // the shader compile) compare against it so a slow load for the previous
    // file can't write its duration/aspect/fps/tracks into the current one or
    // start the engine twice.
    var loadGeneration = 0
    var pendingOpenURL: URL?
    // MetalFX scaler build that failed for these (input, output) dimensions;
    // don't retry every frame until the sizes change.
    var scalerFailedFor: (Int, Int, Int, Int)?
    var pendingSeekTime: Double?
    private var seekRequestGeneration = 0
    private var seekDisplayFloor: Double?
    var isSeeking = false
    var info = ""
    var showInfo = false
    var scaleMode: ScaleMode = .fit {
        didSet {
            scaler = nil
            needsRedraw = true
        }
    }
    // Black bars baked into the picture (4:3 pillarboxed in 16:9, scope
    // letterboxed in 16:9) are detected and cropped in the intake pass, so
    // fit/fill/MetalFX/EWA all see only the real picture. 'c' toggles.
    let blackBars = BlackBarDetector()
    var autoCrop = true {
        didSet { needsRedraw = true }
    }
    // Coded luma size of the frame the Y/CbCr textures hold, and the crop the
    // intake uniforms + linearTexture currently reflect.
    private var sourceLumaSize = (width: 0, height: 0)
    private var appliedCrop = BlackBarCrop()
    var currentTime: Double = 0
    var duration: Double = 0
    var colorspaceLabel = "sRGB"
    var subtitleText = ""
    var statusLabel = ""
    private(set) var volumePercent = 100
    var selectedSubtitleIndex = -1
    var errorMessage: String?
    var subtitleOptions: [AVMediaSelectionOption] = []
    var subtitleGroup: AVMediaSelectionGroup?
    var audioOptions: [AVMediaSelectionOption] = []
    var audioGroup: AVMediaSelectionGroup?
    var selectedAudioIndex = 0
    var legibleOutput: AVPlayerItemLegibleOutput?
    var didSetColorSpace = false
    var scalerColorMode: MTLFXSpatialScalerColorProcessingMode = .perceptual
    var itemStatusObservation: NSKeyValueObservation?
    var endObservation: NSObjectProtocol?
    var displayLink: CADisplayLink?
    // Render-rate + drop accounting for the info overlay. FPS is presented frames
    // over a ~0.5s sliding window. Drops are detected from gaps between the PTS of
    // consecutively pulled video frames — that catches frames that went by without
    // being displayed whether decode or render was late. lastPulledItemTime = -1 is
    // a sentinel meaning "don't judge the next gap" (fresh video, seek, loop).
    var measuredFPS: Double = 0
    var fpsFrameCount = 0
    var fpsWindowStart: CFTimeInterval = 0
    var droppedFrames = 0
    var lastPulledItemTime: Double = -1
    var nextOutputHostTime: CFTimeInterval = 0
    // Interval of the current display link cadence (targetTimestamp − timestamp).
    // Used to pull the frame NEAREST the upcoming vsync (half-interval lookahead)
    // instead of newest-at-or-before, which centers the presentation error.
    var nextOutputPeriod: CFTimeInterval = 0
    // Forces one render through draw() when the output itself changed while no
    // new frame is due (resize, scale-mode change, screen move) — draw() skips
    // all GPU work otherwise whenever the pull comes back empty.
    var needsRedraw = true
    var screenObservation: NSObjectProtocol?

    // Compare CFString names directly against CGColorSpace constants — substring
    // matching on `cs.name` was broken because the runtime returns e.g.
    // "kCGColorSpaceITUR_2100_PQ" (no underscore between ITU and R).
    // BT.709 / BT.2020 SDR use BT.1886 (~pure 2.4 gamma) in spec, but
    // approximating with the sRGB piecewise EOTF is close enough that the
    // residual error is far below the EWA-in-linear-vs-encoded-space gap.
    static func classify(colorspace cs: CGColorSpace) -> (label: String, isHDR: Bool, tf: TransferFunction) {
        guard let cfName = cs.name else { return ("Unknown", false, .sRGB) }
        switch cfName {
        case CGColorSpace.itur_2100_PQ:            return ("BT.2100 PQ",                true,  .pq)
        case CGColorSpace.displayP3_PQ:            return ("Display P3 PQ",             true,  .pq)
        case CGColorSpace.itur_2100_HLG:           return ("BT.2100 HLG",               true,  .hlg)
        case CGColorSpace.displayP3_HLG:           return ("Display P3 HLG",            true,  .hlg)
        case CGColorSpace.itur_2020:               return ("BT.2020",                   false, .sRGB)
        case CGColorSpace.itur_709:                return ("BT.709",                    false, .sRGB)
        case CGColorSpace.sRGB:                    return ("sRGB",                      false, .sRGB)
        case CGColorSpace.displayP3:               return ("Display P3",                false, .sRGB)
        case CGColorSpace.extendedLinearDisplayP3: return ("Extended Linear Display P3", true,  .linear)
        case CGColorSpace.extendedLinearSRGB:      return ("Extended Linear sRGB",       true,  .linear)
        default:                                   return (cfName as String,            false, .sRGB)
        }
    }

    deinit {
        playlistLoadTask?.cancel()
        currentSetupTask?.cancel()
        engine?.shutdown()
        displayLink?.invalidate()
        if let screenObservation { NotificationCenter.default.removeObserver(screenObservation) }
        if let endObservation { NotificationCenter.default.removeObserver(endObservation) }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        for url in accessedURLs { url.stopAccessingSecurityScopedResource() }
    }

    // Hold the idle-sleep assertion only while actually playing — a paused player
    // shouldn't keep the display awake indefinitely.
    func setPlaybackActivity(_ playing: Bool) {
        if playing, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled, reason: "Video playback")
        } else if !playing, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    // Attach (or re-attach) a CADisplayLink bound to the view's current screen.
    // Called after the view is in a window and on screen changes — the link is
    // screen-specific, so dragging the window to a 60Hz panel from a 120Hz panel
    // must rebuild it to get the new vsync cadence.
    @MainActor
    func ensureDisplayLink(view: MTKView, preferredFPS: Double? = nil) {
        let screen = view.window?.screen ?? NSScreen.main
        guard let screen else { return }
        displayLink?.invalidate()
        let link = screen.displayLink(target: self, selector: #selector(displayLinkFired(_:)))
        let panelMaxHz = screen.maximumFramesPerSecond
        if let fps = preferredFPS, fps > 0, abs(fps - fps.rounded()) < 0.01,
           panelMaxHz > 0, panelMaxHz % Int(fps.rounded()) == 0 {
            // Exact-rate content whose rate divides the panel's maximum refresh
            // (24/30/60 on a 120 Hz ProMotion panel, 30/60 on a 60 Hz panel): lock
            // the link so VRR panels drop to the content cadence and every vsync
            // is one frame.
            //
            // macOS quantizes fixed-rate CAFrameRateRange requests to a grid of
            // the panel maximum over an integer (measured on a ProMotion MBP,
            // 120/n: requesting 23.976 grants 24.000, requesting 25 grants
            // 24.000, requesting 50 grants 60). Two families are therefore
            // deliberately NOT locked:
            //  - Fractional NTSC-family rates (23.976 = 24000/1001, 29.97, 59.94):
            //    a 24.000 vsync grid slips one full frame against the
            //    audio-clocked 23.976 timeline every 1001 frames — a visible
            //    repeat/skip burst every ~42 s.
            //  - Integer rates that don't divide the panel maximum (PAL 25/50 on
            //    a 120 Hz panel, 24 on a 60 Hz panel): the granted grid is a
            //    different rate outright, so the timeline slips a whole frame
            //    every second — 25 fps on the 24 Hz grid it actually gets skips
            //    one frame per second, continuously.
            // Both leave the link at the panel's native cadence (120 Hz
            // ProMotion) and let draw() pick the frame nearest each vsync —
            // worst-case cadence error is half a native refresh (~4 ms), far
            // below a full-frame 40 ms hitch.
            let f = Float(fps.rounded())
            link.preferredFrameRateRange = CAFrameRateRange(minimum: f, maximum: f, preferred: f)
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
        needsRedraw = true

        if screenObservation == nil, let window = view.window {
            screenObservation = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self, weak view] _ in
                guard let self, let view else { return }
                // Delivered on .main (see queue: above), so we're already on the main
                // actor — assert it so the @MainActor call is statically legal.
                MainActor.assumeIsolated {
                    self.ensureDisplayLink(view: view, preferredFPS: self.contentFPS)
                }
            }
        }
    }

    var contentFPS: Double?

    @objc func displayLinkFired(_ link: CADisplayLink) {
        nextOutputHostTime = link.targetTimestamp
        nextOutputPeriod = link.targetTimestamp - link.timestamp
        view?.draw()
    }

    // YUV→RGB matrix for a given (Kr, Kb) pair, expecting Y ∈ [0,1] and Cb/Cr ∈ [-0.5,0.5].
    // Columns map to Y, Cb, Cr — Metal does matrix * vector, with columns in memory order.
    static func yuvToRgb(kr: Float, kb: Float) -> simd_float3x3 {
        let kg = 1.0 - kr - kb
        let col0 = simd_float3(1, 1, 1)
        let col1 = simd_float3(0, -2 * kb * (1 - kb) / kg, 2 * (1 - kb))
        let col2 = simd_float3(2 * (1 - kr), -2 * kr * (1 - kr) / kg, 0)
        return simd_float3x3(columns: (col0, col1, col2))
    }

    // Populate intakeUniformsBuffer from a pixel buffer's format, range, bit depth,
    // YCbCr matrix and chroma siting. Called once per video — these parameters don't
    // change frame-to-frame within a stream.
    func writeIntakeUniforms(pixelBuffer: CVPixelBuffer, attachments: NSDictionary) {
        let pixFmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isVideoRange: Bool
        let bitDepth: Int
        switch pixFmt {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:  isVideoRange = true;  bitDepth = 8
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:   isVideoRange = false; bitDepth = 8
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: isVideoRange = true;  bitDepth = 10
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:  isVideoRange = false; bitDepth = 10
        default:
            // Unexpected format slipped past our negotiated list — fall back to
            // 8-bit video range BT.709, which is the safest assumption for SDR.
            isVideoRange = true; bitDepth = 8
        }

        // Sample → 10-bit-normalized scale. 8-bit r8Unorm already returns V/255 ∈ [0,1];
        // 10-bit MSB-aligned in r16Unorm returns V*64/65535, so multiply by 65535/65472
        // to recover V/1023. Negligible (≈0.1%) but exact.
        let bdScale: Float = bitDepth == 10 ? 65535.0 / 65472.0 : 1.0
        let yScale: Float
        let yBias:  Float
        let cScale: Float
        let cBias:  Float
        if isVideoRange {
            if bitDepth == 8 {
                yScale = bdScale * 255.0 / 219.0;  yBias = -16.0 / 219.0
                cScale = bdScale * 255.0 / 224.0;  cBias = -128.0 / 224.0
            } else {
                yScale = bdScale * 1023.0 / 876.0; yBias = -64.0 / 876.0
                cScale = bdScale * 1023.0 / 896.0; cBias = -512.0 / 896.0
            }
        } else {
            // Full range: 8-bit chroma is biased around 128/255; 10-bit around 512/1023.
            let chromaCenter: Float = bitDepth == 8 ? 128.0 / 255.0 : 512.0 / 1023.0
            yScale = bdScale;        yBias = 0
            cScale = bdScale;        cBias = -chromaCenter
        }

        // YCbCr matrix from the attached identifier. Fall back to BT.709 — that's
        // what the OS does when the source omits the matrix tag.
        let matrixKey = attachments[kCVImageBufferYCbCrMatrixKey] as? String
        let m2020 = kCVImageBufferYCbCrMatrix_ITU_R_2020       as String
        let m601  = kCVImageBufferYCbCrMatrix_ITU_R_601_4      as String
        let m240  = kCVImageBufferYCbCrMatrix_SMPTE_240M_1995  as String
        let m: simd_float3x3
        if matrixKey == m2020 {
            m = Self.yuvToRgb(kr: 0.2627, kb: 0.0593)
        } else if matrixKey == m601 {
            m = Self.yuvToRgb(kr: 0.299, kb: 0.114)
        } else if matrixKey == m240 {
            m = Self.yuvToRgb(kr: 0.212, kb: 0.087)
        } else {
            m = Self.yuvToRgb(kr: 0.2126, kb: 0.0722)  // BT.709 default
        }

        // Chroma siting. Per CVImageBuffer.h:104-112, the values describe where
        // the chroma sample sits inside its 2×2 luma block. Convert each named
        // position to a chroma-Metal-coord offset (in chroma-pixel units) such
        // that `chromaMetal = lumaMetal/2 - chromaOffset` lands on the right spot.
        // Derivations:
        //   Left:        chroma at luma (2i, 2j+0.5) → cMetal = (lx/2+0.25, ly/2)        ⇒ offset (-0.25,  0)
        //   TopLeft:     chroma at luma (2i,   2j  ) → cMetal = (lx/2+0.25, ly/2+0.25)   ⇒ offset (-0.25, -0.25)
        //   Top:         chroma at luma (2i+0.5,2j ) → cMetal = (lx/2,      ly/2+0.25)   ⇒ offset ( 0,    -0.25)
        //   Center:      chroma at luma (2i+0.5,2j+0.5) → cMetal = (lx/2,    ly/2)        ⇒ offset ( 0,     0)
        //   BottomLeft:  chroma at luma (2i,   2j+1) → cMetal = (lx/2+0.25, ly/2-0.25)   ⇒ offset (-0.25,  0.25)
        //   Bottom:      chroma at luma (2i+0.5,2j+1) → cMetal = (lx/2,      ly/2-0.25)  ⇒ offset ( 0,     0.25)
        let chromaSite = attachments[kCVImageBufferChromaLocationTopFieldKey] as? String
        let chromaTopLeft    = kCVImageBufferChromaLocation_TopLeft    as String
        let chromaTop        = kCVImageBufferChromaLocation_Top        as String
        let chromaCenter     = kCVImageBufferChromaLocation_Center     as String
        let chromaBottomLeft = kCVImageBufferChromaLocation_BottomLeft as String
        let chromaBottom     = kCVImageBufferChromaLocation_Bottom     as String
        let chromaOffset: simd_float2
        if chromaSite == chromaTopLeft {
            chromaOffset = simd_float2(-0.25, -0.25)
        } else if chromaSite == chromaTop {
            chromaOffset = simd_float2(0, -0.25)
        } else if chromaSite == chromaCenter {
            chromaOffset = simd_float2(0, 0)
        } else if chromaSite == chromaBottomLeft {
            chromaOffset = simd_float2(-0.25, 0.25)
        } else if chromaSite == chromaBottom {
            chromaOffset = simd_float2(0, 0.25)
        } else {
            // _Left / _DV420 / nil → MPEG-2 / H.264 / HEVC default
            chromaOffset = simd_float2(-0.25, 0)
        }

        ycbcrMatrix = m

        // Layout matches shader IntakeUniforms exactly: float3x3 (48, columns padded
        // to 16) + 3× float2 (24) + float2x2 (16, 8-aligned at offset 72) + tf + pad
        // = 96 bytes.
        let p = intakeUniformsBuffer.contents()
        p.assumingMemoryBound(to: simd_float3x3.self).pointee = m
        let offset0 = MemoryLayout<simd_float3x3>.size
        let f = p.advanced(by: offset0).assumingMemoryBound(to: Float.self)
        f[0] = yScale;       f[1] = yBias
        f[2] = cScale;       f[3] = cBias
        f[4] = chromaOffset.x; f[5] = chromaOffset.y
        f[6] = rotation.columns.0.x; f[7] = rotation.columns.0.y
        f[8] = rotation.columns.1.x; f[9] = rotation.columns.1.y
        f[10] = Float(transferFunction.rawValue)
        f[11] = 0
    }

    // Crop rect in normalized coded-frame coords (origin, size) at offset 96,
    // after IntakeUniforms' tf/_pad. Kept apart from writeIntakeUniforms,
    // which only reruns on pixel-format changes.
    func writeIntakeCrop(_ crop: BlackBarCrop, lumaWidth w: Int, lumaHeight h: Int) {
        let f = intakeUniformsBuffer.contents().advanced(by: 96).assumingMemoryBound(to: Float.self)
        f[0] = Float(crop.left) / Float(w)
        f[1] = Float(crop.top) / Float(h)
        f[2] = Float(w - crop.left - crop.right) / Float(w)
        f[3] = Float(h - crop.top - crop.bottom) / Float(h)
    }

    @MainActor
    func cycleSubtitles() {
        if let engine {
            let tracks = engine.subtitleTracks
            guard !tracks.isEmpty else {
                statusLabel = "Subtitles: None Available"
                return
            }
            selectedSubtitleIndex += 1
            if selectedSubtitleIndex >= tracks.count {
                selectedSubtitleIndex = -1
                subtitleText = ""
                statusLabel = "Subtitles: Off"
            } else {
                let t = tracks[selectedSubtitleIndex]
                let label = t.name ?? t.language
                statusLabel = "Subtitles \(selectedSubtitleIndex + 1)/\(tracks.count): \(label)"
            }
            return
        }
        guard let group = subtitleGroup, !subtitleOptions.isEmpty else {
            statusLabel = "Subtitles: None Available"
            return
        }
        selectedSubtitleIndex += 1
        if selectedSubtitleIndex >= subtitleOptions.count {
            selectedSubtitleIndex = -1
            playerItem?.select(nil, in: group)
            updateQueuedMediaSelection()
            subtitleText = ""
            statusLabel = "Subtitles: Off"
        } else {
            let option = subtitleOptions[selectedSubtitleIndex]
            playerItem?.select(option, in: group)
            updateQueuedMediaSelection()
            let lang = option.displayName
            statusLabel = "Subtitles: \(lang)"
        }
    }

    @MainActor
    func cycleAudio() {
        if let engine {
            statusLabel = engine.cycleAudioTrack()
            return
        }
        guard let group = audioGroup, !audioOptions.isEmpty else {
            statusLabel = "Audio: None Available"
            return
        }
        selectedAudioIndex = (selectedAudioIndex + 1) % audioOptions.count
        let option = audioOptions[selectedAudioIndex]
        playerItem?.select(option, in: group)
        updateQueuedMediaSelection()
        if audioOptions.count > 1 {
            statusLabel = "Audio \(selectedAudioIndex + 1)/\(audioOptions.count): \(option.displayName)"
        } else {
            statusLabel = "Audio: \(option.displayName)"
        }
    }

    func seek(to time: Double, completion: (() -> Void)? = nil) {
        // duration is 0 until the AVPlayer path's async load lands (and stays
        // 0 for containers without one) — only clamp against it when known.
        let upper = (duration > 0 && duration.isFinite) ? duration : .infinity
        let clamped = max(0, min(upper, time.isFinite ? time : 0))
        pendingSeekTime = clamped
        currentTime = clamped
        seekDisplayFloor = clamped
        isSeeking = true
        lastPulledItemTime = -1
        let generation = loadGeneration
        seekRequestGeneration &+= 1
        let request = seekRequestGeneration
        if let engine {
            engine.seek(toSeconds: clamped) { [weak self] in
                guard let self, self.loadGeneration == generation,
                      self.seekRequestGeneration == request else { return }
                if self.pendingSeekTime == clamped {
                    self.pendingSeekTime = nil
                    self.isSeeking = false
                    self.currentTime = clamped
                    completion?()
                }
            }
            return
        }
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation,
                      self.seekRequestGeneration == request else { return }
                if self.pendingSeekTime == clamped {
                    self.pendingSeekTime = nil
                    self.isSeeking = false
                    self.currentTime = clamped
                    if finished { completion?() }
                }
            }
        }
    }

    func seek(by seconds: Double) {
        let current = pendingSeekTime
            ?? seekDisplayFloor
            ?? engine.map { $0.currentTimeSeconds() }
            ?? player?.currentTime().seconds
            ?? 0
        seek(to: (current.isFinite ? current : 0) + seconds)
    }

    private func updatePlaybackTime(_ now: Double) {
        guard !isSeeking, now.isFinite else { return }
        // The audio device's presentation latency can briefly put the new
        // clock just before the requested position, even after the time jump.
        // Hold the requested display time until playback reaches it.
        if let floor = seekDisplayFloor {
            guard now >= floor else { return }
            seekDisplayFloor = nil
        }
        if abs(now - currentTime) >= 0.1 { currentTime = now }
    }

    @MainActor
    func adjustVolume(by percentage: Int) {
        volumePercent = max(0, min(100, volumePercent + percentage))
        let volume = Float(volumePercent) / 100
        engine?.volume = volume
        player?.volume = volume
        statusLabel = "Volume: \(volumePercent)%"
    }

    func togglePlayback() {
        if let engine {
            setPlaybackActivity(engine.togglePlayPause())
            return
        }
        guard let player else { return }
        if player.rate == 0 {
            player.play()
            setPlaybackActivity(true)
        } else {
            player.pause()
            setPlaybackActivity(false)
        }
    }

    @MainActor
    func open(url: URL) {
        loadPlaylist(urls: [url])
    }

    @MainActor
    func loadPlaylist(urls: [URL], appending: Bool = false) {
        playlistLoadTask?.cancel()
        playlistLoadGeneration &+= 1
        let generation = playlistLoadGeneration
        for url in urls where !accessedURLs.contains(url) {
            if url.startAccessingSecurityScopedResource() { accessedURLs.append(url) }
        }
        playlistLoadTask = Task { @MainActor [weak self] in
            do {
                let files = try await Task.detached {
                    try PlaylistFiles.expand(urls)
                }.value
                guard let self, !Task.isCancelled,
                      self.playlistLoadGeneration == generation else { return }
                guard !files.isEmpty else {
                    self.errorMessage = "No video files found in the selection."
                    return
                }
                let wasEmpty = self.playlist.files.isEmpty
                if appending { self.playlist.append(files) }
                else { self.playlist.replace(with: files) }
                self.failedPlaylistFiles.removeAll()
                self.showPlaylist = self.playlist.files.count > 1
                if !appending || wasEmpty, let url = self.playlist.currentURL {
                    self.openPlaylistFile(url)
                }
            } catch {
                guard let self, !Task.isCancelled,
                      self.playlistLoadGeneration == generation else { return }
                self.errorMessage = "Open failed: \(error.localizedDescription)"
            }
        }
    }

    @MainActor
    func savePlaylist() {
        guard !playlist.files.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "Save Playlist"
        panel.nameFieldStringValue = "Playlist.m3u8"
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u8") ?? .plainText]
        panel.begin { [weak self] response in
            guard response == .OK, let destination = panel.url, let self else { return }
            do {
                try PlaylistFiles.save(self.playlist.files, to: destination)
            } catch {
                self.errorMessage = "Save failed: \(error.localizedDescription)"
            }
        }
    }

    @MainActor
    func previousFile() {
        guard let url = playlist.previous() else { return }
        failedPlaylistFiles.removeAll()
        openPlaylistFile(url)
    }

    @MainActor
    func nextFile() {
        guard let url = playlist.next() else { return }
        failedPlaylistFiles.removeAll()
        openPlaylistFile(url)
    }

    @MainActor
    func playFile(_ url: URL) {
        guard playlist.files.contains(url) else { return }
        playlist.select(url)
        failedPlaylistFiles.removeAll()
        openPlaylistFile(url)
    }

    @MainActor
    func removeFile(_ url: URL) {
        let wasCurrent = playlist.currentURL == url
        playlist.remove(url)
        guard wasCurrent else { return }
        failedPlaylistFiles.removeAll()
        if let next = playlist.currentURL { openPlaylistFile(next) }
        else {
            pendingOpenURL = nil
            tearDownPlayback()
        }
    }

    // Moves the playing file to the Trash, then drops it from the playlist,
    // which advances to the file that followed it.
    @MainActor
    func trashCurrentFile() {
        guard let url = playlist.currentURL else { return }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            errorMessage = "Couldn't move \(url.lastPathComponent) to Trash: \(error.localizedDescription)"
            return
        }
        removeFile(url)
        statusLabel = "Moved \(url.lastPathComponent) to Trash"
    }

    // Keep the playlist intact while switching producers. Cold launches defer
    // only this file's setup until the Metal view exists.
    @MainActor
    private func openPlaylistFile(_ url: URL) {
        statusLabel = "\((playlist.currentIndex ?? 0) + 1)/\(playlist.files.count): \(url.lastPathComponent)"
        guard let view else {
            pendingOpenURL = url
            return
        }
        setupVideo(url: url, view: view)
    }

    @MainActor
    private func playbackEnded() {
        failedPlaylistFiles.removeAll()
        let previous = playlist.currentURL
        if let next = playlist.next(automatic: true) {
            // Seeking an existing producer avoids rebuilding Metal resources on
            // every current-file loop (including a one-file playlist loop).
            if next == previous {
                restartCurrentFile(playing: true)
            } else {
                openPlaylistFile(next)
            }
        } else {
            restartCurrentFile(playing: false)
        }
    }

    @MainActor
    private func restartCurrentFile(playing: Bool) {
        if let engine {
            engine.setPlaying(playing)
            setPlaybackActivity(playing)
            seek(to: 0)
            return
        }
        player?.pause()
        setPlaybackActivity(false)
        seek(to: 0) { [weak self] in
            guard let self else { return }
            if playing { self.player?.play() }
            self.setPlaybackActivity(playing)
        }
    }

    private var loopsCurrentFile: Bool {
        playlist.loopMode == .current
            || (playlist.loopMode == .playlist && playlist.files.count == 1)
    }

    @MainActor
    func updateLooping() {
        engine?.setLooping(loopsCurrentFile)
        guard let queue = player as? AVQueuePlayer else { return }
        queue.actionAtItemEnd = loopsCurrentFile ? .advance : .pause
        if loopsCurrentFile, queue.items().count == 1, let item = queue.currentItem {
            // Prepare the next item, including Metal/subtitle outputs, before
            // EOF. The queue advances without a seek or a stopped playback clock.
            let next = makePlayerItem(asset: item.asset)
            queue.insert(next, after: item)
        } else if !loopsCurrentFile {
            for item in queue.items() where item !== queue.currentItem { queue.remove(item) }
        }
    }

    @MainActor
    private func fileFailed(_ message: String) {
        errorMessage = message
        setPlaybackActivity(false)
        guard let current = playlist.currentURL else { return }
        failedPlaylistFiles.insert(current)
        // A bad file in a folder must not prevent the remaining videos from
        // playing. Ignore current-file looping here and stop after one full
        // unsuccessful pass, even when playlist looping is enabled.
        if let next = playlist.next() {
            guard !failedPlaylistFiles.contains(next) else {
                playlist.select(current)
                return
            }
            let generation = loadGeneration
            statusLabel = "Skipped \(current.lastPathComponent): \(message)"
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == generation,
                      self.playlist.currentURL == next else { return }
                self.openPlaylistFile(next)
            }
        }
    }

    @MainActor
    func setupVideo(url: URL, view: MTKView) {
        tearDownPlayback()
        let ext = url.pathExtension.lowercased()
        if ext == "mkv" || ext == "webm" {
            setupEnginePipeline(url: url, view: view)
        } else {
            currentSetupTask = Task { @MainActor [weak self] in
                let asset = AVURLAsset(url: url)
                var avfDecodable = true
                if let vTrack = try? await asset.loadTracks(withMediaType: .video).first {
                    avfDecodable = (try? await vTrack.load(.isDecodable)) ?? true
                }
                guard let self, !Task.isCancelled else { return }
                if !avfDecodable, let demuxer = try? await MP4Demuxer(asset: asset) {
                    guard !Task.isCancelled else { return }
                    self.setupEnginePipeline(url: url, view: view, demuxer: demuxer)
                } else {
                    self.setupVideoPipeline(url: url, view: view)
                }
            }
        }
    }

    @MainActor
    private func tearDownPlayback() {
        currentSetupTask?.cancel()
        currentSetupTask = nil
        loadGeneration &+= 1
        errorMessage = nil
        engine?.shutdown()
        engine = nil
        player?.pause()
        playerItemObservation?.invalidate()
        playerItemObservation = nil
        (player as? AVQueuePlayer)?.removeAllItems()
        player = nil
        // Detach the previous AVPlayer graph completely: a lingering status
        // observer would pop the old item's failure over the new file, and the
        // old item (with its outputs attached) would stay resident all session.
        if let item = playerItem {
            if let videoOutput { item.remove(videoOutput) }
            if let legibleOutput { item.remove(legibleOutput) }
        }
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        if let endObservation { NotificationCenter.default.removeObserver(endObservation) }
        endObservation = nil
        playerItem = nil
        videoOutput = nil
        legibleOutput = nil
        contentLight = ContentLightInfo()
        currentSceneLight = nil
        tmActive = false
        resetPlaybackState()
        setPlaybackActivity(false)
    }

    // Per-file renderer state, in one place so neither load path can miss a
    // field (isSeeking and contentFPS used to survive into the next file: a
    // seek in flight at open time froze the new picture, and a stale fps
    // re-locked the display link on the next screen change).
    @MainActor
    private func resetPlaybackState() {
        selectedSubtitleIndex = -1
        subtitleText = ""
        subtitleOptions = []
        subtitleGroup = nil
        audioOptions = []
        audioGroup = nil
        selectedAudioIndex = 0
        currentTime = 0
        duration = 0
        pendingSeekTime = nil
        seekDisplayFloor = nil
        isSeeking = false
        contentFPS = nil
        displayAspect = 0
        rotationQuadrant = 0
        rotation = matrix_identity_float2x2
        measuredFPS = 0
        fpsFrameCount = 0
        fpsWindowStart = 0
        droppedFrames = 0
        lastPulledItemTime = -1
    }

    // MKV/WebM go through the native engine: our own Matroska demuxer feeding
    // VideoToolbox and AVSampleBufferAudioRenderer. MP4/MOV files AVFoundation
    // can't decode ride the same engine behind an MP4Demuxer passed in by the
    // router; the AVPlayer path below remains for decodable MP4/MOV until
    // Phase 4 unifies the two.
    @MainActor
    func setupEnginePipeline(url: URL, view: MTKView, demuxer: (any MediaDemuxer)? = nil) {
        setPlaybackActivity(false)
        let newEngine: PlaybackEngine
        do {
            newEngine = try PlaybackEngine(demuxer: demuxer ?? MKVDemuxer(url: url))
        } catch {
            fileFailed("Cannot play this file: \(error)")
            return
        }
        engine = newEngine
        newEngine.setLooping(loopsCurrentFile)
        newEngine.volume = Float(volumePercent) / 100
        setupMetalCore(view: view)
        guard errorMessage == nil else {
            engine = nil
            return
        }

        duration = newEngine.durationSeconds
        displayAspect = CGFloat(newEngine.displayAspect ?? 0)
        if let fps = newEngine.contentFPS, fps > 0 {
            contentFPS = fps
            ensureDisplayLink(view: view, preferredFPS: fps)
        }

        // Both callbacks hop to the main queue, so one can land after the
        // user has already opened the next file — they act only on the
        // engine they were installed on.
        newEngine.onStatus = { [weak self, weak newEngine] message in
            guard let self, let newEngine, self.engine === newEngine else { return }
            self.statusLabel = message
        }
        newEngine.onEnded = { [weak self, weak newEngine] in
            guard let self, let newEngine, self.engine === newEngine else { return }
            self.playbackEnded()
        }
    }


    // MP4/MOV playback via AVPlayer (unchanged legacy path — Phase 4 moves
    // this onto the engine through an AVAssetReader-backed demuxer).
    @MainActor
    func setupVideoPipeline(url: URL, view: MTKView) {
        setupMetalCore(view: view)
        guard errorMessage == nil else { return }

        let asset = AVURLAsset(url: url)
        let item = makePlayerItem(asset: asset)
        let queue = AVQueuePlayer(items: [item])
        player = queue
        queue.volume = Float(volumePercent) / 100
        adoptPlayerItem(item)
        playerItemObservation = queue.observe(\.currentItem, options: [.new]) { [weak self, weak queue] _, _ in
            Task { @MainActor in
                guard let self, let queue, self.player === queue,
                      let current = queue.currentItem else { return }
                self.adoptPlayerItem(current)
                self.updateLooping()
            }
        }
        updateLooping()

        if let endObservation { NotificationCenter.default.removeObserver(endObservation) }
        endObservation = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard let ended = notification.object as? AVPlayerItem,
                      self.player?.currentItem === ended else { return }
                // A queued loop already has its successor ready. EOF must not
                // also seek/restart the producer while the queue is advancing.
                if self.loopsCurrentFile,
                   let queue = self.player as? AVQueuePlayer, queue.items().count > 1 { return }
                self.playbackEnded()
            }
        }

        // Every write below checks the load generation: these loads can
        // outlive a quick switch to another file.
        let generation = loadGeneration
        Task { [weak self] in
            guard let self else { return }
            if let dur = try? await asset.load(.duration) {
                await MainActor.run {
                    guard self.loadGeneration == generation else { return }
                    self.duration = CMTimeGetSeconds(dur)
                }
            }
            // Pull display orientation + frame rate + PAR off the first video track.
            // preferredTransform rotates the encoded frame for display (portrait phone
            // clips are typically encoded landscape with a 90° transform). PAR comes
            // from the format description and stretches non-square encoded pixels
            // (DVD, some broadcast).
            if let track = try? await asset.loadTracks(withMediaType: .video).first {
                let naturalSize = (try? await track.load(.naturalSize)) ?? .zero
                let preferredTransform = (try? await track.load(.preferredTransform)) ?? .identity
                let fps = (try? await track.load(.nominalFrameRate)) ?? 0
                let descriptions: [CMFormatDescription] = (try? await track.load(.formatDescriptions)) ?? []

                // Decompose preferredTransform to a 90°-quantized rotation. atan2(b, a)
                // is the rotation angle in CG's row-vector convention. Round to nearest
                // 90° (the actual content of preferredTransform is almost always exact).
                let angleDeg = atan2(preferredTransform.b, preferredTransform.a) * 180.0 / .pi
                let normalizedDeg = (angleDeg + 360.0).truncatingRemainder(dividingBy: 360.0)
                let quadrant = Int((normalizedDeg / 90.0).rounded()) % 4
                let rotMatrix: simd_float2x2
                switch quadrant {
                case 1: rotMatrix = simd_float2x2(columns: (SIMD2<Float>(0, -1), SIMD2<Float>(1, 0)))
                case 2: rotMatrix = simd_float2x2(columns: (SIMD2<Float>(-1, 0), SIMD2<Float>(0, -1)))
                case 3: rotMatrix = simd_float2x2(columns: (SIMD2<Float>(0, 1), SIMD2<Float>(-1, 0)))
                default: rotMatrix = matrix_identity_float2x2
                }

                // Content peak (MaxCLL / mastering display) from the sample
                // entry's clli/mdcv boxes, when the muxer wrote them. AVPlayer
                // exposes no raw NALs, so SEI-only files show no line here —
                // the engine path scans the bitstream instead.
                if let desc = descriptions.first,
                   let ext = CMFormatDescriptionGetExtensions(desc) as? [CFString: Any] {
                    var light = ContentLightInfo()
                    if let d = ext[kCMFormatDescriptionExtension_ContentLightLevelInfo] as? Data,
                       let cll = parseCLLPayload(d) {
                        light.maxCLL = cll.maxCLL
                        light.maxFALL = cll.maxFALL
                    }
                    if let d = ext[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] as? Data,
                       let nits = parseMDCVMaxNits(d) {
                        light.masteringMaxNits = nits
                    }
                    if !light.isEmpty {
                        await MainActor.run {
                            guard self.loadGeneration == generation else { return }
                            self.contentLight = light
                        }
                    }
                }

                // Pixel aspect ratio (PAR) — typically 1:1 for digital files. When
                // present, multiplies encoded width to get display width.
                var par: (CGFloat, CGFloat) = (1, 1)
                if let desc = descriptions.first,
                   let parDict = CMFormatDescriptionGetExtension(
                        desc,
                        extensionKey: kCMFormatDescriptionExtension_PixelAspectRatio
                   ) as? [String: Any],
                   let h = parDict[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String] as? Double,
                   let v = parDict[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String] as? Double,
                   v > 0 {
                    par = (CGFloat(h), CGFloat(v))
                }

                let preRotAspect = (naturalSize.height > 0)
                    ? (naturalSize.width * par.0 / par.1) / naturalSize.height
                    : 1.0
                let aspect = (quadrant % 2 == 0) ? preRotAspect : 1.0 / preRotAspect

                await MainActor.run {
                    guard self.loadGeneration == generation else { return }
                    self.rotationQuadrant = quadrant
                    self.rotation = rotMatrix
                    self.displayAspect = aspect
                    if fps > 0 {
                        self.contentFPS = Double(fps)
                        if let v = self.view { self.ensureDisplayLink(view: v, preferredFPS: Double(fps)) }
                    }
                    // Force re-derivation of intake uniforms (which now include rotation).
                    self.lastPixelFormat = 0
                    // Force linearTexture realloc if rotation changes its dimensions.
                    self.linearTexture = nil
                }
            }
            if let group = try? await asset.loadMediaSelectionGroup(for: .legible) {
                await MainActor.run {
                    guard self.loadGeneration == generation else { return }
                    self.subtitleGroup = group
                    self.subtitleOptions = group.options
                    self.updateQueuedMediaSelection()
                }
            }
            if let group = try? await asset.loadMediaSelectionGroup(for: .audible) {
                await MainActor.run {
                    guard self.loadGeneration == generation else { return }
                    self.audioGroup = group
                    self.audioOptions = group.options
                    // Start the cycle from whichever track AVPlayer picked by
                    // default (system language preference), so the first 'a'
                    // press moves to a different language, not back onto it.
                    if let item = self.playerItem,
                       let current = item.currentMediaSelection.selectedMediaOption(in: group),
                       let idx = group.options.firstIndex(of: current) {
                        self.selectedAudioIndex = idx
                    }
                    self.updateQueuedMediaSelection()
                }
            }
        }
    }

    @MainActor
    private func makePlayerItem(asset: AVAsset) -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        // Keep YUV/HDR buffers available for Metal on every queued copy.
        let attributes = CVPixelBufferAttributes(
            pixelFormatTypes: [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                               kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                               kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                               kCVPixelFormatType_420YpCbCr8BiPlanarFullRange].map { CVPixelFormatType(rawValue: $0) },
            compatibility: .metalTexture)
        item.add(AVPlayerItemVideoOutput(pixelBufferAttributes: attributes))
        let subtitles = AVPlayerItemLegibleOutput()
        subtitles.setDelegate(self, queue: .main)
        subtitles.suppressesPlayerRendering = true
        item.add(subtitles)
        applyMediaSelection(to: item)
        return item
    }

    @MainActor
    private func applyMediaSelection(to item: AVPlayerItem) {
        if let group = subtitleGroup {
            let option = subtitleOptions.indices.contains(selectedSubtitleIndex)
                ? subtitleOptions[selectedSubtitleIndex] : nil
            item.select(option, in: group)
        }
        if let group = audioGroup, audioOptions.indices.contains(selectedAudioIndex) {
            item.select(audioOptions[selectedAudioIndex], in: group)
        }
    }

    @MainActor
    private func adoptPlayerItem(_ item: AVPlayerItem) {
        guard playerItem !== item else { return }
        playerItem = item
        videoOutput = item.outputs.compactMap { $0 as? AVPlayerItemVideoOutput }.first
        legibleOutput = item.outputs.compactMap { $0 as? AVPlayerItemLegibleOutput }.first
        subtitleText = ""
        currentTime = 0
        seekDisplayFloor = nil
        lastPulledItemTime = -1
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                guard let self, self.playerItem === item else { return }
                self.fileFailed("Cannot play this file: \(item.error?.localizedDescription ?? "Unknown decode error")")
            }
        }
    }

    @MainActor
    private func updateQueuedMediaSelection() {
        guard let queue = player as? AVQueuePlayer else { return }
        for item in queue.items() { applyMediaSelection(to: item) }
    }

    // Kicks off playback once the render pipelines exist — whichever producer
    // the current file uses.
    @MainActor
    func startProducers() {
        if let engine {
            engine.start(playing: true)
            setPlaybackActivity(true)
        } else if let player {
            player.play()
            setPlaybackActivity(true)
        }
    }

    // Producer-agnostic Metal setup: device objects, texture cache, kernel
    // LUT, argument table, uniforms, and the async shader compile. Shared by
    // the engine (MKV) and AVPlayer (MP4) paths.
    @MainActor
    func setupMetalCore(view: MTKView) {
        device = view.device
        queue = device.makeMTL4CommandQueue()

        do {
            compiler = try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
        } catch {
            errorMessage = "Metal compiler init failed: \(error.localizedDescription)"
            return
        }

        if let oldCache = textureCache { CVMetalTextureCacheFlush(oldCache, 0) }
        textureCache = nil
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        guard textureCache != nil else {
            errorMessage = "Couldn't create texture cache."
            return
        }

        scaler = nil
        didSetColorSpace = false
        lastPixelFormat = 0
        rotationQuadrant = 0
        rotation = matrix_identity_float2x2
        displayAspect = 0
        blackBars.reset()
        sourceLumaSize = (0, 0)
        yTexture = nil
        cbcrTexture = nil
        linearTexture = nil
        ySource = nil
        cbcrSource = nil

        // Spin up the display link now (before the async track-fps fetch completes)
        // so we start ticking and can render the first frames as soon as the player
        // is ready. Frame-rate range gets refined once we know the source fps.
        ensureDisplayLink(view: view, preferredFPS: nil)

        do {
            let tableDesc = MTL4ArgumentTableDescriptor()
            // Texture bindings: 0 Y / linear source, 1 CbCr / kernelLUT.
            // Buffer bindings: 0 uniforms (intake or scaling).
            tableDesc.maxTextureBindCount = 2
            tableDesc.maxBufferBindCount = 1
            argumentTable = try device.makeArgumentTable(descriptor: tableDesc)
            residencySet = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        } catch {
            errorMessage = "Metal table/residency-set init failed: \(error.localizedDescription)"
            return
        }

        // ewa_lanczossharp kernel LUT (libplacebo). Standard jinc * jinc-window
        // with a mild 0.98125 blur factor and the 3rd jinc zero as support.
        // libplacebo evaluates the window as window(x / radius * windowRadius),
        // i.e. the window's own first zero (1.2197 for jinc) lands exactly on
        // the kernel's support edge; without that factor the window is still
        // 0.18 at the edge and the outer lobes ring more than the real filter.
        // Precomputed into a 1D LUT indexed by r / maxR ∈ [0, 1].
        let lutSize = 512
        let kernelRadius = 3.2383154841662362
        let jincWindowRadius = 1.2196698912665045
        let blur = 0.98125058372237073
        let maxR = kernelRadius * blur
        func jinc(_ x: Double) -> Double {
            if abs(x) < 1e-8 { return 1.0 }
            return 2.0 * j1(.pi * x) / (.pi * x)
        }
        var lutData = [Float](repeating: 0, count: lutSize)
        for i in 0..<lutSize {
            let r = (Double(i) / Double(lutSize - 1)) * maxR
            let rPrime = r / blur
            if rPrime >= kernelRadius {
                lutData[i] = 0
            } else {
                lutData[i] = Float(jinc(rPrime) * jinc(rPrime / kernelRadius * jincWindowRadius))
            }
        }
        let lutDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: lutSize, height: 1, mipmapped: false)
        lutDesc.usage = .shaderRead
        lutDesc.storageMode = .shared
        guard let lutTex = device.makeTexture(descriptor: lutDesc) else {
            errorMessage = "Failed to allocate kernel LUT."
            return
        }
        lutData.withUnsafeBytes { bytes in
            lutTex.replace(region: MTLRegionMake2D(0, 0, lutSize, 1), mipmapLevel: 0, withBytes: bytes.baseAddress!, bytesPerRow: lutSize * MemoryLayout<Float>.size)
        }
        kernelLUT = lutTex

        // Intake uniforms: float3x3 (48) + 3× float2 (24) + float2x2 (16) + 2× float (8)
        // + float4 crop (16) = 112. See IntakeUniforms in shader.
        guard let uBuf = device.makeBuffer(length: 32, options: .storageModeShared),
              let iBuf = device.makeBuffer(length: 112, options: .storageModeShared),
              let alloc = device.makeCommandAllocator(),
              let intakeF = device.makeFence(),
              let cmd = device.makeCommandBuffer(),
              let event = device.makeSharedEvent() else {
            errorMessage = "Failed to allocate Metal resources."
            return
        }
        uniformsBuffer = uBuf
        intakeUniformsBuffer = iBuf
        writeIntakeCrop(BlackBarCrop(), lumaWidth: 1, lumaHeight: 1)
        appliedCrop = BlackBarCrop()
        allocator = alloc
        intakeFence = intakeF
        commandBuffer = cmd
        frameEvent = event
        pendingFrameValue = 0

        // Pipeline:
        //
        //   YUV planes ──[Intake]──▶ linear-light extended RGB (source res, rgba16Float)
        //                             ├──[EWA-in-linear]──▶ scaled linear target
        //                             ├──[MetalFX .hdr]──▶ scaled linear target
        //                             └──[no scale]
        //                                          │
        //                              [Final blit + TF encode]
        //                                          ▼
        //                                  drawable (PQ/HLG/sRGB-tagged layer)
        //
        // Intake performs YUV→RGB matrix, Mitchell-Netravali 4×4 chroma upsample
        // with chroma-siting offset, range expansion (video/full × 8/10-bit), and
        // PQ/HLG/sRGB EOTF decode. Everything downstream operates in linear light.
        // The final blit re-applies the source TF on the way to the drawable.
        let shaderSource = """
            #include <metal_stdlib>
            using namespace metal;
            struct VertexOut { float4 position [[position]]; float2 texCoord; };

            // Scaling/blit uniforms — vertex uses quadScale, EWA uses ratio,
            // bilinear blit uses tf to re-encode on output. tmPQ carries the
            // tone-map endpoints as PQ-encoded signal levels (source peak,
            // panel peak); tmPQ.x <= tmPQ.y (or zero) disables tone mapping.
            struct Uniforms { float2 quadScale; float ratio; float tf; float2 tmPQ; float2 quadOffset; };

            // Intake uniforms — columns of float3x3 each padded to float4 stride
            // (48 bytes), then 8/8/8/16/4/4/16 = 112 bytes total.
            struct IntakeUniforms {
                float3x3 yuvToRgb;
                float2 yScaleBias;     // Y' = sample * yScaleBias.x + yScaleBias.y
                float2 cScaleBias;     // C' = sample * cScaleBias.x + cScaleBias.y, ∈[-0.5,0.5]
                float2 chromaOffset;   // siting offset, in chroma-pixel units
                float2x2 rotation;     // display texCoord → source texCoord, about (0.5, 0.5)
                float tf;
                float _pad;
                float4 crop;           // picture rect in coded texCoords: origin.xy, size.zw
            };

            vertex VertexOut vertexShader(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
                float2 positions[6] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(-1,1), float2(1,-1), float2(1,1) };
                float2 texCoords[6] = { float2(0,1), float2(1,1), float2(0,0), float2(0,0), float2(1,1), float2(1,0) };
                return { float4(positions[vid] * u.quadScale + u.quadOffset, 0, 1), texCoords[vid] };
            }

            // Full-coverage triangle for intake — no quad scale, writes to the
            // entire linear intermediate texture at source resolution.
            vertex VertexOut vertexShaderFull(uint vid [[vertex_id]]) {
                float2 positions[6] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(-1,1), float2(1,-1), float2(1,1) };
                float2 texCoords[6] = { float2(0,1), float2(1,1), float2(0,0), float2(0,0), float2(1,1), float2(1,0) };
                return { float4(positions[vid], 0, 1), texCoords[vid] };
            }

            // sRGB piecewise EOTF / inverse (IEC 61966-2-1). Used for sRGB and as
            // a close approximation of BT.1886 for BT.709/BT.2020 SDR content.
            static inline float3 srgbToLinear(float3 c) {
                float3 lo = c / 12.92;
                float3 hi = pow(max((c + 0.055) / 1.055, 0.0), 2.4);
                return select(hi, lo, c <= 0.04045);
            }
            static inline float3 linearToSrgb(float3 c) {
                float3 lo = c * 12.92;
                float3 hi = 1.055 * pow(max(c, 0.0), 1.0 / 2.4) - 0.055;
                return select(hi, lo, c <= 0.0031308);
            }

            // SMPTE ST 2084 PQ EOTF / inverse (BT.2100). 1.0 ⇒ 10000 cd/m² peak.
            static inline float3 pqToLinear(float3 e) {
                constexpr float m1 = 2610.0 / 16384.0;
                constexpr float m2 = 2523.0 / 4096.0 * 128.0;
                constexpr float c1 = 3424.0 / 4096.0;
                constexpr float c2 = 2413.0 / 4096.0 * 32.0;
                constexpr float c3 = 2392.0 / 4096.0 * 32.0;
                float3 p = pow(max(e, 0.0), 1.0 / m2);
                float3 num = max(p - c1, 0.0);
                float3 den = c2 - c3 * p;
                return pow(num / max(den, 1e-10), 1.0 / m1);
            }
            static inline float3 linearToPq(float3 y) {
                constexpr float m1 = 2610.0 / 16384.0;
                constexpr float m2 = 2523.0 / 4096.0 * 128.0;
                constexpr float c1 = 3424.0 / 4096.0;
                constexpr float c2 = 2413.0 / 4096.0 * 32.0;
                constexpr float c3 = 2392.0 / 4096.0 * 32.0;
                float3 yp = pow(max(y, 0.0), m1);
                float3 num = c1 + c2 * yp;
                float3 den = 1.0 + c3 * yp;
                return pow(num / den, m2);
            }

            // BT.2100 HLG inverse OETF / OETF. Scene-linear [0,1]. We deliberately
            // do NOT apply the HLG OOTF here: the layer carries CAEDRMetadata.hlg
            // (see draw()), so the OS applies the system OOTF at display time to
            // the HLG-encoded values we write back out.
            static inline float3 hlgToLinear(float3 e) {
                constexpr float a = 0.17883277;
                constexpr float b = 0.28466892;
                constexpr float c = 0.55991073;
                float3 lo = (e * e) / 3.0;
                float3 hi = (exp((e - c) / a) + b) / 12.0;
                return select(hi, lo, e <= 0.5);
            }
            static inline float3 linearToHlg(float3 y) {
                constexpr float a = 0.17883277;
                constexpr float b = 0.28466892;
                constexpr float c = 0.55991073;
                float3 yc = max(y, 0.0);
                float3 lo = sqrt(3.0 * yc);
                float3 hi = a * log(12.0 * yc - b) + c;
                return select(hi, lo, yc <= 1.0 / 12.0);
            }

            // BT.2390 EETF: compress source-peak highlights into the panel's
            // range with a hermite-spline knee, computed in PQ signal space on
            // maxRGB so hue/saturation ride along unchanged. Endpoints are
            // PQ-encoded peaks; identity when the panel covers the source.
            static inline float3 toneMapBT2390(float3 lin, float srcPeakPQ, float dstPeakPQ) {
                float m = max(lin.r, max(lin.g, lin.b));
                if (m <= 1e-6) return lin;
                float E = linearToPq(float3(m)).x / srcPeakPQ;
                E = min(E, 1.0);   // metadata can undershoot the actual signal
                float maxT = dstPeakPQ / srcPeakPQ;
                float KS = 1.5 * maxT - 0.5;
                if (E > KS) {
                    float T = (E - KS) / (1.0 - KS);
                    float T2 = T * T;
                    float T3 = T2 * T;
                    E = (2.0 * T3 - 3.0 * T2 + 1.0) * KS
                      + (T3 - 2.0 * T2 + T) * (1.0 - KS)
                      + (-2.0 * T3 + 3.0 * T2) * maxT;
                }
                float mOut = pqToLinear(float3(E * srcPeakPQ)).x;
                return lin * (mOut / m);
            }

            static inline float3 encodedToLinear(float3 c, int tf) {
                if (tf == 1) return srgbToLinear(c);
                if (tf == 2) return pqToLinear(c);
                if (tf == 3) return hlgToLinear(c);
                return c;
            }
            static inline float3 linearToEncoded(float3 c, int tf) {
                if (tf == 1) return linearToSrgb(c);
                if (tf == 2) return linearToPq(c);
                if (tf == 3) return linearToHlg(c);
                return c;
            }

            // Mitchell-Netravali cubic with B = C = 1/3 — minimal ringing, slightly
            // softer than Catmull-Rom; recommended for image reconstruction. We use
            // it for chroma upsampling 4:2:0 → 4:4:4 inside the intake pass.
            static inline float mitchell(float x) {
                x = fabs(x);
                constexpr float B = 1.0 / 3.0;
                constexpr float C = 1.0 / 3.0;
                if (x < 1.0) {
                    float x2 = x * x;
                    return ((12.0 - 9.0 * B - 6.0 * C) * x * x2 +
                            (-18.0 + 12.0 * B + 6.0 * C) * x2 +
                            (6.0 - 2.0 * B)) / 6.0;
                } else if (x < 2.0) {
                    float x2 = x * x;
                    return ((-B - 6.0 * C) * x * x2 +
                            (6.0 * B + 30.0 * C) * x2 +
                            (-12.0 * B - 48.0 * C) * x +
                            (8.0 * B + 24.0 * C)) / 6.0;
                }
                return 0.0;
            }

            // Intake fragment — YUV planes → linear-light extended RGB. Runs at
            // the source luma resolution. Caches all per-format details (matrix,
            // range, bit depth, chroma siting, TF) in IntakeUniforms.
            fragment half4 fragmentShaderIntake(VertexOut in [[stage_in]],
                                                 texture2d<float> yTex [[texture(0)]],
                                                 texture2d<float> cbcrTex [[texture(1)]],
                                                 constant IntakeUniforms &u [[buffer(0)]]) {
                constexpr sampler ySampler(coord::pixel, address::clamp_to_edge, filter::nearest);
                constexpr sampler cSampler(coord::pixel, address::clamp_to_edge, filter::nearest);

                float lumaW = float(yTex.get_width());
                float lumaH = float(yTex.get_height());
                float chromaW = float(cbcrTex.get_width());
                float chromaH = float(cbcrTex.get_height());

                // The render target is display-oriented (dimensions swapped for 90°/
                // 270° sources); rotate the coord about the center to sample the
                // unrotated source planes.
                float2 tc = u.rotation * (in.texCoord - 0.5) + 0.5;
                // Then into the picture rect (black bars cropped away).
                tc = u.crop.xy + tc * u.crop.zw;

                // Luma: sampled at the corresponding integer luma pixel (1:1).
                float lx = tc.x * lumaW;
                float ly = tc.y * lumaH;
                float ySample = yTex.sample(ySampler, float2(lx, ly)).x;
                float Yn = ySample * u.yScaleBias.x + u.yScaleBias.y;

                // Chroma: fractional position in chroma-pixel units, with siting
                // offset subtracted so the kernel re-centers on the true chroma
                // sample grid. 4×4 Mitchell neighborhood centred on the sample:
                // floor(c - 0.5) is the nearest tap at or below c, so the window
                // starts one tap before it (two below, two above — the old
                // start at floor(c - 0.5) skipped the in-support tap on the low
                // side and spent one on a zero-weight tap on the high side, a
                // phase-dependent chroma shift). Outside-radius taps get weight
                // 0 from `mitchell(|x|>=2)`.
                float2 cFrac = float2(lx, ly) * 0.5 - u.chromaOffset;
                int cx0 = int(floor(cFrac.x - 0.5)) - 1;
                int cy0 = int(floor(cFrac.y - 0.5)) - 1;
                float2 cSum = float2(0);
                float wSum = 0;
                for (int j = 0; j < 4; ++j) {
                    float sy = float(cy0 + j) + 0.5;
                    float wy = mitchell(sy - cFrac.y);
                    for (int i = 0; i < 4; ++i) {
                        float sx = float(cx0 + i) + 0.5;
                        float wx = mitchell(sx - cFrac.x);
                        float w = wx * wy;
                        float2 cSampleRaw = cbcrTex.sample(cSampler,
                            float2(clamp(sx, 0.5, chromaW - 0.5),
                                   clamp(sy, 0.5, chromaH - 0.5))).xy;
                        cSum += w * cSampleRaw;
                        wSum += w;
                    }
                }
                float2 cNorm = cSum / max(wSum, 1e-6);
                float Cb = cNorm.x * u.cScaleBias.x + u.cScaleBias.y;
                float Cr = cNorm.y * u.cScaleBias.x + u.cScaleBias.y;

                float3 ycbcr = float3(Yn, Cb, Cr);
                float3 rgb = u.yuvToRgb * ycbcr;
                int tf = int(u.tf + 0.5);
                rgb = encodedToLinear(rgb, tf);
                return half4(half3(rgb), half(1.0));
            }

            // Final blit — input is linear extended HDR (rgba16Float), output
            // re-applies the source TF and writes to the drawable. Used for
            // scaleMode == .off, the MetalFX path, and the EWA output.
            fragment half4 fragmentShaderBlitEncode(VertexOut in [[stage_in]],
                                                    texture2d<half> tex [[texture(0)]],
                                                    constant Uniforms &u [[buffer(0)]]) {
                constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
                float4 t = float4(tex.sample(s, in.texCoord));
                int tf = int(u.tf + 0.5);
                t.rgb = max(t.rgb, 0.0);
                if (u.tmPQ.x > u.tmPQ.y && u.tmPQ.y > 0.0) {
                    t.rgb = toneMapBT2390(t.rgb, u.tmPQ.x, u.tmPQ.y);
                }
                t.rgb = linearToEncoded(t.rgb, tf);
                return half4(t);
            }

            // ewa_lanczossharp (libplacebo). Input is linear-light extended HDR
            // from the intake pass; output stays in linear light. Filtering MUST
            // happen in linear — PQ in particular is so non-linear that filtering
            // in PQ-code space crushes highlight detail.
            //   kernelRadius = 3.2383 (third zero of J1), blur = 0.98125,
            //   maxR = kernelRadius * blur ≈ 3.178
            fragment half4 fragmentShaderEWA(VertexOut in [[stage_in]],
                                              texture2d<half> tex [[texture(0)]],
                                              texture2d<float> kernelLUT [[texture(1)]],
                                              constant Uniforms &u [[buffer(0)]]) {
                constexpr sampler texSampler(coord::pixel, address::clamp_to_edge, filter::nearest);
                constexpr sampler lutSampler(coord::normalized, address::clamp_to_edge, filter::linear);
                constexpr float kernelRadius = 3.2383154841662362;
                constexpr float blur = 0.98125058372237073;
                constexpr float maxR = kernelRadius * blur;

                float ratio = max(u.ratio, 1.0);
                int taps = min(int(ceil(maxR * ratio)), 20);
                int tf = int(u.tf + 0.5);

                float texW = float(tex.get_width());
                float texH = float(tex.get_height());
                float cx = in.texCoord.x * texW;
                float cy = in.texCoord.y * texH;
                int baseX = int(floor(cx - 0.5));
                int baseY = int(floor(cy - 0.5));

                float4 sum = float4(0);
                float wSum = 0;
                for (int j = -taps + 1; j <= taps; ++j) {
                    float sy = float(baseY + j) + 0.5;
                    float dy = (sy - cy) / ratio;
                    for (int i = -taps + 1; i <= taps; ++i) {
                        float sx = float(baseX + i) + 0.5;
                        float dx = (sx - cx) / ratio;
                        float r = sqrt(dx * dx + dy * dy);
                        if (r >= maxR) continue;
                        float w = kernelLUT.sample(lutSampler, float2(r / maxR, 0.5)).x;
                        float4 t = float4(tex.sample(texSampler, float2(sx, sy)));
                        sum += w * t;
                        wSum += w;
                    }
                }
                float4 result = sum / max(wSum, 1e-6);
                result.rgb = max(result.rgb, 0.0);
                if (u.tmPQ.x > u.tmPQ.y && u.tmPQ.y > 0.0) {
                    result.rgb = toneMapBT2390(result.rgb, u.tmPQ.x, u.tmPQ.y);
                }
                result.rgb = linearToEncoded(result.rgb, tf);
                return half4(result);
            }
            """

        let pixelFormat = view.colorPixelFormat
        // A compile still running when the next file opens must neither
        // start that file's engine (a second start() would spawn a second
        // demux/decode pair) nor report its failure over the new file.
        let generation = loadGeneration
        Task { [weak self] in
            guard let self else { return }
            let libDesc = MTL4LibraryDescriptor()
            libDesc.source = shaderSource
            let library: MTLLibrary
            do {
                library = try await self.compiler.makeLibrary(descriptor: libDesc)
            } catch {
                await MainActor.run {
                    guard self.loadGeneration == generation else { return }
                    self.errorMessage = "Shader compile failed: \(error.localizedDescription)"
                }
                return
            }

            func makePipeline(vertexName: String, fragmentName: String, colorFormat: MTLPixelFormat) async throws -> MTLRenderPipelineState {
                let desc = MTL4RenderPipelineDescriptor()
                desc.vertexFunctionDescriptor = {
                    let d = MTL4LibraryFunctionDescriptor()
                    d.name = vertexName
                    d.library = library
                    return d
                }()
                desc.fragmentFunctionDescriptor = {
                    let d = MTL4LibraryFunctionDescriptor()
                    d.name = fragmentName
                    d.library = library
                    return d
                }()
                desc.colorAttachments[0].pixelFormat = colorFormat
                return try await self.compiler.makeRenderPipelineState(descriptor: desc)
            }

            do {
                let intake   = try await makePipeline(vertexName: "vertexShaderFull",
                                                      fragmentName: "fragmentShaderIntake",
                                                      colorFormat: .rgba16Float)
                let ewa      = try await makePipeline(vertexName: "vertexShader",
                                                      fragmentName: "fragmentShaderEWA",
                                                      colorFormat: .rgba16Float)
                let bilinear = try await makePipeline(vertexName: "vertexShader",
                                                      fragmentName: "fragmentShaderBlitEncode",
                                                      colorFormat: pixelFormat)
                await MainActor.run {
                    guard self.loadGeneration == generation else { return }
                    self.renderPipelineIntake = intake
                    self.renderPipelineEWA = ewa
                    self.renderPipelineBilinear = bilinear
                    self.startProducers()
                }
            } catch {
                await MainActor.run {
                    guard self.loadGeneration == generation else { return }
                    self.errorMessage = "Pipeline state build failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func draw(in view: MTKView) {
        guard renderPipelineIntake != nil,
              renderPipelineBilinear != nil,
              renderPipelineEWA != nil,
              let frameEvent
        else { return }

        // Predict which media-time will be on screen at the NEXT vsync, so the
        // frame we pull lines up with the frame we'll actually present.
        // nextOutputHostTime is the targetTimestamp from the most recent display
        // link fire (the host time of the upcoming refresh). Pulling half a
        // refresh interval ahead selects the frame NEAREST that vsync rather
        // than newest-at-or-before, centering the cadence error at ±half a
        // refresh (matters when the link runs at panel-native rate for
        // fractional-fps content). While an AVPlayer seek is in flight, freeze
        // on the last texture instead of pulling — otherwise forward seeks
        // visibly fast-forward through buffered frames. The engine holds its
        // own frames back, and hands over the target frame once decoded.
        let hostTime = nextOutputHostTime > 0 ? nextOutputHostTime : CACurrentMediaTime()
        let pullHostTime = hostTime + nextOutputPeriod / 2
        var pulledBuffer: CVPixelBuffer?
        var pulledPts: Double = .nan

        if let engine {
            let mediaNs = engine.mediaTimeNs(forHostSeconds: pullHostTime)
            let now = engine.currentTimeSeconds()
            updatePlaybackTime(now)
            if let frame = engine.pullFrame(atMediaTimeNs: mediaNs) {
                pulledBuffer = frame.buffer
                pulledPts = Double(frame.ptsNs) / 1e9
                if let scene = frame.sceneLight { currentSceneLight = scene }
                // Static HDR metadata may arrive from the SEI scan a few
                // frames in; the tone mapper reads it every frame (it used to
                // be refreshed only while the info overlay was open).
                contentLight = engine.contentLightInfo
            }
            // Subtitles come from the engine's cue store, keyed by media time.
            if selectedSubtitleIndex >= 0 {
                let text = engine.subtitleText(atMediaTimeNs: mediaNs, trackIndex: selectedSubtitleIndex)
                if text != subtitleText { subtitleText = text }
            }
        } else {
            if let current = player?.currentItem { adoptPlayerItem(current) }
            if let output = videoOutput, let item = playerItem {
                let time = output.itemTime(forHostTime: pullHostTime)
                let now = item.currentTime().seconds
                updatePlaybackTime(now)
                if !isSeeking, output.hasNewPixelBuffer(forItemTime: time) {
                    let pulled = output.pixelBufferAndDisplayTime(forItemTime: time)
                    pulledBuffer = pulled.pixelBuffer?.withUnsafeBuffer { $0 }
                    if pulledBuffer != nil, pulled.itemTimeForDisplay.isNumeric {
                        pulledPts = pulled.itemTimeForDisplay.seconds
                    }
                }
            }
        }

        if let pixelBuffer = pulledBuffer,
           let attachmentsCF = CVBufferCopyAttachments(pixelBuffer, .shouldPropagate) {

                // The previous frame's command buffer may still be sampling the
                // textures and reading the intake uniforms replaced below —
                // Metal 4 command buffers don't retain resources, and dropping
                // the old CVMetalTexture hands its IOSurface back to the decoder
                // pool. Serialize on it first. A timed-out wait means the GPU is
                // wedged: leave everything untouched and try again next tick.
                if pendingFrameValue > 0,
                   !frameEvent.wait(untilSignaledValue: pendingFrameValue, timeoutMS: 1000) {
                    needsRedraw = true
                    return
                }

                // Drop detection: consecutive pulled frames should be ~1/fps apart.
                // A gap well beyond that means intermediate frames were never shown.
                // Negative deltas (loop-around, backwards steps) just re-arm the chain.
                let producing = engine?.isPlaying ?? ((player?.rate ?? 0) > 0)
                if pulledPts.isFinite, let fps = contentFPS, fps > 0, producing {
                    let t = pulledPts
                    let expected = 1.0 / fps
                    if lastPulledItemTime >= 0 {
                        let delta = t - lastPulledItemTime
                        if delta > expected * 1.75 {
                            droppedFrames += max(1, Int((delta / expected).rounded()) - 1)
                        }
                    }
                    lastPulledItemTime = t
                }

                let attachments = attachmentsCF as NSDictionary
                // Re-derive colorspace and intake uniforms whenever the pixel format
                // changes — most streams are stable but some sources splice between
                // SDR/HDR or 8/10-bit segments, and both the layer tagging and the
                // per-format constants (range scale/bias, chroma layout) go stale if
                // we latch them once per video.
                let curPixFmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
                let formatChanged = curPixFmt != lastPixelFormat
                if !didSetColorSpace || formatChanged,
                   let cs = CVImageBufferCreateColorSpaceFromAttachments(attachmentsCF)?.takeRetainedValue(),
                   let metalLayer = view.layer as? CAMetalLayer {
                    metalLayer.colorspace = cs
                    let (label, hdr, tf) = Self.classify(colorspace: cs)
                    metalLayer.wantsExtendedDynamicRangeContent = hdr
                    colorspaceLabel = label
                    isHDR = hdr
                    // After the intake pass everything is linear-light, so the
                    // perceptual / sRGB-encoded scaler mode no longer applies.
                    // For HDR we stay in `.hdr` because PQ-decoded peaks reach
                    // [0, 1] = [0, 10000 nits] — the "reversible tone map" is
                    // identity in our case. For SDR we use `.linear` since the
                    // intake pass already removed the sRGB curve. MTLFXSpatialScaler.h:19-28.
                    scalerColorMode = hdr ? .hdr : .linear
                    transferFunction = tf
                    // For PQ and SDR we leave edrMetadata nil — per CAMetalLayer.h:131
                    // that means "render without tone mapping; clip above max EDR."
                    // For HLG we attach CAEDRMetadata.hlg so the OS applies the
                    // standard HLG EOTF (which includes the BT.2100 OOTF) to the
                    // HLG-encoded values we write to the drawable. Without this the
                    // OS still color-manages the HLG-tagged layer, but attaching
                    // the metadata makes the system gamma choice explicit.
                    metalLayer.edrMetadata = (tf == .hlg) ? CAEDRMetadata.hlg : nil
                    didSetColorSpace = true
                    // If the scaler was built under a stale colorProcessingMode, rebuild it.
                    scaler = nil
                }

                if formatChanged {
                    writeIntakeUniforms(pixelBuffer: pixelBuffer, attachments: attachments)
                    lastPixelFormat = curPixFmt
                }

                // Bi-planar YUV intake. Plane 0 = Y, plane 1 = CbCr interleaved at
                // half-resolution. Pixel format dictates Metal format per plane:
                // 8-bit → r8Unorm / rg8Unorm; 10-bit MSB-aligned → r16Unorm /
                // rg16Unorm (we compensate for the 6-bit shift in-shader via yScale).
                let is10bit = (curPixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                               curPixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
                let yFmt: MTLPixelFormat  = is10bit ? .r16Unorm : .r8Unorm
                let cFmt: MTLPixelFormat  = is10bit ? .rg16Unorm : .rg8Unorm
                let lumaW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
                let lumaH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
                let chromaW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
                let chromaH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

                var yCV: CVMetalTexture?
                var cCV: CVMetalTexture?
                CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, textureCache, pixelBuffer, nil,
                    yFmt, lumaW, lumaH, 0, &yCV)
                CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, textureCache, pixelBuffer, nil,
                    cFmt, chromaW, chromaH, 1, &cCV)
                ySource = yCV
                cbcrSource = cCV
                yTexture = yCV.flatMap { CVMetalTextureGetTexture($0) }
                cbcrTexture = cCV.flatMap { CVMetalTextureGetTexture($0) }

                sourceLumaSize = (lumaW, lumaH)
                let fullRange = curPixFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                    || curPixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                _ = blackBars.observe(pixelBuffer, fullRange: fullRange, now: CACurrentMediaTime())
        }

        // No new frame due and nothing about the output changed — keep the last
        // presented frame on the layer and skip all GPU work. With the display
        // link at panel-native cadence (e.g. 120 Hz for 23.976 content) most
        // ticks land here, so the render pipeline still runs at content rate.
        if pulledBuffer == nil && !needsRedraw { return }

        // Linear-light intermediate at picture resolution (coded size minus
        // any detected black bars), display-oriented: dimensions swap for
        // 90°/270° sources so everything downstream (EWA, MetalFX, fit/fill)
        // sees an upright, bar-free image. Realloc when the dimensions change
        // (track metadata arriving, a crop being found, mid-stream shifts).
        let crop = autoCrop ? blackBars.crop : BlackBarCrop()
        if sourceLumaSize.width > 0 {
            let (lumaW, lumaH) = sourceLumaSize
            let picW = lumaW - crop.left - crop.right, picH = lumaH - crop.top - crop.bottom
            let rotated = rotationQuadrant % 2 == 1
            let intakeW = rotated ? picH : picW
            let intakeH = rotated ? picW : picH
            if linearTexture?.width != intakeW || linearTexture?.height != intakeH || crop != appliedCrop {
                // A needsRedraw-only tick (crop toggled while paused) skipped
                // the pull block's wait; the previous frame may still be
                // reading the old texture and uniforms.
                if pendingFrameValue > 0,
                   !frameEvent.wait(untilSignaledValue: pendingFrameValue, timeoutMS: 1000) {
                    needsRedraw = true
                    return
                }
                if linearTexture?.width != intakeW || linearTexture?.height != intakeH {
                    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: intakeW, height: intakeH, mipmapped: false)
                    d.usage = [.renderTarget, .shaderRead]
                    linearTexture = device.makeTexture(descriptor: d)
                    scaler = nil
                }
                writeIntakeCrop(crop, lumaWidth: lumaW, lumaHeight: lumaH)
                appliedCrop = crop
            }
        }

        guard let yTexture, let cbcrTexture, let linearTexture else { return }
        // The drawable is acquired only on ticks that actually render —
        // grabbing one per tick and not presenting it would churn the
        // CAMetalLayer drawable pool.
        guard let drawable = view.currentDrawable,
              let renderPassDescriptor = view.currentMTL4RenderPassDescriptor
        else { return }
        needsRedraw = false
        let inputTexture = linearTexture

        let viewportSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        // PAR-corrected display aspect once track metadata is in (anamorphic DVD /
        // broadcast sources); the display-oriented texture's own aspect until then.
        // A crop scales the aspect by the kept fraction of each coded axis
        // (axes swap for 90°/270° sources, as displayAspect already does).
        var imageAspect = displayAspect > 0
            ? displayAspect
            : CGFloat(inputTexture.width) / CGFloat(inputTexture.height)
        if displayAspect > 0, !appliedCrop.isEmpty, sourceLumaSize.width > 0 {
            let keepW = CGFloat(sourceLumaSize.width - appliedCrop.left - appliedCrop.right) / CGFloat(sourceLumaSize.width)
            let keepH = CGFloat(sourceLumaSize.height - appliedCrop.top - appliedCrop.bottom) / CGFloat(sourceLumaSize.height)
            imageAspect *= rotationQuadrant % 2 == 1 ? keepH / keepW : keepW / keepH
        }
        let viewportAspect = viewportSize.width / viewportSize.height

        var targetSize: CGSize
        switch scaleMode {
        case .fit:
            targetSize = imageAspect > viewportAspect
                ? CGSize(width: viewportSize.width, height: viewportSize.width / imageAspect)
                : CGSize(width: viewportSize.height * imageAspect, height: viewportSize.height)
        case .fill:
            targetSize = imageAspect > viewportAspect
                ? CGSize(width: viewportSize.height * imageAspect, height: viewportSize.height)
                : CGSize(width: viewportSize.width, height: viewportSize.width / imageAspect)
        case .off:
            targetSize = CGSize(width: CGFloat(inputTexture.width), height: CGFloat(inputTexture.height))
        }

        // Exactly source-sized output (1080p content on a 1080p panel, say) is
        // a pixel copy: no scaler, no EWA — the jinc kernel is not
        // interpolating and would soften a 1:1 image.
        let isUnity = abs(targetSize.width - CGFloat(inputTexture.width)) < 0.5
            && abs(targetSize.height - CGFloat(inputTexture.height)) < 0.5
        if isUnity {
            targetSize = CGSize(width: CGFloat(inputTexture.width), height: CGFloat(inputTexture.height))
        }

        if scaleMode != .off && !isUnity && scaler == nil {
            let (outputWidth, outputHeight) = (Int(targetSize.width), Int(targetSize.height))
            let sizeKey = (inputTexture.width, inputTexture.height, outputWidth, outputHeight)

            // MetalFX is an upscaler: both axes must grow. A mixed case
            // (anamorphic source fitted into a window that's wider but
            // shorter) goes to EWA, which handles any ratio. A failed build is
            // remembered per size so it isn't retried on every frame.
            if outputWidth > inputTexture.width && outputHeight > inputTexture.height,
               scalerFailedFor == nil || scalerFailedFor! != sizeKey,
               MTLFXSpatialScalerDescriptor.supportsMetal4FX(device) {
                let desc = MTLFXSpatialScalerDescriptor()
                desc.inputWidth = inputTexture.width
                desc.inputHeight = inputTexture.height
                desc.outputWidth = outputWidth
                desc.outputHeight = outputHeight
                desc.colorTextureFormat = .rgba16Float
                desc.outputTextureFormat = .rgba16Float
                desc.colorProcessingMode = scalerColorMode

                if let s = desc.makeSpatialScaler(device: device, compiler: compiler) {
                    // The scaler waits on this fence before reading its input and
                    // signals it after writing its output (MTLFXSpatialScaler.h:169 —
                    // single fence for untracked resources). It MUST be the same fence
                    // the intake pass updates, otherwise the scaler races the intake
                    // write into linearTexture and samples not-yet-rendered tiles —
                    // black speckle in the not-yet-written region (e.g. bottom of the
                    // frame). Metal 4 command buffers don't auto-track this hazard.
                    s.fence = intakeFence
                    let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: outputWidth, height: outputHeight, mipmapped: false)
                    outDesc.usage = s.outputTextureUsage
                    if let outTex = device.makeTexture(descriptor: outDesc) {
                        scaler = (s, outTex)
                    }
                }
                if scaler == nil { scalerFailedFor = sizeKey }
            }
        }

        // EWA filter runs whenever we're sampling the source ourselves (i.e. no
        // MetalFX) and actually resampling. Downscale ratios widen the kernel
        // to low-pass at the output Nyquist. `.off` and exact 1:1 are pixel
        // copies through the bilinear blit, placed on integer pixels below.
        let useEWA = scaler == nil && scaleMode != .off && !isUnity
        let pixelExact = scaleMode == .off || isUnity

        if showInfo {
            let scalingMode: String
            let outputSize: CGSize
            if pixelExact {
                scalingMode = scaleMode == .off ? "No Scaling" : "1:1: pixel copy"
                outputSize = CGSize(width: inputTexture.width, height: inputTexture.height)
            } else if let (_, output) = scaler {
                let upRatio = Double(output.width) / Double(inputTexture.width)
                scalingMode = String(format: "Upscaling %.2fx: MetalFX spatial", upRatio)
                outputSize = CGSize(width: output.width, height: output.height)
            } else {
                let downRatio = max(Double(inputTexture.width) / Double(max(targetSize.width, 1)),
                                    Double(inputTexture.height) / Double(max(targetSize.height, 1)))
                let mode = downRatio < 1.0 ? "Upscaling" : "Downscaling"
                scalingMode = String(format: "%@ %.2fx: ewa_lanczossharp", mode, downRatio)
                outputSize = targetSize
            }
            // EDR headroom is the multiplier above SDR diffuse white (100 nits per
            // CAEDRMetadata.h opticalOutputScale doc) that the OS is currently
            // letting us push — varies live with the brightness slider on XDR
            // displays. Only meaningful when the layer is in HDR mode.
            let edr = view.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0
            let edrLine = isHDR ? String(format: "\nPanel peak: %.0f nits", edr * 100) : ""
            // Content peak sits under panel peak so clipping risk reads at a
            // glance: MaxCLL (brightest pixel in the program) when present,
            // else the mastering display's peak as the grading ceiling.
            let contentLine: String
            if isHDR, contentLight.maxCLL > 0 {
                let mastered = contentLight.masteringMaxNits > 0
                    ? String(format: " · mastered %.0f", contentLight.masteringMaxNits) : ""
                contentLine = "\nContent peak: \(contentLight.maxCLL) nits (MaxCLL)\(mastered)"
            } else if isHDR, contentLight.masteringMaxNits > 0 {
                contentLine = String(format: "\nContent peak: %.0f nits (mastering)", contentLight.masteringMaxNits)
            } else {
                contentLine = ""
            }
            // Dynamic metadata + tone-map status. Scene peak updates live as
            // the bitstream's per-scene stats change; the tone-map line shows
            // what the shader is doing about it this frame.
            var sceneLine = ""
            if let scene = currentSceneLight {
                sceneLine = String(format: "\nScene peak: %.0f nits · avg %.0f (%@)",
                                   scene.peakNits, scene.avgNits, scene.sourceLabel)
            }
            var tmLine = ""
            if tmActive {
                tmLine = String(format: "\nTone map: BT.2390 %.0f → %.0f nits", tmSourceNits, tmPanelNits)
            } else if isHDR, !toneMapEnabled {
                tmLine = "\nTone map: DISABLED (t)"
            } else if isHDR, tmSourceNits > 0 {
                tmLine = "\nTone map: off (fits panel)"
            }
            // Vsync cadence the display link actually runs at (locked to the
            // content rate, or panel-native) — a mismatch against the content
            // fps is the first thing to check when Dropped climbs steadily.
            let vsyncHz = nextOutputPeriod > 0 ? 1 / nextOutputPeriod : 0
            let statsLine = String(format: "\nFPS: %.1f · Dropped: %d · Vsync: %.0f Hz",
                                   measuredFPS, droppedFrames, vsyncHz)
            let engineLine = engine.map { "\nEngine: native \($0.containerLabel) · \($0.usingHardwareDecode ? "hardware" : "software") decode" } ?? ""
            let cropLine: String
            if !autoCrop {
                cropLine = "\nBlack bars: crop off (c)"
            } else if !appliedCrop.isEmpty {
                cropLine = "\nBlack bars: cropped from \(sourceLumaSize.width)x\(sourceLumaSize.height)"
            } else {
                cropLine = ""
            }
            let newInfo = "Input: \(inputTexture.width)x\(inputTexture.height)\(cropLine)\nOutput: \(Int(outputSize.width))x\(Int(outputSize.height))\n\(scalingMode)\nColorspace: \(colorspaceLabel)\(edrLine)\(contentLine)\(sceneLine)\(tmLine)\(statsLine)\(engineLine)"
            if newInfo != info { info = newInfo }
        }

        // Wait for the previous frame's GPU work before mutating shared per-frame state
        // (allocator memory, uniform buffer contents, argumentTable bindings, residencySet).
        // Normally already satisfied by the wait in the pull block above; this
        // covers needsRedraw-only ticks.
        if pendingFrameValue > 0,
           !frameEvent.wait(untilSignaledValue: pendingFrameValue, timeoutMS: 1000) {
            needsRedraw = true
            return
        }

        // Uniforms: quad scale fits the target inside the drawable; ratio is the
        // radial downscale factor for EWA; linearize toggles sRGB↔linear in the kernel.
        let finalQuadScale = SIMD2<Float>(Float(targetSize.width / viewportSize.width),
                                          Float(targetSize.height / viewportSize.height))
        // Pixel-exact paths: the centred quad's edge lands on a half pixel
        // whenever the letterbox margin is odd, and the bilinear blit then
        // averages neighbouring texels. Nudge by half a pixel so texel centres
        // sit on pixel centres (half a pixel of placement is invisible; the
        // blur is not).
        var quadOffset = SIMD2<Float>(0, 0)
        if pixelExact {
            let marginX = Int((viewportSize.width - targetSize.width).rounded())
            let marginY = Int((viewportSize.height - targetSize.height).rounded())
            if marginX % 2 != 0 { quadOffset.x = Float(1.0 / viewportSize.width) }
            if marginY % 2 != 0 { quadOffset.y = Float(1.0 / viewportSize.height) }
        }
        let ratioEWA: Float = useEWA
            ? Float(max(CGFloat(inputTexture.width) / max(targetSize.width, 1.0),
                        CGFloat(inputTexture.height) / max(targetSize.height, 1.0)))
            : 1.0
        // Both EWA and the bilinear blit need the output TF — the final pass to the
        // drawable is the one and only place we re-encode linear → source-TF.
        let tfFlag: Float = Float(transferFunction.rawValue)
        // Tone mapping: only for PQ content whose current source peak exceeds
        // what the panel can show right now (EDR headroom moves with the
        // brightness slider, so this re-evaluates every frame). Source peak is
        // the dynamic scene value when the bitstream provides one (HDR10+/
        // DoVi L1), else static MaxCLL, else the mastering display peak.
        // Without any metadata we keep the old clip-to-EDR behavior.
        let panelNits = Double(view.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0) * 100.0
        var sourceNits = 0.0
        if let scene = currentSceneLight {
            sourceNits = scene.peakNits
        } else if contentLight.maxCLL > 0 {
            sourceNits = Double(contentLight.maxCLL)
        } else if contentLight.masteringMaxNits > 0 {
            sourceNits = contentLight.masteringMaxNits
        }
        tmActive = toneMapEnabled && transferFunction == .pq && sourceNits > panelNits && panelNits > 0
        tmSourceNits = sourceNits
        tmPanelNits = panelNits
        do {
            let p = uniformsBuffer.contents().assumingMemoryBound(to: Float.self)
            p[0] = finalQuadScale.x
            p[1] = finalQuadScale.y
            p[2] = ratioEWA
            p[3] = tfFlag
            p[4] = tmActive ? Float(pqEncodeNits(sourceNits)) : 0
            p[5] = tmActive ? Float(pqEncodeNits(panelNits)) : 0
            p[6] = quadOffset.x
            p[7] = quadOffset.y
        }

        residencySet.removeAllAllocations()
        residencySet.addAllocation(yTexture)
        residencySet.addAllocation(cbcrTexture)
        residencySet.addAllocation(linearTexture)
        residencySet.addAllocation(uniformsBuffer)
        residencySet.addAllocation(intakeUniformsBuffer)
        residencySet.addAllocation(kernelLUT)
        if let (_, output) = scaler { residencySet.addAllocation(output) }
        residencySet.commit()

        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residencySet)
        // Encoder creation failing mid-frame: close the command buffer (never
        // committed) and ask for a redraw, rather than leaving it open across
        // the next allocator reset with an unpresented drawable in hand.
        func abandonFrame() {
            commandBuffer.endCommandBuffer()
            needsRedraw = true
        }

        // Pass A — Intake: YUV planes → linear extended RGB at source resolution.
        // The shader does matrix conversion + Mitchell chroma upsample + TF decode
        // in one pass; everything downstream is in linear light.
        do {
            let intakeDesc = MTL4RenderPassDescriptor()
            intakeDesc.colorAttachments[0].texture = linearTexture
            intakeDesc.colorAttachments[0].loadAction = .dontCare
            intakeDesc.colorAttachments[0].storeAction = .store

            argumentTable.setTexture(yTexture.gpuResourceID, index: 0)
            argumentTable.setTexture(cbcrTexture.gpuResourceID, index: 1)
            argumentTable.setAddress(intakeUniformsBuffer.gpuAddress, index: 0)

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: intakeDesc, options: MTL4RenderEncoderOptions()) else { abandonFrame(); return }
            encoder.setRenderPipelineState(renderPipelineIntake!)
            encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment])
            encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 6)
            encoder.updateFence(intakeFence, afterEncoderStages: .fragment)
            encoder.endEncoding()
        }

        // Pass B — MetalFX. Now legitimate `.hdr` mode usage: input texture is
        // linear-extended (MTLFXSpatialScaler.h:19-28 says `.hdr` "indicates your
        // input and output textures use a high dynamic range color space, beyond
        // the [0,1] range").
        if let (s, output) = scaler {
            s.colorTexture = linearTexture
            s.outputTexture = output
            s.inputContentWidth = linearTexture.width
            s.inputContentHeight = linearTexture.height
        }
        scaler?.0.encode(commandBuffer: commandBuffer)

        // Pass C — Final pass to drawable. Either EWA-scale-and-encode in one
        // shader, or bilinear blit + TF encode of the linear/scaled source.
        if useEWA {
            argumentTable.setTexture(linearTexture.gpuResourceID, index: 0)
            argumentTable.setTexture(kernelLUT.gpuResourceID, index: 1)
            argumentTable.setAddress(uniformsBuffer.gpuAddress, index: 0)

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor, options: MTL4RenderEncoderOptions()) else { abandonFrame(); return }
            encoder.waitForFence(intakeFence, beforeEncoderStages: .fragment)
            encoder.setRenderPipelineState(renderPipelineEWA!)
            encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment])
            encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 6)
            encoder.endEncoding()
        } else {
            let finalTexture = scaler?.1 ?? linearTexture
            argumentTable.setTexture(finalTexture.gpuResourceID, index: 0)
            argumentTable.setAddress(uniformsBuffer.gpuAddress, index: 0)

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor, options: MTL4RenderEncoderOptions()) else { abandonFrame(); return }
            // Waiting on intakeFence covers both paths: the intake pass updates it,
            // and (when a scaler ran) the MetalFX scaler re-updates it after writing
            // its output — so this one wait orders the blit after whichever produced
            // the texture we sample below.
            encoder.waitForFence(intakeFence, beforeEncoderStages: .fragment)
            encoder.setRenderPipelineState(renderPipelineBilinear!)
            encoder.setArgumentTable(argumentTable, stages: [.vertex, .fragment])
            encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 6)
            encoder.endEncoding()
        }

        commandBuffer.endCommandBuffer()
        queue.waitForDrawable(drawable)
        queue.commit([commandBuffer], options: nil)
        pendingFrameValue += 1
        queue.signalEvent(frameEvent, value: pendingFrameValue)
        queue.signalDrawable(drawable)
        // Schedule presentation for the predicted vsync. Falls back to ASAP if we
        // haven't received a display-link tick yet (first frame).
        if nextOutputHostTime > 0 {
            drawable.present(at: nextOutputHostTime)
        } else {
            drawable.present()
        }

        // Presented-frame rate over a ~0.5s sliding window.
        let now = CACurrentMediaTime()
        if fpsWindowStart == 0 { fpsWindowStart = now }
        fpsFrameCount += 1
        if now - fpsWindowStart >= 0.5 {
            measuredFPS = Double(fpsFrameCount) / (now - fpsWindowStart)
            fpsFrameCount = 0
            fpsWindowStart = now
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        scaler = nil
        needsRedraw = true
    }

    func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString], nativeSampleBuffers: [Any], forItemTime itemTime: CMTime) {
        guard output === legibleOutput else { return }
        subtitleText = strings.map { $0.string }.joined(separator: "\n")
    }
}
