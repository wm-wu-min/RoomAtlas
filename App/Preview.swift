import ARKit
import SwiftUI

private func modelNode(_ mesh: MeshSnapshot, inspection: Bool, confirmedOnly: Bool = false) -> SCNNode {
    let root = SCNNode()
    root.name = "measured"
    guard mesh.count > 0 else { return root }
    let source = SCNGeometrySource(
        data: mesh.vertices.withUnsafeBytes { Data($0) }, semantic: .vertex,
        vectorCount: mesh.vertices.count, usesFloatComponents: true, componentsPerVector: 3,
        bytesPerComponent: 4, dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride)
    var groups: [([UInt32], UIColor)] = [(mesh.confirmed, UIColor(red: 0.08, green: 1, blue: 0.73, alpha: 1))]
    if !confirmedOnly {
        groups.append((mesh.provisional, UIColor(red: 0.24, green: 0.70, blue: 1, alpha: 1)))
        groups.append((mesh.retake, .systemOrange))
    }
    for (indices, tint) in groups where !indices.isEmpty {
        let element = SCNGeometryElement(indices: indices, primitiveType: .triangles)
        for wire in [false, true] {
            let geometry = SCNGeometry(sources: [source], elements: [element])
            let material = SCNMaterial()
            material.isDoubleSided = true
            material.lightingModel = .constant
            material.fillMode = wire ? .lines : .fill
            material.diffuse.contents = wire ? tint : (inspection ? tint.withAlphaComponent(0.24) : tint)
            material.transparency = wire ? (inspection ? 0.9 : 0.54) : (inspection ? 1 : 0.075)
            material.writesToDepthBuffer = !wire
            material.readsFromDepthBuffer = true
            geometry.materials = [material]
            let node = SCNNode(geometry: geometry)
            node.renderingOrder = wire ? 2 : 1
            root.addChildNode(node)
        }
    }
    return root
}

struct CameraPreview: UIViewRepresentable {
    let session: ARSession
    let mesh: MeshSnapshot
    let generation: Int
    let intensity: Int
    let projectFromSession: simd_float4x4
    final class Coordinator { var shown = -1 }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.automaticallyUpdatesLighting = false
        view.session = session
        return view
    }
    func updateUIView(_ view: ARSCNView, context: Context) {
        let root = view.scene.rootNode
        if context.coordinator.shown != generation {
            root.childNode(withName: "measured", recursively: false)?.removeFromParentNode()
            root.addChildNode(modelNode(mesh, inspection: false))
            context.coordinator.shown = generation
        }
        let node = root.childNode(withName: "measured", recursively: false)
        node?.simdTransform = projectFromSession.inverse
        node?.opacity =
            [0.0, 0.48, 1.0][min(2, max(0, intensity))]
    }
}

struct OrbitModel: UIViewRepresentable {
    let mesh: MeshSnapshot
    let pose: simd_float4x4
    let confirmedOnly: Bool
    final class Coordinator { var last: Bool? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.scene = SCNScene()
        view.backgroundColor = UIColor(red: 0.015, green: 0.027, blue: 0.055, alpha: 1)
        view.allowsCameraControl = true
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zNear = 0.008
        camera.camera?.zFar = 100
        camera.camera?.fieldOfView = 67
        view.scene?.rootNode.addChildNode(camera)
        camera.simdTransform = pose
        view.pointOfView = camera
        let viewMatrix = pose.inverse
        let center =
            mesh.vertices.min { a, b in
                func rank(_ p: SIMD3<Float>) -> Float {
                    let v = viewMatrix * SIMD4(p, 1)
                    return v.z < -0.05 ? (abs(v.x) + abs(v.y)) / (-v.z) : 1000
                }
                return rank(a) < rank(b)
            } ?? [0, 0, -1]
        view.defaultCameraController.automaticTarget = false
        view.defaultCameraController.target = SCNVector3(center.x, center.y, center.z)
        view.defaultCameraController.interactionMode = .orbitTurntable
        return view
    }
    func updateUIView(_ view: SCNView, context: Context) {
        guard context.coordinator.last != confirmedOnly, let root = view.scene?.rootNode else { return }
        root.childNode(withName: "measured", recursively: false)?.removeFromParentNode()
        root.addChildNode(modelNode(mesh, inspection: true, confirmedOnly: confirmedOnly))
        context.coordinator.last = confirmedOnly
    }
}

struct MeshInspector: View {
    let mesh: MeshSnapshot
    let pose: simd_float4x4
    var reviewing = false
    let close: () -> Void
    @State private var confirmedOnly = false
    @State private var reset = 0
    var body: some View {
        ZStack {
            OrbitModel(mesh: mesh, pose: pose, confirmedOnly: confirmedOnly).id(reset).ignoresSafeArea()
            VStack(spacing: 14) {
                HStack {
                    Text("已采集结构").font(.headline)
                    Spacer()
                    Button("复位") { reset += 1 }
                    Button(reviewing ? "返回项目" : "继续扫描", action: close).buttonStyle(.borderedProminent)
                }
                Picker("显示范围", selection: $confirmedOnly) {
                    Text("全部三角面").tag(false)
                    Text("仅多视角清晰面").tag(true)
                }.pickerStyle(.segmented)
                Text("青绿 · 多视角    蓝 · 待复扫    橙 · 建议补拍").font(.caption)
                Spacer()
                if confirmedOnly && mesh.confirmed.isEmpty { Text("尚无多视角清晰面，请换位置补扫") }
                Text("拖动旋转 · 捏合缩放 · 双指平移").font(.subheadline)
                Text(reviewing ? "空白处缺少三角面，返回项目可继续补扫。" : "已暂停拍摄。空白处缺少可显示的三角面。").font(.caption)
            }.foregroundStyle(.white).padding(18)
        }.preferredColorScheme(.dark)
    }
}
