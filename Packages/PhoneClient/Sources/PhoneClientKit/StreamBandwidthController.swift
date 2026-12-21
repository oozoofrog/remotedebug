import CoreGraphics
import Foundation
import RDModels

/// iPhone이 Mac과 통신 중인 현재 네트워크·경로 힌트.
public struct StreamNetworkHint: Equatable, Sendable {
    public enum RouteKind: Equatable, Sendable {
        case directLAN
        case officialTailscale
        case builtinSwiftail
        case unknown
    }

    public var route: RouteKind
    public var isExpensive: Bool
    public var isConstrained: Bool
    /// 최근 속도 측정(또는 직전 스트림)에서 관측된 다운로드 대역폭(bps).
    public var recentMeasuredDownloadBps: Double?

    public init(
        route: RouteKind = .unknown,
        isExpensive: Bool = false,
        isConstrained: Bool = false,
        recentMeasuredDownloadBps: Double? = nil
    ) {
        self.route = route
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
        self.recentMeasuredDownloadBps = recentMeasuredDownloadBps
    }
}

/// 사용자가 선택한 검토 스트림 화질 모드.
public enum StreamQualitySelection: Equatable, Hashable, Sendable {
    /// 통신 상태에 맞춰 대역폭·해상도를 자동 조절한다.
    case auto
    /// 원본 동영상 파일 그대로 재생한다.
    case original
    /// 특정 ABR 단계로 상한을 고정한다.
    case tier(ReviewStreamTierID)
}

/// 화면에 노출할 검토 스트림의 현재 적응형 대역폭 상태.
public struct StreamAdaptiveState: Equatable, Sendable {
    public var selection: StreamQualitySelection
    public var variants: [ReviewStreamVariant]
    public var activeVariant: ReviewStreamVariant?
    public var estimatedBandwidthBps: Double?
    /// `AVPlayerItem.preferredPeakBitRate`에 적용 중인 목표 상한(bps). `0`이면 무제한.
    public var targetPeakBitRateBps: Double
    /// Mac이 백그라운드에서 ABR 변형을 인코딩 중이라 원본으로 먼저 재생하고 있는가.
    public var isPreparingAdaptive: Bool
    public var stallCount: Int

    public init(
        selection: StreamQualitySelection = .auto,
        variants: [ReviewStreamVariant] = [],
        activeVariant: ReviewStreamVariant? = nil,
        estimatedBandwidthBps: Double? = nil,
        targetPeakBitRateBps: Double = 0,
        isPreparingAdaptive: Bool = false,
        stallCount: Int = 0
    ) {
        self.selection = selection
        self.variants = variants
        self.activeVariant = activeVariant
        self.estimatedBandwidthBps = estimatedBandwidthBps
        self.targetPeakBitRateBps = targetPeakBitRateBps
        self.isPreparingAdaptive = isPreparingAdaptive
        self.stallCount = stallCount
    }

    public var hasVariants: Bool { !variants.isEmpty }
    public var isAdaptiveActive: Bool { !variants.isEmpty && selection != .original }
}

/// 통신 상태·실측 세그먼트 속도·버퍼 정지(stall)에 따라 `preferredPeakBitRate`와 `preferredMaximumResolution`을 계산한다.
public struct StreamBandwidthEstimator: Sendable, Equatable {
    public static let minimumSampleBytes: Int64 = 32 * 1024
    public static let dropAlpha: Double = 0.40
    public static let riseAlpha: Double = 0.25
    public static let safetyFactor: Double = 0.80
    public static let stallReductionFactor: Double = 0.55
    public static let stallCooldownSeconds: TimeInterval = 8.0
    public static let stepUpHealthyCount: Int = 2
    public static let uncapHeadroomFactor: Double = 1.35

    public private(set) var variants: [ReviewStreamVariant]
    public private(set) var selection: StreamQualitySelection
    public private(set) var networkHint: StreamNetworkHint
    public private(set) var ewmaBps: Double?
    public private(set) var targetPeakBitRateBps: Double
    public private(set) var targetMaxResolution: CGSize
    public private(set) var activeVariant: ReviewStreamVariant?
    public private(set) var stallCount: Int = 0
    public private(set) var isPreparingAdaptive: Bool

