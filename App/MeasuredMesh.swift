import Foundation
import simd

/// A replayable project preview. Only adjacent pixels in an actual depth image create faces.
struct MeshSnapshot {
    var vertices = [SIMD3<Float>]()
    var provisional = [UInt32]()
    var confirmed = [UInt32]()
    var retake = [UInt32]()
    var full = false
    var count: Int { (provisional.count + confirmed.count + retake.count) / 3 }
}

struct MeasuredMesh {
    struct Vertex {
        var point: SIMD3<Float>
        var origin: SIMD3<Float>
        var frame: Int
        var votes = 1
        var misses = 0
        var multipleViews = false
        var good: Bool
    }

    private let pitch: Float
    private let baseline: Float
    private var ids = [SIMD3<Int32>: Int]()
    private var vertices = [Vertex]()
    private var triangles = [SIMD3<Int>]()
    private var faces = Set<SIMD3<Int>>()
    private var number = 0
    private let maxVertices = 180_000
    private let maxFaces = 340_000

    var atCapacity: Bool { vertices.count >= maxVertices || triangles.count >= maxFaces }

    init(front: Bool, resolutionScale: Float = 1) {
        pitch = (front ? 0.010 : 0.034) * resolutionScale
        baseline = front ? 0.025 : 0.07
    }

    mutating func integrate(
        _ grid: SurfaceGrid, pose: simd_float4x4, k: simd_float3x3,
        image: SIMD2<Float>, quality: PhotoQuality, motion: Float
    ) {
        guard grid.width >= 2, grid.height >= 2 else { return }
        number += 1
        let origin = SIMD3(pose[3, 0], pose[3, 1], pose[3, 2])
        let view = pose.inverse
        // A nearer measurement can hide a real surface. Only repeated clear sight through
        // an old vertex contradicts it. Skip silhouette pixels and invalid neighborhoods.
        for i in vertices.indices where vertices[i].misses < 2 {
            let p = view * SIMD4(vertices[i].point, 1)
            let z = -p.z
            guard z > 0.05 else { continue }
            let u = (k[0, 0] * p.x / z + k[2, 0]) / image.x
            let v = (k[2, 1] - k[1, 1] * p.y / z) / image.y
            guard u > 0 && u < 1 && v > 0 && v < 1 else { continue }
            let x = Int(u * Float(grid.width))
            let y = Int(v * Float(grid.height))
            guard x > 0 && x < grid.width - 1 && y > 0 && y < grid.height - 1 else { continue }
            let a = y * grid.width + x
            let margin = z + max(2 * pitch, z * 0.04)
            if grid.nodes[a].depth > margin && grid.nodes[a - 1].depth > margin && grid.nodes[a + 1].depth > margin
                && grid.nodes[a - grid.width].depth > margin && grid.nodes[a + grid.width].depth > margin
            {
                vertices[i].misses += 1
            }
        }

        var sampleIDs = [Int](repeating: -1, count: grid.nodes.count)
        for (a, node) in grid.nodes.enumerated() where node.depth > 0 {
            let scaled = (node.point / pitch).rounded(.down)
            let key = SIMD3<Int32>(Int32(scaled.x), Int32(scaled.y), Int32(scaled.z))
            let good = quality.at(node.uv) == .captured && motion <= 5
            if let i = ids[key] {
                sampleIDs[a] = i
                if vertices[i].frame == number { continue }
                var v = vertices[i]
                if v.misses >= 2 {
                    v = Vertex(point: node.point, origin: origin, frame: number, good: good)
                } else {
                    v.frame = number
                    v.votes += 1
                    v.good = v.good || good
                    v.multipleViews = v.multipleViews || simd_distance(v.origin, origin) >= baseline
                    v.point += (node.point - v.point) / Float(min(v.votes, 12))
                    v.misses = 0
                }
                vertices[i] = v
            } else if vertices.count < maxVertices {
                sampleIDs[a] = vertices.count
                ids[key] = vertices.count
                vertices.append(Vertex(point: node.point, origin: origin, frame: number, good: good))
            }
        }
        func add(_ a: Int, _ b: Int, _ c: Int) {
            let i = sampleIDs[a]
            let j = sampleIDs[b]
            let l = sampleIDs[c]
            guard i >= 0, j >= 0, l >= 0, i != j, i != l, j != l, triangles.count < maxFaces else { return }
            let x = grid.nodes[a].depth
            let y = grid.nodes[b].depth
            let z = grid.nodes[c].depth
            let near = min(x, y, z)
            guard max(x, y, z) - near < min(pitch * 2.7, 0.35 * pitch + near * 0.042) else { return }
            let lo = min(i, j, l)
            let hi = max(i, j, l)
            let key = SIMD3(lo, i + j + l - lo - hi, hi)
            if faces.insert(key).inserted { triangles.append(SIMD3(i, j, l)) }
        }
        for y in 1..<grid.height {
            for x in 1..<grid.width {
                let d = y * grid.width + x
                let a = d - grid.width - 1
                let b = a + 1
                let c = d - 1
                if abs(grid.nodes[a].depth - grid.nodes[d].depth) < abs(grid.nodes[b].depth - grid.nodes[c].depth)
                {
                    add(a, c, d)
                    add(a, d, b)
                } else {
                    add(a, c, b)
                    add(b, c, d)
                }
            }
        }
    }

