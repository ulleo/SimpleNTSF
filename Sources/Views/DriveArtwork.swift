import SwiftUI

/// A small drive drawn at display scale. The front indicator mirrors the text status.
struct DriveArtwork: View {
    let active: Bool

    var body: some View {
        ZStack {
            Ellipse().fill(Color.black.opacity(0.22))
                .frame(width: 106, height: 9)
                .blur(radius: 4)
                .offset(y: 39)
            Canvas { context, _ in
                let face = Path { p in
                    p.move(to: CGPoint(x: 5, y: 63))
                    p.addLine(to: CGPoint(x: 17, y: 17))
                    p.addQuadCurve(to: CGPoint(x: 28, y: 9), control: CGPoint(x: 19, y: 9))
                    p.addLine(to: CGPoint(x: 100, y: 9))
                    p.addQuadCurve(to: CGPoint(x: 111, y: 17), control: CGPoint(x: 109, y: 9))
                    p.addLine(to: CGPoint(x: 123, y: 63))
                    p.addQuadCurve(to: CGPoint(x: 114, y: 75), control: CGPoint(x: 126, y: 75))
                    p.addLine(to: CGPoint(x: 14, y: 75))
                    p.addQuadCurve(to: CGPoint(x: 5, y: 63), control: CGPoint(x: 2, y: 75))
                    p.closeSubpath()
                }
                let body = Path(roundedRect: CGRect(x: 4.5, y: 56, width: 119, height: 36), cornerRadius: 11)
                let sides = Gradient(stops: [
                    .init(color: .init(white: 0.13), location: 0),
                    .init(color: .init(white: 0.35), location: 0.035),
                    .init(color: .init(white: 0.20), location: 0.10),
                    .init(color: Color(red: 0.10, green: 0.14, blue: 0.21), location: 0.84),
                    .init(color: .init(white: 0.08), location: 1)
                ])
                context.fill(body, with: .linearGradient(sides, startPoint: .init(x: 5, y: 76), endPoint: .init(x: 123, y: 76)))
                let blues = [Color(red: 0.49, green: 0.86, blue: 1), .blue, Color(red: 0.13, green: 0.32, blue: 0.85)]
                let silver = [Color(white: 0.9), Color(red: 0.65, green: 0.7, blue: 0.77), Color(white: 0.45)]
                let gradient = Gradient(colors: active ? blues : silver)
                context.fill(face.offsetBy(dx: 0, dy: 2), with: .color(active ? .indigo : .gray))
                context.fill(face, with: .linearGradient(gradient, startPoint: .init(x: 20, y: 5), endPoint: .init(x: 95, y: 83)))
                context.stroke(face, with: .color(.white.opacity(0.4)), lineWidth: 1)
                for i in 0..<7 {
                    let slot = CGRect(x: 16 + 4 * i, y: 80, width: 2, height: 6)
                    context.fill(Path(roundedRect: slot, cornerRadius: 1), with: .color(.black.opacity(0.65)))
                }
                let led = Path(roundedRect: CGRect(x: 99, y: 81, width: 11, height: 4), cornerRadius: 2)
                context.fill(led, with: .color(active ? .mint : .gray))
            }
            Image(systemName: "square.3.stack.3d")
                .font(.system(size: 31, weight: .medium))
                .foregroundColor(.white.opacity(0.86))
                .offset(y: -11)
        }
        .frame(width: 128, height: 104)
        .accessibilityHidden(true)
    }
}
