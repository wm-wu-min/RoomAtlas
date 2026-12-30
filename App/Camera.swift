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
    var sessionID: UUID?
    var motionPixels: Float?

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
        var sample = Sample(
            id: number, time: time, depthTime: depthTime, exposure: exposure,
            manual: manual, width: CVPixelBufferGetWidth(rgb), height: CVPixelBufferGetHeight(rgb),
            depthWidth: dw, depthHeight: dh, k: k, pose: pose, view: view,
            calibration: calibration, center: center.isEmpty ? nil : center.sorted()[center.count / 2],
            validFraction: Double(valid) / Double(dw * dh), hasConfidence: quality != nil)
        sample.sessionID = sessionID
        sample.motionPixels = motionPixels
        sample.qualityTiles = PhotoQuality(buffer: rgb).encoded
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
    let resume: ResumeRequest?
    private let sessionID = UUID()
    @Published private(set) var aligning = false
    @Published private(set) var usingMap = false
    @Published private(set) var canMerge = false
    @Published var matching: MatchPair?
    @Published private(set) var projectFromSession = matrix_identity_float4x4
    private var candidate = false
    private var gate = OverlapGate()
    private var lastCheck: Double = -1
    private var savingMap = false
    private var persistingMap = false
    private var switchingUntil = 0.0
    private var initialCount: Int { resume?.model.frames.count ?? 0 }
    var hasNewFrames: Bool { count > initialCount }
    func confirmResume() {
        guard aligning, canMerge, candidate, gate.ready, let frame = session.currentFrame,
            case .normal = frame.camera.trackingState, frame.timestamp - lastCheck < 0.35
        else { return }
        aligning = false
        update("已恢复项目坐标，开始补扫")
    }

    func manualAlignment() {
        guard aligning, running else { return }
        if usingMap {
            usingMap = false
            locating = true
            candidate = false
            gate = OverlapGate()
            canMerge = false
            let config = ARWorldTrackingConfiguration()
            config.frameSemantics = .sceneDepth
            switchingUntil = (session.currentFrame?.timestamp ?? 0) + 0.35
            session.run(config, options: [.resetTracking, .removeExistingAnchors])
            update("请对准参考图中的物体，再点三点对齐")
            return
        }
        guard let frame = session.currentFrame, case .normal = frame.camera.trackingState,
            let ref = resume?.reference, frame.timestamp > switchingUntil,
            let grid = liveGrid(frame, pose: frame.camera.transform, width: 256),
            let saved = try? SavedSurface(dataset: dataset, frame: ref),
            let old = UIImage(contentsOfFile: dataset.root.appending(path: ref.file_path).path)?.cgImage
        else {
            update("请保持手机稳定，等待有效深度后重试")
            return
        }
        let rgb = CIImage(cvPixelBuffer: frame.capturedImage)
        guard let live = context.createCGImage(rgb, from: rgb.extent) else { return }
        let front = dataset.project.sensor == .trueDepth
        let orientation: UIImage.Orientation = front ? .left : .right
        matching = MatchPair(
            old: UIImage(cgImage: old, scale: 1, orientation: orientation),
            live: UIImage(cgImage: live, scale: 1, orientation: orientation),
            previous: saved.grid(target: 256), current: grid, front: front)
    }
    func acceptMatch(_ alignment: Alignment) {
        projectFromSession = alignment.transform
        candidate = true
        gate = OverlapGate()
        canMerge = false
        lastCheck = -1
        update("正在核验深度重合")
    }
    private func liveGrid(_ frame: ARFrame, pose: simd_float4x4, width: Int) -> SurfaceGrid? {
        var depth = frame.sceneDepth?.depthMap
        if dataset.project.sensor == .trueDepth {
            guard let raw = frame.capturedDepthData, raw.depthDataAccuracy == .absolute,
                abs(frame.capturedDepthDataTimestamp - frame.timestamp) <= 0.034
            else { return nil }
            depth = raw.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32).depthDataMap
        }
        guard let depth else { return nil }
        return SurfaceGrid(
            depth: depth, confidence: frame.sceneDepth?.confidenceMap, rgb: frame.capturedImage,
            k: frame.camera.intrinsics, pose: pose, targetWidth: width)
    }
    private func verify(_ frame: ARFrame) {
        if usingMap && !candidate {
            if let anchor = frame.anchors.first(where: { $0.name == dataset.originName }) {
                projectFromSession = anchor.transform.inverse
                candidate = true
            } else {
                update("查找项目定位锚点，请慢慢移动")
            }
        }
        guard candidate else { return }
        if locating { locating = false }
        guard frame.timestamp - lastCheck >= 0.14 else { return }
        let pose = projectFromSession * frame.camera.transform
        guard let grid = liveGrid(frame, pose: pose, width: 48) else {
            if frame.timestamp - lastCheck > 0.4 {
                gate = OverlapGate()
                canMerge = false
                update("等待有效深度")
            }
            return
        }
        if frame.timestamp - lastCheck > 0.45 { gate = OverlapGate() }
        lastCheck = frame.timestamp
        gate.sample(grid, map: guide.map)
        canMerge = gate.ready
        let percent = Int(gate.fraction * 100)
        update("深度重合 \(percent)% · " + (canMerge ? "请核对网格与实景" : "请对准已扫区域并保持稳定"))
    }

    private let fusion: FusionWorker
    private(set) var mesh = MeshSnapshot()
    @Published private(set) var generation = 0
    @Published private(set) var locating = true
    @Published var inspecting = false
    private(set) var inspectPose = matrix_identity_float4x4
    func inspect() {
        guard mesh.count > 0 else { return }
        inspectPose =
            projectFromSession
            * (session.currentFrame?.camera.viewMatrix(for: .portrait).inverse ?? matrix_identity_float4x4)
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

    init(project: Project, resume: ResumeRequest? = nil) {
        self.resume = resume
        dataset = Dataset(project)
        fusion = FusionWorker(front: project.sensor == .trueDepth, previous: resume?.model.mesh)
        guide = ScanGuide(front: project.sensor == .trueDepth)
        super.init()
        if let resume {
            count = resume.model.frames.count
            last = resume.model.frames.last
            mesh = resume.model.preview
            guide.map = resume.model.coverage
            aligning = true
            status = "请对准参考图后点三点对齐"
        }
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
        if resume != nil {
            do { try dataset.checkNextID(count + 1) } catch {
                stop(error.localizedDescription)
                return
            }
        }
        let configuration: ARConfiguration
        switch sensor {
        case .lidar:
            let config = ARWorldTrackingConfiguration()
            config.frameSemantics = .sceneDepth
            if aligning, let map = dataset.readMap() {
                config.initialWorldMap = map
                usingMap = true
                update("正在恢复原空间，请缓慢移动")
            }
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
        UIApplication.shared.isIdleTimerDisabled = false
        failure = message
        guard message == nil, dataset.project.sensor == .lidar, !dataset.project.simulated, !aligning,
            hasNewFrames || busy, let frame = session.currentFrame, case .normal = frame.camera.trackingState,
            frame.worldMappingStatus == .mapped || frame.worldMappingStatus == .extending
        else {
            session.pause()
            if !busy { done = true }
            return
        }
        savingMap = true
        let origin = projectFromSession.inverse
        session.getCurrentWorldMap { [weak self] map, _ in
            DispatchQueue.main.async {
                guard let self, self.savingMap else { return }
                self.session.pause()
                guard let map else {
                    self.mapFinished()
                    return
                }
                self.persistingMap = true
                self.io.async { [dataset = self.dataset] in
                    try? dataset.writeMap(map, origin: origin)
                    DispatchQueue.main.async { self.mapFinished() }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if self?.persistingMap == false { self?.mapFinished() }
        }
    }

    private func mapFinished() {
        guard savingMap else { return }
        session.pause()
        savingMap = false
        if !busy { done = true }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        stop("相机被中断，已结束本次采集。")
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        stop(error.localizedDescription)
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard running, !inspecting, matching == nil, frame.timestamp > switchingUntil else { return }
        let camera = frame.camera
        guard case .normal = camera.trackingState else {
            if !locating { locating = true }
            guide.clear()
            previousPreview = nil
            if aligning {
                gate = OverlapGate()
                canMerge = false
            }
            update(aligning && usingMap ? "请回到扫描过的位置，缓慢移动以恢复定位" : "定位中，请缓慢移动并对准有纹理的表面")
            return
        }
        if aligning {
            verify(frame)
            if !candidate && !usingMap { update("请对准参考图后点三点对齐") }
            return
        }
        let time = frame.timestamp
        let pose = projectFromSession * camera.transform
        if locating { locating = false }
        guide.refresh(frame, pose: pose)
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
            view: camera.viewMatrix(for: .landscapeRight) * projectFromSession.inverse, k: camera.intrinsics,
            sessionID: sessionID)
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
            var observation = packet
            observation.motionPixels = motion
            let result = Result {
                try observation.write(to: dataset, number: next, manual: manual, context: context)
            }
            if case .success(.some(let saved)) = result,
                let surface = SurfaceGrid(
                    depth: packet.depth, confidence: packet.confidence, rgb: packet.rgb,
                    k: packet.k, pose: packet.pose, targetWidth: 128)
            {
                let quality = PhotoQuality(encoded: saved.qualityTiles) ?? PhotoQuality(fill: .soft)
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
        if finishing && !savingMap { done = true }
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
                for i in count..<(count + 12) {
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
                        calibration: nil, pose: pose, view: pose.inverse, k: k, sessionID: sessionID)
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
    init(front: Bool, previous: MeasuredMesh?) { mesh = previous ?? MeasuredMesh(front: front) }
    func add(
        _ grid: SurfaceGrid, pose: simd_float4x4, k: simd_float3x3, image: SIMD2<Float>,
        quality: PhotoQuality, motion: Float
    ) -> MeshSnapshot {
        mesh.integrate(grid, pose: pose, k: k, image: image, quality: quality, motion: motion)
        return mesh.snapshot()
    }
}
