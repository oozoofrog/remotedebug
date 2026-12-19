import Foundation
import RDModels

/// 빌드·보낸 파일 목록의 변화에서 새 항목을 가린다. 부작용이 없다.
///
/// 첫 관찰은 기준선으로만 삼는다(앱을 켤 때 이미 있던 항목은 알리지 않는다). 목록을 다시 읽기만 했거나
/// 항목이 빠지기만 했으면 아무것도 내지 않는다. 리소스 id는 이름과 내용의 해시로 정해지므로(`ResourceDescriptor.makeID`)
/// 같은 이름으로 내용을 바꿔 다시 보내면 새 항목이고, 같은 파일을 그대로 다시 보내면 새 항목이 아니다.
public struct PushTracker: Sendable, Hashable {
    private var buildIDs: Set<String>?
    private var resourceIDs: Set<String>?
    var hasBaseline: Bool { buildIDs != nil }

    public init() {}

    public struct Changes: Sendable, Hashable {
        public var builds: [BuildDescriptor] = []
        public var resources: [ResourceDescriptor] = []
        public var isEmpty: Bool { builds.isEmpty && resources.isEmpty }
    }

    /// 지금 목록을 보고 새 항목을 돌려준다. 기준선은 지금 목록으로 바뀐다.
    public mutating func observe(builds: [BuildDescriptor], resources: [ResourceDescriptor]?) -> Changes {
        var changes = Changes()
        if let seen = buildIDs { changes.builds = builds.filter { !seen.contains($0.id) } }
        buildIDs = Set(builds.map(\.id))
        // 파일 목록을 읽지 못한 경우(nil)는 빈 목록과 다르다. 복구 후 첫 목록을 기준으로 삼는다.
        if let resources {
            if let seen = resourceIDs { changes.resources = resources.filter { !seen.contains($0.id) } }
            resourceIDs = Set(resources.map(\.id))
        }
        return changes
    }
}

/// 묶는 동안 쌓인 새 항목. 빌드는 bundleId마다 가장 최근 것 하나, 파일·링크는 모두.
public struct PushBatch: Sendable, Hashable {
    public private(set) var builds: [String: BuildDescriptor] = [:]
    public private(set) var resources: [ResourceDescriptor] = []

    public init() {}

    public var isEmpty: Bool { builds.isEmpty && resources.isEmpty }

    mutating func reconcileResources(with live: [ResourceDescriptor]) {
        let ids = Set(resources.map(\.id))
        resources = live.filter { ids.contains($0.id) }
    }

    public mutating func add(_ changes: PushTracker.Changes) {
        for build in changes.builds {
            if let held = builds[build.bundleId], held.publishedAt > build.publishedAt { continue }
            builds[build.bundleId] = build
        }
        for resource in changes.resources where !resources.contains(where: { $0.id == resource.id }) {
            resources.append(resource)
        }
    }
}

/// 알림 문구(docs/protocol-addenda.md P). 부작용이 없다.
public enum PushPlanner {
    /// 마지막 변화 뒤 이만큼 조용하면 보낸다.
    public static let quietPeriod: Duration = .seconds(5)

    /// 알림 문구 키(docs/protocol-addenda.md P.5). iPhone은 자기 언어로 이 키를 찾아 보이고, 못 찾으면 title·body를 그대로 보인다.
    /// 키마다 아래에서 같은 글자의 `String(localized:)`로 대체 문구를 만들므로 문자열 추출이 키를 카탈로그에 넣는다.
    enum Key {
        static let newBuildTitle = "새 빌드"
        static let newFileTitle = "새 파일"
        static let newLinkTitle = "새 링크"
        static let newBuildsHidden = "새 빌드가 있습니다"
        static let newFilesHidden = "새 파일이 있습니다"
        static let test = "시험 알림입니다"
        static let fileCount = "파일 %@개"
        static let linkCount = "링크 %@개"
        static let reviewTitle = "검토 요청"
        static let reviewRevisionTitle = "검토 요청 (수정본)"
        static let reviewHidden = "새 검토 요청이 있습니다"
        static let pairingTitle = "페어링 요청"
        static let pairingBody = "%@ 기기가 페어링을 요청했습니다"
        static let pairingHidden = "새 페어링 요청이 있습니다"
    }

    /// 대리 승인할 페어링 요청 알림(issue #1). 묶지 않고 바로 보낸다.
    /// 6자리 확인 숫자는 절대 싣지 않는다: 승인 기기는 앱 안에서 인증된 TLS 연결로 숫자를 받아 대조한다.
    /// 이름을 숨겨도 요청 id는 싣는다(앱이 그 요청을 연다. id는 내용을 드러내지 않는다).
    public static func pairingNotification(request: PairRequestEvent, hideNames: Bool) -> APNsNotification {
        let threadID = "pairing-\(request.requestId)"
        if hideNames {
            return APNsNotification(title: "RemoteDebug", body: String(localized: "새 페어링 요청이 있습니다"), kind: .pairing,
                                    id: request.requestId, category: .pairing, bodyLocKey: Key.pairingHidden, threadID: threadID)
        }
        let trimmed = request.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = String((trimmed.isEmpty ? request.nodeName : trimmed).prefix(80))
        return APNsNotification(title: String(localized: "페어링 요청"), body: String(localized: "\(name) 기기가 페어링을 요청했습니다"),
                                kind: .pairing, id: request.requestId, category: .pairing, titleLocKey: Key.pairingTitle,
                                bodyLocKey: Key.pairingBody, bodyLocArgs: [name], threadID: threadID)
    }

