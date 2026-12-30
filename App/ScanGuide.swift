import ARKit
import SwiftUI

// Intersect world-space grid planes with the visible depth surface. Do not span depth edges.
struct GuideDrawing {
    var captured = Path()
    var missing = Path()
    var retake = Path()
    var marks = Path()
    var unknown = Path()
    var hint = ""

    init(grid: SurfaceGrid, map: SurfaceMap, transform: CGAffineTransform, size: CGSize, front: Bool) {
        let pitch: Float = front ? 0.055 : 0.23
        let states = grid.nodes.map(map.state)
        let screen = grid.nodes.map { node in
            let uv = CGPoint(x: CGFloat(node.uv.x), y: CGFloat(node.uv.y)).applying(transform)
            return SIMD2<Float>(Float(uv.x * size.width), Float(uv.y * size.height))
        }
        let bounds = CGRect(origin: .zero, size: size)
        var counts = Array(repeating: 0, count: SurfaceState.allCases.count)
        func point(_ xy: SIMD2<Float>) -> CGPoint { CGPoint(x: CGFloat(xy.x), y: CGFloat(xy.y)) }

        func triangle(_ a: Int, _ b: Int, _ c: Int) {
            let p = grid.nodes[a]
            let q = grid.nodes[b]
            let r = grid.nodes[c]
            let near = min(p.depth, q.depth, r.depth)
            guard near > 0, max(p.depth, q.depth, r.depth) - near < 0.025 + 0.09 * near else { return }
            let s =
                states[a] == states[b] || states[a] == states[c]
                ? states[a]
                : (states[b] == states[c] ? states[b] : states[a])
            let x = p.point / pitch
            let y = q.point / pitch
            let z = r.point / pitch
            for axis in 0..<3 {
                let lo = min(x[axis], y[axis], z[axis])
                let hi = max(x[axis], y[axis], z[axis])
                // Discard nearly parallel contours and excessively dense grazing-angle lines.
                guard hi - lo > 0.018, hi - lo < 1.2 else { continue }
                let plane = lo.rounded(.down) + 1
                guard plane <= hi else { continue }
                let sa = x[axis] < plane
                let sb = y[axis] < plane
                let sc = z[axis] < plane
                func intersect(_ i: Int, _ j: Int, _ u: Float, _ v: Float) -> SIMD2<Float> {
                    screen[i] + (screen[j] - screen[i]) * ((plane - u) / (v - u))
                }
                let start = sa != sb ? intersect(a, b, x[axis], y[axis]) : intersect(a, c, x[axis], z[axis])
                let end = sb != sc ? intersect(b, c, y[axis], z[axis]) : intersect(a, c, x[axis], z[axis])
                let from = point(start)
                let to = point(end)
                if s == .captured {
                    captured.move(to: from)
                    captured.addLine(to: to)
                } else if s == .missing {
                    // Use a common dash phase across tiny triangle segments.
                    let delta = end - start
                    let axis = abs(delta.x) >= abs(delta.y) ? 0 : 1
                    let u = start[axis]
                    let v = end[axis]
                    if abs(v - u) < 0.001 { continue }
                    var t = (min(u, v) / 11).rounded(.down) * 11
                    while t < max(u, v) {
                        let a = max(t, min(u, v))
                        let b = min(t + 5, max(u, v))
                        if b > a {
                            missing.move(to: point(start + delta * ((a - u) / (v - u))))
                            missing.addLine(to: point(start + delta * ((b - u) / (v - u))))
                        }
                        t += 11
                    }
                } else {
                    retake.move(to: from)
                    retake.addLine(to: to)
                }
            }
        }

        guard grid.width > 1 && grid.height > 1 else { return }
        let strideX = max(1, Int((54 / max(1, simd_distance(screen[1], screen[0]))).rounded()))
        let strideY = max(1, Int((54 / max(1, simd_distance(screen[grid.width], screen[0]))).rounded()))
        for j in 0..<grid.height {
            for i in 0..<grid.width {
                let a = j * grid.width + i
                let pos = point(screen[a])
                guard bounds.insetBy(dx: -30, dy: -30).contains(pos) else { continue }
                if bounds.contains(pos) { counts[states[a].rawValue] += 1 }
                if i % strideX == 0 && j % strideY == 0 {
                    if states[a] == .unknown {
                        unknown.addEllipse(in: CGRect(x: pos.x - 1.35, y: pos.y - 1.35, width: 2.7, height: 2.7))
                    } else if states[a].retake {
                        marks.move(to: CGPoint(x: pos.x - 3, y: pos.y - 3))
                        marks.addLine(to: CGPoint(x: pos.x + 3, y: pos.y + 3))
                        marks.move(to: CGPoint(x: pos.x - 3, y: pos.y + 3))
                        marks.addLine(to: CGPoint(x: pos.x + 3, y: pos.y - 3))
                    }
                }
                if i + 1 < grid.width && j + 1 < grid.height {
                    let d = a + grid.width
                    triangle(a, a + 1, d)
                    triangle(a + 1, d + 1, d)
                }
            }
        }
        let total = counts.reduce(0, +)
        if let issue = SurfaceState.allCases.filter({ $0.retake }).max(by: {
            counts[$0.rawValue] < counts[$1.rawValue]
        }),
            counts[issue.rawValue] > total / 30
        {
            hint = issue.advice
        } else if counts[SurfaceState.unknown.rawValue] > total / 3 {
            hint = "灰点处深度不可靠，请靠近或换角度"
        }
    }
}

