import PhoneClientKit
import RDModels
import SwiftUI

extension EnvironmentValues {
    /// 페어링 대리 승인 시트를 열 수 있게 넣어 둔 모델. 없으면 설정의 승인 요청 줄을 숨긴다.
    @Entry var pairingApprovalModel: ClientModel? = nil
}

/// 다른 기기가 보낸 페어링 요청을 이 기기에서 허용하거나 거부한다(issue #1).
struct PendingPairRequestsSheet: View {
    let model: ClientModel
    /// 새 기기 초대(QR) 시트를 연다. `nil`이면 초대 단추를 숨긴다.
    var onOpenInvite: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.ownerAuthenticator) private var ownerAuthenticator
    /// 마지막 승인·거부 실패 안내. 403·404·409·410으로 행이 즉시 사라져도 시트 위쪽에 남는다.
    @State private var decisionError: String?
    /// 시트가 열리고 첫 목록 조회를 시작·완료했는지. 첫 프레임에 빈 화면이 잠깐 뜨지 않게 한다.
    @State private var hasAttemptedInitialLoad = false
    /// 허용 전 본인 확인 창이 떠 있는지. 그동안 다른 결정을 막는다.
    @State private var isAuthenticating = false

    private var canOpenInvite: Bool { model.canApprovePairing && onOpenInvite != nil }

    private var isLoadingInitial: Bool {
        (model.isLoadingPairRequests || !hasAttemptedInitialLoad) && model.pendingPairRequests.isEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoadingInitial {
                    ProgressView("페어링 요청을 불러오는 중…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.pendingPairRequests.isEmpty, let fetchError = model.pairRequestsError {
                    ContentUnavailableView {
                        Label("페어링 요청을 불러오지 못했습니다", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(fetchError)
                    } actions: {
                        Button {
                            Task { await refresh() }
                        } label: {
                            Text("다시 시도")
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isLoadingPairRequests)
                    }
                } else if !model.canApprovePairing && model.pendingPairRequests.isEmpty {
                    ContentUnavailableView {
                        Label("이 Mac에서는 대리 승인을 쓸 수 없습니다", systemImage: "person.badge.shield.checkmark")
                    } description: {
                        Text("Mac의 RemoteDebug 앱을 최신 버전으로 업데이트하면 페어링한 모든 기기에서 요청을 확인할 수 있습니다.")
                    } actions: {
                        Button {
                            Task { await refresh() }
                        } label: {
                            Text("새로고침")
                                .frame(minHeight: 44)
                        }
                        .disabled(model.isLoadingPairRequests)
                    }
                } else if model.pendingPairRequests.isEmpty {
                    ContentUnavailableView {
                        Label("대기 중인 페어링 요청이 없습니다.", systemImage: "person.badge.shield.checkmark")
                    } actions: {
                        if canOpenInvite, let onOpenInvite {
                            Button(action: onOpenInvite) {
                                Label("새 기기 초대", systemImage: "qrcode")
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        Button {
                            Task { await refresh() }
                        } label: {
                            Text("새로고침")
                                .frame(minHeight: 44)
                        }
                        .disabled(model.isLoadingPairRequests)
                    }
                } else {
                    List {
                        ForEach(model.pendingPairRequests) { request in
                            PendingPairRequestRow(
                                request: request,
                                deciding: model.decidingPairRequestID == request.requestId,
                                busy: model.decidingPairRequestID != nil || isAuthenticating
                            ) { approve in
                                Task { await decide(request, approve: approve) }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                topBanners
            }
            .refreshable { await refresh() }
            .navigationTitle("페어링 승인 요청")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                }
                if canOpenInvite, let onOpenInvite {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: onOpenInvite) {
                            Label("새 기기 초대", systemImage: "qrcode")
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await refresh() }
                    } label: {
                        if model.isLoadingPairRequests {
                            ProgressView()
                        } else {
                            Label("새로고침", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(model.isLoadingPairRequests)
                }
            }
        }
        .task {
            await refresh()
            hasAttemptedInitialLoad = true
        }
        .tint(PhoneTheme.tint)
    }

    @ViewBuilder
    private var topBanners: some View {
        let fetchBanner = model.pendingPairRequests.isEmpty ? nil : model.pairRequestsError
        if decisionError != nil || fetchBanner != nil {
            VStack(spacing: 8) {
                if let decisionError {
                    SheetErrorBanner(message: decisionError, dismiss: { self.decisionError = nil })
                }
                if let fetchBanner {
                    SheetErrorBanner(
                        message: fetchBanner,
                        retryTitle: String(localized: "다시 시도"),
                        retryDisabled: model.isLoadingPairRequests,
                        retry: { Task { await refresh() } }
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private func refresh() async {
        guard !model.isLoadingPairRequests else { return }
        await model.refreshPairRequests()
    }

    private func decide(_ request: PendingPairingRequest, approve: Bool) async {
        guard !isAuthenticating else { return }
        decisionError = nil
        isAuthenticating = approve
        defer { isAuthenticating = false }
        let message = await DelegatedApprovalGate.decide(
            request: request, approve: approve, authenticator: ownerAuthenticator
        ) { request, approve in
            isAuthenticating = false
            return await model.decidePairRequest(request, approve: approve)
        }
        if let message { decisionError = message }
    }
}

/// 시트 상단에 고정되는 오류 배너. 행이 제거되거나 목록이 비어도 보인다.
struct SheetErrorBanner: View {
    var message: String
    var retryTitle: String?
    var retryDisabled = false
    var retry: (() -> Void)?
    var dismiss: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                if let dismiss {
                    Button(action: dismiss) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("안내 닫기")
                }
            }
            if let retryTitle, let retry {
                Button(action: retry) {
                    Text(retryTitle)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(retryDisabled)
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// 요청 한 건: 기기·노드·계정, 남은 시간, 확인 숫자, 허용·거부.
struct PendingPairRequestRow: View {
    var request: PendingPairingRequest
    var deciding: Bool
    var busy: Bool
    var decide: (_ approve: Bool) -> Void

    private var isApp: Bool { request.kind == "app" }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(request.deviceName.isEmpty ? request.nodeName : request.deviceName)
                        .font(.headline)
                    Spacer(minLength: 8)
                    Text(isApp ? "앱 QR 요청" : "설치 페이지 요청")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.tint.opacity(0.15), in: Capsule())
                        .foregroundStyle(.tint)
                }
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("노드", value: request.nodeName)
                    LabeledContent("계정", value: request.loginName)
                    PairRequestCountdown(expiresAt: request.expiresAt)
                }
                .font(.subheadline)

                if isApp, let code = request.confirmationCode {
                    VStack(spacing: 6) {
                        ConfirmationCodeView(code: code)
                        Label("새 기기 화면의 숫자 6자리와 같을 때만 허용하세요.", systemImage: "exclamationmark.shield")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                    }
                    .padding(.vertical, 4)
                }

                HStack(spacing: 12) {
                    Button(role: .destructive) {
                        decide(false)
                    } label: {
                        Text("거부").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        decide(true)
                    } label: {
                        Group {
                            if deciding {
                                ProgressView()
                            } else {
                                Text("허용").bold()
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .disabled(busy)
            }
            .padding(.vertical, 4)
        }
    }
}

/// 요청 마감까지 남은 시간. 1초마다 다시 그린다.
private struct PairRequestCountdown: View {
    var expiresAt: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, Int(expiresAt.timeIntervalSince(context.date).rounded(.up)))
            LabeledContent("남은 시간") {
                Text(remaining == 0 ? String(localized: "만료됨") : String(format: "%d:%02d", remaining / 60, remaining % 60))
                    .monospacedDigit()
                    .foregroundStyle(remaining <= 30 ? .orange : .secondary)
            }
            .accessibilityLabel("남은 시간 \(remaining / 60)분 \(remaining % 60)초")
        }
    }
}

/// 승인할 페어링 요청이 있을 때 화면 위쪽에 보이는 단추.
struct PendingPairRequestsBanner: View {
    var count: Int
    var open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: "person.badge.key.fill")
                    .font(.title3)
                    .accessibilityHidden(true)
                Text("새 기기 페어링 요청 \(count)건")
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderedProminent)
        .tint(.orange)
    }
}
