import Foundation
import RDModels

// docs/protocol-addenda.md I.4: 내장 Swiftail 노드에서 같은 Tailscale 계정(또는 페어링된 기기)에 직접 여는
// RemoteDebug iPhone·iPad 앱 업데이트 페이지(`/update/`).
// Mac의 공식 Tailscale 앱 없이도 iPhone·iPad에서 같은 계정의 공식 Tailscale VPN을 켜고 Safari로 설치할 수 있다.
extension HostLogic {
    static let updatePageBaseHeaders: [(String, String)] = [
        ("Cache-Control", "no-store"),
        ("X-Content-Type-Options", "nosniff"),
        ("Referrer-Policy", "no-referrer"),
    ]

    /// 게시된 빌드 중 RemoteDebug iPhone·iPad 앱(다른 팀 서명 앞부분 포함)인지 판정한다.
    static func isPhoneAppBundleID(_ bundleID: String) -> Bool {
        bundleID == "com.oozoofrog.app.RemoteDebugPhone" || bundleID.hasSuffix(".RemoteDebugPhone")
    }

    /// 게시된 빌드 가운데 가장 최근 RemoteDebug iPhone·iPad 앱 빌드.
    func latestPhoneUpdateBuild() -> Build? {
        builds.values
            .filter { Self.isPhoneAppBundleID($0.descriptor.bundleId) }
            .sorted {
                let a = $0.sortTimestamp ?? hostTimestamp($0.descriptor.publishedAt)
                let b = $1.sortTimestamp ?? hostTimestamp($1.descriptor.publishedAt)
                return a == b ? $0.descriptor.id < $1.descriptor.id : a > b
            }
            .first
    }

    /// 내장 Swiftail 노드의 업데이트 페이지 주소(`https://<fqdn>/update/`).
    /// 게시된 RemoteDebugPhone 빌드가 있고 HTTPS 기준 주소가 준비됐을 때만 돌려준다.
    func swiftailUpdatePageURL() -> String? {
        guard latestPhoneUpdateBuild() != nil, let base = httpsUpdateBaseURL() else { return nil }
        return base + "/update/"
    }

    private func httpsUpdateBaseURL() -> String? {
        Self.validatedHTTPSBase(options.baseURL())
    }

