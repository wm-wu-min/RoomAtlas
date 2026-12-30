import SwiftUI

struct Review: View {
    let project: Project
    var dataset: Dataset { Dataset(project) }
    @Environment(\.dismiss) private var dismiss
    @State private var frames: [Sample] = []
    @State private var selected = 0
    @State private var failure: String?
    @State private var busy = false
    @State private var exported = false
    @State private var confirm = false
    @State private var photo: Sample?
    @State private var model: ProjectModel?
    @State private var modelFailure: String?
    @State private var showModel = false
    @State private var request: ResumeRequest?
    @State private var reloadKey = 0
    @State private var changed = false

    @ViewBuilder private var preview: some View {
        if let model {
            VStack(alignment: .leading, spacing: 12) {
                if model.preview.count > 0 {
                    ZStack {
                        OrbitModel(mesh: model.preview, pose: model.thumbnailPose, confirmedOnly: false)
                            .allowsHitTesting(false).accessibilityHidden(true)
                        Button {
                            showModel = true
                        } label: {
                            Label("查看三维模型", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.subheadline.bold()).padding(10)
                                .background(.black.opacity(0.64), in: Capsule())
                                .foregroundStyle(.white).padding(10)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("查看三维模型")
                    }.frame(height: 194).clipShape(RoundedRectangle(cornerRadius: 18))
                } else {
                    Text("暂时没有可显示的三角面。").font(.subheadline)
                }
                if model.preview.full {
                    Text("预览已达到容量上限，完整原始帧仍会保留。").font(.footnote)
                } else if model.reduced {
                    Text("大场景已降低预览精度，原始帧保持不变。").font(.footnote)
                }
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(
                            project.simulated
                                ? "模拟数据 · 跳过定位"
                                : FileManager.default.fileExists(atPath: dataset.worldMapURL.path)
                                    ? "优先自动定位" : "需手动三点对齐"
                        ).font(.subheadline.bold())
                        Text("下方轨迹可选参考图 · 第 \(frames[selected].id) 帧").font(.caption).foregroundStyle(Color.muted)
                    }
                    Spacer()
                    Button(project.simulated ? "模拟补扫" : "继续补扫") {
                        request = ResumeRequest(model: model, reference: frames[selected])
                    }.buttonStyle(.borderedProminent).tint(Color.atlas).disabled(busy)
                }
            }
        } else if let modelFailure {
            Text(modelFailure).font(.subheadline).foregroundStyle(.orange)
        } else {
            ProgressView("正在从深度帧重建模型…").frame(maxWidth: .infinity, minHeight: 115)
        }
    }

    private func load() async {
        let data = dataset
        model = nil
        modelFailure = nil
        exported = false
        selected = 0
        frames = []
        do {
            let loaded = try await Task.detached { try data.samples() }.value
            try Task.checkCancellation()
            guard !loaded.isEmpty else { throw DatasetError("项目中没有已保存的帧。") }
            frames = loaded
            exported = FileManager.default.fileExists(atPath: data.archiveURL(loaded).path)
            let replay = Task.detached(priority: .userInitiated) { try ProjectModel.rebuild(data, frames: loaded) }
            model = try await withTaskCancellationHandler(
                operation: { try await replay.value }, onCancel: { replay.cancel() })
        } catch is CancellationError {} catch {
            if frames.isEmpty { failure = error.localizedDescription }
            modelFailure = "无法载入模型，已暂停补扫。" + error.localizedDescription
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let sample = frames.first, frames.indices.contains(selected) {
                        HStack {
                            Text(project.simulated ? "模拟数据" : project.sensor.title)
                            Spacer()
                            Text("\(frames.count) 帧 · \(sample.w) × \(sample.h)")
                        }.font(.subheadline.weight(.medium)).foregroundStyle(Color.muted)
                        preview
                        let frame = frames[selected]
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text("拍摄轨迹").font(.headline)
                                Spacer()
                                Text("俯视 · X / Z").foregroundStyle(Color.muted).font(.caption)
                            }
                            Track(frames: frames, selected: selected).frame(height: 165)
                            HStack(spacing: 12) {
                                Button {
                                    photo = frame
                                } label: {
                                    Thumbnail(
                                        url: dataset.root.appending(path: frame.file_path), size: 85,
                                        front: project.sensor == .trueDepth)
                                }
                                .accessibilityLabel("查看照片与深度")
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("第 \(frame.id) 帧 · " + (frame.manual ? "手动" : "自动")).font(
                                        .subheadline.bold())
                                    let p = frame.position
                                    Text(String(format: "(%.2f, %.2f, %.2f) m", p.x, p.y, p.z)).monospacedDigit()
                                    Text(
                                        "有效深度 \(Int(frame.validDepthFraction*100))% · \(frame.depthWidth) × \(frame.depthHeight)"
                                    )
                                }.font(.caption).foregroundStyle(Color.ink)
                            }
                            if frames.count > 1 {
                                Slider(
                                    value: Binding(get: { Double(selected) }, set: { selected = Int($0) }),
                                    in: 0...Double(frames.count - 1), step: 1
                                ).accessibilityLabel("选择帧")
                            }
                        }.padding().background(.white, in: RoundedRectangle(cornerRadius: 20))
                        VStack(alignment: .leading, spacing: 12) {
                            Label("相机原始画幅 JPEG", systemImage: "photo")
                            Label("每帧位姿、内参和时间戳 JSON", systemImage: "move.3d")
                            Label("逐像素深度 Float32（米）", systemImage: "square.3.layers.3d")
                            if frames.contains(where: { $0.confidenceFile != nil }) {
                                Label("深度置信度 UInt8", systemImage: "checkmark.seal")
                            }
                        }.font(.subheadline).foregroundStyle(Color.muted).padding(.horizontal, 5)
                        Text(
                            exported
                                ? "ZIP 已保存到“文件” → “我的 iPhone” → “空间图册”。" : "导出后，ZIP 会保存在“我的 iPhone”中的“空间图册”文件夹。"
                        )
                        .font(.footnote).foregroundStyle(exported ? Color.atlas : Color.muted)
                    } else if failure == nil {
                        ProgressView()
                    }
                }.padding(20)
            }.background(Color.paper).navigationTitle(project.name).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() }.disabled(busy) }
                    ToolbarItem(placement: .primaryAction) {
                        Button(role: .destructive) {
                            confirm = true
                        } label: {
                            Image(systemName: "trash")
                        }.disabled(busy)
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if !frames.isEmpty {
                        Group {
                            if exported {
                                ShareLink(item: dataset.archiveURL(frames)) {
                                    Label("分享 ZIP", systemImage: "square.and.arrow.up")
                                }
                            } else {
                                Button(action: export) {
                                    Label(busy ? "正在压缩…" : "导出 ZIP 到本机", systemImage: "archivebox")
                                }
                                .disabled(busy)
                            }
                        }.buttonStyle(Primary()).padding().background(.regularMaterial)
                    }
                }
                .task(id: reloadKey) {
                    if model == nil || changed {
                        changed = false
                        await load()
                    }
                }
                .fullScreenCover(isPresented: $showModel) {
                    if let model {
                        MeshInspector(mesh: model.preview, pose: model.overview, reviewing: true) {
                            showModel = false
                        }
                    }
                }
                .fullScreenCover(
                    item: $request,
                    onDismiss: {
                        if changed { reloadKey += 1 }
                    }
                ) { item in
                    Scanner(project: project, resume: item) { saved in
                        changed = saved
                        request = nil
                    }
                }
                .confirmationDialog("删除本机原始数据？已导出的 ZIP 会保留。", isPresented: $confirm, titleVisibility: .visible) {
                    Button("删除项目", role: .destructive) {
                        do {
                            if FileManager.default.fileExists(atPath: dataset.privateState.path) {
                                try FileManager.default.removeItem(at: dataset.privateState)
                            }
                            try FileManager.default.removeItem(at: dataset.root)
                            dismiss()
                        } catch { failure = error.localizedDescription }
                    }
                }
                .alert("操作失败", isPresented: Binding(get: { failure != nil }, set: { _ in failure = nil })) {
                    Button("好") {}
                } message: {
                    Text(failure ?? "")
                }
                .sheet(item: $photo) { frame in
                    FrameDetail(dataset: dataset, frame: frame)
                }
        }.interactiveDismissDisabled(busy)
    }

    func export() {
        busy = true
        let data = dataset
        Task {
            defer { busy = false }
            do {
                let target = data.archiveURL(frames)
                try await Task.detached(priority: .userInitiated) { try data.export(to: target) }.value
                exported = true
            } catch { failure = error.localizedDescription }
        }
    }
}

