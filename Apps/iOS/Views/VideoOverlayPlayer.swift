import AVFoundation
import OSLog
import RDModels
import SwiftUI
import UIKit

// MARK: - 화면 방향

/// 전체 화면 동영상이 열려 있는 동안에만 가로 방향을 허용한다. 나머지 화면은 세로로 둔다.
///
/// `PhoneAppDelegate.application(_:supportedInterfaceOrientationsFor:)`가 `supportedMask`를 돌려준다.
/// 전체 화면마다 표(token)를 받아 두고 돌려준다. 같은 표를 두 번 돌려줘도 다른 전체 화면에는 영향이 없고,
/// 열린 표가 모두 돌아와야 세로로 돌아간다.
///
/// iPad(`isPad`)는 앱 전체가 네 방향으로 돈다. 허용 방향을 좁히거나 세로를 요청하지 않는다.
@MainActor
final class VideoOrientationLock {
    /// UIKit 창 장면과 주고받는 부분. 테스트는 창 없이 이 부분만 바꿔 끼운다.
    struct Hooks {
        /// 지금 화면이 가로 방향인가.
        var isLandscape: @MainActor () -> Bool
        /// 화면을 이 방향으로 돌려 달라고 요청한다.
        var requestOrientations: @MainActor (UIInterfaceOrientationMask) -> Void
        /// 허용 방향이 바뀌었음을 화면 컨트롤러에 알린다.
        var supportedOrientationsChanged: @MainActor () -> Void
    }

    static let shared = VideoOrientationLock(isPad: UIDevice.current.userInterfaceIdiom == .pad)

    private(set) var supportedMask: UIInterfaceOrientationMask
    /// 열려 있는 전체 화면의 표.
    private(set) var activeTokens: Set<UUID> = []
    /// iPad면 언제나 네 방향을 모두 허용한다.
    let isPad: Bool
    private let hooks: Hooks

    init(hooks: Hooks = .windowScene(), isPad: Bool = false) {
        self.hooks = hooks
        self.isPad = isPad
        supportedMask = isPad ? .all : .portrait
    }

    /// 전체 화면을 열 때. 지금 방향을 그대로 두고, 기기를 돌리면 가로로도 돌게 한다.
    /// 돌려받은 표는 닫을 때 `endFullscreen(_:)`에 넘긴다.
    func beginFullscreen() -> UUID {
        let token = UUID()
        activeTokens.insert(token)
        guard !isPad else { return token }
        supportedMask = .allButUpsideDown
        hooks.supportedOrientationsChanged()
        return token
    }

    /// 화면 회전 단추. 세로 방향 잠금이 켜져 있어도 가로·세로를 바꾼다.
    func toggleOrientation() {
        guard !isPad, !activeTokens.isEmpty else { return }
        supportedMask = .allButUpsideDown
        hooks.requestOrientations(hooks.isLandscape() ? .portrait : .landscapeRight)
    }

    /// 전체 화면을 닫을 때. 이 표만 돌려받고, 마지막 표가 돌아오면 세로로 되돌린다.
    func endFullscreen(_ token: UUID) {
        guard activeTokens.remove(token) != nil, activeTokens.isEmpty, !isPad else { return }
        supportedMask = .portrait
        hooks.supportedOrientationsChanged()
        hooks.requestOrientations(.portrait)
    }
}

extension VideoOrientationLock.Hooks {
    static let logger = Logger(subsystem: "com.oozoofrog.app.RemoteDebugPhone", category: "video-orientation")

    /// 앞에 있는 `UIWindowScene`을 쓴다. 방향 요청이 거절되면 `errorHandler`가 받는다(기본은 기록).
    static func windowScene(
        errorHandler: @escaping @Sendable (any Error) -> Void = { error in
            logger.error("화면 방향 요청 실패: \(error.localizedDescription, privacy: .public)")
        }
    ) -> Self {
        Self(
            isLandscape: { activeScene?.effectiveGeometry.interfaceOrientation.isLandscape ?? false },
            requestOrientations: { mask in
                activeScene?.requestGeometryUpdate(.iOS(interfaceOrientations: mask), errorHandler: errorHandler)
            },
            supportedOrientationsChanged: {
                for window in activeScene?.windows ?? [] {
                    var controller = window.rootViewController
                    while let current = controller {
                        current.setNeedsUpdateOfSupportedInterfaceOrientations()
                        controller = current.presentedViewController
                    }
                }
            }
        )
    }

