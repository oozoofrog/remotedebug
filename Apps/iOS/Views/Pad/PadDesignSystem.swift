import SwiftUI

/// iPad 전용 화면의 여백·카드·모서리 둥글기 기준값.
enum PadLayout {
    static let canvasPadding: CGFloat = 20
    static let cardPadding: CGFloat = 16
    static let cardRadius: CGFloat = 16
    static let cardSpacing: CGFloat = 16
    static let dockMaxWidth: CGFloat = 960
}

/// iPadOS 26 캔버스 위에서 콘텐츠를 묶는 둥근 표면 카드.
struct PadSurfaceCard<Content: View>: View {
    var padding: CGFloat
    var cornerRadius: CGFloat
    var accentBorder: Color?
    var borderWidth: CGFloat
    var tintFill: Color?
    @ViewBuilder var content: Content

    @Environment(\.colorSchemeContrast) private var contrast

    init(
        padding: CGFloat = PadLayout.cardPadding,
        cornerRadius: CGFloat = PadLayout.cardRadius,
        accentBorder: Color? = nil,
        borderWidth: CGFloat = 2,
        tintFill: Color? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.accentBorder = accentBorder
        self.borderWidth = borderWidth
        self.tintFill = tintFill
        self.content = content()
    }

    private var strokeColor: Color {
        if let accentBorder { return accentBorder }
        return Color.primary.opacity(contrast == .increased ? 0.24 : 0.08)
    }

    private var strokeWidth: CGFloat {
        if accentBorder != nil {
            return contrast == .increased ? max(borderWidth, 2.5) : borderWidth
        }
        return 1
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .padding(padding)
            .background {
                ZStack {
                    Color(uiColor: .secondarySystemGroupedBackground)
                    if let tintFill { tintFill }
                }
                .clipShape(shape)
            }
            .overlay(shape.strokeBorder(strokeColor, lineWidth: strokeWidth))
    }
}

/// iPad 섹션 제목 줄. 선택적으로 개수 배지와 우측 보조 조작을 둔다.
struct PadSectionHeader<Trailing: View>: View {
    let title: LocalizedStringKey
    var count: Int?
    @ViewBuilder var trailing: Trailing

    init(_ title: LocalizedStringKey, count: Int? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.count = count
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.title3.weight(.semibold))
            if let count {
                Text(verbatim: String(count))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

extension PadSectionHeader where Trailing == EmptyView {
    init(_ title: LocalizedStringKey, count: Int? = nil) {
        self.init(title, count: count) { EmptyView() }
    }
}

/// 색상과 아이콘·글자를 함께 쓰는 iPad 상태 배지.
struct PadStatusPill: View {
    private enum TitleSource {
        case localized(LocalizedStringKey)
        case verbatim(String)
    }

    private let title: TitleSource
    let systemImage: String
    let color: Color
    var foreground: Color?
    var prominent: Bool

    @Environment(\.colorSchemeContrast) private var contrast

    init(_ title: LocalizedStringKey, systemImage: String, color: Color, foreground: Color? = nil, prominent: Bool = false) {
        self.title = .localized(title)
        self.systemImage = systemImage
        self.color = color
        self.foreground = foreground
        self.prominent = prominent
    }

    init(text: String, systemImage: String, color: Color, foreground: Color? = nil, prominent: Bool = false) {
        self.title = .verbatim(text)
        self.systemImage = systemImage
        self.color = color
        self.foreground = foreground
        self.prominent = prominent
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .accessibilityHidden(true)
            switch title {
            case .localized(let key):
                Text(key)
            case .verbatim(let text):
                Text(verbatim: text)
            }
        }
        .font(.caption.weight(.semibold))
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(prominent ? .white : (foreground ?? color))
        .background(
            prominent ? color : color.opacity(contrast == .increased ? 0.22 : 0.14),
            in: Capsule()
        )
        .overlay {
            if !prominent && contrast == .increased {
                Capsule().strokeBorder(color.opacity(0.55), lineWidth: 1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// `List`가 아닌 iPad 캔버스에 시스템 그룹 바탕색을 입힌다.
struct PadCanvasModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemGroupedBackground))
    }
}

extension View {
    func padCanvasBackground() -> some View {
        modifier(PadCanvasModifier())
    }
}
