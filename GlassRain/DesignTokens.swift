import SwiftUI

/// GlassRain共通のデザイントークンと浮遊部品。
/// 水面が主役のため、素材（ガラス）は浮遊する操作部品だけに使う。
enum GlassRainDesign {
    /// 水面のきらめきに合わせた青緑。選択状態と強調だけに使う
    static let accent = Color(red: 0.55, green: 0.90, blue: 0.88)
    /// シートの地色（深海の色）。全シートで統一する
    static let sheetBackground = Color(red: 0.04, green: 0.07, blue: 0.10)
    static let panelRadius: CGFloat = 26
    static let spring = Animation.spring(response: 0.35, dampingFraction: 1.0)
}

/// 押下で少し縮むボタン。タッチダウンの瞬間に反応させる。
struct PressableButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(reduceMotion ? nil : GlassRainDesign.spring,
                       value: configuration.isPressed)
    }
}

/// 旧名。考察シート側の呼び出しをそのまま使うための別名
typealias PressScaleButtonStyle = PressableButtonStyle

/// 水面の上に浮く素材パネル。上辺だけ少し明るい縁でガラスの厚みを出す。
struct FloatingPanelModifier: ViewModifier {
    var radius: CGFloat = GlassRainDesign.panelRadius

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(.ultraThinMaterial, in: shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.30), .white.opacity(0.07)],
                        startPoint: .top, endPoint: .bottom),
                    lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.28), radius: 24, y: 10)
    }
}

/// 選択状態を持つカプセルチップの地。
struct GlassChipModifier: ViewModifier {
    var isOn: Bool
    var accent: Color = GlassRainDesign.accent

    func body(content: Content) -> some View {
        content
            .background(isOn ? accent.opacity(0.32) : .white.opacity(0.10), in: Capsule())
            .overlay(
                Capsule().strokeBorder(isOn ? accent.opacity(0.55) : .white.opacity(0.08),
                                       lineWidth: 1)
            )
    }
}

/// シート内の見出し。説明文の代わりに短いラベルだけ置く。
struct SheetSectionTitle: View {
    var title: String

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

/// 空状態・未接続・見つからないときの表示。アイコン＋短い一文だけ。
struct EmptyStateView: View {
    var systemImage: String
    var message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.white.opacity(0.35))
                .accessibilityHidden(true)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 12)
    }
}

extension View {
    func floatingPanel(radius: CGFloat = GlassRainDesign.panelRadius) -> some View {
        modifier(FloatingPanelModifier(radius: radius))
    }

    func glassChip(isOn: Bool, accent: Color = GlassRainDesign.accent) -> some View {
        modifier(GlassChipModifier(isOn: isOn, accent: accent))
    }
}
