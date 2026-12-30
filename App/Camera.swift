import ARKit
import AVFoundation
import CoreImage
import SwiftUI

extension Sensor {
    var available: Bool {
        switch self {
        case .lidar:
            return ARWorldTrackingConfiguration.isSupported
                && ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
        case .trueDepth:
            return ARFaceTrackingConfiguration.isSupported && ARFaceTrackingConfiguration.supportsWorldTracking
                && AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) != nil
        }
    }
}

extension Calibration {
    init?(_ data: AVDepthData) {
        guard let c = data.cameraCalibrationData else { return nil }
        let k = c.intrinsicMatrix
        let e = c.extrinsicMatrix
        func floats(_ table: Data?) -> [Float]? {
            table?.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        self.init(
            intrinsicMatrix: (0..<3).map { r in (0..<3).map { k[$0, r] } },
            referenceWidth: c.intrinsicMatrixReferenceDimensions.width,
            referenceHeight: c.intrinsicMatrixReferenceDimensions.height,
            distortionCenter: [c.lensDistortionCenter.x, c.lensDistortionCenter.y],
            lensDistortion: floats(c.lensDistortionLookupTable),
            inverseLensDistortion: floats(c.inverseLensDistortionLookupTable),
            extrinsicMatrix: (0..<3).map { r in (0..<4).map { e[$0, r] } },
            filtered: data.isDepthDataFiltered)
    }
}

private func packed(_ buffer: CVPixelBuffer, bytes: Int) throws -> Data {
    guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
        throw DatasetError("无法读取深度缓冲区。")
    }
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let row = CVPixelBufferGetWidth(buffer) * bytes
    let height = CVPixelBufferGetHeight(buffer)
    let pitch = CVPixelBufferGetBytesPerRow(buffer)
    guard let ptr = CVPixelBufferGetBaseAddress(buffer), pitch >= row else {
        throw DatasetError("深度缓冲区格式异常。")
    }
    var result = Data(capacity: row * height)
    for y in 0..<height {
        result.append(ptr.advanced(by: y * pitch).assumingMemoryBound(to: UInt8.self), count: row)
    }
    return result
}

// Keep only the buffers for one pending observation. Holding a queue of ARFrames stalls ARKit.
private struct Observation: @unchecked Sendable {
    let rgb, depth: CVPixelBuffer
    let confidence: CVPixelBuffer?
    let time, depthTime, exposure: Double
    let calibration: Calibration?
    let pose, view: simd_float4x4
    let k: simd_float3x3

    func write(to dataset: Dataset, number: Int, manual: Bool, context: CIContext) throws -> Sample? {
        let dw = CVPixelBufferGetWidth(depth)
        let dh = CVPixelBufferGetHeight(depth)
        guard CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32 else {
            throw DatasetError("相机没有返回以米为单位的深度。")
        }
        let raw = try packed(depth, bytes: 4)
        var valid = 0
        var center: [Float] = []
        raw.withUnsafeBytes { bytes in
            let z = bytes.bindMemory(to: Float.self)
            for d in z where d.isFinite && d > 0 { valid += 1 }
            for y in max(0, dh / 2 - 2)...min(dh - 1, dh / 2 + 2) {
                for x in max(0, dw / 2 - 2)...min(dw - 1, dw / 2 + 2) {
                    let d = z[y * dw + x]
                    if d.isFinite && d > 0 { center.append(d) }
                }
            }
        }
        guard valid > 0 else { return nil }
        let quality = try confidence.map { map in
            guard CVPixelBufferGetWidth(map) == dw, CVPixelBufferGetHeight(map) == dh else {
                throw DatasetError("置信度图与深度图未对齐。")
            }
            return try packed(map, bytes: 1)
        }
        let sample = Sample(
            id: number, time: time, depthTime: depthTime, exposure: exposure,
            manual: manual, width: CVPixelBufferGetWidth(rgb), height: CVPixelBufferGetHeight(rgb),
            depthWidth: dw, depthHeight: dh, k: k, pose: pose, view: view,
            calibration: calibration, center: center.isEmpty ? nil : center.sorted()[center.count / 2],
            validFraction: Double(valid) / Double(dw * dh), hasConfidence: quality != nil)
        let image = CIImage(cvPixelBuffer: rgb)
        let options = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95
        ]
        guard
            let jpeg = context.jpegRepresentation(
                of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                options: options)
        else {
            throw DatasetError("无法生成照片。")
        }
        try dataset.append(sample, jpeg: jpeg, depth: raw, confidence: quality)
        return sample
    }
}

