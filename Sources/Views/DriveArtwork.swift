import CoreImage
import SwiftUI

/// A small drive drawn at display scale. The front indicator mirrors the text status.
struct DriveArtwork: View {
    let active: Bool

    private static let markRect = CGRect(x: 29, y: 22, width: 70, height: 40)

    // Rasterize once so the grain stays fixed when the volume state changes.
    private static let textures: (grain: CGImage?, mark: CGImage?) = {
        let renderer = CIContext(options: [.useSoftwareRenderer: true])
        let noise = CIFilter(name: "CIRandomGenerator")?.outputImage?
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        let grain = noise.flatMap { renderer.createCGImage($0, from: CGRect(x: 0, y: 0, width: 240, height: 132)) }

        // The icon's white and mint strokes have high green values, unlike the dark tile.
        guard let icon = NSImage(named: "AppIcon")?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return (grain, nil)
        }
        let source = CIImage(cgImage: icon)
        let alpha = source.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 1.3, z: 0, w: -0.055)
        ])
        // The sides (17,17)–(5,63) and (111,17)–(123,63) converge at (64,-163).
        // Narrow the far edge so the mark converges at that same point.
        let w = source.extent.width
        let h = w * markRect.height / markRect.width
        let inset = w * 0.5 * markRect.height / (markRect.maxY + 163)
        let projected = alpha.applyingFilter("CIPerspectiveTransform", parameters: [
            "inputTopLeft": CIVector(x: inset, y: h), "inputTopRight": CIVector(x: w - inset, y: h),
            "inputBottomLeft": CIVector(x: 0, y: 0), "inputBottomRight": CIVector(x: w, y: 0)
        ])
        return (grain, renderer.createCGImage(projected, from: CGRect(x: 0, y: 0, width: w, height: h)))
    }()

    private func drawMark(_ mark: CGImage, finish: GraphicsContext.Shading, in context: inout GraphicsContext) {
        var stencil = context.resolve(Image(decorative: mark, scale: 1).renderingMode(.template))
        let rect = Self.markRect
        func layer(_ shading: GraphicsContext.Shading, dx: CGFloat = 0, dy: CGFloat = 0) {
            stencil.shading = shading
            context.draw(stencil, in: rect.offsetBy(dx: dx, dy: dy))
        }
        // Light catches the lower lip of a recess, with a fine shadow above it.
        layer(.color(.white.opacity(0.42)), dx: 0.24, dy: 0.55)
        layer(.color(.black.opacity(0.28)), dx: -0.24, dy: -0.72)
        layer(finish)
        let tint = Gradient(colors: [.black.opacity(0.15), .black.opacity(0.055), .black.opacity(0.19)])
        layer(.linearGradient(tint, startPoint: .init(x: 48, y: 27), endPoint: .init(x: 79, y: 52)))
    }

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
                let rim = active ? Color(red: 0.12, green: 0.34, blue: 0.69)
                                 : Color(red: 0.47, green: 0.51, blue: 0.57)
                let finish = Gradient(colors: active
                    ? [Color(red: 0.52, green: 0.83, blue: 1), Color(red: 0.23, green: 0.55, blue: 0.89), rim]
                    : [Color(white: 0.94), Color(red: 0.73, green: 0.77, blue: 0.82), rim])
                context.fill(face.offsetBy(dx: 0, dy: 2), with: .color(rim))
                let surfaceColor = GraphicsContext.Shading.linearGradient(finish, startPoint: .init(x: 25, y: 4),
                                                                         endPoint: .init(x: 83, y: 92))
                context.fill(face, with: surfaceColor)
                let highlight = Gradient(colors: [.white.opacity(0.75), .white.opacity(0.2), .white.opacity(0.5)])
                context.stroke(face, with: .linearGradient(highlight, startPoint: .init(x: 64, y: 9),
                                                          endPoint: .init(x: 64, y: 75)), lineWidth: 0.8)
                if let grain = Self.textures.grain {
                    var surface = context
                    surface.clip(to: face)
                    surface.opacity = 0.13
                    surface.blendMode = .softLight
                    surface.draw(Image(decorative: grain, scale: 2), in: face.boundingRect)
                }
                if let mark = Self.textures.mark {
                    drawMark(mark, finish: surfaceColor, in: &context)
                }
                for i in 0..<7 {
                    let slot = CGRect(x: 16 + 4 * i, y: 80, width: 2, height: 6)
                    context.fill(Path(roundedRect: slot, cornerRadius: 1), with: .color(.black.opacity(0.65)))
                }
                let led = Path(roundedRect: CGRect(x: 99, y: 81, width: 11, height: 4), cornerRadius: 2)
                context.fill(led, with: .color(active ? .mint : .gray))
            }
        }
        .frame(width: 128, height: 104)
        .accessibilityHidden(true)
    }
}
