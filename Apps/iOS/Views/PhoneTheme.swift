import RDModels
import SwiftUI
import UIKit

/// 앱 아이콘과 같은 계열의 색. 라이트·다크 모드와 고대비 설정에서 모두 WCAG AA(4.5:1) 이상 대비를 지킨다.
enum PhoneTheme {
    static let tint = Color(uiColor: UIColor { traits in
        let high = traits.accessibilityContrast == .high
        if traits.userInterfaceStyle == .dark {
            return high
                ? UIColor(red: 0.34, green: 0.84, blue: 0.87, alpha: 1)
                : UIColor(red: 0.20, green: 0.74, blue: 0.77, alpha: 1)
        }
        return high
            ? UIColor(red: 0.01, green: 0.36, blue: 0.39, alpha: 1)
            : UIColor(red: 0.02, green: 0.44, blue: 0.47, alpha: 1)
    })

    /// 흰 글자를 올리는 캡슐·단추 바탕색(라이트·다크 모두 5.1:1 이상 대비).
    static let pillFill = Color(uiColor: UIColor { traits in
        let high = traits.accessibilityContrast == .high
        if traits.userInterfaceStyle == .dark {
            return high
                ? UIColor(red: 0.02, green: 0.40, blue: 0.43, alpha: 1)
                : UIColor(red: 0.04, green: 0.47, blue: 0.50, alpha: 1)
        }
        return high
            ? UIColor(red: 0.01, green: 0.36, blue: 0.39, alpha: 1)
            : UIColor(red: 0.02, green: 0.44, blue: 0.47, alpha: 1)
    })

    /// 검토 `보류` 배지 색(노란색은 흰 바탕에서 1.51:1로 흐려 고대비 호박색을 쓴다).
    static let heldBadge = Color(uiColor: UIColor { traits in
        let high = traits.accessibilityContrast == .high
        if traits.userInterfaceStyle == .dark {
            return high
                ? UIColor(red: 1.0, green: 0.88, blue: 0.36, alpha: 1)
                : UIColor(red: 1.0, green: 0.82, blue: 0.20, alpha: 1)
        }
        return high
            ? UIColor(red: 0.40, green: 0.25, blue: 0.0, alpha: 1)
            : UIColor(red: 0.49, green: 0.30, blue: 0.0, alpha: 1)
    })
}

/// 본문에 넣는 미디어의 높이. 넓은 화면(`horizontalSizeClass == .regular`, iPad)에서는 더 크게 보인다.
enum MediaHeight {
    case video, image, document

    /// 넓은 화면에서 쓰는 높이(pt).
    var regular: CGFloat {
        switch self {
        case .video: 440
        case .image: 480
        case .document: 560
        }
    }

    /// 좁은 화면(iPhone, iPad Slide Over)이면 `compact`를 그대로 쓴다.
    func value(compact: CGFloat, regular: CGFloat? = nil, for sizeClass: UserInterfaceSizeClass?) -> CGFloat {
        sizeClass == .regular ? (regular ?? self.regular) : compact
    }
}

/// 현재 실행 기기(iPad·iPhone)에 맞춘 문구 도우미.
@MainActor
enum DeviceCopy {
    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    static var deviceLabel: String { isPad ? "iPad" : "iPhone" }

    static func filesLocation(name: String) -> String {
        isPad
            ? String(localized: "나의 iPad › RemoteDebug › \(name)")
            : String(localized: "나의 iPhone › RemoteDebug › \(name)")
    }

    static var settingsLookupLabel: String {
        isPad
            ? String(localized: "iPad 설정에서 기록 찾기")
            : String(localized: "iPhone 설정에서 기록 찾기")
    }
}

/// iPad 넓은 화면(`.regular`)에서 단일 열 `List`·`ScrollView`가 1000pt 넘게 늘어나지 않도록 좌우 여백을 맞춘다.
struct ReadableListMargins: ViewModifier {
    var maxWidth: CGFloat = 760
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var width: CGFloat = 0

    private var margin: CGFloat {
        guard sizeClass == .regular, width > maxWidth + 40 else { return 0 }
        return max(20, ((width - maxWidth) / 2).rounded(.down))
    }

    func body(content: Content) -> some View {
        content
            .safeAreaPadding(.horizontal, margin)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                if abs(newWidth - width) > 1 {
                    width = newWidth
                }
            }
    }
}

extension View {
    func readableListMargins(maxWidth: CGFloat = 760) -> some View {
        modifier(ReadableListMargins(maxWidth: maxWidth))
    }

    @ViewBuilder
    func hideSystemStatusBar() -> some View {
        if #available(iOS 27.0, *) {
            toolbarVisibility(.hidden, for: .statusBar)
        } else {
            statusBarHidden()
        }
    }
}

/// 어느 탭에서든 공통 설정 시트를 여는 Equatable 액션 래퍼.
struct OpenSettingsAction: Equatable {
    let token: ObjectIdentifier
    let perform: @MainActor () -> Void

    @MainActor func callAsFunction() { perform() }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.token == rhs.token }
}

extension EnvironmentValues {
    /// 어느 탭에서든 공통 설정 시트를 여는 동작.
    @Entry var openSettingsAction: OpenSettingsAction? = nil
}

/// 이름 첫 글자를 넣은 앱 타일. 색은 번들 ID에서 정해져 같은 앱은 늘 같은 색이다.
struct PhoneAppTile: View {
    let name: String
    let seed: String
    var size: CGFloat = 48

    private var hue: Double {
        Double(seed.unicodeScalars.reduce(UInt32(7)) { ($0 &* 31) &+ $1.value } % 360) / 360
    }

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(LinearGradient(colors: [Color(hue: hue, saturation: 0.55, brightness: 0.92),
                                          Color(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: 0.75, brightness: 0.62)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                Text(String(name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.44, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Mac이 빌드 정보에 담아 보낸 앱 아이콘. 없거나 읽지 못하면 색 타일을 보여 준다.
struct PhoneBuildIcon: View {
    let build: BuildDescriptor
    var size: CGFloat = 48

    var body: some View {
        if let image = Self.image(for: build) {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
                .accessibilityHidden(true)
        } else {
            PhoneAppTile(name: build.displayName, seed: build.bundleId, size: size)
        }
    }

    /// 화면은 설치 진행을 1초마다 다시 그리므로 아이콘 내용(해시)별로 한 번만 디코딩한다.
    /// 늦게 받은 아이콘도 바로 보이고, 아이콘이 같은 빌드끼리는 그림 하나를 함께 쓴다.
    @MainActor private static let cache = NSCache<NSString, UIImage>()

    @MainActor private static func image(for build: BuildDescriptor) -> UIImage? {
        guard let data = build.icon else { return nil }
        let key = (build.iconHash ?? "\(build.id):\(data.count)") as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let image = UIImage(data: data) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}