    func snapshot() -> MeshSnapshot {
        var mesh = MeshSnapshot(vertices: vertices.map(\.point))
        mesh.full = atCapacity
        for f in triangles {
            let a = vertices[f.x]
            let b = vertices[f.y]
            let c = vertices[f.z]
            if max(a.misses, b.misses, c.misses) >= 2 { continue }
            // Averaging can move a vertex after the original face passed the depth test.
            let maxEdge = pitch * 3.3
            if max(
                simd_distance_squared(a.point, b.point), simd_distance_squared(a.point, c.point),
                simd_distance_squared(b.point, c.point)) > maxEdge * maxEdge
            {
                continue
            }
            let ids = SIMD3<UInt32>(truncatingIfNeeded: f)
            if !(a.good && b.good && c.good) {
                mesh.retake.append(ids.x)
                mesh.retake.append(ids.y)
                mesh.retake.append(ids.z)
            } else if a.multipleViews && b.multipleViews && c.multipleViews {
                mesh.confirmed.append(ids.x)
                mesh.confirmed.append(ids.y)
                mesh.confirmed.append(ids.z)
            } else {
                mesh.provisional.append(ids.x)
                mesh.provisional.append(ids.y)
                mesh.provisional.append(ids.z)
            }
        }
        return mesh
    }
}

#if targetEnvironment(simulator) || os(macOS)
    enum PitFixture {
        // Opening 0.8 x 0.5 m, wall at 1.6 m, recessed floor at 2.05 m.
        static let k = simd_float3x3(columns: ([240, 0, 0], [0, 240, 0], [128, 96, 1]))
        static func pose(_ x: Float) -> simd_float4x4 {
            var p = matrix_identity_float4x4
            p[3, 0] = x
            return p
        }
        static func grid(_ x: Float, flat: Bool = false, missing: Bool = false) -> SurfaceGrid {
            SurfaceGrid(width: 256, height: 192, targetWidth: 128, rgbSize: [256, 192], k: k, pose: pose(x)) {
                i, j in
                let u = (Float(i) + 0.5 - 128) / 240
                let v = (96 - Float(j) - 0.5) / 240
                guard !flat, abs(x + 1.6 * u) < 0.4, abs(1.6 * v) < 0.25 else { return 1.6 }
                if missing { return 0 }
                return min(2.05, ((u > 0 ? 0.4 : -0.4) - x) / u, 0.25 / abs(v))
            }
        }
        static func add(_ x: Float, to mesh: inout MeasuredMesh, flat: Bool = false, missing: Bool = false) {
            mesh.integrate(
                grid(x, flat: flat, missing: missing), pose: pose(x), k: k, image: [256, 192],
                quality: PhotoQuality(fill: .captured), motion: 0)
        }
    }
#endif
