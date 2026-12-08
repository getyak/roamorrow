import SwiftUI

/// The paper-cut traveler shared by the walk map and Live Activity.
struct WalkCompanionMark: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            paperPiece(.boots, fill: Color(red: 0.10, green: 0.19, blue: 0.15))
            paperPiece(.cloak, fill: Color(red: 0.17, green: 0.31, blue: 0.25))
            if size >= 24 {
                PaperTravelerPiece.cloakFold
                    .fill(Color(red: 0.11, green: 0.24, blue: 0.20))
            }
            PaperTravelerPiece.strap
                .stroke(Color(red: 0.94, green: 0.70, blue: 0.35),
                        style: StrokeStyle(lineWidth: size * 0.054, lineCap: .round))
            PaperTravelerPiece.satchel
                .fill(Color(red: 0.95, green: 0.69, blue: 0.33))
            if size >= 24 {
                PaperTravelerPiece.satchelFlap
                    .stroke(Color(red: 0.43, green: 0.28, blue: 0.13),
                            style: StrokeStyle(lineWidth: size * 0.025, lineCap: .round))
            }
            paperPiece(.hat, fill: Color(red: 0.22, green: 0.32, blue: 0.25))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func paperPiece(_ piece: PaperTravelerPiece, fill: Color) -> some View {
        piece.fill(fill)
            .overlay {
                piece.stroke(Color(red: 0.99, green: 0.89, blue: 0.71),
                             style: StrokeStyle(lineWidth: max(0.75, size * 0.035), lineJoin: .round))
            }
    }
}

private enum PaperTravelerPiece: Shape {
    case boots, cloak, cloakFold, strap, satchel, satchelFlap, hat

    func path(in rect: CGRect) -> Path {
        let piece = Path { path in
            switch self {
            case .boots:
                path.move(to: CGPoint(x: 12.6, y: 32.1))
                path.addQuadCurve(to: CGPoint(x: 10.4, y: 36.0), control: CGPoint(x: 10.1, y: 34.4))
                path.addQuadCurve(to: CGPoint(x: 17.3, y: 35.1), control: CGPoint(x: 11.3, y: 39.9))
                path.closeSubpath()

                path.move(to: CGPoint(x: 22.9, y: 34.3))
                path.addQuadCurve(to: CGPoint(x: 24.7, y: 38.0), control: CGPoint(x: 23.5, y: 37.8))
                path.addQuadCurve(to: CGPoint(x: 28.8, y: 35.3), control: CGPoint(x: 28.5, y: 39.3))
                path.addLine(to: CGPoint(x: 27.9, y: 33.2))
                path.closeSubpath()
            case .cloak:
                path.move(to: CGPoint(x: 23.8, y: 11.4))
                path.addCurve(to: CGPoint(x: 31.0, y: 20.6),
                              control1: CGPoint(x: 27.2, y: 12.6), control2: CGPoint(x: 29.4, y: 15.7))
                path.addCurve(to: CGPoint(x: 31.9, y: 29.0),
                              control1: CGPoint(x: 34.3, y: 26.9), control2: CGPoint(x: 34.7, y: 30.0))
                path.addQuadCurve(to: CGPoint(x: 32.4, y: 32.9), control: CGPoint(x: 33.1, y: 31.8))
                path.addCurve(to: CGPoint(x: 8.1, y: 31.8),
                              control1: CGPoint(x: 28.5, y: 37.3), control2: CGPoint(x: 12.6, y: 37.1))
                path.addCurve(to: CGPoint(x: 17.8, y: 13.2),
                              control1: CGPoint(x: 7.0, y: 29.0), control2: CGPoint(x: 12.6, y: 16.7))
                path.closeSubpath()
            case .cloakFold:
                path.move(to: CGPoint(x: 25.1, y: 14.0))
                path.addCurve(to: CGPoint(x: 31.4, y: 32.6),
                              control1: CGPoint(x: 29.8, y: 18.5), control2: CGPoint(x: 28.7, y: 25.6))
                path.addQuadCurve(to: CGPoint(x: 23.5, y: 34.4), control: CGPoint(x: 27.8, y: 34.4))
                path.addQuadCurve(to: CGPoint(x: 25.1, y: 14.0), control: CGPoint(x: 25.8, y: 24.3))
                path.closeSubpath()
            case .strap:
                path.move(to: CGPoint(x: 25.2, y: 13.9))
                path.addQuadCurve(to: CGPoint(x: 13.0, y: 28.1), control: CGPoint(x: 19.7, y: 21.9))
            case .satchel:
                path.move(to: CGPoint(x: 10.5, y: 25.1))
                path.addQuadCurve(to: CGPoint(x: 19.2, y: 27.1), control: CGPoint(x: 14.8, y: 25.5))
                path.addQuadCurve(to: CGPoint(x: 15.9, y: 33.8), control: CGPoint(x: 18.9, y: 32.6))
                path.addQuadCurve(to: CGPoint(x: 8.1, y: 31.0), control: CGPoint(x: 9.8, y: 33.9))
                path.addQuadCurve(to: CGPoint(x: 10.5, y: 25.1), control: CGPoint(x: 8.0, y: 28.6))
                path.closeSubpath()
            case .satchelFlap:
                path.move(to: CGPoint(x: 9.9, y: 28.2))
                path.addQuadCurve(to: CGPoint(x: 17.3, y: 29.9), control: CGPoint(x: 13.1, y: 30.8))
            case .hat:
                path.move(to: CGPoint(x: 7.0, y: 13.8))
                path.addQuadCurve(to: CGPoint(x: 12.0, y: 9.6), control: CGPoint(x: 7.3, y: 12.0))
                path.addCurve(to: CGPoint(x: 23.4, y: 5.9),
                              control1: CGPoint(x: 15.4, y: 3.7), control2: CGPoint(x: 19.6, y: 3.3))
                path.addCurve(to: CGPoint(x: 33.2, y: 8.5),
                              control1: CGPoint(x: 26.2, y: 7.7), control2: CGPoint(x: 30.8, y: 7.2))
                path.addCurve(to: CGPoint(x: 26.8, y: 14.4),
                              control1: CGPoint(x: 38.0, y: 10.8), control2: CGPoint(x: 30.6, y: 13.3))
                path.addCurve(to: CGPoint(x: 7.0, y: 13.8),
                              control1: CGPoint(x: 19.6, y: 16.4), control2: CGPoint(x: 6.0, y: 17.4))
                path.closeSubpath()
            }
        }
        return piece
            .applying(CGAffineTransform(scaleX: rect.width / 40, y: rect.height / 40))
            .offsetBy(dx: rect.minX, dy: rect.minY)
    }
}