    @MainActor private static var activeScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}

// MARK: - 조작부 표시 상태

/// 동영상 위 조작부를 보이고 숨기는 상태.
///
/// 재생 중이고, 위치를 옮기는 중이 아니고, 막힌 상태(불러오는 중·오류·VoiceOver)가 아닐 때만
/// `autoHideDelay` 뒤에 숨긴다. 그 밖에는 타이머를 취소한다.
@MainActor
@Observable
final class VideoOverlayHUDState {
    var isVisible = true
    private(set) var isScrubbing = false
    var autoHideDelay: Duration
    /// 예약된 자동 숨김(테스트에서 기다린다).
    @ObservationIgnored private(set) var autoHideTask: Task<Void, Never>?
    private let sleep: @Sendable (Duration) async throws -> Void

    init(autoHideDelay: Duration = .seconds(3.5),
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.autoHideDelay = autoHideDelay
        self.sleep = sleep
    }

    isolated deinit {
        autoHideTask?.cancel()
    }

    /// 동영상을 한 번 눌렀을 때. 멈춰 있거나, 위치를 옮기는 중이거나, 막혀 있으면 숨기지 않는다.
    func toggle(isPlaying: Bool, isBlocked: Bool) {
        guard isPlaying, !isScrubbing, !isBlocked else {
            isVisible = true
            cancelAutoHide()
            return
        }
        isVisible.toggle()
        reschedule(isPlaying: isPlaying, isBlocked: isBlocked)
    }

    /// 조작부를 만졌을 때. 보이게 하고 숨김 시간을 처음부터 다시 센다.
    func userInteracted(isPlaying: Bool, isBlocked: Bool) {
        isVisible = true
        reschedule(isPlaying: isPlaying, isBlocked: isBlocked)
    }

    /// 재생·막힘 상태가 바뀌었을 때. 멈추거나 막히면 조작부를 보인다.
    func updatePlayback(isPlaying: Bool, isBlocked: Bool) {
        if !isPlaying || isBlocked { isVisible = true }
        reschedule(isPlaying: isPlaying, isBlocked: isBlocked)
    }

    func beginScrubbing() {
        isScrubbing = true
        isVisible = true
        cancelAutoHide()
    }

    func endScrubbing(isPlaying: Bool, isBlocked: Bool) {
        isScrubbing = false
        reschedule(isPlaying: isPlaying, isBlocked: isBlocked)
    }

    /// 화면에서 사라질 때.
    func cancel() {
        cancelAutoHide()
    }

    private func cancelAutoHide() {
        autoHideTask?.cancel()
        autoHideTask = nil
    }

    private func reschedule(isPlaying: Bool, isBlocked: Bool) {
        cancelAutoHide()
        guard isVisible, isPlaying, !isScrubbing, !isBlocked else { return }
        let sleep = self.sleep
        let delay = autoHideDelay
        autoHideTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.autoHideTask = nil
            self.isVisible = false
        }
    }
}

// MARK: - 동영상 면

/// `AVPlayerLayer`를 바탕 층으로 쓰는 뷰. 재생 조작은 SwiftUI 조작부가 맡는다.
struct AVPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer?
    var videoGravity: AVLayerVideoGravity = .resizeAspect

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.backgroundColor = .black
        // 누르기와 끌기는 위의 SwiftUI 몸짓이 받는다.
        view.isUserInteractionEnabled = false
        view.playerLayer.player = player
        view.playerLayer.videoGravity = videoGravity
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        if view.playerLayer.videoGravity != videoGravity { view.playerLayer.videoGravity = videoGravity }
    }

    static func dismantleUIView(_ view: PlayerView, coordinator: ()) {
        view.playerLayer.player = nil
    }
}

