import ARKit
import UIKit

struct ProjectModel {
    let frames: [Sample]
    let mesh: MeasuredMesh
    let coverage: SurfaceMap
    let preview: MeshSnapshot
    let thumbnailPose, overview: simd_float4x4
    let reduced: Bool

    static func rebuild(_ dataset: Dataset, frames: [Sample]) throws -> ProjectModel {
        let front = dataset.project.sensor == .trueDepth
        // Rebuild at lower preview resolution if a full room would crowd out later passes.
        // Never discard source frames or change their pose, depth or RGB data.
        var scale: Float = 1
        while true {
            var mesh = MeasuredMesh(front: front, resolutionScale: scale)
            var coverage = SurfaceMap(front: front)
            for frame in frames {
                try Task.checkCancellation()
                try autoreleasepool {
                    let grid = try SavedSurface(dataset: dataset, frame: frame).grid()
                    let quality = PhotoQuality(encoded: frame.qualityTiles) ?? legacyQuality(dataset, frame)
                    let motion = frame.motionPixels ?? 0
                    mesh.integrate(
                        grid, pose: frame.pose, k: frame.intrinsics, image: frame.imageSize, quality: quality,
                        motion: motion)
                    coverage.record(grid, quality: quality, motion: motion)
                }
                if mesh.atCapacity && scale < 2.5 { break }
            }
            if mesh.atCapacity && scale < 2.5 {
                scale *= 1.6
                continue
            }
            let snapshot = mesh.snapshot()
            return ProjectModel(
                frames: frames, mesh: mesh, coverage: coverage, preview: snapshot,
                thumbnailPose: fit(snapshot, aspect: 1.46), overview: fit(snapshot, aspect: 0.45),
                reduced: scale > 1)
        }
    }

    private static func legacyQuality(_ dataset: Dataset, _ frame: Sample) -> PhotoQuality {
        guard let source = CGImageSourceCreateWithURL(dataset.root.appending(path: frame.file_path) as CFURL, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 720,
                ] as CFDictionary)
        else { return PhotoQuality(fill: .soft) }
        let w = image.width
        let h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h)
        return pixels.withUnsafeMutableBytes { bytes in
            guard
                let ctx = CGContext(
                    data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            else { return PhotoQuality(fill: .soft) }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return PhotoQuality(width: w, height: h) { x, y in Int(bytes[y * w + x]) }
        }
    }

    private static func fit(_ preview: MeshSnapshot, aspect: Float) -> simd_float4x4 {
        guard let first = preview.vertices.first else { return matrix_identity_float4x4 }
        var low = first
        var high = first
        for p in preview.vertices {
            low = simd_min(low, p)
            high = simd_max(high, p)
        }
        let center = (low + high) * 0.5
        let back = simd_normalize(SIMD3<Float>(0.45, 0.68, 1))
        let right = simd_normalize(simd_cross([0, 1, 0], back))
        let up = simd_cross(back, right)
        let tangent = tan(Float.pi * 67 / 360)
        var distance: Float = 0.12
        for p in preview.vertices {
            let d = p - center
            let radius = max(abs(simd_dot(d, right)) / aspect, abs(simd_dot(d, up)))
            distance = max(distance, simd_dot(d, back) + max(0.05, 1.15 * radius / tangent))
        }
        let eye = center + back * distance
        return simd_float4x4(columns: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), SIMD4(eye, 1)))
    }
}

struct ResumeRequest: Identifiable {
    let id = UUID()
    let model: ProjectModel
    let reference: Sample
}

extension Dataset {
    var originName: String { "RoomAtlas.origin." + project.id.uuidString }
    func readMap() -> ARWorldMap? {
        guard let data = try? Data(contentsOf: worldMapURL),
            let map = try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: data),
            map.anchors.contains(where: { $0.name == originName })
        else { return nil }
        return map
    }
    func writeMap(_ map: ARWorldMap, origin: simd_float4x4) throws {
        map.anchors = [ARAnchor(name: originName, transform: origin)]
        let data = try NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true)
        try FileManager.default.createDirectory(at: privateState, withIntermediateDirectories: true)
        try data.write(to: worldMapURL, options: [.atomic, .completeFileProtection])
    }
}