@MainActor
final class ScanGuide: ObservableObject {
    @Published private(set) var drawing: GuideDrawing?
    var viewport: CGSize = .zero
    private var map: SurfaceMap
    private var lastDraw = -1.0
    private let front: Bool
    var enabled = true { didSet { if !enabled { clear() } } }

    init(front: Bool) {
        self.front = front
        map = SurfaceMap(front: front)
    }

    func record(_ grid: SurfaceGrid, quality: PhotoQuality, motion: Float) {
        map.record(grid, quality: quality, motion: motion)
    }

    func clear() { if drawing != nil { drawing = nil } }

    func refresh(_ frame: ARFrame) {
        guard enabled, viewport.width > 0, viewport.height > 0 else { return }
        let t = frame.timestamp
        if t - lastDraw < 1.0 / 15 { return }
        var depth: CVPixelBuffer?
        var confidence: CVPixelBuffer?
        if front {
            if let raw = frame.capturedDepthData, raw.depthDataAccuracy == .absolute,
                abs(t - frame.capturedDepthDataTimestamp) <= 0.034
            {
                depth = raw.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32).depthDataMap
            }
        } else {
            depth = frame.sceneDepth?.depthMap
            confidence = frame.sceneDepth?.confidenceMap
        }
        guard let depth,
            let grid = SurfaceGrid(
                depth: depth, confidence: confidence, rgb: frame.capturedImage,
                k: frame.camera.intrinsics, pose: frame.camera.transform, targetWidth: 64)
        else {
            if t - lastDraw > 0.22 { clear() }
            return
        }
        lastDraw = t
        let transform = frame.displayTransform(for: .portrait, viewportSize: viewport)
        drawing = GuideDrawing(grid: grid, map: map, transform: transform, size: viewport, front: front)
    }

    #if targetEnvironment(simulator)
        func preview(_ grid: SurfaceGrid) {
            guard viewport.width > 0 else { return }
            drawing = GuideDrawing(grid: grid, map: map, transform: .identity, size: viewport, front: false)
        }
    #endif
}

private let scannedColor = Color(red: 0.13, green: 1, blue: 0.77)
private let retryColor = Color(red: 1, green: 0.61, blue: 0.12)

struct GuideOverlay: View {
    @ObservedObject var guide: ScanGuide
    let intensity: Int
    var body: some View {
        GeometryReader { proxy in
            Canvas { context, size in
                guard let lines = guide.drawing, intensity > 0 else { return }
                var area = Path(CGRect(origin: .zero, size: size))
                area.addEllipse(in: CGRect(x: size.width / 2 - 26, y: size.height / 2 - 26, width: 52, height: 52))
                context.clip(to: area, style: FillStyle(eoFill: true))
                context.opacity = intensity == 1 ? 0.6 : 1
                func ink(_ path: Path, color: Color, width: CGFloat) {
                    let style = StrokeStyle(lineWidth: width, lineCap: .round)
                    var outline = style
                    outline.lineWidth += 1.1
                    context.stroke(path, with: .color(.black.opacity(0.19)), style: outline)
                    context.stroke(path, with: .color(color), style: style)
                }
                #if targetEnvironment(simulator)
                    ink(lines.captured, color: scannedColor.opacity(0.50), width: 0.95)
                #endif
                ink(lines.missing, color: .white.opacity(0.64), width: 1.15)
                ink(lines.retake, color: retryColor.opacity(0.60), width: 1.2)
                ink(lines.marks, color: retryColor.opacity(0.74), width: 1.55)
                context.fill(lines.unknown, with: .color(.gray.opacity(0.65)))
            }
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.13), .init(color: .white, location: 0.28),
                        .init(color: .white, location: 0.68), .init(color: .clear, location: 0.86),
                    ], startPoint: .top, endPoint: .bottom)
            )
            .onChange(of: proxy.size, initial: true) { _, size in guide.viewport = size }
            .onChange(of: intensity, initial: true) { _, value in guide.enabled = value > 0 }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct GuideLegend: View {
    @ObservedObject var guide: ScanGuide
    let intensity: Int
    var body: some View {
        if intensity > 0 {
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    item("多视角", scannedColor, "triangle")
                    item("待复扫", .cyan, "triangle")
                    item("未扫", .white, "ellipsis")
                    item("补拍", retryColor, "multiply")
                    item("深度弱", Color(white: 0.73), "circle.fill")
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 12).padding(.vertical, 7).background(.black.opacity(0.40), in: Capsule())
                if let hint = guide.drawing?.hint, !hint.isEmpty {
                    Text(hint).font(.caption.weight(.medium))
                        .padding(.horizontal, 10).padding(.vertical, 5).background(
                            .black.opacity(0.45), in: Capsule())
                }
            }.allowsHitTesting(false)
        }
    }
    func item(_ text: String, _ color: Color, _ symbol: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: symbol == "circle.fill" ? 6 : 11, weight: .bold))
                .foregroundStyle(color)
            Text(text)
        }
    }
}