// MARK: - 화면 전환 줌 연결

struct ZoomTransitionSourceModifier: ViewModifier {
    let id: String?
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if let id, let namespace {
            content.matchedTransitionSource(id: id, in: namespace)
        } else {
            content
        }
    }
}

struct ZoomNavigationTransitionModifier: ViewModifier {
    let sourceID: String?
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if let sourceID, let namespace {
            content.navigationTransition(.zoom(sourceID: sourceID, in: namespace))
        } else {
            content
        }
    }
}

// MARK: - 공통 조작부

/// 동영상 위에 놓는 흰 아이콘 단추(누르는 영역 44pt 이상).
struct OverlayIconButton: View {
    let systemImage: String
    let label: LocalizedStringKey
    var size: CGFloat = 44
    var font: Font = .body.weight(.semibold)
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(font)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.5), radius: 2)
        .accessibilityLabel(Text(label))
    }
}

/// 반투명 검은 원 안의 재생·일시 정지 단추. 불러오는 중이면 진행 표시.
struct OverlayPlayButton: View {
    let playback: MediaPlayback
    let size: CGFloat
    let action: () -> Void

    private var isLoading: Bool { playback.player == nil || playback.isBuffering }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(.black.opacity(0.5))
                if isLoading {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                        .font(size >= 64 ? .title : .title2)
                        .foregroundStyle(.white)
                }
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(playback.player == nil)
        .accessibilityLabel(playback.isPlaying ? Text("일시 정지") : Text("재생"))
    }
}

/// 자막 겹쳐 보기 켬·끔.
struct CaptionsToggleButton: View {
    @Binding var showsCaptions: Bool
    let interacted: () -> Void

    var body: some View {
        OverlayIconButton(systemImage: showsCaptions ? "captions.bubble.fill" : "captions.bubble",
                          label: "자막 겹쳐 보기") {
            showsCaptions.toggle()
            interacted()
        }
        .accessibilityValue(showsCaptions ? Text("켬") : Text("끔"))
    }
}

/// 무한 반복 재생 켬·끔 단추.
struct RepeatToggleButton: View {
    let playback: MediaPlayback
    let interacted: () -> Void

    var body: some View {
        Button {
            playback.toggleLoop()
            interacted()
        } label: {
            Image(systemName: "repeat")
                .font(.body.weight(.semibold))
                .frame(width: 34, height: 34)
                .background(playback.isLooping ? PhoneTheme.pillFill : Color.clear, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.5), radius: 2)
        .accessibilityIdentifier("media.video.loop")
        .accessibilityLabel(Text("반복 재생"))
        .accessibilityValue(playback.isLooping ? Text("켬") : Text("끔"))
    }
}

/// 위치 막대와 현재 시각·전체 길이.
struct VideoScrubBar: View {
    let playback: MediaPlayback
    let hud: VideoOverlayHUDState
    let isBlocked: Bool
    @State private var scrubbing: TimeInterval?

    var body: some View {
        HStack(spacing: 10) {
            Text(MediaTransportControls.label(scrubbing ?? playback.current))
            Slider(
                value: Binding(get: { scrubbing ?? playback.current }, set: { value in
                    if hud.isScrubbing {
                        scrubbing = value
                    } else {
                        // VoiceOver 조정은 onEditingChanged 없이 값만 바꾼다. 바로 옮긴다.
                        playback.seek(to: value)
                        hud.userInteracted(isPlaying: playback.isPlaying, isBlocked: isBlocked)
                    }
                }),
                in: 0...max(playback.duration ?? 0, 0.1),
                onEditingChanged: { editing in
                    if editing {
                        hud.beginScrubbing()
                        return
                    }
                    if let target = scrubbing { playback.seek(to: target) }
                    scrubbing = nil
                    hud.endScrubbing(isPlaying: playback.isPlaying, isBlocked: isBlocked)
                }
            )
            .tint(.white)
            .disabled(playback.duration == nil)
            .accessibilityLabel(Text("재생 위치"))
            .accessibilityValue(Text(verbatim: "\(MediaTransportControls.label(scrubbing ?? playback.current)) / \(playback.duration.map(MediaTransportControls.label) ?? "--:--")"))
            Text(playback.duration.map(MediaTransportControls.label) ?? "--:--")
        }
        .font(.caption.monospacedDigit())
        .lineLimit(1)
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.black.opacity(0.35), in: Capsule())
        .shadow(color: .black.opacity(0.5), radius: 2)
    }
}

