import SwiftUI

extension Color {
    static let atlas = Color(red: 0.15, green: 0.34, blue: 0.94)
    static let ink = Color(red: 0.07, green: 0.12, blue: 0.23)
    static let muted = Color(red: 0.35, green: 0.40, blue: 0.50)
    static let paper = Color(red: 0.955, green: 0.966, blue: 0.985)
}

struct RoomDrawing: View {
    var body: some View {
        Canvas { ctx, size in
            let scale = min(size.width / 340, size.height / 236)
            ctx.translateBy(x: size.width / 2, y: size.height / 2)
            ctx.scaleBy(x: scale, y: scale)
            let line = Color(red: 0.17, green: 0.36, blue: 0.85)
            let pale = Color(red: 0.86, green: 0.91, blue: 1)
            let side = Color(red: 0.66, green: 0.77, blue: 1)
            typealias V = SIMD3<Double>
            func p(_ xyz: V) -> CGPoint {
                CGPoint(x: (xyz.x - xyz.y) * 1.31, y: (xyz.x + xyz.y) * 0.64 - xyz.z * 1.38 - 26)
            }
            func stroke(_ a: V, _ b: V, _ alpha: Double = 1, dashed: Bool = false) {
                var path = Path()
                path.move(to: p(a))
                path.addLine(to: p(b))
                ctx.stroke(
                    path, with: .color(line.opacity(alpha)),
                    style: .init(lineWidth: 0.8, dash: dashed ? [4, 3] : []))
            }
            func face(_ v: [V], _ fill: Color, edge: Double = 0.9) {
                var path = Path()
                path.addLines(v.map(p))
                path.closeSubpath()
                ctx.fill(path, with: .color(fill))
                ctx.stroke(path, with: .color(line.opacity(edge)), style: .init(lineWidth: 0.95, lineJoin: .round))
            }
            func box(_ origin: V, _ size: V, _ light: Color = .white, _ dark: Color = side) {
                let a = origin
                let b = a + V(size.x, 0, 0)
                let c = a + V(0, size.y, 0)
                let d = b + c - a
                let h = V(0, 0, size.z)
                face([c, d, d + h, c + h], dark)
                face([d, b, b + h, d + h], pale)
                face([a + h, b + h, d + h, c + h], light)
            }
            for i in stride(from: -120.0, through: 240, by: 10) {
                stroke([i, -160, 0], [i, 250, 0], 0.09)
                stroke([-160, i, 0], [250, i, 0], 0.09)
            }
            box([0, 0, -3], [100, 100, 3], .white)
            box([0, 0, 0], [3, 100, 54])
            box([3, 0, 0], [97, 3, 54])
            for i in stride(from: 10.0, through: 90, by: 10) {
                stroke([i, 3, 0], [i, 100, 0], 0.16)
                stroke([3, i, 0], [100, i, 0], 0.16)
            }
            // Recessed window and wall print
            box([3, 23, 19], [1, 51, 27], .white, .white)
            for i in [24.0, 41, 58] {
                face([[4, i, 20], [4, i + 15, 20], [4, i + 15, 45], [4, i, 45]], .white)
                stroke([4, i + 3, 34], [4, i + 10, 36], 0.45)
                stroke([4, i + 5, 31], [4, i + 12, 33], 0.45)
            }
            box([3, 20, 17], [4, 58, 2])
            box([36, 3, 26], [26, 1, 19], .white, .white)
            face([[38, 4, 28], [46, 4, 39], [53, 4, 33], [57, 4, 36], [60, 4, 28]], side)
            // Rug, couch with three seat cushions and armrests
            box([22, 32, 0], [55, 42, 0.5], pale)
            box([25, 9, 1], [54, 20, 6])
            box([25, 7, 4], [54, 5, 15], pale)
            for i in [29.0, 44, 59] {
                box([i, 11, 8], [14.8, 4, 10], .white, pale)
                box([i, 15, 7], [14.8, 14, 3], .white, pale)
            }
            for x in [24.0, 74] { box([x, 10, 4], [5, 20, 10]) }
            for x in [38.0, 61] {
                for y in [44.0, 54] { box([x, y, 0], [1.5, 1.5, 7]) }
            }
            box([36, 42, 7], [29, 16, 2])
            box([40, 46, 9], [8, 6, 1], side)
            box([9, 39, 0], [8, 35, 11])
            for y in [50.0, 62] { stroke([17, y, 0], [17, y, 11]) }
            // Potted plant
            box([10, 10, 0], [8, 8, 10])
            for i in 0..<11 {
                let t = Double(i) * 2.4
                let end = V(14 + 8 * sin(t), 14 + 8 * cos(t), Double(17 + i))
                let mid = (end + V(14, 14, 9)) * 0.5 + V(0, 0, 5)
                face([[14, 14, 9], mid + V(2, 0, 0), end, mid - V(1, 1, 0)], i % 2 == 0 ? line : side)
            }
            let origin = V(86, 78, 7)
            face([origin, [7, 72, 0], [7, 16, 0], [67, 5, 0]], line.opacity(0.09), edge: 0)
            for end in [V(7, 72, 0), V(67, 5, 0)] { stroke(origin, end, 0.8, dashed: true) }
            for i in stride(from: 4.0, through: 98, by: 6) {
                for j in stride(from: 4.0, through: 50, by: 6) where i < 32 || j < 14 {
                    let xy = p([i, 3, j])
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: xy.x - 0.7, y: xy.y - 0.7, width: 1.4, height: 1.4)),
                        with: .color(line.opacity(0.55)))
                }
            }
            for r in [13.0, 8, 5] {
                let point = p(origin)
                ctx.fill(
                    Path(ellipseIn: CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r)),
                    with: .color(r == 13 ? line.opacity(0.2) : (r == 8 ? .white : .atlas)))
            }
            stroke([0, 110, 0], [100, 110, 0], 0.65)
            for x in [0.0, 100] { stroke([x, 107, 0], [x, 113, 0]) }
            stroke([110, 0, 0], [110, 100, 0], 0.65)
            for y in [0.0, 100] { stroke([107, y, 0], [113, y, 0]) }
        }
        .accessibilityHidden(true)
    }
}
