import PhoneClientKit
import RDModels
import SwiftUI
import UIKit

/// 붙여넣은 페어링 링크를 검증한 결과. 원본 링크와 비밀은 `description`·`dump`에 드러내지 않는다.
struct PastedPairingProposal: Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let rawLink: String
    let host: String
    let expires: Date
    let hasAuthKey: Bool

    var description: String {
        "PastedPairingProposal(host: \(host), expires: \(expires), hasAuthKey: \(hasAuthKey), rawLink: <가림>)"
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: [
            "host": host,
            "expires": expires,
            "hasAuthKey": hasAuthKey,
            "rawLink": "<가림>",
        ])
    }

    /// 페어링 시작 전 사용자에게 보일 대상 Mac 확인 문구.
    var confirmationMessage: String {
        if hasAuthKey {
            return String(localized: "\(host)에 페어링을 요청합니다. 이 링크에는 1회용 Tailscale 인증 키가 포함되어 있어 진행하면 이 기기의 VPN이 연결되거나 바뀔 수 있습니다. 직접 받은 Mac 앱의 링크일 때만 진행하세요.")
        }
        return String(localized: "\(host)에 페어링을 요청합니다. 직접 받은 Mac 앱의 링크일 때만 진행하세요.")
    }
}

enum PastedPairingValidation: Equatable {
    case valid(PastedPairingProposal)
    case invalid(String)
}

/// 붙여넣은 페어링 링크를 모델에 넘기기 전에 검증하고 대상 Mac 주소를 꺼낸다.
/// 실패 안내는 `PairingOfferIssue`와 만료 여부만 보여 주며 원본 링크나 비밀은 절대 포함하지 않는다.
enum PastedPairingLink {
    static let emptyClipboardMessage = String(localized: "클립보드에 페어링 링크가 없습니다. 받은 링크를 아래에 붙여넣으세요.")
    static let expiredMessage = String(localized: "만료된 페어링 링크입니다. Mac에서 QR 코드나 링크를 새로 여세요.")

    static func validate(
        _ text: String,
        linkBase: PairingLinkBase? = PairingLinkBase.fromInfo(Bundle.main.infoDictionary),
        now: Date = .now,
        service: any PairingService = SwiftailPairingService(),
        policy: HostPolicy = .tailnetOnly
    ) -> PastedPairingValidation {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .invalid(emptyClipboardMessage)
        }
        let proposal: PairingProposal
        do throws(PairingOfferIssue) {
            proposal = try PairingInput.read(trimmed, with: service, policy: policy, linkBase: linkBase)
        } catch {
            return .invalid(error.userMessage)
        }
        guard proposal.expires > now else {
            return .invalid(expiredMessage)
        }
        return .valid(PastedPairingProposal(
            rawLink: trimmed,
            host: proposal.host,
            expires: proposal.expires,
            hasAuthKey: proposal.authKey != nil
        ))
    }
}

/// QR 스캔과 페어링 링크 붙여넣기. 페어링은 QR과 Mac이 보낸 링크로만 시작한다.
struct PairingForm: View {
    var handleScanned: (_ text: String) -> String?
    /// 페어링을 시작한 뒤(시트를 닫을 때) 부른다.
    var onSubmit: () -> Void
    /// `true`면 눈에 띄는 버튼으로 보인다(페어링 전 첫 화면).
    var isPrimary = false

    @State private var showsScanner = false
    @State private var showsLinkEntry = false
    /// 클립보드에서 읽었지만 페어링 링크가 아니었을 때의 안내. 링크 입력 시트에 보인다.
    @State private var pasteProblem: String?
    /// 붙여넣은 링크의 대상 Mac을 사용자에게 확인받기 위한 제안.
    @State private var pendingPasted: PastedPairingProposal?

    var body: some View {
        scanButton
            .sheet(isPresented: $showsScanner) {
                QRScannerSheet(handleScanned: handleScanned) {
                    showsScanner = false
                    onSubmit()
                }
                .presentationSizing(.form)
            }
        pasteButton
            .sheet(isPresented: $showsLinkEntry) {
                PairingLinkEntrySheet(handleScanned: handleScanned, initialProblem: pasteProblem) {
                    showsLinkEntry = false
                    onSubmit()
                }
                .presentationSizing(.form)
            }
            .alert(
                "링크로 페어링할까요?",
                isPresented: Binding(
                    get: { pendingPasted != nil },
                    set: { if !$0 { pendingPasted = nil } }
                ),
                presenting: pendingPasted
            ) { proposal in
                Button("페어링 요청") {
                    confirmPasted(proposal)
                }
                Button("취소", role: .cancel) {
                    pendingPasted = nil
                }
            } message: { proposal in
                Text(proposal.confirmationMessage)
            }
    }