@MainActor
final class Camera: NSObject, ObservableObject, @preconcurrency ARSessionDelegate {
    let session = ARSession()
    private let fusion: FusionWorker
    private(set) var mesh = MeshSnapshot()
    @Published private(set) var generation = 0
    @Published private(set) var locating = true
    @Published var inspecting = false
    private(set) var inspectPose = matrix_identity_float4x4
    func inspect() {
        guard mesh.count > 0 else { return }
        inspectPose = session.currentFrame?.camera.viewMatrix(for: .portrait).inverse ?? matrix_identity_float4x4
        inspecting = true
    }
    let guide: ScanGuide
    private var previousPreview: (simd_float4x4, Double)?
    let dataset: Dataset
    @Published var count = 0
    @Published var status = "正在初始化相机"
    @Published var automatic = true
    @Published var requested = false
    @Published var finishing = false
    @Published var done = false
    @Published var failure: String?
    @Published var denied = false
    @Published var position = SIMD3<Float>.zero
    @Published var last: Sample?
    private var previous: (simd_float4x4, Double)?
    private var busy = false
    private var running = false
    private var lastReadout = -1.0
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let io = DispatchQueue(label: "com.gzf.roomatlas.writer", qos: .userInitiated)

    init(project: Project) {
        dataset = Dataset(project)
        fusion = FusionWorker(front: project.sensor == .trueDepth)
        guide = ScanGuide(front: project.sensor == .trueDepth)
    }

