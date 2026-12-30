import Foundation
import simd

struct Alignment {
    let transform: simd_float4x4
    let rms: Float

    // Both sessions are gravity aligned. Fit yaw and translation, never scale the room.
    static func solve(local: [SIMD3<Float>], project: [SIMD3<Float>], front: Bool) throws -> Alignment {
        guard local.count == project.count, local.count >= 3 else { throw DatasetError("请选三对固定点。") }
        let n = Float(local.count)
        let l = local.reduce(.zero, +) / n
        let p = project.reduce(.zero, +) / n
        var dot: Float = 0
        var cross: Float = 0
        var spread: Float = 0
        for (a, b) in zip(local, project) {
            let x = a - l
            let y = b - p
            dot += x.x * y.x + x.z * y.z
            cross += x.z * y.x - x.x * y.z
            spread += x.x * x.x + x.z * x.z
        }
        let minSpan: Float = front ? 0.08 : 0.35
        guard spread > minSpan * minSpan / 2,
            simd_length(simd_cross(local[1] - local[0], local[2] - local[0])) > minSpan * minSpan * 0.15
        else {
            throw DatasetError("请选分散且不共线的三点，避开玻璃与遮挡边缘。")
        }
        let rotation = simd_quatf(angle: atan2(cross, dot), axis: [0, 1, 0])
        let translation = p - rotation.act(l)
        var matrix = simd_float4x4(rotation)
        matrix.columns.3 = SIMD4(translation, 1)
        let error = zip(local, project).reduce(Float(0)) { value, pair in
            value + simd_distance_squared(rotation.act(pair.0) + translation, pair.1)
        }
        let rms = sqrt(error / n)
        guard rms < (front ? 0.022 : 0.055) else {
            throw DatasetError("对应点偏差过大，请重新选择相同位置。")
        }
        return Alignment(transform: matrix, rms: rms)
    }
}

struct OverlapGate {
    var consecutive = 0
    var fraction: Float = 0
    var ready: Bool { consecutive >= 4 }
    mutating func sample(_ grid: SurfaceGrid, map: SurfaceMap) {
        var valid = 0
        var matches = 0
        var sectors = Set<Int>()
        for node in grid.nodes where node.depth > 0 {
            valid += 1
            if map.state(node) != .missing {
                matches += 1
                sectors.insert(Int(node.uv.x * 3) + 3 * Int(node.uv.y * 3))
            }
        }
        fraction = Float(matches) / Float(max(1, valid))
        consecutive = valid >= 80 && sectors.count >= 4 && fraction >= 0.35 ? consecutive + 1 : 0
    }
}

struct SavedSurface {
    let frame: Sample
    let depth: Data
    let confidence: Data?
    init(dataset: Dataset, frame: Sample) throws {
        self.frame = frame
        depth = try Data(contentsOf: dataset.root.appending(path: frame.depthFile))
        confidence = try frame.confidenceFile.map { try Data(contentsOf: dataset.root.appending(path: $0)) }
        let count = frame.depthWidth * frame.depthHeight
        guard depth.count == count * 4, confidence == nil || confidence?.count == count else {
            throw DatasetError("第 \(frame.id) 帧深度文件损坏。")
        }
    }
    func grid(target: Int = 128) -> SurfaceGrid {
        depth.withUnsafeBytes { bytes in
            SurfaceGrid(
                width: frame.depthWidth, height: frame.depthHeight, targetWidth: target,
                rgbSize: frame.imageSize, k: frame.intrinsics, pose: frame.pose
            ) { x, y in
                let i = y * frame.depthWidth + x
                if let confidence, confidence[i] == 0 { return 0 }
                return bytes.loadUnaligned(fromByteOffset: i * 4, as: Float.self)
            }
        }
    }
}

extension SurfaceGrid {
    func point(u: Float, v: Float) -> SIMD3<Float>? {
        let x = min(width - 1, max(0, Int(u * Float(width))))
        let y = min(height - 1, max(0, Int(v * Float(height))))
        let center = nodes[y * width + x]
        guard center.depth > 0 else { return nil }
        return center.point
    }
}