    @ViewBuilder private var scanButton: some View {
        let label = Label("QR 코드 스캔", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity, alignment: isPrimary ? .center : .leading)
        if isPrimary {
            Button { showsScanner = true } label: { label }
                .bold()
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .labelStyle(.titleAndIcon)
        } else {
            Button { showsScanner = true } label: { label }
                .bold()
        }
    }

    @ViewBuilder private var pasteButton: some View {
        let label = Label("페어링 링크 붙여넣기", systemImage: "doc.on.clipboard").frame(maxWidth: .infinity, alignment: isPrimary ? .center : .leading)
        if isPrimary {
            Button(action: pasteLink) { label }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .labelStyle(.titleAndIcon)
        } else {
            Button(action: pasteLink) { label }
        }
    }

    /// 클립보드의 글자를 검증한 뒤 대상 Mac 확인을 거쳐 페어링한다. 비었거나 유효하지 않으면 이유와 함께 입력 시트를 연다.
    private func pasteLink() {
        let board = UIPasteboard.general
        // `hasStrings`·`hasURLs`는 붙여넣기 허용을 묻지 않는다. 읽을 글자가 있을 때만 내용을 읽는다.
        let text = (board.hasURLs ? board.url?.absoluteString : nil) ?? (board.hasStrings ? board.string : nil)
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch PastedPairingLink.validate(trimmed) {
        case .valid(let proposal):
            pasteProblem = nil
            pendingPasted = proposal
        case .invalid(let message):
            pasteProblem = message
            showsLinkEntry = true
        }
    }

    private func confirmPasted(_ proposal: PastedPairingProposal) {
        pendingPasted = nil
        if let message = handleScanned(proposal.rawLink) {
            pasteProblem = message
            showsLinkEntry = true
        } else {
            onSubmit()
        }
    }
}

/// 페어링 링크(`remotedebug://pair#…`, `https://…#…`)를 직접 붙여넣는 시트.
struct PairingLinkEntrySheet: View {
    var handleScanned: (_ text: String) -> String?
    var initialProblem: String?
    /// 링크를 넘겨 페어링을 시작한 뒤 부른다.
    var finished: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var problem: String?
    @State private var pendingPasted: PastedPairingProposal?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("remotedebug://pair#…", text: $text, axis: .vertical)
                        .lineLimit(2...6)
                        .font(.callout.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .focused($focused)
                        .onSubmit(submit)
                    // 시스템 붙여넣기 단추는 붙여넣기 허용을 묻지 않는다.
                    PasteButton(payloadType: String.self) { strings in
                        guard let first = strings.first else { return }
                        text = first
                        problem = nil
                    }
                } header: {
                    Text("페어링 링크")
                } footer: {
                    Text("Mac이나 다른 기기에서 받은 페어링 링크를 붙여넣으세요. 직접 받은 링크일 때만 진행하세요.")
                }

                if let problem {
                    Section {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("페어링 링크 붙여넣기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("페어링", action: submit)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .onAppear {
            problem = initialProblem
            focused = true
        }
        .alert(
            "링크로 페어링할까요?",
            isPresented: Binding(
                get: { pendingPasted != nil },
                set: { if !$0 { pendingPasted = nil } }
            ),
            presenting: pendingPasted
        ) { proposal in
            Button("페어링 요청") {
                confirmPasted(proposal)
            }
            Button("취소", role: .cancel) {
                pendingPasted = nil
            }
        } message: { proposal in
            Text(proposal.confirmationMessage)
        }
    }

    private func submit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch PastedPairingLink.validate(trimmed) {
        case .valid(let proposal):
            problem = nil
            focused = false
            pendingPasted = proposal
        case .invalid(let message):
            problem = message
        }
    }