    private var healthyStreak: Int = 0
    private var lastStallAt: Date?

    public init(
        variants: [ReviewStreamVariant],
        selection: StreamQualitySelection = .auto,
        hint: StreamNetworkHint = StreamNetworkHint(),
        isPreparingAdaptive: Bool = false
    ) {
        let sorted = variants.sorted {
            if $0.bandwidth != $1.bandwidth { return $0.bandwidth < $1.bandwidth }
            return $0.id.sortRank < $1.id.sortRank
        }
        self.variants = sorted
        self.selection = selection
        self.networkHint = hint
        self.ewmaBps = hint.recentMeasuredDownloadBps
        self.isPreparingAdaptive = isPreparingAdaptive
        self.targetMaxResolution = .zero
        self.targetPeakBitRateBps = Self.initialPeakBitRate(variants: sorted, selection: selection, hint: hint)
        if case .tier(let id) = selection, let chosen = sorted.first(where: { $0.id == id }) {
            self.targetMaxResolution = CGSize(width: chosen.width, height: chosen.height)
            self.activeVariant = chosen
        } else {
            self.activeVariant = Self.predictedVariant(variants: sorted, peakBitRate: self.targetPeakBitRateBps)
        }
    }

    public var snapshot: StreamAdaptiveState {
        StreamAdaptiveState(
            selection: selection,
            variants: variants,
            activeVariant: activeVariant,
            estimatedBandwidthBps: ewmaBps,
            targetPeakBitRateBps: targetPeakBitRateBps,
            isPreparingAdaptive: isPreparingAdaptive,
            stallCount: stallCount
        )
    }

    public mutating func setPreparingAdaptive(_ preparing: Bool) {
        isPreparingAdaptive = preparing
    }

    /// 세그먼트 바이트 전송이 끝났을 때 실측 처리량을 반영해 목표 상한 대역폭(bps)을 갱신한다.
    @discardableResult
    public mutating func recordTransfer(bytes: Int64, durationSeconds: Double, now: Date = Date()) -> Double {
        guard bytes >= Self.minimumSampleBytes, durationSeconds.isFinite, durationSeconds > 0.001 else {
            return targetPeakBitRateBps
        }
        let sampleBps = (Double(bytes) * 8.0) / durationSeconds
        if let prev = ewmaBps {
            let alpha = sampleBps < prev ? Self.dropAlpha : Self.riseAlpha
            ewmaBps = alpha * sampleBps + (1.0 - alpha) * prev
        } else {
            ewmaBps = sampleBps
        }
        guard selection == .auto, !variants.isEmpty else { return targetPeakBitRateBps }
        recomputeAutoCeiling(now: now)
        return targetPeakBitRateBps
    }

    /// 재생 버퍼 정지(`AVPlayerItemPlaybackStalled`) 또는 세그먼트 타임아웃 재시도 시 대역폭 상한을 즉시 한 단계 낮춘다.
    @discardableResult
    public mutating func recordStall(now: Date = Date()) -> Double {
        stallCount += 1
        lastStallAt = now
        healthyStreak = 0
        guard selection == .auto, let lowest = variants.first, let highest = variants.last else {
            return targetPeakBitRateBps
        }
        let lowestFloor = Double(lowest.bandwidth) * 1.05
        let currentRef: Double
        if targetPeakBitRateBps > 0 {
            currentRef = targetPeakBitRateBps
        } else if let active = activeVariant {
            currentRef = Double(active.bandwidth)
        } else {
            currentRef = Double(highest.bandwidth)
        }
        let base = ewmaBps.map { min(currentRef, $0) } ?? currentRef
        let reduced = max(lowestFloor, base * Self.stallReductionFactor)
        // 현재 단계보다 실제로 낮아지도록 직전 하위 변형 대역폭 이하로 맞춘다.
        if let active = activeVariant,
           let lower = variants.last(where: { $0.bandwidth < active.bandwidth }) {
            targetPeakBitRateBps = min(reduced, Double(lower.bandwidth) * 1.05)
        } else {
            targetPeakBitRateBps = reduced
        }
        targetPeakBitRateBps = max(lowestFloor, targetPeakBitRateBps)
        if let ewma = ewmaBps {
            ewmaBps = min(ewma, targetPeakBitRateBps)
        }
        activeVariant = Self.predictedVariant(variants: variants, peakBitRate: targetPeakBitRateBps)
        return targetPeakBitRateBps
    }

