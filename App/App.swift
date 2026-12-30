import ImageIO
import SwiftUI

@main
struct RoomAtlas: App {
    var body: some Scene {
        WindowGroup { Library().tint(.atlas).preferredColorScheme(.light) }
    }
}

struct Primary: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).foregroundStyle(.white)
            .frame(maxWidth: .infinity).frame(height: 56)
            .background(Color.atlas.gradient, in: RoundedRectangle(cornerRadius: 17))
            .shadow(color: .atlas.opacity(0.18), radius: 10, y: 5)
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

struct Thumbnail: View {
    let url: URL
    var size: CGFloat = 65
    var front = false
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            Color.paper
            if let image { Image(uiImage: image).resizable().scaledToFill() }
        }
        .frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 12))
        .task(id: url) {
            image = await Task.detached(priority: .utility) { [url, front] in
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                    let cg = CGImageSourceCreateThumbnailAtIndex(
                        source, 0,
                        [
                            kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceThumbnailMaxPixelSize: 280,
                        ] as CFDictionary)
                else { return nil as UIImage? }
                return UIImage(cgImage: cg, scale: 1, orientation: front ? .left : .right)
            }.value
        }
    }
}

struct Library: View {
    @State private var projects: [Project] = []
    @State private var setup = false
    @State private var help = false
    @State private var active: Project?
    @State private var review: Project?
    @State private var pending: Project?
    @State private var error: String?

    private func reload() {
        do { projects = try Dataset.list() } catch { self.error = error.localizedDescription }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 21) {
                    HStack {
                        Image(systemName: "viewfinder.circle.fill").foregroundStyle(Color.atlas).font(.title)
                        Text("RoomAtlas").font(.system(size: 23, weight: .bold, design: .rounded))
                        Spacer()
                        Button {
                            help = true
                        } label: {
                            Image(systemName: "questionmark.circle").font(.title2).frame(width: 44, height: 44)
                        }.accessibilityLabel("采集指南")
                    }
                    VStack(spacing: 0) {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 7) {
                                Text("空间采集").font(.system(size: 30, weight: .bold))
                                Text("同步记录照片、相机位姿和深度").font(.subheadline).foregroundStyle(Color.muted)
                            }
                            Spacer()
                        }.padding(.horizontal, 20).padding(.top, 21)
                        RoomDrawing().aspectRatio(1.44, contentMode: .fit)
                        Button {
                            setup = true
                        } label: {
                            Label("新建项目", systemImage: "plus")
                        }
                        .buttonStyle(Primary()).padding(16)
                    }
                    .background(
                        LinearGradient(
                            colors: [.white, Color(red: 0.88, green: 0.92, blue: 1)], startPoint: .top,
                            endPoint: .bottom)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 26))
                    .overlay(RoundedRectangle(cornerRadius: 26).stroke(.blue.opacity(0.1)))
                    HStack {
                        Text("本机项目").font(.title3.bold())
                        Text("\(projects.count)").font(.subheadline.bold()).foregroundStyle(Color.muted)
                        Spacer()
                        Label("仅本地", systemImage: "lock").font(.caption).foregroundStyle(Color.muted)
                    }.padding(.top, 6)
                    if projects.isEmpty {
                        HStack(spacing: 16) {
                            Image(systemName: "folder").font(.title2).foregroundStyle(Color.atlas)
                                .frame(width: 48, height: 48).background(Color.paper, in: Circle())
                            VStack(alignment: .leading, spacing: 5) {
                                Text("还没有项目").font(.headline)
                                Text("完成采集后，在这里查看和导出 ZIP。")
                                    .font(.footnote).foregroundStyle(Color.muted)
                            }
                            Spacer(minLength: 0)
                        }.padding(18).background(.white, in: RoundedRectangle(cornerRadius: 20))
                    }
                    LazyVStack(spacing: 12) {
                        ForEach(projects) { project in
                            Button {
                                review = project
                            } label: {
                                HStack(spacing: 14) {
                                    Thumbnail(
                                        url: Dataset(project).root.appending(path: "frames/000001/rgb.jpg"),
                                        front: project.sensor == .trueDepth)
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(project.name).font(.headline).lineLimit(1)
                                        Text(project.simulated ? "模拟数据" : project.sensor.title).font(.caption)
                                            .foregroundStyle(Color.atlas)
                                        Text(project.created, format: .dateTime.month().day().hour().minute())
                                            .font(.caption).foregroundStyle(Color.muted)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(Color.muted)
                                }.padding(14).background(.white, in: RoundedRectangle(cornerRadius: 18))
                            }.buttonStyle(.plain)
                        }
                    }
                }.foregroundStyle(Color.ink).padding(.horizontal, 20).padding(.bottom, 24)
            }.background(Color.paper).toolbar(.hidden, for: .navigationBar)
                .onAppear { reload() }
                .sheet(isPresented: $help) { Guide() }
                .sheet(
                    isPresented: $setup,
                    onDismiss: {
                        active = pending
                        pending = nil
                    }
                ) {
                    Setup(number: projects.count + 1) { project in
                        pending = project
                        setup = false
                    }
                }
                .fullScreenCover(
                    item: $active,
                    onDismiss: {
                        reload()
                        review = pending
                        pending = nil
                    }
                ) { project in
                    Scanner(project: project) { saved in
                        pending = saved ? project : nil
                        active = nil
                    }
                }
                .sheet(item: $review, onDismiss: reload) { project in Review(project: project) }
                .alert("无法读取项目", isPresented: Binding(get: { error != nil }, set: { _ in error = nil })) {
                    Button("好") {}
                } message: {
                    Text(error ?? "")
                }
        }
    }
}

