import ARKit
import SwiftUI

struct MatchPair: Identifiable {
    let id = UUID()
    let old, live: UIImage
    let previous, current: SurfaceGrid
    let front: Bool
}

struct ManualMatch: View {
    let pair: MatchPair
    let accept: (Alignment) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var old: [SIMD2<Float>] = []
    @State private var new: [SIMD2<Float>] = []
    @State private var error = ""
    private var pickingOld: Bool { old.count == new.count }
    private func world(_ p: SIMD2<Float>, _ grid: SurfaceGrid) -> SIMD3<Float>? {
        let uv: SIMD2<Float> = pair.front ? [1 - p.y, p.x] : [p.y, 1 - p.x]
        return grid.point(u: uv.x, v: uv.y)
    }
    private func tile(_ image: UIImage, _ isOld: Bool) -> some View {
        let points = isOld ? old : new
        let active = pickingOld == isOld && new.count < 3
        return VStack {
            Text(isOld ? "原项目" : "本次取景").font(.subheadline.bold()).foregroundStyle(active ? Color.cyan : .white)
            Image(uiImage: image).resizable().scaledToFit()
                .overlay {
                    GeometryReader { geo in
                        ForEach(points.indices, id: \.self) { i in
                            Text("\(i+1)").font(.caption.bold()).foregroundStyle(.black)
                                .frame(width: 21, height: 21).background(.cyan, in: Circle())
                                .position(
                                    x: CGFloat(points[i].x) * geo.size.width,
                                    y: CGFloat(points[i].y) * geo.size.height)
                        }
                        Rectangle().fill(Color.clear).contentShape(Rectangle()).onTapGesture { pos in
                            guard active else { return }
                            let p = SIMD2<Float>(Float(pos.x / geo.size.width), Float(pos.y / geo.size.height))
                            guard world(p, isOld ? pair.previous : pair.current) != nil else {
                                error = "该点没有可靠深度，请改选附近的固定点。"
                                return
                            }
                            error = ""
                            if isOld { old.append(p) } else { new.append(p) }
                        }
                    }
                }.overlay(Rectangle().stroke(active ? Color.cyan : .clear, lineWidth: 2))
        }
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Text(new.count == 3 ? "检查三对标记是否对应" : "请在\(pickingOld ? "左图" : "右图")点选第 \(new.count+1) 个固定点")
                        .font(.headline)
                    HStack(alignment: .top) {
                        tile(pair.old, true)
                        tile(pair.live, false)
                    }
                    Text("按顺序在两张图中点同一位置。选三个分散、不在一条线上的固定细节，如墙面图案或柜门把手。避开反光和深度突变处。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if !error.isEmpty { Text(error).foregroundStyle(.orange).font(.subheadline) }
                    HStack {
                        Button("撤销一点") {
                            if pickingOld { new.removeLast() } else { old.removeLast() }
                            error = ""
                        }
                        .disabled(old.isEmpty)
                        Spacer()
                        Button("重新选点") {
                            old = []
                            new = []
                            error = ""
                        }
                    }
                    Button("核对空间位置") {
                        do {
                            let fit = try Alignment.solve(
                                local: new.compactMap { world($0, pair.current) },
                                project: old.compactMap { world($0, pair.previous) }, front: pair.front)
                            accept(fit)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }.buttonStyle(.borderedProminent).disabled(new.count != 3)
                }.padding()
            }.navigationTitle("三点对齐").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("重新取景") { dismiss() } } }
        }.preferredColorScheme(.dark)
    }
}

struct AlignmentControls: View {
    @ObservedObject var camera: Camera
    var body: some View {
        VStack(spacing: 12) {
            if let ref = camera.resume?.reference {
                HStack {
                    Thumbnail(
                        url: camera.dataset.root.appending(path: ref.file_path), size: 72,
                        front: camera.dataset.project.sensor == .trueDepth)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("参考第 \(ref.id) 帧 · 暂未写入").bold()
                        Text("回到熟悉的区域，对准相同的固定物体。").font(.footnote)
                    }
                }
            }
            HStack {
                Button(camera.usingMap ? "切换手动对齐" : "三点对齐") { camera.manualAlignment() }
                    .buttonStyle(.bordered)
                Button("确认重合，开始补扫") { camera.confirmResume() }
                    .buttonStyle(.borderedProminent).disabled(!camera.canMerge)
            }.font(.subheadline)
        }.padding(12).background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 18))
    }
}