    /// 네트워크 경로 변화(Wi-Fi↔5G, 저데이터 모드, 직접 연결↔릴레이)를 즉시 반영한다.
    @discardableResult
    public mutating func updateNetworkHint(_ next: StreamNetworkHint, now: Date = Date()) -> Double {
        let previous = networkHint
        networkHint = next
        guard selection == .auto, !variants.isEmpty else { return targetPeakBitRateBps }

        if next.isConstrained && !previous.isConstrained {
            healthyStreak = 0
            targetPeakBitRateBps = Self.initialPeakBitRate(variants: variants, selection: .auto, hint: next)
            activeVariant = Self.predictedVariant(variants: variants, peakBitRate: targetPeakBitRateBps)
            return targetPeakBitRateBps
        }
        if (next.route == .directLAN || next.route == .officialTailscale) && !next.isConstrained && !next.isExpensive
            && (previous.route == .builtinSwiftail || previous.isExpensive || previous.isConstrained) {
            // 고속·비과금 망으로 복귀하면 상한을 풀어 즉시 고화질로 회복한다.
            lastStallAt = nil
            healthyStreak = Self.stepUpHealthyCount
            targetPeakBitRateBps = 0
            activeVariant = variants.last
            return targetPeakBitRateBps
        }
        if next.isExpensive && !previous.isExpensive {
            let cap = Self.initialPeakBitRate(variants: variants, selection: .auto, hint: next)
            if cap > 0, targetPeakBitRateBps == 0 || cap < targetPeakBitRateBps {
                targetPeakBitRateBps = cap
                activeVariant = Self.predictedVariant(variants: variants, peakBitRate: targetPeakBitRateBps)
            }
        }
        return targetPeakBitRateBps
    }

    /// 사용자 화질 선택 변경(자동 / 원본 / 특정 단계 고정).
    @discardableResult
    public mutating func setSelection(_ next: StreamQualitySelection, now: Date = Date()) -> (peakBitRate: Double, maxResolution: CGSize) {
        selection = next
        switch next {
        case .auto:
            targetMaxResolution = .zero
            if ewmaBps != nil, !variants.isEmpty {
                healthyStreak = 0
                recomputeAutoCeiling(now: now, allowImmediateStepUp: true)
            } else {
                targetPeakBitRateBps = Self.initialPeakBitRate(variants: variants, selection: .auto, hint: networkHint)
            }
            activeVariant = Self.predictedVariant(variants: variants, peakBitRate: targetPeakBitRateBps)
        case .original:
            targetPeakBitRateBps = 0
            targetMaxResolution = .zero
            activeVariant = variants.last
        case .tier(let id):
            if let chosen = variants.first(where: { $0.id == id }) {
                targetPeakBitRateBps = Double(chosen.bandwidth) * 1.05
                targetMaxResolution = CGSize(width: chosen.width, height: chosen.height)
                activeVariant = chosen
            } else {
                targetPeakBitRateBps = 0
                targetMaxResolution = .zero
            }
        }
        return (targetPeakBitRateBps, targetMaxResolution)
    }

    /// `AVPlayerItemAccessLog`와 `presentationSize`를 반영해 실제 재생 중인 변형과 관측 속도를 갱신한다.
    public mutating func recordAccessLog(
        indicatedBitrate: Double,
        observedBitrate: Double,
        presentationSize: CGSize,
        now: Date = Date()
    ) {
        if observedBitrate.isFinite, observedBitrate > 50_000 {
            if let prev = ewmaBps {
                let alpha = observedBitrate < prev ? Self.dropAlpha : Self.riseAlpha
                ewmaBps = alpha * observedBitrate + (1.0 - alpha) * prev
            } else {
                ewmaBps = observedBitrate
            }
        }
        if let matched = matchVariant(indicatedBitrate: indicatedBitrate, presentationSize: presentationSize) {
            activeVariant = matched
        }
        if selection == .auto, !variants.isEmpty, observedBitrate.isFinite, observedBitrate > 50_000 {
            recomputeAutoCeiling(now: now)
        }
    }