    /// 검토 요청 알림(docs/protocol-addenda.md U.7). 묶지 않고 바로 보낸다.
    /// 이름을 숨겨도 검토 id와 수정본 번호는 싣는다(동작 버튼이 쓴다. id는 내용을 드러내지 않는다).
    public static func reviewNotification(_ item: ReviewItem, hideNames: Bool) -> APNsNotification {
        let category: PushCategory = item.requiresInAppReview ? .reviewInspect : .review
        if hideNames {
            return APNsNotification(title: "RemoteDebug", body: String(localized: "새 검토 요청이 있습니다"), kind: .review, id: item.id,
                                    category: category, bodyLocKey: Key.reviewHidden, revision: item.revision, threadID: "rd.review")
        }
        let revised = item.revision > 1
        let title = revised ? String(localized: "검토 요청 (수정본)") : String(localized: "검토 요청")
        let body = item.sourceBot.map { $0 + " · " + item.title } ?? item.title
        return APNsNotification(title: title, body: body, kind: .review, id: item.id, category: category,
                                titleLocKey: revised ? Key.reviewRevisionTitle : Key.reviewTitle, revision: item.revision, threadID: "rd.review")
    }

    public static let test = APNsNotification(title: "RemoteDebug", body: String(localized: "시험 알림입니다"), kind: .test,
                                              bodyLocKey: Key.test)

    /// 묶음을 보낼 알림으로 바꾼다. 빌드는 앱마다 하나(이름을 숨기면 하나로 합친다), 파일·링크는 하나.
    public static func notifications(for batch: PushBatch, hideNames: Bool) -> [APNsNotification] {
        var list: [APNsNotification] = []
        if !batch.builds.isEmpty {
            if hideNames {
                list.append(APNsNotification(title: "RemoteDebug", body: String(localized: "새 빌드가 있습니다"), kind: .build,
                                             bodyLocKey: Key.newBuildsHidden))
            } else {
                list += batch.builds.values.sorted { ($0.publishedAt, $0.bundleId) < ($1.publishedAt, $1.bundleId) }.map(buildNotification)
            }
        }
        if let files = resourceNotification(batch.resources, hideNames: hideNames) { list.append(files) }
        return list
    }

    /// 알림 본문에 싣는 업데이트 내역 첫 줄의 최대 글자 수(넘으면 줄이고 …를 붙인다).
    static let notesLineLimit = 120

    public static func buildNotification(_ build: BuildDescriptor) -> APNsNotification {
        var body = "\(build.displayName) \(build.version) (\(build.buildNumber))"
        // 업데이트 내역의 첫 줄을 둘째 줄에 싣는다(docs/protocol-addenda.md P.5, T.4).
        if let line = build.releaseNotes?.split(separator: "\n").first.map({ $0.trimmingCharacters(in: .whitespaces) }), !line.isEmpty {
            body += "\n" + (line.count > notesLineLimit ? line.prefix(notesLineLimit - 1) + "…" : line)
        }
        return APNsNotification(title: String(localized: "새 빌드"), body: body, kind: .build,
                         id: build.id, category: .build, titleLocKey: Key.newBuildTitle)
    }

    public static func resourceNotification(_ items: [ResourceDescriptor], hideNames: Bool) -> APNsNotification? {
        guard let first = items.first else { return nil }
        let links = items.count(where: \.isLink)
        let files = items.count - links
        if hideNames {
            if links > 0 {
                let body = files > 0 ? String(localized: "새 파일과 링크가 있습니다") : String(localized: "새 링크가 있습니다")
                return APNsNotification(title: "RemoteDebug", body: body, kind: .resource)
            }
            return APNsNotification(title: "RemoteDebug", body: String(localized: "새 파일이 있습니다"), kind: .resource,
                                    bodyLocKey: Key.newFilesHidden)
        }
        if links > 0 && files > 0 {
            return APNsNotification(title: String(localized: "새 파일과 링크"),
                                    body: String(localized: "파일 \(String(files))개, 링크 \(String(links))개"), kind: .resource)
        }
        let allLinks = files == 0
        let title = allLinks ? String(localized: "새 링크") : String(localized: "새 파일")
        let titleKey = allLinks ? Key.newLinkTitle : Key.newFileTitle
        if items.count == 1 {
            return APNsNotification(title: title, body: first.name, kind: .resource, id: first.id,
                                    category: first.isLink ? .link : .file, titleLocKey: titleKey)
        }
        // 개수는 문자열로 넘긴다(loc-args는 문자열만, 자릿수 묶음 없이).
        let count = String(items.count)
        let body = allLinks ? String(localized: "링크 \(count)개") : String(localized: "파일 \(count)개")
        return APNsNotification(title: title, body: body, kind: .resource, titleLocKey: titleKey,
                                bodyLocKey: allLinks ? Key.linkCount : Key.fileCount, bodyLocArgs: [count])
    }
}
