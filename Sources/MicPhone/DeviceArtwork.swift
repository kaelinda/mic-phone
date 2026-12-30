import SwiftUI

struct DeviceArtwork: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let scale = min(1, size.width / 335, size.height / 178)
            ribbon
                .opacity(active ? 0.80 : 0.52)
            phone
                .rotationEffect(.degrees(9))
                .scaleEffect(scale)
                .position(x: size.width * 0.66, y: size.height * 0.5)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: active)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var ribbon: some View {
        let tint = scheme == .dark ? Color(red: 1, green: 0.45, blue: 0.24) : Color(red: 0.93, green: 0.31, blue: 0.12)
        return Canvas { context, size in
            context.scaleBy(x: size.width / 370, y: size.height / 184)
            for index in 0...20 {
                let i = CGFloat(index)
                var curve = Path()
                curve.move(to: CGPoint(x: 0, y: 103 + i))
                curve.addCurve(to: CGPoint(x: 156, y: 92 + i * 2),
                               control1: CGPoint(x: 65, y: 116 - i * 3),
                               control2: CGPoint(x: 104, y: 187 - i * 4))
                curve.addCurve(to: CGPoint(x: 315, y: 90 - i * 2),
                               control1: CGPoint(x: 208, y: i * 8 - 3),
                               control2: CGPoint(x: 240, y: 6 + i * 6))
                curve.addCurve(to: CGPoint(x: 470, y: 88),
                               control1: CGPoint(x: 390, y: 174 - i * 10),
                               control2: CGPoint(x: 410, y: 113 + i * 2))
                context.stroke(curve, with: .color(tint), lineWidth: 0.72)
            }
        }
        .mask(LinearGradient(colors: [.clear, .black, .black], startPoint: .leading, endPoint: .trailing))
    }

    private var phone: some View {
        let shell = RoundedRectangle(cornerRadius: 17, style: .circular)
        return ZStack {
            shell.fill(Color(red: 0.64, green: 0.55, blue: 0.47))
                .offset(x: 1, y: 2.5)
            shell.fill(LinearGradient(colors: [
                Color(red: 0.94, green: 0.87, blue: 0.81), .brown, .white,
                Color(red: 0.82, green: 0.73, blue: 0.64), .gray,
                Color(red: 1, green: 0.86, blue: 0.76), .brown, .white
            ], startPoint: .topLeading, endPoint: .bottomTrailing))
            shell.stroke(.black.opacity(0.55), lineWidth: 0.7)
            RoundedRectangle(cornerRadius: 16, style: .circular)
                .fill(Color(white: 0.07)).padding(1)
            wallpaper
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .circular))
                .padding(4)
            Capsule().fill(Color(white: 0.07)).frame(width: 22, height: 6)
                .offset(y: -63)
            HStack(spacing: 3.2) {
                ForEach([10, 22, 30, 20, 9], id: \.self) { height in
                    Capsule().fill(.white).frame(width: 3.3, height: CGFloat(height))
                }
            }
            .scaleEffect(active && !reduceMotion ? 1.12 : 1)
            .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
        }
        .frame(width: 75, height: 149)
        .compositingGroup()
        .shadow(color: .black.opacity(0.14), radius: 3, x: 2, y: 5)
        .shadow(color: .brown.opacity(0.27), radius: 10, x: 8, y: 12)
    }

    private var wallpaper: some View {
        let tangerine = Color(red: 1, green: 0.38, blue: 0.13)
        return ZStack {
            LinearGradient(colors: [Color(red: 1, green: 0.85, blue: 0.61), tangerine,
                                    Color(red: 0.71, green: 0.12, blue: 0.04),
                                    Color(red: 0.49, green: 0.08, blue: 0.14)],
                           startPoint: .top, endPoint: .bottomTrailing)
            Path { path in
                path.move(to: .zero)
                path.addLine(to: CGPoint(x: 46, y: 0))
                path.addCurve(to: CGPoint(x: 0, y: 73),
                              control1: CGPoint(x: 73, y: 64), control2: CGPoint(x: 42, y: 78))
                path.closeSubpath()
            }
            .fill(LinearGradient(colors: [Color(red: 1, green: 0.66, blue: 0.32),
                                          Color(red: 1, green: 0.84, blue: 0.66),
                                          Color(red: 1, green: 0.45, blue: 0.31), .red],
                                 startPoint: UnitPoint(x: 0.24, y: 0), endPoint: UnitPoint(x: 0.75, y: 0.52)))
            Path { path in
                path.move(to: CGPoint(x: 14, y: 141))
                path.addCurve(to: CGPoint(x: 67, y: 66),
                              control1: CGPoint(x: 16, y: 107), control2: CGPoint(x: 38, y: 84))
                path.addLine(to: CGPoint(x: 67, y: 141))
                path.closeSubpath()
            }
            .fill(LinearGradient(colors: [Color(red: 1, green: 0.79, blue: 0.58), tangerine,
                                          Color(red: 0.77, green: 0.17, blue: 0.18)],
                                 startPoint: UnitPoint(x: 0.4, y: 0.55), endPoint: UnitPoint(x: 0.9, y: 1.12)))
            .stroke(Color(red: 1, green: 0.88, blue: 0.66), lineWidth: 0.75)
        }
    }
}
