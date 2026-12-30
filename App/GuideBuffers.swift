import CoreVideo
import simd

extension PhotoQuality {
    init(buffer: CVPixelBuffer) {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            self.init(fill: .missing)
            return
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let type = CVPixelBufferGetPixelFormatType(buffer)
        if type == kCVPixelFormatType_32BGRA, let base = CVPixelBufferGetBaseAddress(buffer) {
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(buffer)
            self.init(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)) { x, y in
                let i = row * y + x * 4
                return (Int(bytes[i]) + 2 * Int(bytes[i + 1]) + Int(bytes[i + 2])) / 4
            }
        } else if CVPixelBufferGetPlaneCount(buffer) > 0,
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
        {
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let video = type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            self.init(
                width: CVPixelBufferGetWidthOfPlane(buffer, 0), height: CVPixelBufferGetHeightOfPlane(buffer, 0)
            ) { x, y in
                let value = Int(bytes[row * y + x])
                return video ? max(0, min(255, (value - 16) * 255 / 219)) : value
            }
        } else {
            self.init(fill: .missing)
        }
    }
}

extension SurfaceGrid {
    init?(
        depth: CVPixelBuffer, confidence: CVPixelBuffer?, rgb: CVPixelBuffer, k: simd_float3x3,
        pose: simd_float4x4, targetWidth: Int
    ) {
        guard CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32,
            CVPixelBufferLockBaseAddress(depth, .readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
        let w = CVPixelBufferGetWidth(depth)
        let h = CVPixelBufferGetHeight(depth)
        guard let z = CVPixelBufferGetBaseAddress(depth)?.assumingMemoryBound(to: Float.self) else { return nil }
        let pitch = CVPixelBufferGetBytesPerRow(depth) / 4
        if let confidence {
            guard CVPixelBufferGetWidth(confidence) == w, CVPixelBufferGetHeight(confidence) == h,
                CVPixelBufferLockBaseAddress(confidence, .readOnly) == kCVReturnSuccess
            else { return nil }
        }
        defer { if let confidence { CVPixelBufferUnlockBaseAddress(confidence, .readOnly) } }
        let c = confidence.flatMap { CVPixelBufferGetBaseAddress($0)?.assumingMemoryBound(to: UInt8.self) }
        let row = confidence.map(CVPixelBufferGetBytesPerRow) ?? 0
        self.init(
            width: w, height: h, targetWidth: targetWidth,
            rgbSize: [Float(CVPixelBufferGetWidth(rgb)), Float(CVPixelBufferGetHeight(rgb))],
            k: k, pose: pose
        ) { x, y in
            if let c, c[y * row + x] == 0 { return 0 }
            return z[y * pitch + x]
        }
    }
}
