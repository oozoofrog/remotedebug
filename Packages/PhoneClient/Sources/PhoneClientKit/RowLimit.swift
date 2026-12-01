import Foundation

/// 긴 목록을 처음에는 최근 몇 개만 보이고 "더 보기"로 펼친다(파일 탭, docs/protocol-addenda.md H.4).
public enum RowLimit {
    /// 한 칸에 처음 보이는 줄 수.
    public static let standard = 8

    /// 보일 줄. 목록은 이미 최근 것부터 놓여 있다.
    public static func visible<T>(_ rows: [T], limit: Int = standard, expanded: Bool) -> [T] {
        expanded || rows.count <= limit ? rows : Array(rows.prefix(limit))
    }

    /// 접어 둔 줄 수. 다 보이면 0.
    public static func hidden(_ count: Int, limit: Int = standard, expanded: Bool) -> Int {
        expanded ? 0 : max(0, count - limit)
    }
}
