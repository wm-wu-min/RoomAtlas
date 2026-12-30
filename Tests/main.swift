import Foundation
import simd

var pit = MeasuredMesh(front: false)
PitFixture.add(0, to: &pit, missing: true)
assert(pit.snapshot().confirmed.isEmpty)
PitFixture.add(0, to: &pit, missing: true)
assert(pit.snapshot().confirmed.isEmpty)
func countInside(_ snap: MeshSnapshot, _ check: (SIMD3<Float>) -> Bool) -> Int {
    (snap.confirmed + snap.provisional).filter { check(snap.vertices[Int($0)]) }.count
}
assert(countInside(pit.snapshot()) { abs($0.x) < 0.32 && abs($0.y) < 0.19 } == 0)
PitFixture.add(0, to: &pit, flat: true)
for x: Float in [-0.55, 0.55, 0, -0.35, 0.35] { PitFixture.add(x, to: &pit) }
let measured = pit.snapshot()
assert(!measured.confirmed.isEmpty)
assert(countInside(measured) { abs($0.x) < 0.27 && abs($0.y) < 0.15 && $0.z > -1.7 } == 0)
assert(countInside(measured) { $0.z < -2.04 } > 80)
assert(countInside(measured) { $0.z < -1.68 && $0.z > -1.99 && abs($0.x) > 0.38 } > 30)
for part in [measured.confirmed, measured.provisional] {
    for i in stride(from: 0, to: part.count, by: 3) {
        let depths = part[i...i + 2].map { measured.vertices[Int($0)].z }
        assert(depths.max()! - depths.min()! < 0.115)
    }
}

let base = URL(fileURLWithPath: CommandLine.arguments[1])
let project = Project(name: "客厅/白天", sensor: .lidar, dense: false, simulated: true)
let store = Dataset(project, base: base)
var pose = matrix_identity_float4x4
let start = (pose, 0.0)
assert(project.accepts(pose: pose, time: 0, previous: nil))
assert(!project.accepts(pose: pose, time: 1, previous: start))
pose[3, 0] = 0.2
assert(!project.accepts(pose: pose, time: 0.1, previous: start))
assert(project.accepts(pose: pose, time: 0.5, previous: start))
let rotated = simd_float4x4(simd_quatf(angle: .pi / 12, axis: [0, 1, 0]))
assert(project.accepts(pose: rotated, time: 1, previous: start))
try FileManager.default.createDirectory(at: store.privateState, withIntermediateDirectories: true)
try Data([0]).write(to: store.worldMapURL)
let archive = base.appending(path: project.zipName)
for id in 1...2 {
    var frame = Sample(
        id: id, time: Double(id), depthTime: Double(id), exposure: 0.01,
        manual: false, width: 4, height: 4, depthWidth: 2, depthHeight: 2,
        k: matrix_identity_float3x3, pose: pose, view: pose.inverse,
        calibration: nil, center: 1, validFraction: 1, hasConfidence: true)
    if id == 2 { frame.sessionID = UUID() }
    do {
        try store.append(frame, jpeg: Data([1]), depth: Data(), confidence: nil)
        assertionFailure()
    } catch is DatasetError {}
    try store.append(
        frame, jpeg: Data([1]), depth: [Float(1), 2, 3, 4].withUnsafeBytes { Data($0) },
        confidence: Data([1, 1, 2, 2]))
    try store.export(to: archive)
}
let projects = try Dataset.list(in: base)
let frames = try store.samples()
assert(projects.first?.id == project.id && frames.count == 2 && frames[0].position.x == 0.2)
assert(frames.first?.sessionID == nil && frames.last?.sessionID != nil)
assert(store.archiveURL([frames[0]]) == store.zip)
assert(store.archiveURL(frames) != store.zip)
try store.checkNextID(3)
do {
    try store.checkNextID(2)
    assertionFailure()
} catch is DatasetError {}
let replay = try SavedSurface(dataset: store, frame: frames[0]).grid()
assert(replay.point(u: 0.8, v: 0.8)?.z == -4)
try Data().write(to: store.root.appending(path: frames[1].depthFile))
do {
    try store.export(to: archive)
    assertionFailure()
} catch is DatasetError {}
print(archive.path)