struct Track: View {
    let frames: [Sample]
    let selected: Int
    var body: some View {
        Canvas { context, size in
            let xs = frames.map { CGFloat($0.position.x) }
            let zs = frames.map { CGFloat($0.position.z) }
            let minX = xs.min() ?? 0
            let minZ = zs.min() ?? 0
            let dx = (xs.max() ?? 0) - minX
            let dz = (zs.max() ?? 0) - minZ
            let scale = min((size.width - 48) / max(0.1, dx), (size.height - 48) / max(0.1, dz))
            func point(_ i: Int) -> CGPoint {
                CGPoint(
                    x: size.width / 2 + (xs[i] - minX - dx / 2) * scale,
                    y: size.height / 2 + (zs[i] - minZ - dz / 2) * scale)
            }
            for x in stride(from: 8.0, to: size.width, by: 15) {
                for y in stride(from: 8.0, to: size.height, by: 15) {
                    context.fill(
                        Path(ellipseIn: CGRect(x: x, y: y, width: 1.6, height: 1.6)),
                        with: .color(.atlas.opacity(0.18)))
                }
            }
            var path = Path()
            for i in frames.indices {
                if i == 0 || frames[i].sessionID != frames[i - 1].sessionID {
                    path.move(to: point(i))
                } else {
                    path.addLine(to: point(i))
                }
            }
            context.stroke(path, with: .color(.atlas.opacity(0.65)), lineWidth: 2)
            for i in frames.indices {
                let p = point(i)
                context.fill(
                    Path(ellipseIn: CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5)), with: .color(.atlas))
            }
            let p = point(selected)
            context.fill(
                Path(ellipseIn: CGRect(x: p.x - 12, y: p.y - 12, width: 24, height: 24)),
                with: .color(.atlas.opacity(0.22)))
            context.fill(
                Path(ellipseIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)), with: .color(.atlas))
        }.background(Color.paper, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct FrameDetail: View {
    let dataset: Dataset
    let frame: Sample
    @State private var depth = false
    @Environment(\.dismiss) private var dismiss

    private var image: UIImage? {
        let orientation: UIImage.Orientation = dataset.project.sensor == .lidar ? .right : .left
        let root = dataset.root
        if !depth {
            guard let cg = UIImage(contentsOfFile: root.appending(path: frame.file_path).path)?.cgImage else {
                return nil
            }
            return UIImage(cgImage: cg, scale: 1, orientation: orientation)
        }
        let w = frame.depthWidth
        let h = frame.depthHeight
        guard let data = try? Data(contentsOf: root.appending(path: frame.depthFile)), data.count == 4 * w * h
        else { return nil }
        let range: Float = dataset.project.sensor == .lidar ? 5 : 1
        let pixels: [UInt8] = data.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Float.self).map { value in
                guard value.isFinite && value > 0 else { return 0 }
                return UInt8(255 - 230 * min(value / range, 1))
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
            let cg = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return UIImage(cgImage: cg, scale: 1, orientation: orientation)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                Picker("图层", selection: $depth) {
                    Text("照片").tag(false)
                    Text("深度").tag(true)
                }.pickerStyle(.segmented)
                if let image {
                    Image(uiImage: image).resizable().interpolation(depth ? .none : .high).scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                } else {
                    Text("无法读取图像")
                }
                if depth { Text("越近越亮，纯黑表示没有有效深度。").font(.caption).foregroundStyle(Color.muted) }
                Text(
                    "曝光 \(frame.exposureSeconds*1000,specifier:"%.1f") ms   ·   深度时间差 \((frame.depthTimestamp-frame.timestamp)*1000,specifier:"%.1f") ms"
                )
                .font(.footnote.monospacedDigit())
            }.padding().navigationTitle("第 \(frame.id) 帧").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { dismiss() } }
        }
    }
}