    func start() async {
        let sensor = dataset.project.sensor
        guard sensor.available else {
            stop("这台设备不支持所选相机的深度与位置同步采集。")
            return
        }
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            denied = true
            stop("需要相机权限才能采集照片和深度。请在系统设置中允许使用相机后重新开始。")
            return
        }
        guard !finishing && !Task.isCancelled else { return }
        let configuration: ARConfiguration
        switch sensor {
        case .lidar:
            let config = ARWorldTrackingConfiguration()
            config.frameSemantics = .sceneDepth
            configuration = config
        case .trueDepth:
            let config = ARFaceTrackingConfiguration()
            config.isWorldTrackingEnabled = true
            configuration = config
        }
        session.delegateQueue = .main
        session.delegate = self
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    func stop(_ message: String? = nil) {
        guard !finishing else { return }
        finishing = true
        running = false
        session.pause()
        UIApplication.shared.isIdleTimerDisabled = false
        failure = message
        if !busy { done = true }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        stop("相机被中断，已结束本次采集。")
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        stop(error.localizedDescription)
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard running, !inspecting else { return }
        let camera = frame.camera
        guard case .normal = camera.trackingState else {
            if !locating { locating = true }
            guide.clear()
            previousPreview = nil
            update("定位中，请缓慢移动并对准有纹理的表面")
            return
        }
        let time = frame.timestamp
        let pose = camera.transform
        if locating { locating = false }
        guide.refresh(frame)
        let prior = previousPreview
        previousPreview = (pose, time)
        if time - lastReadout > 0.12 {
            lastReadout = time
            position = [pose[3, 0], pose[3, 1], pose[3, 2]]
        }
        guard !busy else { return }
        let project = dataset.project
        guard requested || (automatic && project.accepts(pose: pose, time: time, previous: previous)) else {
            if !automatic {
                update("自动拍摄已暂停，仍可手动补拍")
            } else if time - (previous?.1 ?? time) > 1 {
                update("缓慢平移或转动手机，保持画面重叠")
            }
            return
        }
        let depth: CVPixelBuffer
        var depthTime = time
        var confidence: CVPixelBuffer?
        var calibration: Calibration?
        switch project.sensor {
        case .lidar:
            guard let scene = frame.sceneDepth else {
                update("等待 LiDAR 深度")
                return
            }
            depth = scene.depthMap
            confidence = scene.confidenceMap
        case .trueDepth:
            guard let raw = frame.capturedDepthData else {
                update("请靠近物体，并保持后置镜头无遮挡")
                return
            }
            guard raw.depthDataAccuracy == .absolute else {
                update("当前只有相对深度，未记录")
                return
            }
            depthTime = frame.capturedDepthDataTimestamp
            guard depthTime > 0 && abs(depthTime - time) <= 0.034 else {
                update("正在同步前置深度")
                return
            }
            let metric = raw.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
            depth = metric.depthDataMap
            calibration = Calibration(metric)
        }
        let packet = Observation(
            rgb: frame.capturedImage, depth: depth, confidence: confidence, time: time,
            depthTime: depthTime, exposure: camera.exposureDuration,
            calibration: calibration, pose: pose,
            view: camera.viewMatrix(for: .landscapeRight), k: camera.intrinsics)
        // Estimate rotational smearing during this exposure in native image pixels.
        var smear: Float = 0
        if let (old, t) = prior, time > t, time - t < 0.12 {
            let delta = simd_quatf(old).inverse * simd_quatf(pose)
            let angle = 2 * atan2(simd_length(delta.imag), abs(delta.real))
            smear = angle * camera.intrinsics[0, 0] * Float(camera.exposureDuration / (time - t))
        }
        let motion = smear
        let manual = requested
        let next = count + 1
        busy = true
        requested = false
        io.async { [dataset, context, fusion] in
            let result = Result { try packet.write(to: dataset, number: next, manual: manual, context: context) }
            if case .success(.some) = result,
                let surface = SurfaceGrid(
                    depth: packet.depth, confidence: packet.confidence, rgb: packet.rgb,
                    k: packet.k, pose: packet.pose, targetWidth: 128)
            {
                let quality = PhotoQuality(buffer: packet.rgb)
                let size = SIMD2(
                    Float(CVPixelBufferGetWidth(packet.rgb)), Float(CVPixelBufferGetHeight(packet.rgb)))
                let result = fusion.add(
                    surface, pose: pose, k: packet.k, image: size, quality: quality, motion: motion)
                DispatchQueue.main.async {
                    self.guide.record(surface, quality: quality, motion: motion)
                    self.mesh = result
                    self.generation += 1
                }
            }
            DispatchQueue.main.async { self.written(result, pose: pose) }
        }
    }

    private func update(_ text: String) {
        if status != text { status = text }
    }

    private func written(_ result: Result<Sample?, Error>, pose: simd_float4x4) {
        busy = false
        switch result {
        case .success(.some(let sample)):
            previous = (pose, sample.timestamp)
            count = sample.id
            last = sample
            update("已记录照片、位置和深度")
        case .success(nil): update("未测到有效深度，请靠近物体")
        case .failure(let error):
            let message = "保存失败，已停止采集。\n" + error.localizedDescription
            if finishing { failure = message } else { stop(message) }
        }
        if finishing { done = true }
    }
}

