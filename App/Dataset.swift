import Foundation
import simd

enum Sensor: String, Codable, CaseIterable {
    case lidar, trueDepth
    var title: String { self == .lidar ? "后置 LiDAR" : "前置 TrueDepth" }
    var purpose: String { self == .lidar ? "整屋采集" : "近景细节" }
}

struct Project: Identifiable, Codable {
    let id: UUID
    let name: String
    let sensor: Sensor
    let created: Date
    let simulated: Bool
    let spacingMeters: Float
    let angleDegrees: Float

    init(name: String, sensor: Sensor, dense: Bool, simulated: Bool = false) {
        id = UUID()
        created = Date()
        self.name = name
        self.sensor = sensor
        self.simulated = simulated
        spacingMeters = (sensor == .lidar ? 0.16 : 0.05) * (dense ? 0.5 : 1)
        angleDegrees = dense ? 5 : 10
    }

    func accepts(pose: simd_float4x4, time: Double, previous: (simd_float4x4, Double)?) -> Bool {
        guard let (last, t) = previous else { return true }
        guard time - t >= 0.45 else { return false }
        let distance = simd_distance(pose.columns.3, last.columns.3)
        let rotation = simd_quatf(last).inverse * simd_quatf(pose)
        return distance >= spacingMeters || abs(rotation.real) <= cos(angleDegrees * .pi / 360)
    }

    var zipName: String {
        let safe = String(name.prefix(48)).components(
            separatedBy: CharacterSet(charactersIn: "/\\:<>|?*\"").union(.controlCharacters)
        ).joined(separator: "_")
        return "RoomAtlas-\(safe)-\(id.uuidString.prefix(8)).zip"
    }
}

extension simd_float4x4 {
    var rows: [[Float]] { (0..<4).map { r in (0..<4).map { c in self[c, r] } } }
}

struct Calibration: Codable {
    let intrinsicMatrix: [[Float]]
    let referenceWidth, referenceHeight: Double
    let distortionCenter: [Double]
    let lensDistortion, inverseLensDistortion: [Float]?
    let extrinsicMatrix: [[Float]]
    let filtered: Bool
}

struct Sample: Codable, Identifiable {
    let id: Int
    let timestamp, depthTimestamp: Double
    let exposureSeconds: Double
    let manual: Bool
    let w, h, depthWidth, depthHeight: Int
    let fl_x, fl_y, cx, cy: Float
    let transform_matrix: [[Float]]
    let viewLandscapeRight: [[Float]]
    let calibration: Calibration?
    let centerDepthMeters: Float?
    let file_path, depthFile: String
    let confidenceFile: String?
    let validDepthFraction: Double
    var sessionID: UUID?
    var motionPixels: Float?
    var qualityTiles: [Int]?
    var pose: simd_float4x4 {
        var p = matrix_identity_float4x4
        for r in 0..<4 { for c in 0..<4 { p[c, r] = transform_matrix[r][c] } }
        return p
    }
    var intrinsics: simd_float3x3 {
        simd_float3x3(columns: ([fl_x, 0, 0], [0, fl_y, 0], [cx, cy, 1]))
    }
    var imageSize: SIMD2<Float> { [Float(w), Float(h)] }

    static func folder(_ id: Int) -> String { String(format: "frames/%06d", id) }
    var position: SIMD3<Float> { [transform_matrix[0][3], transform_matrix[1][3], transform_matrix[2][3]] }

    init(
        id: Int, time: Double, depthTime: Double, exposure: Double, manual: Bool,
        width: Int, height: Int, depthWidth: Int, depthHeight: Int, k: simd_float3x3,
        pose: simd_float4x4, view: simd_float4x4, calibration: Calibration?,
        center: Float?, validFraction: Double, hasConfidence: Bool
    ) {
        self.id = id
        timestamp = time
        depthTimestamp = depthTime
        exposureSeconds = exposure
        self.manual = manual
        w = width
        h = height
        self.depthWidth = depthWidth
        self.depthHeight = depthHeight
        fl_x = k[0, 0]
        fl_y = k[1, 1]
        cx = k[2, 0]
        cy = k[2, 1]
        transform_matrix = pose.rows
        viewLandscapeRight = view.rows
        self.calibration = calibration
        centerDepthMeters = center
        validDepthFraction = validFraction
        let base = Self.folder(id)
        file_path = base + "/rgb.jpg"
        depthFile = base + "/depth.f32"
        confidenceFile = hasConfidence ? base + "/confidence.u8" : nil
    }
}

