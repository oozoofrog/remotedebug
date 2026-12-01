import Darwin
import Foundation

/// Mac·iPhone의 로컬 HTML·정적 웹 번들(`rd-bundle://`)과 외부 `reviewUrl` 웹 보기에서 공유하는 격리 정책.
/// 외부 HTTPS CDN은 허용하되, 비영구 저장소를 쓰고 루프백·사설망·Tailscale·비암호화 스킴 접근은 차단한다.
public enum ReviewWebIsolation {
    public static let bundleScheme = "rd-bundle"
    public static let bundleHost = "bundle"
    public static let cspHeader = "base-uri 'self'; form-action 'none'; object-src 'none'; frame-ancestors 'none'"

    /// 호스트가 루프백, 사설망, 링크-로컬, mDNS(`.local`), Tailscale(`*.ts.net`, CGNAT, ULA) 또는 추가 차단 목록에 해당하는지 확인한다.
    public static func isBlockedHost(_ rawHost: String, extraBlockedHosts: [String] = []) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.isEmpty { return true }

        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || host.hasSuffix(".ts.net") {
            return true
        }
        for extra in extraBlockedHosts {
            var normalized = extra.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while normalized.hasSuffix(".") { normalized.removeLast() }
            if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
                normalized = String(normalized.dropFirst().dropLast())
            }
            if !normalized.isEmpty && (host == normalized || host.hasSuffix("." + normalized)) {
                return true
            }
        }

        if let ipv4 = parseIPv4(host) {
            return isBlockedIPv4(ipv4)
        }
        if let ipv6 = parseIPv6(host) {
            return isBlockedIPv6(ipv6)
        }
        return false
    }

    /// 외부 웹 보기(`reviewUrl` 또는 클릭 탐색)에서 허용할 안전한 HTTPS 주소인지 검사한다.
    public static func isAllowedExternalNavigation(_ url: URL, extraBlockedHosts: [String] = []) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host,
              !isBlockedHost(host, extraBlockedHosts: extraBlockedHosts) else {
            return false
        }
        return true
    }

    /// `WKContentRuleListStore`용 차단 규칙 JSON. 커스텀 스킴 최상위 프레임에서도 subresource까지 차단되도록 순수 `url-filter`만 사용한다.
    /// 주의: WebKit Content Blocker는 DNS 해석 이전의 URL 문자열만 검사하므로, 외부 도메인 DNS 리바인딩 방어는
    /// 비영구 저장소, Mac 호스트의 `Origin` 검증 및 TLS 인증서 검증과 함께 동작한다.
    public static func contentRuleListJSON(extraBlockedHosts: [String] = []) -> String {
        let userinfo = "([^/?#]*@)?"
        var patterns: [String] = [
            "^http://",
            "^ws://",
            "^ftp://",
            "^file://"
        ]

        func appendHostRules(_ hostPattern: String) {
            for scheme in ["https", "wss"] {
                patterns.append("^\(scheme)://\(userinfo)\(hostPattern)$")
                patterns.append("^\(scheme)://\(userinfo)\(hostPattern)[.:/?#]")
            }
        }

        func appendPrefixRules(_ prefixPattern: String) {
            for scheme in ["https", "wss"] {
                patterns.append("^\(scheme)://\(userinfo)\(prefixPattern)")
            }
        }

        appendHostRules("localhost")
        appendHostRules("[^/?#]+\\.localhost")
        appendHostRules("0\\.0\\.0\\.0")
        appendHostRules("0[xX][0-9a-fA-F]+")
        appendHostRules("[0-9]+")
        appendHostRules("[^/?#]+\\.local")
        appendHostRules("[^/?#]+\\.ts\\.net")

        appendPrefixRules("0[0-7]+\\.")
        appendPrefixRules("127\\.")
        appendPrefixRules("10\\.")
        appendPrefixRules("169\\.254\\.")
        appendPrefixRules("192\\.168\\.")
        appendPrefixRules("172\\.1[6-9]\\.")
        appendPrefixRules("172\\.2[0-9]\\.")
        appendPrefixRules("172\\.3[0-1]\\.")
        appendPrefixRules("100\\.6[4-9]\\.")
        appendPrefixRules("100\\.[7-9][0-9]\\.")
        appendPrefixRules("100\\.1[0-1][0-9]\\.")
        appendPrefixRules("100\\.12[0-7]\\.")

        // IPv6 루프백, 미지정(::), IPv4-매핑(::ffff:), 링크-로컬(fe80::), ULA/Tailscale(fc00::/7)
        appendPrefixRules("\\[::\\]")
        appendPrefixRules("\\[::1\\]")
        appendPrefixRules("\\[0+:")
        appendPrefixRules("\\[::[fF][fF][fF][fF]:")
        appendPrefixRules("\\[[fF][cCdD][0-9a-fA-F][0-9a-fA-F]:")
        appendPrefixRules("\\[[fF][eE][89aAbB][0-9a-fA-F]:")

        for extra in extraBlockedHosts {
            var normalized = extra.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while normalized.hasSuffix(".") { normalized.removeLast() }
            if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
                normalized = String(normalized.dropFirst().dropLast())
            }
            guard !normalized.isEmpty else { continue }
            let escaped = regexEscapeASCII(normalized)
            appendHostRules(escaped)
            appendHostRules("\\[\(escaped)\\]")
        }

        let rules: [[String: Any]] = patterns.map { pattern in
            [
                "trigger": ["url-filter": pattern],
                "action": ["type": "block"]
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return json
    }

    /// 번들 내부 리소스 제공용 MIME 타입.
    public static func mimeType(forPathExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": "text/html; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "json", "map": "application/json; charset=utf-8"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        case "avif": "image/avif"
        case "gif": "image/gif"
        case "ico": "image/x-icon"
        case "woff2": "font/woff2"
        case "woff": "font/woff"
        case "ttf": "font/ttf"
        case "otf": "font/otf"
        case "wasm": "application/wasm"
        case "mp4": "video/mp4"
        case "m4v": "video/x-m4v"
        case "mov": "video/quicktime"
        case "webm": "video/webm"
        case "mp3": "audio/mpeg"
        case "m4a": "audio/mp4"
        case "wav": "audio/wav"
        case "aac": "audio/aac"
        case "vtt": "text/vtt; charset=utf-8"
        case "pdf": "application/pdf"
        case "txt", "md", "markdown", "log", "csv", "yaml", "yml", "xml": "text/plain; charset=utf-8"
        default: "application/octet-stream"
        }
    }

    private static func regexEscapeASCII(_ value: String) -> String {
        let meta = Set("\\.^$*+?()[]{}|")
        var out = ""
        for ch in value {
            if meta.contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    private static func parseIPv4(_ host: String) -> UInt32? {
        var addr = in_addr()
        guard host.withCString({ inet_aton($0, &addr) }) != 0 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    private static func isBlockedIPv4(_ ip: UInt32) -> Bool {
        let b0 = (ip >> 24) & 0xFF
        let b1 = (ip >> 16) & 0xFF
        if b0 == 0 || b0 == 10 || b0 == 127 { return true }
        if b0 == 100 && (64...127).contains(b1) { return true }
        if b0 == 169 && b1 == 254 { return true }
        if b0 == 172 && (16...31).contains(b1) { return true }
        if b0 == 192 && b1 == 168 { return true }
        return false
    }

    private static func parseIPv6(_ host: String) -> in6_addr? {
        let clean = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        var addr = in6_addr()
        guard clean.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else { return nil }
        return addr
    }

    private static func isBlockedIPv6(_ addr: in6_addr) -> Bool {
        var copy = addr
        let bytes = withUnsafeBytes(of: &copy) { Array($0) }
        guard bytes.count == 16 else { return true }
        let isAllZero = bytes.allSatisfy { $0 == 0 }
        let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
        if isAllZero || isLoopback { return true }
        if (bytes[0] & 0xFE) == 0xFC { return true } // fc00::/7 (Tailscale fd7a:: 포함)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true } // fe80::/10
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            let v4 = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return isBlockedIPv4(v4)
        }
        return false
    }
}
