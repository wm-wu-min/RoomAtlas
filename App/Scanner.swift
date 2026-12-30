import SwiftUI

struct Scanner: View {
    @Environment(\.scenePhase) private var phase
    @StateObject private var camera: Camera
    @AppStorage("RoomAtlas.guide") private var intensity = 2
    let finish: (Bool) -> Void
    init(project: Project, resume: ResumeRequest? = nil, finish: @escaping (Bool) -> Void) {
        _camera = StateObject(wrappedValue: Camera(project: project, resume: resume))
        self.finish = finish
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if camera.dataset.project.simulated {
                #if targetEnvironment(simulator)
                    if CommandLine.arguments.contains("--guide-preview") {
                        Color(white: 0.44).ignoresSafeArea()
                        RoomDrawing().aspectRatio(1.44, contentMode: .fit).opacity(0.48)
                    } else {
                        ProgressView().tint(.white)
                    }
                #endif
            } else {
                CameraPreview(
                    session: camera.session, mesh: camera.mesh, generation: camera.generation,
                    intensity: camera.locating ? 0 : (camera.aligning ? 2 : intensity),
                    projectFromSession: camera.projectFromSession
                ).ignoresSafeArea()
            }
            GuideOverlay(guide: camera.guide, intensity: intensity).ignoresSafeArea()
            LinearGradient(
                colors: [.black.opacity(0.75), .clear, .clear, .black.opacity(0.85)], startPoint: .top,
                endPoint: .bottom
            ).ignoresSafeArea()
            Image(systemName: "plus").font(.title2).shadow(radius: 2)
            VStack(spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(camera.dataset.project.name).font(.headline).lineLimit(1)
                        Text(camera.dataset.project.sensor.title).font(.caption)
                    }
                    Spacer()
                    if !camera.aligning {
                        Menu {
                            Picker("辅助线", selection: $intensity) {
                                Text("标准").tag(2)
                                Text("淡显").tag(1)
                                Text("关闭").tag(0)
                            }
                        } label: {
                            Image(systemName: intensity > 0 ? "square.grid.3x3" : "eye.slash")
                                .font(.title3).frame(width: 44, height: 44)
                                .background(.black.opacity(0.35), in: Circle())
                        }.accessibilityLabel("辅助线")
                    }
                    Button(!camera.hasNewFrames ? "退出" : "结束") { camera.stop() }
                        .font(.headline).padding(.horizontal, 19).padding(.vertical, 11).background(
                            .white, in: Capsule()
                        )
                        .foregroundStyle(Color.ink)
                }
                HStack {
                    Label("\(camera.count) 帧", systemImage: "photo.on.rectangle")
                    Spacer()
                    if let value = camera.last?.centerDepthMeters {
                        Text("上帧中心 \(value,specifier:"%.2f") m")
                    }
                }.font(.subheadline.monospacedDigit())
                if !camera.aligning {
                    GuideLegend(guide: camera.guide, intensity: intensity)
                    if camera.mesh.full { Text("预览缓存已满，原始采集仍在继续").font(.caption) }
                    HStack {
                        Spacer()
                        Button {
                            camera.inspect()
                        } label: {
                            Label("检查结构", systemImage: "cube.transparent")
                                .font(.subheadline.bold()).padding(11).background(
                                    .black.opacity(0.46), in: Capsule())
                        }.disabled(camera.mesh.count == 0).opacity(camera.mesh.count == 0 ? 0.45 : 1)
                    }
                }
                Spacer()
                Text(camera.finishing ? "正在保存" : camera.status)
                    .font(.subheadline).multilineTextAlignment(.center)
                    .padding(.vertical, 10).padding(.horizontal, 16).background(
                        .black.opacity(0.55), in: Capsule())
                if camera.aligning {
                    AlignmentControls(camera: camera)
                } else {
                    let p = camera.position
                    Text(String(format: "X %+.2f   Y %+.2f   Z %+.2f m", p.x, p.y, p.z))
                        .font(.system(.footnote, design: .monospaced)).shadow(radius: 2)
                    HStack {
                        Button {
                            camera.automatic.toggle()
                        } label: {
                            VStack(spacing: 8) {
                                Image(systemName: camera.automatic ? "pause.circle" : "play.circle").font(.title)
                                Text(camera.automatic ? "暂停自动" : "恢复自动").font(.caption)
                            }.frame(width: 80)
                        }
                        Spacer()
                        Button {
                            camera.requested = true
                        } label: {
                            VStack(spacing: 6) {
                                Circle().fill(camera.requested ? .gray : .white).frame(width: 60, height: 60)
                                    .padding(
                                        5
                                    )
                                    .overlay(Circle().stroke(.white, lineWidth: 3))
                                Text(camera.requested ? "等待同步" : "手动补拍").font(.caption)
                            }
                        }.disabled(camera.requested)
                        Spacer()
                        Group {
                            if let last = camera.last {
                                Thumbnail(
                                    url: camera.dataset.root.appending(path: last.file_path), size: 58,
                                    front: camera.dataset.project.sensor == .trueDepth)
                            } else {
                                Image(systemName: "photo").font(.title2)
                            }
                        }.frame(width: 80)
                    }.padding(.bottom, 12)
                }
            }.padding(20).disabled(camera.finishing)
        }
        .overlay {
            if camera.inspecting {
                MeshInspector(mesh: camera.mesh, pose: camera.inspectPose) { camera.inspecting = false }
            }
        }
        .foregroundStyle(.white)
        .task {
            #if targetEnvironment(simulator)
                if camera.dataset.project.simulated {
                    await camera.simulate()
                    return
                }
            #endif
            await camera.start()
        }
        .sheet(item: $camera.matching) { pair in
            ManualMatch(pair: pair) { camera.acceptMatch($0) }
        }
        .onChange(of: phase) { _, new in
            if new == .background { camera.stop() }
        }
        .onChange(of: camera.done) { _, done in
            if done && camera.failure == nil { finish(camera.hasNewFrames) }
        }
        .alert("采集已停止", isPresented: Binding(get: { camera.done && camera.failure != nil }, set: { _ in })) {
            if camera.denied {
                Button("前往设置") {
                    finish(false)
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
            Button(!camera.hasNewFrames ? "返回" : "查看已保存数据") { finish(camera.hasNewFrames) }
        } message: {
            Text(camera.failure ?? "")
        }
    }
}