struct DatasetError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

struct Dataset {
    let project: Project
    let base: URL
    static var library: URL { URL.applicationSupportDirectory.appending(path: "RoomAtlas") }
    static let manager = FileManager.default
    var root: URL { base.appending(path: project.id.uuidString) }
    var zip: URL { URL.documentsDirectory.appending(path: project.zipName) }

    var privateState: URL { base.appending(path: ".local-" + project.id.uuidString) }
    var worldMapURL: URL { privateState.appending(path: "room.worldmap") }
    func archiveURL(_ frames: [Sample]) -> URL {
        guard Set(frames.map(\.sessionID)).count > 1 else { return zip }
        return zip.deletingPathExtension().appendingPathExtension("\(frames.count)-frames.zip")
    }
    func checkNextID(_ expected: Int) throws {
        let files = try Self.manager.contentsOfDirectory(atPath: root.appending(path: "frames").path)
        guard files.count + 1 == expected,
            !Self.manager.fileExists(atPath: root.appending(path: Sample.folder(expected)).path)
        else {
            throw DatasetError("已有项目发生变化，请重新打开后再补扫。")
        }
    }

    init(_ project: Project, base: URL = Self.library) {
        self.project = project
        self.base = base
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func list(in base: URL = library) throws -> [Project] {
        try manager.createDirectory(at: base, withIntermediateDirectories: true)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try manager.contentsOfDirectory(at: base, includingPropertiesForKeys: nil).compactMap { url in
            guard let id = UUID(uuidString: url.lastPathComponent),
                let data = try? Data(contentsOf: url.appending(path: "project.json")),
                let project = try? decoder.decode(Project.self, from: data), project.id == id,
                manager.fileExists(atPath: url.appending(path: "frames/000001/camera.json").path)
            else { return nil }
            return project
        }.sorted { $0.created > $1.created }
    }

    func samples() throws -> [Sample] {
        let paths = try Self.manager.contentsOfDirectory(
            at: root.appending(path: "frames"), includingPropertiesForKeys: nil)
        return try paths.sorted { $0.path < $1.path }.enumerated().map { index, path in
            let frame = try JSONDecoder().decode(
                Sample.self, from: Data(contentsOf: path.appending(path: "camera.json")))
            let folder = Sample.folder(index + 1)
            guard frame.id == index + 1, path.lastPathComponent == String(format: "%06d", index + 1),
                frame.file_path == folder + "/rgb.jpg", frame.depthFile == folder + "/depth.f32",
                frame.confidenceFile == nil || frame.confidenceFile == folder + "/confidence.u8",
                frame.transform_matrix.count == 4, frame.transform_matrix.allSatisfy({ $0.count == 4 }),
                frame.fl_x > 0, frame.fl_y > 0, frame.w > 0, frame.h > 0,
                (1...8192).contains(frame.depthWidth), (1...8192).contains(frame.depthHeight)
            else { throw DatasetError("第 \(index+1) 帧不完整，已阻止补扫。") }
            return frame
        }
    }

    // Publish a frame only after every component is on disk. Staging stays outside the ZIP.
    func append(_ frame: Sample, jpeg: Data, depth: Data, confidence: Data?) throws {
        let size = frame.depthWidth * frame.depthHeight
        guard !jpeg.isEmpty, depth.count == size * 4, size > 0,
            (frame.confidenceFile == nil && confidence == nil)
                || (frame.confidenceFile != nil && confidence?.count == size)
        else {
            throw DatasetError("图像和深度尺寸不一致。")
        }
        let fm = Self.manager
        if frame.id == 1 {
            guard !fm.fileExists(atPath: root.appending(path: "project.json").path) else {
                throw DatasetError("禁止覆盖已有项目。")
            }
            try fm.createDirectory(at: root.appending(path: "frames"), withIntermediateDirectories: true)
            try Self.encode(project).write(to: root.appending(path: "project.json"), options: .atomic)
        }
        let target = root.appending(path: Sample.folder(frame.id))
        let staging = base.appending(path: ".writing-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        try jpeg.write(to: staging.appending(path: "rgb.jpg"))
        try depth.write(to: staging.appending(path: "depth.f32"))
        try confidence?.write(to: staging.appending(path: "confidence.u8"))
        try Self.encode(frame).write(to: staging.appending(path: "camera.json"))
        try fm.moveItem(at: staging, to: target)
    }

    struct Manifest: Encodable {
        // Additive format revision. Keep the v1 names, paths and matrix convention.
        let schemaVersion = 1
        let format = "org.roomatlas.rgbd"
        let formatVersion = "1.1"
        let units = ["depth": "m", "translation": "m", "intrinsics": "px", "time": "s"]
        let coordinates = [
            "pose": "camera_to_world", "matrixStorage": "row_major", "vector": "column",
            "cameraAxes": "right_up_back", "worldUp": "+Y", "imageOrigin": "top_left",
            "pixelCenter": "half_integer", "timeBase": "device_monotonic",
        ]
        let depthEncoding = [
            "type": "float32", "endianness": "little", "layout": "row_major_packed",
            "invalid": "nonfinite_or_nonpositive", "confidence": "uint8_0_low_1_medium_2_high",
        ]
        let source: String
        let frameCount: Int
        let camera_model = "PINHOLE"
        let project: Project
        let frames: [Sample]
    }

    func export(to target: URL) throws {
        let frames = try samples()
        guard !frames.isEmpty else { throw DatasetError("项目还没有采集数据。") }
        for (index, frame) in frames.enumerated() {
            let count = frame.depthWidth * frame.depthHeight
            func size(_ path: String) throws -> Int? {
                try root.appending(path: path).resourceValues(forKeys: [.fileSizeKey]).fileSize
            }
            guard frame.id == index + 1, try (size(frame.file_path) ?? 0) > 0,
                try size(frame.depthFile) == 4 * count,
                try frame.confidenceFile.map({ try size($0) == count }) ?? true
            else {
                throw DatasetError("第 \(frame.id) 帧不完整，未生成压缩包。")
            }
        }
        let manifest = Manifest(
            source: project.simulated
                ? "synthetic" : (project.sensor == .lidar ? "ARKit.sceneDepth" : "AVDepthData"),
            frameCount: frames.count, project: project, frames: frames)
        try Self.encode(manifest).write(to: root.appending(path: "transforms.json"), options: .atomic)
        try Self.guide.write(to: root.appending(path: "README.txt"), atomically: true, encoding: .utf8)
        let fm = Self.manager
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = target.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).zip")
        defer { try? fm.removeItem(at: temp) }
        var error: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(readingItemAt: root, options: .forUploading, error: &error) { archive in
            do { try fm.copyItem(at: archive, to: temp) } catch { failure = error }
        }
        if let problem = error ?? failure as NSError? { throw problem }
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: temp)
        } else {
            try fm.moveItem(at: temp, to: target)
        }
    }

    static let guide = """
        RoomAtlas RGB-D 1.1 | Capture for desktop reconstruction
        Use the directory containing transforms.json as the root. project.simulated=true means test data only.
        frames/NNNNNN/ contains one synchronized observation. camera.json repeats its entry in transforms.json.
        timestamp and depthTimestamp: device monotonic seconds within each sessionID, not UTC. exposureSeconds: RGB exposure.
        rgb.jpg: camera raster in native sensor order, no UI crop, rotation or preview mirroring applied.
        w,h,fl_x,fl_y,cx,cy: RGB dimensions and ARCamera intrinsics in pixels. PINHOLE is an approximation.
        sessionID changes at each resume (missing on legacy frames). Order by id across sessions.
        transform_matrix: camera to original project world as four ROWS. Multiply a column vector on the left by this
        matrix to go from camera to ARKit world. Translation in last column, meters, +Y up. Each project
        has a NEW local origin. viewLandscapeRight: original project world to landscape-right view.
        depth.f32: depthHeight rows x depthWidth, little-endian IEEE754 Float32 meters, no padding.
        Reject nonfinite or <=0 samples. confidence.u8 when present: same dimensions, 0 low, 1 medium, 2 high.
        Rear LiDAR sceneDepth: for depth index (i,j), u=(i+0.5)*w/depthWidth, v=(j+0.5)*h/depthHeight.
        For z=depth[j,i], world = transform_matrix @ [(u-cx)*z/fl_x, -(v-cy)*z/fl_y, -z, 1].
        Front TrueDepth: capturedDepthData converted to absolute meters, not sceneDepth. Check time offset,
        image axes and distortion before fusion. calibration (if supplied) contains AVFoundation depth
        intrinsics, reference size, extrinsics (translation mm), distortion center and radial lookup tables.
        No face anchors are stored. Do not combine front/rear projects without registration.
        Positions are tracking estimates. Refine poses and verify scale on the desktop before training.
        """
}