    private mutating func recomputeAutoCeiling(now: Date, allowImmediateStepUp: Bool = false) {
        guard let ewma = ewmaBps, let lowest = variants.first, let highest = variants.last else { return }
        let lowestFloor = Double(lowest.bandwidth) * 1.05
        let safeBudget = max(lowestFloor, ewma * Self.safetyFactor)

        if networkHint.isConstrained {
            let constrainedCap = max(lowestFloor, min(safeBudget, 1_300_000))
            targetPeakBitRateBps = constrainedCap
            return
        }

        let effectiveCurrent = targetPeakBitRateBps > 0 ? targetPeakBitRateBps : Double(highest.bandwidth)
        if safeBudget < effectiveCurrent * 0.88 {
            // 대역폭 하락에는 즉시 대응한다.
            healthyStreak = 0
            targetPeakBitRateBps = safeBudget
            return
        }

        // 최근 스톨 쿨다운 동안은 상향하지 않는다.
        if !allowImmediateStepUp, let lastStallAt, now.timeIntervalSince(lastStallAt) < Self.stallCooldownSeconds {
            return
        }

        healthyStreak += 1
        guard allowImmediateStepUp || healthyStreak >= Self.stepUpHealthyCount else { return }

        if ewma >= Double(highest.bandwidth) * Self.uncapHeadroomFactor {
            targetPeakBitRateBps = 0
            return
        }

        if targetPeakBitRateBps > 0, safeBudget > targetPeakBitRateBps * 1.15 {
            // 한 단계씩 부드럽게 상향해 진동을 막는다.
            if let nextTier = variants.first(where: { Double($0.bandwidth) > targetPeakBitRateBps && Double($0.bandwidth) <= safeBudget }) {
                targetPeakBitRateBps = Double(nextTier.bandwidth) * 1.05
            } else {
                targetPeakBitRateBps = safeBudget
            }
            healthyStreak = 0
        }
    }

    private func matchVariant(indicatedBitrate: Double, presentationSize: CGSize) -> ReviewStreamVariant? {
        guard !variants.isEmpty else { return nil }
        let shortEdge = Int(min(presentationSize.width, presentationSize.height).rounded())
        if shortEdge > 0 {
            if let exact = variants.min(by: {
                abs(min($0.width, $0.height) - shortEdge) < abs(min($1.width, $1.height) - shortEdge)
            }), abs(min(exact.width, exact.height) - shortEdge) <= 24 {
                return exact
            }
        }
        if indicatedBitrate.isFinite, indicatedBitrate > 0 {
            return variants.min {
                abs(Double($0.bandwidth) - indicatedBitrate) < abs(Double($1.bandwidth) - indicatedBitrate)
            }
        }
        return activeVariant
    }

    private static func initialPeakBitRate(
        variants: [ReviewStreamVariant],
        selection: StreamQualitySelection,
        hint: StreamNetworkHint
    ) -> Double {
        guard let lowest = variants.first, let highest = variants.last else { return 0 }
        let lowestFloor = Double(lowest.bandwidth) * 1.05
        switch selection {
        case .original:
            return 0
        case .tier(let id):
            guard let chosen = variants.first(where: { $0.id == id }) else { return 0 }
            return Double(chosen.bandwidth) * 1.05
        case .auto:
            if hint.isConstrained {
                return max(lowestFloor, min(1_300_000, Double(highest.bandwidth)))
            }
            if let measured = hint.recentMeasuredDownloadBps, measured > 0 {
                if measured >= Double(highest.bandwidth) * uncapHeadroomFactor { return 0 }
                return max(lowestFloor, measured * safetyFactor)
            }
            if hint.route == .builtinSwiftail || hint.isExpensive {
                let startCap = 2_200_000.0
                if Double(highest.bandwidth) <= startCap { return 0 }
                return max(lowestFloor, startCap)
            }
            return 0
        }
    }

    private static func predictedVariant(variants: [ReviewStreamVariant], peakBitRate: Double) -> ReviewStreamVariant? {
        guard !variants.isEmpty else { return nil }
        guard peakBitRate > 0 else { return variants.last }
        return variants.last(where: { Double($0.bandwidth) <= peakBitRate }) ?? variants.first
    }
}