    private func confirmPasted(_ proposal: PastedPairingProposal) {
        pendingPasted = nil
        if let message = handleScanned(proposal.rawLink) {
            problem = message
        } else {
            finished()
        }
    }
}

/// 같은 Tailscale 계정으로 로그인한 Mac의 줄들. QR·승인 없이 누르면 바로 연결한다(docs/protocol-addenda.md W).
struct AccountHostRows: View {
    var hosts: [AccountHost]
    var connect: @MainActor @Sendable (AccountHost) async -> Void

    static let footer = String(localized: "이 기기와 같은 Tailscale 계정으로 로그인한 Mac입니다. QR 코드와 승인 없이 연결합니다. Mac 앱 설정 > 고급에서 ‘같은 Tailscale 계정의 기기는 페어링 없이 연결’이 켜져 있어야 합니다.")

    var body: some View {
        ForEach(hosts) { host in
            HStack(spacing: 12) {
                Image(systemName: "laptopcomputer")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.nodeName)
                        .font(.body.monospaced())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(host.fqdn)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Button("연결하기") { Task { await connect(host) } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("\(host.nodeName)에 연결")
            }
        }
    }
}

/// VPN 대기·Mac에 연결 중·승인 대기.
struct PairingProgressSection: View {
    var state: PhoneViewState
    var cancel: () -> Void
    var takeOverVPN: @MainActor @Sendable () async -> Void = {}

    var body: some View {
        if let queued = state.queuedPairingHost {
            Section("페어링 대기") {
                Label {
                    Text("VPN이 연결되면 \(queued)에 페어링을 요청합니다.")
                } icon: {
                    Image(systemName: "clock")
                }
                // 페어링은 이 앱의 터널로만 맺는다. 다른 VPN(공식 Tailscale 앱 등)이 켜져 있거나,
                // 다른 VPN 구성이 선택돼 있어 저절로 켜지지 않을 때 사용자가 켠다.
                Button(state.vpnPair.owner == .other ? "이 앱으로 VPN 가져오기" : "VPN 켜기") { Task { await takeOverVPN() } }
                    .bold()
                Button("페어링 취소", role: .destructive, action: cancel)
            }
        } else {
            switch state.phase {
            case .requestingPairing:
                Section("페어링") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Mac에 연결하는 중")
                        }
                        Text("방금 연결한 VPN은 Mac에 닿기까지 최대 1분 걸릴 수 있습니다.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    Button("페어링 취소", role: .destructive, action: cancel)
                }
            case .waitingApproval(let deviceName):
                Section("페어링") {
                    if let code = state.confirmationCode {
                        ConfirmationCodeView(code: code)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Mac의 승인을 기다리는 중").font(.headline)
                        }
                        Text("Mac 화면의 숫자와 같은지 확인하고, 같으면 Mac 앱에서 ‘\(deviceName)’의 페어링을 승인하세요. 다르면 취소하세요.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    if let expiresAt = state.pairingExpiresAt {
                        PairingCountdown(expiresAt: expiresAt)
                    }
                    Button("페어링 취소", role: .destructive, action: cancel)
                }
            case .unpaired, .paired:
                EmptyView()
            }
        }
    }
}

/// Mac 화면의 숫자와 견주는 확인 숫자(6자리). 세 자리씩 끊어 크게 보인다.
struct ConfirmationCodeView: View {
    var code: String

    var body: some View {
        VStack(spacing: 4) {
            Text("확인 숫자")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(Self.grouped(code))
                .font(.system(size: 44, weight: .semibold, design: .monospaced))
                .minimumScaleFactor(0.6)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("확인 숫자 \(code.map(String.init).joined(separator: " "))")
    }

    /// `482915` → `482 915`.
    static func grouped(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return String(code.prefix(3)) + " " + String(code.suffix(3))
    }
}

/// 승인 대기 마감까지 남은 시간.
struct PairingCountdown: View {
    var expiresAt: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, Int(expiresAt.timeIntervalSince(context.date).rounded(.up)))
            LabeledContent("남은 시간") {
                Text(String(format: "%d:%02d", remaining / 60, remaining % 60))
                    .monospacedDigit()
                    .foregroundStyle(remaining <= 30 ? .orange : .secondary)
            }
            .accessibilityLabel("남은 시간 \(remaining / 60)분 \(remaining % 60)초")
        }
    }
}
