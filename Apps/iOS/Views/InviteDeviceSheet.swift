import CoreImage
import CoreImage.CIFilterBuiltins
import PhoneClientKit
import RDModels
import SwiftUI
import UIKit

/// 페어링 링크를 QR 그림으로 만든다.
enum PairingQRCode {
    /// QR 한 칸을 몇 화소로 키울지. 정수배라야 칸 경계가 흐려지지 않는다.
    static let moduleScale = 10
    private static let context = CIContext()

    /// 글자를 오류 정정 수준 `M`의 QR 그림으로 만든다. 빈 글자나 만들 수 없는 글자는 `nil`.
    static func makeImage(from text: String) -> CGImage? {
        guard !text.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scale = CGFloat(moduleScale)
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return context.createCGImage(scaled, from: scaled.extent.integral)
    }
}

/// 새 기기(iPad·iPhone)를 이 Mac에 페어링하도록 초대한다.
/// Tailscale 키 없는 QR을 보여 주고, 새 기기가 보낸 요청을 바로 아래에서 허용·거부한다.
struct InviteDeviceSheet: View {
    let model: ClientModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.ownerAuthenticator) private var ownerAuthenticator
    @State private var offer: DelegatedPairingOfferResponse?
    @State private var qrImage: CGImage?
    @State private var offerError: String?
    @State private var isLoadingOffer = false
    @State private var hasAttemptedLoad = false
    @State private var copied = false
    /// 이 QR로 새 기기를 허용했다. 같은 QR을 다시 나눠 주지 않게 한다.
    @State private var offerConsumed = false
    @State private var decisionError: String?
    @State private var approvedDeviceName: String?
    /// 허용 전 본인 확인 창이 떠 있는지. 그동안 다른 결정을 막는다.
    @State private var isAuthenticating = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    offerContent
                }
                WebInstallLinkSection(url: model.host?.webInstallURL, showQR: true)
                if model.canApprovePairing {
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
            }
            .listStyle(.insetGrouped)
            .animation(.default, value: model.pendingPairRequests.map(\.requestId))
            .safeAreaInset(edge: .top, spacing: 0) {
                topBanners
            }
            .navigationTitle("새 기기 초대")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                }
            }
        }
        .task {
            await loadOffer()
        }
        .task(id: offer?.expiresAt) {
            await pollPairRequests()
        }
        .onChange(of: model.canApprovePairing) { _, canApprove in
            if !canApprove { discardOffer() }
        }
        .tint(PhoneTheme.tint)
    }

    // MARK: QR

    @ViewBuilder
    private var offerContent: some View {
        if offer == nil && (isLoadingOffer || !hasAttemptedLoad) {
            ProgressView("페어링 QR을 만드는 중…")
                .frame(maxWidth: .infinity, minHeight: 160)
        } else if !model.canApprovePairing {
            VStack(spacing: 12) {
                Label("이 Mac에서는 대리 승인을 쓸 수 없습니다", systemImage: "person.badge.shield.checkmark")
                    .font(.headline)
                Text("Mac의 RemoteDebug 앱을 최신 버전으로 업데이트하면 페어링한 모든 기기에서 초대 QR을 만들 수 있습니다.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                retryButton(title: String(localized: "다시 시도"))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        } else if let offer, let qrImage {
            OfferCard(
                offer: offer,
                qrImage: qrImage,
                isLoadingOffer: isLoadingOffer,
                copied: copied,
                consumed: offerConsumed,
                makeNew: { Task { await loadOffer() } },
                copyLink: { copyLink(offer) }
            )
        } else {
            VStack(spacing: 12) {
                Label("페어링 QR을 만들지 못했습니다", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                if let offerError {
                    Text(offerError)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                retryButton(title: String(localized: "다시 시도"))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }

    private func retryButton(title: String) -> some View {
        Button {
            Task { await loadOffer() }
        } label: {
            Text(title)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .disabled(isLoadingOffer)
    }

    // MARK: 안내 배너

    @ViewBuilder
    private var topBanners: some View {
        // 새 QR을 만들지 못했는데 이전 QR이 남아 있으면 위쪽에 알린다.
        let offerBanner = offer == nil || !model.canApprovePairing ? nil : offerError
        // 요청 목록을 받지 못하면 새 기기의 요청이 보이지 않는다. 다시 받을 수 있게 알린다.
        let fetchBanner = model.canApprovePairing ? model.pairRequestsError : nil
        if decisionError != nil || approvedDeviceName != nil || offerBanner != nil || fetchBanner != nil {
            VStack(spacing: 8) {
                if let decisionError {
                    SheetErrorBanner(message: decisionError, dismiss: { self.decisionError = nil })
                }
                if let offerBanner {
                    SheetErrorBanner(message: offerBanner, dismiss: { offerError = nil })
                }
                if let fetchBanner {
                    SheetErrorBanner(
                        message: fetchBanner,
                        retryTitle: String(localized: "다시 시도"),
                        retryDisabled: model.isLoadingPairRequests,
                        retry: { Task { await model.refreshPairRequests() } }
                    )
                }
                if let approvedDeviceName {
                    ApprovedBanner(deviceName: approvedDeviceName, dismiss: { self.approvedDeviceName = nil })
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    // MARK: 동작

    private func loadOffer() async {
        guard !isLoadingOffer else { return }
        isLoadingOffer = true
        offerError = nil
        defer {
            isLoadingOffer = false
            hasAttemptedLoad = true
        }
        do {
            let response = try await model.openDelegatedPairOffer()
            if !model.canApprovePairing {
                // 앞서 거절했던 Mac이 이제 받아 줬다(Mac 앱을 업데이트했을 수 있다). 목록으로 다시 확인하기 전에는 QR을 보이지 않는다.
                await model.refreshPairRequests()
                guard model.canApprovePairing else {
                    discardOffer()
                    return
                }
            }
            guard let image = PairingQRCode.makeImage(from: response.link) else {
                offerError = String(localized: "페어링 QR을 만들지 못했습니다. 다시 시도하세요.")
                return
            }
            offer = response
            qrImage = image
            copied = false
            offerConsumed = false
        } catch is CancellationError {
            return
        } catch {
            offerError = (error as? HostAPIError)?.userMessage ?? error.localizedDescription
            if !model.canApprovePairing { discardOffer() }
        }
    }

    /// Mac이 대리 승인을 거절했다. 이전 QR을 보이지 않고 목록 조회도 멈춘다(`offer`가 바뀌어 폴링 작업이 취소된다).
    private func discardOffer() {
        offer = nil
        qrImage = nil
        copied = false
        offerConsumed = false
    }

    /// QR이 유효한 동안 2초마다 요청 목록을 다시 받아, 새 기기가 QR을 읽자마자 아래에 요청이 보이게 한다.
    private func pollPairRequests() async {
        guard let expiresAt = offer?.expiresAt else { return }
        while !Task.isCancelled && expiresAt > Date() {
            guard model.canApprovePairing else {
                discardOffer()
                return
            }
            if model.decidingPairRequestID == nil && !isAuthenticating && !model.isLoadingPairRequests {
                await model.refreshPairRequests()
                guard !Task.isCancelled else { return }
                guard model.canApprovePairing else {
                    discardOffer()
                    return
                }
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func copyLink(_ offer: DelegatedPairingOfferResponse) {
        // 링크가 만료되는 시각에 클립보드에서도 지워지게 한다.
        UIPasteboard.general.setItems(
            [[UIPasteboard.typeAutomatic: offer.link]],
            options: [.expirationDate: offer.expiresAt]
        )
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }

    private func decide(_ request: PendingPairingRequest, approve: Bool) async {
        guard !isAuthenticating else { return }
        decisionError = nil
        approvedDeviceName = nil
        isAuthenticating = approve
        defer { isAuthenticating = false }
        let message = await DelegatedApprovalGate.decide(
            request: request, approve: approve, authenticator: ownerAuthenticator
        ) { request, approve in
            isAuthenticating = false
            switch await model.decidePairRequestOutcome(request, approve: approve) {
            case .decided:
                if approve {
                    approvedDeviceName = request.deviceName.isEmpty ? request.nodeName : request.deviceName
                    offerConsumed = true
                }
                return nil
            case .ignored:
                return nil
            case .failed(let message):
                return message
            }
        }
        if let message { decisionError = message }
    }
}

/// QR 그림, 남은 시간, 새 QR 만들기, 링크 복사.
private struct OfferCard: View {
    var offer: DelegatedPairingOfferResponse
    var qrImage: CGImage
    var isLoadingOffer: Bool
    var copied: Bool
    /// 이 QR로 새 기기를 이미 허용했다.
    var consumed: Bool
    var makeNew: () -> Void
    var copyLink: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, Int(offer.expiresAt.timeIntervalSince(context.date).rounded(.up)))
            let expired = remaining == 0
            let unusable = expired || consumed
            VStack(spacing: 14) {
                Image(decorative: qrImage, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 240, maxHeight: 240)
                    .padding(16)
                    .background(.white, in: RoundedRectangle(cornerRadius: 16))
                    .opacity(unusable ? 0.25 : 1)
                    .accessibilityElement()
                    .accessibilityLabel("새 기기 페어링 QR 코드")
                    .accessibilityAddTraits(.isImage)
                    .frame(maxWidth: .infinity)

                if consumed {
                    Label("이 QR로 새 기기를 허용했습니다. 다른 기기를 초대하려면 새 QR 만들기를 누르세요.", systemImage: "checkmark.circle")
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("새 기기(iPad·iPhone)의 RemoteDebug 앱으로 이 QR을 스캔하세요. 같은 tailnet에 연결되어 있어야 합니다.")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                LabeledContent("남은 시간") {
                    Text(expired ? String(localized: "만료됨") : String(format: "%d:%02d", remaining / 60, remaining % 60))
                        .monospacedDigit()
                        .foregroundStyle(expired || remaining <= 30 ? .orange : .secondary)
                }
                .font(.subheadline)
                .accessibilityLabel(expired ? Text("QR 만료됨") : Text("남은 시간 \(remaining / 60)분 \(remaining % 60)초"))

                HStack(spacing: 12) {
                    Button(action: copyLink) {
                        Label(copied ? "복사됨" : "링크 복사", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .disabled(unusable)

                    Button(action: makeNew) {
                        Group {
                            if isLoadingOffer {
                                ProgressView()
                            } else {
                                Label("새 QR 만들기", systemImage: "arrow.clockwise")
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isLoadingOffer)
                }

                Text("Tailscale 키가 없는 안전한 링크입니다. 승인 전에는 연결되지 않습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 8)
        }
    }
}

/// 허용을 마친 뒤 위쪽에 보이는 확인 배너.
private struct ApprovedBanner: View {
    var deviceName: String
    var dismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text("'\(deviceName)' 페어링을 허용했습니다.")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("안내 닫기")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// 다른 iPhone·iPad에 전달할 Tailscale용 웹 RemoteDebug 설치 링크 구역.
/// 설정(iPhone·iPad)과 새 기기 초대 시트에서 함께 쓴다.
struct WebInstallLinkSection: View {
    var url: URL?
    var showQR: Bool = true

    @State private var copied = false
    @State private var expandsQR = false

    var body: some View {
        if let url {
            Section {
                Text(url.absoluteString)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                ShareLink(item: url) {
                    Label("웹 설치 링크 공유", systemImage: "square.and.arrow.up")
                }

                Button {
                    UIPasteboard.general.string = url.absoluteString
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                } label: {
                    Label(copied ? "복사됨" : "웹 설치 링크 복사", systemImage: copied ? "checkmark" : "doc.on.doc")
                }

                if showQR {
                    DisclosureGroup("설치 페이지 QR 보기", isExpanded: $expandsQR) {
                        if let qrImage = PairingQRCode.makeImage(from: url.absoluteString) {
                            Image(decorative: qrImage, scale: 1)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 200, maxHeight: 200)
                                .padding(12)
                                .background(.white, in: RoundedRectangle(cornerRadius: 14))
                                .accessibilityElement()
                                .accessibilityLabel("웹 설치 페이지 QR 코드")
                                .accessibilityAddTraits(.isImage)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                    }
                }
            } header: {
                Text("다른 기기용 웹 설치 링크")
            } footer: {
                Text("다른 iPhone·iPad에서 Tailscale을 켠 Safari로 이 링크를 열면 RemoteDebug 앱을 설치할 수 있습니다.")
            }
        }
    }
}
