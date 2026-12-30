import Foundation
import simd

enum SurfaceState: Int, CaseIterable {
    case unknown, missing, dark, bright, soft, captured

    var retake: Bool { self == .dark || self == .bright || self == .soft }
    var advice: String {
        switch self {
        case .dark: return "偏暗，增加照明后补拍"
        case .bright: return "过曝，换个角度补拍"
        case .soft: return "可能模糊，稳住手机补拍"
        default: return ""
        }
    }
}

// Sample local contrast at two scales. A flat, evenly-lit wall by itself is not evidence of blur.
struct PhotoQuality {
    static let columns = 24, rows = 18
    private var tiles: [SurfaceState]

    var encoded: [Int] { tiles.map(\.rawValue) }
    init?(encoded: [Int]?) {
        guard let encoded, encoded.count == Self.columns * Self.rows else { return nil }
        tiles = encoded.compactMap(SurfaceState.init(rawValue:))
        if tiles.count != encoded.count { return nil }
    }
    init(fill: SurfaceState) {
        tiles = Array(repeating: fill, count: Self.columns * Self.rows)
    }

    init(width: Int, height: Int, luminance: (Int, Int) -> Int) {
        tiles = []
        for row in 0..<Self.rows {
            for col in 0..<Self.columns {
                let x0 = col * width / Self.columns
                let x1 = (col + 1) * width / Self.columns
                let y0 = row * height / Self.rows
                let y1 = (row + 1) * height / Self.rows
                var sum = 0
                var low = 0
                var high = 0
                var edges = 0
                var crisp = 0
                var n = 0
                for y in stride(from: y0, to: y1, by: max(1, (y1 - y0) / 14)) {
                    for x in stride(from: x0, to: x1, by: max(1, (x1 - x0) / 14)) {
                        let a = luminance(x, y)
                        n += 1
                        sum += a
                        if a < 16 { low += 1 }
                        if a >= 249 { high += 1 }
                        // Check both sides so a regular texture cannot hide all its edges between samples.
                        let near = max(
                            abs(a - luminance(min(width - 1, x + 1), y)),
                            abs(a - luminance(x, min(height - 1, y + 1))),
                            abs(a - luminance(max(0, x - 1), y)),
                            abs(a - luminance(x, max(0, y - 1))))
                        let far = max(
                            abs(a - luminance(min(width - 1, x + 6), y)),
                            abs(a - luminance(x, min(height - 1, y + 6))))
                        if far > 26 { edges += 1 }
                        if near > 15 && near * 3 > far { crisp += 1 }
                    }
                }
                if n == 0 {
                    tiles.append(.missing)
                } else if sum < n * 37 || low * 2 > n {
                    tiles.append(.dark)
                } else if high * 2 > n || sum > n * 247 {
                    tiles.append(.bright)
                } else if edges > max(6, n / 14) && crisp * 22 < edges {
                    tiles.append(.soft)
                } else {
                    tiles.append(.captured)
                }
            }
        }
    }

    func at(_ uv: SIMD2<Float>) -> SurfaceState {
        let x = min(Self.columns - 1, max(0, Int(uv.x * Float(Self.columns))))
        let y = min(Self.rows - 1, max(0, Int(uv.y * Float(Self.rows))))
        return tiles[y * Self.columns + x]
    }
}

struct SurfaceGrid {
    struct Node {
        let uv: SIMD2<Float>
        let point: SIMD3<Float>
        let depth: Float
    }
    let width, height: Int
    let nodes: [Node]

    // Depth coordinates are normalized in the same unrotated image space as the saved JPEG.
    init(
        width w: Int, height h: Int, targetWidth: Int, rgbSize: SIMD2<Float>,
        k: simd_float3x3, pose: simd_float4x4, read: (Int, Int) -> Float
    ) {
        let step = max(1, w / targetWidth)
        width = w / step
        height = h / step
        var result: [Node] = []
        result.reserveCapacity(width * height)
        let focal = SIMD2(k[0, 0], k[1, 1])
        let center = SIMD2(k[2, 0], k[2, 1])
        for j in 0..<height {
            for i in 0..<width {
                let x = i * step + step / 2
                let y = j * step + step / 2
                let uv = (SIMD2(Float(x), Float(y)) + 0.5) / SIMD2(Float(w), Float(h))
                let d = read(x, y)
                let z: Float = d.isFinite && d > 0.06 && d < 12 ? d : 0
                let xy = (uv * rgbSize - center) / focal * z
                let world = pose * SIMD4(xy.x, -xy.y, -z, 1)
                let p = SIMD3(world.x, world.y, world.z)
                result.append(Node(uv: uv, point: p, depth: simd_length_squared(p) < 1e8 ? z : 0))
            }
        }
        nodes = result
    }
}

// Replayed from saved frames when resuming. A poorer observation must never downgrade a good one.
struct SurfaceMap {
    private typealias Key = SIMD3<Int32>
    private var cells: [Key: SurfaceState] = [:]
    private let pitch: Float
    private let limit: Int
    private var order: [Key] = []
    private var oldest = 0

    init(front: Bool, limit: Int = 220_000) {
        pitch = front ? 0.022 : 0.075
        self.limit = limit
    }

    private func key(_ p: SIMD3<Float>) -> Key {
        let voxel = (p / pitch).rounded(.down)
        return Key(Int32(voxel.x), Int32(voxel.y), Int32(voxel.z))
    }

    mutating func record(_ grid: SurfaceGrid, quality: PhotoQuality, motion: Float = 0) {
        for node in grid.nodes where node.depth > 0 {
            let k = key(node.point)
            let old = cells[k]
            if old == .captured { continue }
            var value = quality.at(node.uv)
            if value == .unknown || value == .missing { continue }
            if value == .captured && motion > 5 { value = .soft }
            if old == nil {
                if order.count == limit {
                    cells.removeValue(forKey: order[oldest])
                    order[oldest] = k
                    oldest = (oldest + 1) % limit
                } else {
                    order.append(k)
                }
            }
            cells[k] = value
        }
    }

    func state(_ node: SurfaceGrid.Node) -> SurfaceState {
        guard node.depth > 0 else { return .unknown }
        let k = key(node.point)
        if let state = cells[k] { return state }
        // Only bridge small boundary jitter, never search behind an occluder along the ray.
        let fraction = node.point / pitch - SIMD3<Float>(k)
        for axis in 0..<3 {
            var neighbor = k
            if fraction[axis] < 0.25 {
                neighbor[axis] -= 1
            } else if fraction[axis] > 0.75 {
                neighbor[axis] += 1
            } else {
                continue
            }
            if let value = cells[neighbor] { return value }
        }
        return .missing
    }
}