// Revisit a saved wall, then walk past it and check the more distant surface.
func wall(_ x: Float = 0, z: Float = 2) -> SurfaceGrid {
    var transform = matrix_identity_float4x4
    transform.columns.3.x = x
    let k = simd_float3x3(columns: ([500, 0, 0], [0, 500, 0], [320, 240, 1]))
    return SurfaceGrid(width: 160, height: 120, targetWidth: 128, rgbSize: [640, 480], k: k, pose: transform) {
        _, _ in z
    }
}
let mixed = PhotoQuality(width: 960, height: 720) { x, y in
    if x < 240 { return 8 }
    if x < 480 { return 253 }
    if x < 720 { return Int(130 + 80 * sin(Double(x) / 9)) }
    return (x / 6 + y / 6).isMultiple(of: 2) ? 45 : 185
}
assert(mixed.at([0.1, 0.5]) == .dark)
assert(mixed.at([0.35, 0.5]) == .bright)
assert(mixed.at([0.6, 0.5]) == .soft)
assert(mixed.at([0.85, 0.5]) == .captured)
let flat = PhotoQuality(width: 960, height: 720) { _, _ in 128 }
assert(flat.at([0.5, 0.5]) == .captured)
var coverage = SurfaceMap(front: false)
let plane = wall()
let point = plane.nodes[60 * plane.width + 20]
assert(coverage.state(point) == .missing)
coverage.record(plane, quality: mixed)
assert(coverage.state(point) == .dark)
assert(coverage.state(wall(z: 3).nodes[60 * plane.width + 20]) == .missing)
assert(coverage.state(wall(z: .nan).nodes[0]) == .unknown)
assert(coverage.state(wall(4).nodes[0]) == .missing)
coverage.record(plane, quality: flat)
coverage.record(plane, quality: mixed)
assert(coverage.state(point) == .captured)
assert(coverage.state(wall(0.16).nodes[60 * plane.width + 10]) == .captured)
var blurred = SurfaceMap(front: false)
blurred.record(plane, quality: flat, motion: 9)
assert(blurred.state(point) == .soft)

let anchors: [SIMD3<Float>] = [[0, 0, -1], [0.6, 0, -1], [0, 0.7, -1.4]]
let spin = simd_quatf(angle: 1.12, axis: [0, 1, 0])
let corresponding = anchors.map { spin.act($0) + SIMD3<Float>(1, 2, -3) }
let fit = try Alignment.solve(local: anchors, project: corresponding, front: false)
assert(fit.rms < 0.00001)
for i in anchors.indices {
    assert(simd_distance(fit.transform * SIMD4(anchors[i], 1), SIMD4(corresponding[i], 1)) < 0.00001)
}
var incorrect = corresponding
incorrect[0].x += 1
do {
    _ = try Alignment.solve(local: anchors, project: incorrect, front: false)
    assertionFailure()
} catch is DatasetError {}
do {
    _ = try Alignment.solve(local: [.zero, .zero, .zero], project: corresponding, front: false)
    assertionFailure()
} catch is DatasetError {}
var gate = OverlapGate()
var previousRoom = SurfaceMap(front: false)
previousRoom.record(plane, quality: flat)
for _ in 0..<3 {
    gate.sample(plane, map: previousRoom)
    assert(!gate.ready)
}
gate.sample(plane, map: previousRoom)
assert(gate.ready)
gate.sample(wall(z: 3), map: previousRoom)
assert(!gate.ready && gate.fraction == 0)
assert(PhotoQuality(encoded: mixed.encoded)?.encoded == mixed.encoded)
