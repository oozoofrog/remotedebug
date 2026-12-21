import RDModels
import SwiftUI
import UIKit

/// Mac이 보낸 링크 하나: 열기, 공유, 복사. 주소를 이루는 부분(스킴·호스트·경로·쿼리)은 "자세한 정보"에 접어 둔다.
struct LinkDetailView: View {
    var resource: ResourceDescriptor
    var deleteFromMac: (@MainActor @Sendable () async -> String?)? = nil
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var openFailed = false
    @State private var copied: String?
    @State private var confirmsRemoteDelete = false
    @State private var remoteDeleteError: String?

    private var url: URL? { resource.link.flatMap(URL.init(string:)) }
    private var components: URLComponents? { url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) } }

    static func isWeb(_ link: String?) -> Bool {
        guard let scheme = link.flatMap(URL.init(string:))?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(resource.name)
                        .font(.headline)
                    Text(resource.link ?? "")
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 4)
            }

            Section {
                if let url {
                    Button {
                        openURL(url) { accepted in openFailed = !accepted }
                    } label: {
                        Label(Self.isWeb(resource.link) ? "Safari에서 열기" : "앱에서 열기", systemImage: Self.isWeb(resource.link) ? "safari" : "arrow.up.forward.app")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    ShareLink(item: url) {
                        Label("공유", systemImage: "square.and.arrow.up")
                    }
                }
                Button {
                    UIPasteboard.general.string = resource.link
                    copied = "주소"
                } label: {
                    Label(copied == "주소" ? "복사함" : "주소 복사", systemImage: copied == "주소" ? "checkmark" : "doc.on.doc")
                }
                if deleteFromMac != nil {
                    Button(role: .destructive) {
                        confirmsRemoteDelete = true
                    } label: {
                        Label("Mac에서 삭제", systemImage: "trash")
                    }
                }
                if openFailed {
                    Label("이 링크를 열 수 있는 앱이 없습니다. 이 링크를 지원하는 앱이 설치돼 있는지 확인하세요.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            } footer: {
                if !Self.isWeb(resource.link) {
                    Text("앱 링크는 이 링크를 지원하는 앱이 설치돼 있어야 열립니다.")
                }
            }

            Section("정보") {
                LabeledContent("Mac에서 보낸 시각", value: resource.publishedAt.formatted(date: .abbreviated, time: .shortened))
                if let project = resource.project { LabeledContent("프로젝트", value: project.name) }
                DisclosureGroup("자세한 정보") {
                    if let components {
                        part("스킴", components.scheme)
                        part("호스트", components.host)
                        if let port = components.port { part("포트", String(port)) }
                        part("경로", components.path.isEmpty ? nil : components.path)
                        part("프래그먼트", components.fragment)
                        if let items = components.queryItems, !items.isEmpty {
                            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                LabeledContent(String(localized: "쿼리 \(item.name)")) {
                                    Text(item.value ?? String(localized: "(값 없음)"))
                                        .font(.callout.monospaced())
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                    LabeledContent("주소 길이", value: String(localized: "\(String((resource.link ?? "").count))자"))
                    LabeledContent("링크 id") { Text(resource.id).font(.caption.monospaced()).textSelection(.enabled) }
                }
            }
        }
        .listStyle(.insetGrouped)
        .readableListMargins(maxWidth: 760)
        .navigationTitle(resource.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .confirmationDialog("Mac 공유 목록에서 삭제할까요?", isPresented: $confirmsRemoteDelete, titleVisibility: .visible) {
            Button("Mac에서 삭제", role: .destructive) {
                guard let deleteFromMac else { return }
                Task {
                    if let message = await deleteFromMac() {
                        remoteDeleteError = message
                    } else {
                        dismiss()
                    }
                }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("'\(resource.name)' 링크를 Mac의 공유 목록에서 삭제합니다.")
        }
        .alert("파일 삭제", isPresented: Binding(get: { remoteDeleteError != nil }, set: { if !$0 { remoteDeleteError = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(remoteDeleteError ?? "")
        }
    }

    @ViewBuilder
    private func part(_ title: LocalizedStringKey, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            LabeledContent(title) {
                Text(value)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
            }
        }
    }
}