struct Setup: View {
    let number: Int
    let start: (Project) -> Void
    @State private var name = ""
    @State private var sensor: Sensor = Sensor.lidar.available || !Sensor.trueDepth.available ? .lidar : .trueDepth
    @State private var dense = false
    @Environment(\.dismiss) private var dismiss

    private var title: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "房间 \(number)" : String(trimmed.prefix(60))
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("项目名称") { TextField("房间 \(number)", text: $name).submitLabel(.done) }
                Section {
                    ForEach(Sensor.allCases, id: \.rawValue) { option in
                        Button {
                            sensor = option
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: option == .lidar ? "cube.transparent" : "camera.rotate")
                                    .font(.title2).frame(width: 32)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(option.title).font(.headline)
                                    Text(option.available ? option.purpose : "设备不支持").font(.caption)
                                        .foregroundStyle(Color.muted)
                                }
                                Spacer()
                                if sensor == option && option.available {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.atlas)
                                }
                            }.padding(.vertical, 5)
                        }.foregroundStyle(Color.ink).disabled(!option.available).opacity(
                            option.available ? 1 : 0.68)
                    }
                } header: {
                    Text("相机")
                } footer: {
                    Text(
                        sensor == .trueDepth
                            ? "前置用于近距离物体，定位时请勿遮挡后置相机。每个项目有独立的局部坐标系。" : "整屋建议使用后置 LiDAR。室内位置以本次启动时的原点为参照。")
                }
                Section {
                    Picker("自动拍摄", selection: $dense) {
                        Text("标准").tag(false)
                        Text("密集").tag(true)
                    }.pickerStyle(.segmented)
                } header: {
                    Text("自动拍摄间隔")
                } footer: {
                    let project = Project(name: title, sensor: sensor, dense: dense)
                    Text(
                        "移动约 \(project.spacingMeters*100,specifier:"%g") 厘米或转动 \(Int(project.angleDegrees))° 时拍摄。请慢速移动，保持相邻画面重叠。"
                    )
                }
                #if targetEnvironment(simulator)
                    Section {
                        Button("生成模拟采集项目") {
                            start(Project(name: title, sensor: .lidar, dense: dense, simulated: true))
                        }
                    }
                #endif
            }
            .navigationTitle("新建项目").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .safeAreaInset(edge: .bottom) {
                Button {
                    start(Project(name: title, sensor: sensor, dense: dense))
                } label: {
                    Label(sensor.available ? "开始采集" : "需要支持深度与定位的设备", systemImage: "viewfinder")
                }.buttonStyle(Primary()).disabled(!sensor.available).opacity(sensor.available ? 1 : 0.5).padding()
            }
        }
    }
}

struct Guide: View {
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section("01  选择相机") {
                    Text("整屋用后置 LiDAR，近物用前置 TrueDepth。使用前置时，后置相机也需要看见周围环境来定位。")
                }
                Section("02  走出视差") {
                    Text("在光线均匀时沿墙慢走，保持相邻照片大部分重叠。高低各绕一圈，再回到起点。不要只站在原地旋转。")
                    Text("跟踪不稳定时会跳过拍摄。玻璃、镜面和远处可能没有有效深度。需要更多角度时可以手动补拍。")
                }
                Section("03  看辅助线") {
                    Text("蓝色三角面表示还需换位置复扫，青绿表示已有多视角观测。白虚线表示尚未记录，橙色提示偏暗、过曝或疑似模糊。稳住手机手动补拍，清晰帧能覆盖旧标记。灰点表示深度缺失或不可靠。")
                    Text("点“检查结构”旋转模型，核对坑底与侧壁。空白可能是漏测，不能当成平面或通道。点取景器右上角的网格可淡显或关闭。原照片不含辅助线。")
                }
                Section("04  回看与补扫") {
                    Text("打开项目，点三维模型旋转检查。拖动轨迹下方的滑块选一张容易找回的参考图，再点“继续补扫”。")
                    Text("回到原扫描区域，缓慢移动。没有定位地图或自动定位失败时，可在新旧照片上依次标记三对相同的固定点。确认网格和实景的墙角、坑沿重合后再开始，错位时请退出重试。")
                    Text("后置扫描结束时会尝试在本机保存定位地图，地图随项目删除，不包含在 ZIP 中。补扫后重新导出会另存新包。")
                }
                Section("05  交给电脑") {
                    Text("结束后查看轨迹和照片，导出 ZIP。用“文件”打开“我的 iPhone → 空间图册”，或直接隔空投送。每个项目的坐标原点独立。")
                }
                Section("隐私说明") {
                    Text(
                        "照片、深度和局部位置保存在设备上，应用不主动上传。前置模式使用 ARKit 面部跟踪配置获取深度，不读取或保存面部锚点、表情或身份信息。照片和深度仍可能记录人脸和室内隐私，请先取得同意。"
                    )
                    Text("删除项目不会删除已导出的 ZIP。请在“文件”中单独管理压缩包。")
                }
            }.navigationTitle("采集指南").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { dismiss() } }
        }
    }
}