#if targetEnvironment(simulator)
    // A textured plane at z = -2 m, moving camera. Only compiled into simulator builds.
    extension Camera {
        func simulate() async {
            if CommandLine.arguments.contains("--guide-preview") {
                let k = simd_float3x3(columns: ([600, 0, 0], [0, 600, 0], [200, 420, 1]))
                let plane = SurfaceGrid(
                    width: 80, height: 168, targetWidth: 80, rgbSize: [400, 840],
                    k: k, pose: matrix_identity_float4x4
                ) { x, y in
                    (x > 60 && y > 90 && y < 125) ? 0 : 2
                }
                let partial = SurfaceGrid(
                    width: 80, height: 168, targetWidth: 80, rgbSize: [400, 840],
                    k: k, pose: matrix_identity_float4x4
                ) { x, _ in x < 53 ? 2 : 0 }
                let quality = PhotoQuality(width: 480, height: 720) { x, y in
                    x > 110 && y > 240 && y < 440 ? 12 : 128
                }
                var simulated = MeasuredMesh(front: false)
                for x: Float in [-0.55, 0, 0.55] { PitFixture.add(x, to: &simulated) }
                mesh = simulated.snapshot()
                generation += 1
                guide.record(partial, quality: quality, motion: 0)
                status = "辅助线测试 · 模拟数据"
                while !Task.isCancelled && !finishing {
                    if guide.enabled { guide.preview(plane) }
                    try? await Task.sleep(for: .milliseconds(200))
                }
                return
            }
            do {
                for i in 0..<12 {
                    guard !finishing else { return }
                    let w = 640
                    let h = 480
                    func buffer(
                        _ width: Int, _ height: Int, _ type: OSType,
                        _ fill: (UnsafeMutableRawPointer, Int, Int) -> Void
                    ) throws -> CVPixelBuffer {
                        var pixel: CVPixelBuffer?
                        guard CVPixelBufferCreate(nil, width, height, type, nil, &pixel) == kCVReturnSuccess,
                            let pixel
                        else {
                            throw DatasetError("无法分配测试图像")
                        }
                        CVPixelBufferLockBaseAddress(pixel, [])
                        let base = CVPixelBufferGetBaseAddress(pixel)!
                        for y in 0..<height {
                            for x in 0..<width {
                                fill(base.advanced(by: y * CVPixelBufferGetBytesPerRow(pixel)), x, y)
                            }
                        }
                        CVPixelBufferUnlockBaseAddress(pixel, [])
                        return pixel
                    }
                    let x = Float(i) * 0.16
                    let y = sin(Float(i) * 0.5) * 0.16
                    let rgb = try buffer(w, h, kCVPixelFormatType_32BGRA) { ptr, u, v in
                        let a = u + Int(x * 250)
                        let b = v - Int(y * 250) + 80
                        let color: UInt32 = (a / 80 + b / 80).isMultiple(of: 2) ? 0xff36_5afa : 0xffdc_e7ff
                        ptr.storeBytes(of: color, toByteOffset: u * 4, as: UInt32.self)
                    }
                    let depth = try buffer(160, 120, kCVPixelFormatType_DepthFloat32) { ptr, u, _ in
                        ptr.storeBytes(of: Float(2), toByteOffset: u * 4, as: Float.self)
                    }
                    let confidence = try buffer(160, 120, kCVPixelFormatType_OneComponent8) { ptr, u, _ in
                        ptr.storeBytes(of: UInt8(2), toByteOffset: u, as: UInt8.self)
                    }
                    var pose = matrix_identity_float4x4
                    pose.columns.3 = [x, y, 0, 1]
                    let k = simd_float3x3(columns: ([500, 0, 0], [0, 500, 0], [320, 240, 1]))
                    let packet = Observation(
                        rgb: rgb, depth: depth, confidence: confidence, time: Double(i), depthTime: Double(i),
                        exposure: 0.01,
                        calibration: nil, pose: pose, view: pose.inverse, k: k)
                    last = try packet.write(to: dataset, number: i + 1, manual: false, context: context)
                    count = i + 1
                    await Task.yield()
                }
                stop()
            } catch { stop(error.localizedDescription) }
        }
    }
#endif

// Invoked exclusively on the existing serial writer queue after a frame commits.
private final class FusionWorker: @unchecked Sendable {
    private var mesh: MeasuredMesh
    init(front: Bool) { mesh = MeasuredMesh(front: front) }
    func add(
        _ grid: SurfaceGrid, pose: simd_float4x4, k: simd_float3x3, image: SIMD2<Float>,
        quality: PhotoQuality, motion: Float
    ) -> MeshSnapshot {
        mesh.integrate(grid, pose: pose, k: k, image: image, quality: quality, motion: motion)
        return mesh.snapshot()
    }
}