/// 지금 시각의 WebVTT 자막.
struct VideoCaptionText: View {
    let cues: [WebVTT.Cue]
    let time: TimeInterval
    let font: Font

    var body: some View {
        let text = WebVTT.active(cues, at: time).map(\.text).joined(separator: "\n")
        if !text.isEmpty {
            Text(text)
                .font(font)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

/// 재생 실패: 가운데 반투명 카드에 오류와 다시 시도.
struct VideoErrorCard: View {
    let message: String
    let retry: (() -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(.orange)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            if let retry {
                Button("다시 시도", action: retry)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .frame(minHeight: 44)
            }
        }
        .padding(14)
        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 24)
    }
}

/// 위·아래 어두운 그러데이션. 누르기를 받지 않는다.
struct VideoScrims: View {
    var top: CGFloat
    var bottom: CGFloat
    var showsBottom = true

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: top)
            Spacer(minLength: 0)
            if showsBottom {
                LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                    .frame(height: bottom)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 화면 안 플레이어

/// 목록 안에 놓는 동영상 플레이어. 모든 조작부가 동영상 위에 겹쳐 있다.
///
/// 전체 화면 전환 중에도 같은 `AVPlayer`와 영상 표면을 그대로 유지해 줌 전환·복귀 시 깜빡임을 없앤다.
struct InlineVideoOverlayPlayer<SaveControl: View>: View {
    let playback: MediaPlayback
    let source: MediaPlayback.Source
    let cues: [WebVTT.Cue]
    @Binding var showsCaptions: Bool
    @Binding var isFullScreen: Bool
    let fullScreenAccessibilityID: String
    let height: CGFloat
    let zoomNamespace: Namespace.ID?
    let zoomSourceID: String?
    let retry: () -> Void
    let saveControl: SaveControl

    @State private var hud = VideoOverlayHUDState()
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    init(playback: MediaPlayback,
         source: MediaPlayback.Source,
         cues: [WebVTT.Cue] = [],
         showsCaptions: Binding<Bool> = .constant(false),
         isFullScreen: Binding<Bool>,
         fullScreenAccessibilityID: String,
         height: CGFloat = 240,
         zoomNamespace: Namespace.ID? = nil,
         zoomSourceID: String? = nil,
         retry: @escaping () -> Void,
         @ViewBuilder saveControl: () -> SaveControl) {
        self.playback = playback
        self.source = source
        self.cues = cues
        _showsCaptions = showsCaptions
        _isFullScreen = isFullScreen
        self.fullScreenAccessibilityID = fullScreenAccessibilityID
        self.height = height
        self.zoomNamespace = zoomNamespace
        self.zoomSourceID = zoomSourceID
        self.retry = retry
        self.saveControl = saveControl()
    }

    private var isBlocked: Bool {
        playback.player == nil || playback.isBuffering || playback.failure != nil || voiceOverEnabled
    }

    var body: some View {
        ZStack {
            canvas
            if !isFullScreen {
                if showsCaptions, playback.failure == nil {
                    VStack {
                        Spacer(minLength: 0)
                        VideoCaptionText(cues: cues, time: playback.current, font: .callout.weight(.semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, hud.isVisible ? 50 : 10)
                    .allowsHitTesting(false)
                }
                if hud.isVisible || playback.failure != nil {
                    controls
                        .transition(.opacity)
                }
                if let failure = playback.failure {
                    VideoErrorCard(message: failure, retry: retry)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .modifier(ZoomTransitionSourceModifier(id: zoomSourceID, namespace: zoomNamespace))
        .animation(.easeInOut(duration: 0.2), value: hud.isVisible)
        .onChange(of: playback.isPlaying, initial: true) { syncHUD() }
        .onChange(of: isBlocked) { syncHUD() }
        .onChange(of: isFullScreen) { _, full in
            if full { hud.cancel() } else { hud.userInteracted(isPlaying: playback.isPlaying, isBlocked: isBlocked) }
        }
        .onDisappear { hud.cancel() }
    }

    /// 조작부 뒤의 검은 바탕과 동영상. 조작부가 없는 곳을 누르면 조작부를 보이거나 숨긴다.
    private var canvas: some View {
        ZStack {
            Color.black
            surface
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isFullScreen, playback.failure == nil else { return }
            hud.toggle(isPlaying: playback.isPlaying, isBlocked: isBlocked)
        }
    }

    @ViewBuilder
    private var surface: some View {
        if let player = playback.player, playback.failure == nil {
            AVPlayerLayerView(player: player)
        }
    }

    private var controls: some View {
        ZStack {
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                if playback.failure == nil {
                    VideoScrubBar(playback: playback, hud: hud, isBlocked: isBlocked)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 6)
                }
            }
            if playback.failure == nil {
                OverlayPlayButton(playback: playback, size: 56) {
                    playback.togglePlay()
                    interacted()
                }
            }
        }
        .background { VideoScrims(top: 64, bottom: 64, showsBottom: playback.failure == nil) }
    }

    private var topBar: some View {
        HStack(spacing: 0) {
            MediaStreamQualityBadge(playback: playback, source: source, style: .overlay)
                .padding(.leading, 10)
            Spacer(minLength: 8)
            saveControl
            RepeatToggleButton(playback: playback, interacted: interacted)
            if !cues.isEmpty {
                CaptionsToggleButton(showsCaptions: $showsCaptions, interacted: interacted)
            }
            OverlayIconButton(systemImage: "arrow.up.left.and.arrow.down.right", label: "전체 화면") {
                isFullScreen = true
            }
            .disabled(playback.player == nil || playback.failure != nil)
            .accessibilityIdentifier(fullScreenAccessibilityID)
        }
        .padding(.trailing, 2)
    }

    private func interacted() {
        hud.userInteracted(isPlaying: playback.isPlaying, isBlocked: isBlocked)
    }

    private func syncHUD() {
        guard !isFullScreen else { return }
        hud.updatePlayback(isPlaying: playback.isPlaying, isBlocked: isBlocked)
    }
}

extension InlineVideoOverlayPlayer where SaveControl == EmptyView {
    init(playback: MediaPlayback,
         source: MediaPlayback.Source,
         cues: [WebVTT.Cue] = [],
         showsCaptions: Binding<Bool> = .constant(false),
         isFullScreen: Binding<Bool>,
         fullScreenAccessibilityID: String,
         height: CGFloat = 240,
         zoomNamespace: Namespace.ID? = nil,
         zoomSourceID: String? = nil,
         retry: @escaping () -> Void) {
        self.init(playback: playback, source: source, cues: cues, showsCaptions: showsCaptions,
                  isFullScreen: isFullScreen, fullScreenAccessibilityID: fullScreenAccessibilityID,
                  height: height, zoomNamespace: zoomNamespace, zoomSourceID: zoomSourceID, retry: retry) { EmptyView() }
    }
}

// MARK: - 전체 화면 플레이어

/// 화면 안 재생과 같은 `MediaPlayback`(같은 `AVPlayer`)을 전체 화면으로 보인다.
/// 재생·멈춤 상태, 위치, 스트림 임대는 덮개를 열고 닫는 동안 그대로다.
///
/// 열려 있는 동안 가로 방향을 허용하고(`VideoOrientationLock`), 닫히면 세로로 돌아간다.
/// 조작부는 모두 동영상 위에 겹치고 안전 영역 안에 둔다. 시점 코멘트는 검토 화면에서만 남긴다.
struct MediaFullScreenPlayer<SaveControl: View>: View {
    let playback: MediaPlayback
    let title: String
    let source: MediaPlayback.Source
    let cues: [WebVTT.Cue]
    @Binding var showsCaptions: Bool
    let usesZoomTransition: Bool
    let retry: (() -> Void)?
    let saveControl: SaveControl
    let onClose: () -> Void

    @State private var hud = VideoOverlayHUDState()
    @State private var gravity: AVLayerVideoGravity = .resizeAspect
    /// `VideoOrientationLock`에서 받은 표. 닫을 때 한 번만 돌려준다.
    @State private var orientationToken: UUID?
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    static var skipInterval: TimeInterval { 10 }

    init(playback: MediaPlayback,
         title: String,
         source: MediaPlayback.Source,
         cues: [WebVTT.Cue] = [],
         showsCaptions: Binding<Bool>,
         usesZoomTransition: Bool = false,
         retry: (() -> Void)? = nil,
         onClose: @escaping () -> Void,
         @ViewBuilder saveControl: () -> SaveControl) {
        self.playback = playback
        self.title = title
        self.source = source
        self.cues = cues
        _showsCaptions = showsCaptions
        self.usesZoomTransition = usesZoomTransition
        self.retry = retry
        self.saveControl = saveControl()
        self.onClose = onClose
    }

    private var isBlocked: Bool {
        playback.player == nil || playback.isBuffering || playback.failure != nil || voiceOverEnabled
    }

    var body: some View {
        ZStack {
            videoLayer
            if showsCaptions, playback.failure == nil {
                VStack {
                    Spacer(minLength: 0)
                    VideoCaptionText(cues: cues, time: playback.current, font: .title3.weight(.semibold))
                }
                .padding(.horizontal, 24)
                .padding(.bottom, hud.isVisible ? 76 : 12)
                .allowsHitTesting(false)
            }
            if hud.isVisible || playback.failure != nil {
                controls
                    .transition(.opacity)
            }
            if let failure = playback.failure {
                VideoErrorCard(message: failure, retry: retry)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .background { keyboardShortcuts }
        .hideSystemStatusBar()
        .persistentSystemOverlays(.hidden)
        .animation(.easeInOut(duration: 0.2), value: hud.isVisible)
        .onAppear {
            if orientationToken == nil { orientationToken = VideoOrientationLock.shared.beginFullscreen() }
            syncHUD()
        }
        .onDisappear {
            hud.cancel()
            // 닫기 단추를 거치지 않고 사라질 때(상위 화면 제거 등)의 안전망.
            releaseOrientation()
        }
        .onChange(of: playback.isPlaying) { syncHUD() }
        .onChange(of: isBlocked) { syncHUD() }
    }

    /// 화면 끝까지 채우는 동영상. 한 번 누르면 조작부, 두 번 누르면 맞춤·채움, 줌 전환이 아니면 아래로 끌면 닫기.
    @ViewBuilder
    private var videoLayer: some View {
        let base = ZStack {
            Color.black
            if let player = playback.player, playback.failure == nil {
                AVPlayerLayerView(player: player, videoGravity: gravity)
            } else if playback.failure == nil {
                ProgressView().tint(.white)
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            gravity = gravity == .resizeAspect ? .resizeAspectFill : .resizeAspect
            interacted()
        }
        .onTapGesture {
            hud.toggle(isPlaying: playback.isPlaying, isBlocked: isBlocked)
        }

        if usesZoomTransition {
            base
        } else {
            base.gesture(DragGesture(minimumDistance: 30).onEnded { value in
                guard !hud.isScrubbing, value.translation.height > 100,
                      abs(value.translation.width) < value.translation.height else { return }
                close()
            })
        }
    }

    private var controls: some View {
        ZStack {
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                if playback.failure == nil { bottomBar }
            }
            if playback.failure == nil { centerControls }
        }
        .padding(.horizontal, 8)
        .background {
            VideoScrims(top: 120, bottom: 140, showsBottom: playback.failure == nil)
                .ignoresSafeArea()
        }
    }

    private var topBar: some View {
        HStack(spacing: 4) {
            OverlayIconButton(systemImage: "xmark", label: "닫기", action: close)
                .accessibilityIdentifier("media.fullscreen.close")
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .shadow(color: .black.opacity(0.5), radius: 2)
            MediaStreamQualityBadge(playback: playback, source: source, style: .overlay)
                .fixedSize()
            Spacer(minLength: 8)
            saveControl
            RepeatToggleButton(playback: playback, interacted: interacted)
            if !cues.isEmpty {
                CaptionsToggleButton(showsCaptions: $showsCaptions, interacted: interacted)
            }
            // iPad는 기기를 돌리면 네 방향으로 돈다. 회전 단추는 iPhone에만 둔다.
            if !VideoOrientationLock.shared.isPad {
                OverlayIconButton(systemImage: "rotate.right", label: "화면 회전") {
                    VideoOrientationLock.shared.toggleOrientation()
                    interacted()
                }
                .accessibilityIdentifier("media.fullscreen.rotate")
            }
        }
    }

    private var centerControls: some View {
        HStack(spacing: 36) {
            OverlayIconButton(systemImage: "gobackward.10", label: "10초 뒤로", size: 48, font: .title2) {
                skip(-Self.skipInterval)
            }
            .disabled(playback.player == nil)
            OverlayPlayButton(playback: playback, size: 64, action: togglePlay)
            OverlayIconButton(systemImage: "goforward.10", label: "10초 앞으로", size: 48, font: .title2) {
                skip(Self.skipInterval)
            }
            .disabled(playback.player == nil)
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 4) {
            VideoScrubBar(playback: playback, hud: hud, isBlocked: isBlocked)
                .padding(.leading, 8)
            OverlayIconButton(systemImage: "arrow.down.right.and.arrow.up.left", label: "전체 화면 닫기", action: close)
                .accessibilityIdentifier("media.fullscreen.collapse")
        }
    }

    /// 하드웨어 키보드: Space 재생·일시 정지, Esc 닫기, ←·→ 10초 이동. 조작부가 숨어 있어도 쓴다.
    private var keyboardShortcuts: some View {
        ZStack {
            Button("재생 / 일시 정지", action: togglePlay)
                .keyboardShortcut(.space, modifiers: [])
            Button("닫기", action: close)
                .keyboardShortcut(.escape, modifiers: [])
            Button("10초 뒤로") { skip(-Self.skipInterval) }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("10초 앞으로") { skip(Self.skipInterval) }
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button("반복 재생") {
                playback.toggleLoop()
                interacted()
            }
            .keyboardShortcut("l", modifiers: [])
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 모든 닫기(✕, 전체 화면 닫기, 아래로 끌기, Esc)가 지나는 곳. 덮개가 내려가기 전에 세로로 되돌린다.
    private func close() {
        releaseOrientation()
        onClose()
    }

    private func releaseOrientation() {
        guard let token = orientationToken else { return }
        orientationToken = nil
        VideoOrientationLock.shared.endFullscreen(token)
    }

    private func togglePlay() {
        playback.togglePlay()
        interacted()
    }

    private func skip(_ delta: TimeInterval) {
        guard playback.player != nil else { return }
        var target = max(0, playback.current + delta)
        if let duration = playback.duration { target = min(target, duration) }
        playback.seek(to: target)
        interacted()
    }

    private func interacted() {
        hud.userInteracted(isPlaying: playback.isPlaying, isBlocked: isBlocked)
    }

    private func syncHUD() {
        hud.updatePlayback(isPlaying: playback.isPlaying, isBlocked: isBlocked)
    }
}

extension MediaFullScreenPlayer where SaveControl == EmptyView {
    init(playback: MediaPlayback,
         title: String,
         source: MediaPlayback.Source,
         cues: [WebVTT.Cue] = [],
         showsCaptions: Binding<Bool>,
         usesZoomTransition: Bool = false,
         retry: (() -> Void)? = nil,
         onClose: @escaping () -> Void) {
        self.init(playback: playback, title: title, source: source, cues: cues, showsCaptions: showsCaptions,
                  usesZoomTransition: usesZoomTransition, retry: retry, onClose: onClose) { EmptyView() }
    }
}