    private static func validatedHTTPSBase(_ value: String) -> String? {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw), url.scheme == "https", url.host?.isEmpty == false else { return nil }
        return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }

    /// tailnet 리스너의 `/update`·`/update/*` 요청을 처리한다. 직접 연결(`.direct`)에서는 부르지 않는다.
    ///
    /// 허용 대상:
    /// 1. 이미 허용 목록에 있거나 기기에 묶인 노드(태그 노드로 페어링한 기기 포함).
    /// 2. 이 Mac과 같은 사람 Tailscale 계정의 노드(`AccountIdentity.isSameAccount`, 태그 노드 제외).
    ///    `accountJoinEnabled` 설정이 꺼져 있어도 허용한다(`/v1/*` API와 허용 목록에는 넣지 않는다).
    func updatePageResponse(_ request: HostRequest, rawPath: String) -> HostResponse? {
        guard rawPath == "/update" || rawPath == "/update/" || rawPath == "/update/index.html"
                || rawPath == "/update/manifest.plist" || rawPath == "/update/RemoteDebug.ipa"
                || rawPath == "/update/icon.png" else {
            return nil
        }
        let originBaseOverride: String?
        switch request.origin {
        case .tailnet(let peer):
            guard !peer.stableID.isEmpty else {
                return withNoStore(deny("not_paired", peer: nil, path: rawPath))
            }
            let authorized = devices[peer.stableID] != nil
                || linkedDevice(peer.stableID) != nil
                || AccountIdentity.isSameAccount(options.selfLoginName(), peer.loginName)
            guard authorized else {
                return withNoStore(deny("account_mismatch", peer: peer, path: rawPath))
            }
            originBaseOverride = nil
        case .officialTailscale(_, let publicOrigin, let loginName):
            guard AccountIdentity.isSameAccount(options.selfLoginName(), loginName) else {
                return withNoStore(deny("account_mismatch", peer: nil, path: rawPath))
            }
            originBaseOverride = Self.validatedHTTPSBase(publicOrigin)
        case .direct:
            return withNoStore(deny("not_paired", peer: nil, path: rawPath))
        }
        guard request.method == "GET" || request.method == "HEAD" else {
            var response = failure(HostErrors.make("method_not_allowed"))
            response.headers += Self.updatePageBaseHeaders + [("Allow", "GET, HEAD")]
            return response
        }

        let effectiveBase = originBaseOverride ?? httpsUpdateBaseURL()

        switch rawPath {
        case "/update":
            return HostResponse(
                status: 301,
                headers: Self.updatePageBaseHeaders + [
                    ("Location", "/update/"),
                    ("Content-Type", "text/html; charset=utf-8"),
                ],
                body: .bytes(Array("<a href=\"/update/\">Moved Permanently</a>.\n\n".utf8))
            )
        case "/update/", "/update/index.html":
            let build = latestPhoneUpdateBuild()
            let publicURL = effectiveBase.map { $0 + "/update/" } ?? ""
            let html = Self.renderUpdatePageHTML(build: build?.descriptor, publicURL: publicURL)
            return HostResponse(
                status: 200,
                headers: Self.updatePageBaseHeaders + [
                    ("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; img-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"),
                    ("X-Frame-Options", "DENY"),
                    ("Content-Type", "text/html; charset=utf-8"),
                ],
                body: .bytes(Array(html.utf8))
            )
        case "/update/manifest.plist":
            guard let build = latestPhoneUpdateBuild(), let base = effectiveBase else {
                return Self.updatePageText(404, "404 page not found")
            }
            let xml = Self.manifest(
                ipaURL: base + "/update/RemoteDebug.ipa",
                bundleID: build.descriptor.bundleId,
                version: build.descriptor.version,
                title: build.descriptor.displayName
            )
            return HostResponse(
                status: 200,
                headers: Self.updatePageBaseHeaders + [("Content-Type", "application/xml")],
                body: .bytes(Array(xml.utf8))
            )
        case "/update/RemoteDebug.ipa":
            guard let build = latestPhoneUpdateBuild() else {
                return Self.updatePageText(404, "404 page not found")
            }
            guard build.file.unchanged() else {
                return Self.updatePageText(410, "build changed")
            }
            return serveFile(
                build.file,
                request: request,
                headers: Self.updatePageBaseHeaders,
                contentType: "application/octet-stream",
                allowMultipleRanges: false
            )
        case "/update/icon.png":
            guard let icon = latestPhoneUpdateBuild()?.descriptor.icon, !icon.isEmpty else {
                return Self.updatePageText(404, "404 page not found")
            }
            return HostResponse(
                status: 200,
                headers: Self.updatePageBaseHeaders + [("Content-Type", "image/png")],
                body: .bytes(Array(icon))
            )
        default:
            return nil
        }
    }

    private static func updatePageText(_ status: Int, _ message: String) -> HostResponse {
        HostResponse(
            status: status,
            headers: updatePageBaseHeaders + [("Content-Type", "text/plain; charset=utf-8")],
            body: .bytes(Array((message + "\n").utf8))
        )
    }

    private static func escapeHTML(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&apos;"
            default: result.append(character)
            }
        }
        return result
    }

    private static func renderUpdatePageHTML(build: BuildDescriptor?, publicURL: String) -> String {
        var body = ""
        if let build {
            let hasIcon = !(build.icon ?? Data()).isEmpty
            body += "<div class=\"app\">\(hasIcon ? "<img src=\"icon.png\" alt=\"\">" : "")\n"
            body += "<div><h1>\(escapeHTML(build.displayName))</h1><div class=\"meta\">\(escapeHTML(build.version)) (\(escapeHTML(build.buildNumber))) · iOS \(escapeHTML(build.minOS)) 이상</div></div></div>\n"
            if !publicURL.isEmpty {
                let install = "itms-services://?action=download-manifest&url=" + Self.queryEscape(publicURL + "manifest.plist")
                body += "<a class=\"button\" href=\"\(escapeHTML(install))\">설치</a>"
            } else {
                body += "<p>이 Mac의 HTTPS 주소가 아직 준비되지 않았습니다. 잠시 뒤 새로고침하세요.</p>"
            }
            body += """

            <ol>
            <li>iOS 창에서 <b>설치</b>를 누릅니다. 설치하는 동안 RemoteDebug 앱이 닫힙니다.</li>
            <li>홈 화면에서 RemoteDebug를 열고 앱의 VPN을 다시 켭니다. 공식 Tailscale VPN은 꺼집니다.</li>
            <li>설정 &gt; "이 앱"에서 버전을 확인합니다.</li>
            </ol>
            <p class="note">앱이 열리지 않으면 설정 &gt; 일반 &gt; VPN 및 기기 관리에서 개발자를 신뢰하고, 설정 &gt; 개인정보 보호 및 보안 &gt; 개발자 모드를 확인하세요.</p>
            <p class="note">SHA-256 \(escapeHTML(build.ipa.sha256))</p>

            """
        } else {
            body += """
            <h1>RemoteDebug 업데이트</h1>
            <p>Mac에 게시된 RemoteDebug iPhone 빌드가 없습니다. Mac에서 RemoteDebugPhone 스킴을 빌드해 게시한 뒤 새로고침하세요.</p>

            """
        }
        return """
        <!doctype html>
        <html lang="ko"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>RemoteDebug 업데이트</title>
        <style>
        :root{color-scheme:light dark;--tint:#0a8c94}
        body{font:17px -apple-system,system-ui,sans-serif;margin:0;padding:24px 16px;max-width:520px;margin:auto}
        .app{display:flex;gap:14px;align-items:center;margin-bottom:20px}
        .app img{width:64px;height:64px;border-radius:14px}
        h1{font-size:22px;margin:0}
        .meta{color:gray;font-size:15px;margin-top:4px}
        a.button{display:block;text-align:center;background:var(--tint);color:#fff;text-decoration:none;font-weight:600;padding:14px;border-radius:12px;margin:20px 0}
        ol{padding-left:20px}li{margin:8px 0}
        .note{color:gray;font-size:14px}
        </style></head><body>
        \(body)</body></html>

        """
    }
}
