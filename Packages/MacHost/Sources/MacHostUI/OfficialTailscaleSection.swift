import AppKit
import MacHostKit
import SwiftUI

/// Mac의 공식 Tailscale(`tailscale serve --https=53443`)으로 API·스트리밍·설치를 직접 전송하는 설정 칸.
struct OfficialTailscaleSection: View {
    @Environment(OfficialTailscaleHostModel.self) private var tailscaleHost: OfficialTailscaleHostModel?

    var body: some View {
        if let tailscaleHost {
            Section {
                status(tailscaleHost)
                if let host = tailscaleHost.publicHost {
                    LabeledContent("주소") {
                        HStack(spacing: 6) {
                            Text("https://\(host)")
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString("https://\(host)", forType: .string)
                            } label: {
                                Label("주소 복사", systemImage: "doc.on.doc").labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                            .help("주소 복사")
                        }
                    }
                }
                if let error = tailscaleHost.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                actions(tailscaleHost)
                    .task { await tailscaleHost.refresh() }
            } header: {
                Text("공식 Tailscale 직접 전송")
            } footer: {
                Text("Mac과 iPhone·iPad가 공식 Tailscale 망에 연결되어 있을 때 내장 Swiftail 대신 공식 Tailscale(tailscaled)로 빌드·파일·영상 스트리밍을 직접 전송합니다. 443 포트는 건드리지 않고 전용 HTTPS 포트(\(tailscaleHost.httpsPort))를 씁니다. 꺼져 있거나 닿지 않으면 내장 Swiftail로 자동 전환됩니다.")
            }
        }
    }

    @ViewBuilder
    private func status(_ tailscaleHost: OfficialTailscaleHostModel) -> some View {
        switch tailscaleHost.tailscale {
        case .checking:
            Label("공식 Tailscale 확인 중", systemImage: "clock")
        case .missing:
            Label("이 Mac에 공식 Tailscale 앱이 없습니다. Tailscale을 설치하고 로그인하세요.", systemImage: "xmark.circle")
                .foregroundStyle(.orange)
        case .notConnected(let state):
            Label("공식 Tailscale이 연결돼 있지 않습니다(\(state)). Tailscale 앱에서 연결하세요.", systemImage: "pause.circle")
                .foregroundStyle(.orange)
        case .connected(let dns):
            if tailscaleHost.isRouted {
                Label("켜짐: \(dns):\(tailscaleHost.httpsPort)", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Label("공식 Tailscale 연결됨(\(dns)). 직접 전송은 꺼져 있습니다.", systemImage: "circle")
            }
        }
    }

    @ViewBuilder
    private func actions(_ tailscaleHost: OfficialTailscaleHostModel) -> some View {
        HStack {
            if case .connected = tailscaleHost.tailscale {
                if tailscaleHost.isRouted {
                    Button("끄기") { Task { await tailscaleHost.disable() } }
                } else {
                    Button("공식 Tailscale 직접 전송 켜기") { Task { await tailscaleHost.enable() } }
                        .buttonStyle(.borderedProminent)
                }
            }
            Button("다시 확인") { Task { await tailscaleHost.refresh() } }
            if tailscaleHost.isWorking { ProgressView().controlSize(.small) }
        }
        .disabled(tailscaleHost.isWorking)
    }
}
