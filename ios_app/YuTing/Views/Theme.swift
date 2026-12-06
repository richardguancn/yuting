import SwiftUI

enum BrandPalette {
    /// 小丑鱼珊瑚橙主强调色
    static let clownfishOrange = Color(red: 0.91, green: 0.42, blue: 0.20)
    /// 深海青辅色
    static let oceanTeal = Color(red: 0.08, green: 0.36, blue: 0.49)
    static let cardRadius: CGFloat = 14
    static let coverRadius: CGFloat = 10
    static let pagePadding: CGFloat = 20
}

struct PressScaleButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1.0)
            .animation(.spring(response: 0.24, dampingFraction: 0.72), value: configuration.isPressed)
    }
}
