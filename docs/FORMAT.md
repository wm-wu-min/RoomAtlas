# RoomAtlas RGB-D 数据约定

App 1.2 开始导出格式 1.1。清单保留整数主版本 `schemaVersion: 1`。旧清单没有 `formatVersion`，按 1.0 读取。新增字段向后兼容。遇到未知主版本停止解析，不猜测单位。格式 1.1 的结构约束见 [JSON Schema](transforms.schema.json)。二进制长度、帧对应关系还要通过 [检查脚本](../Tests/check_zip.py) 核验。

## 文件定位

解压 ZIP 后查找唯一的 `transforms.json`，其所在目录为项目根，不依赖顶层目录名。JSON 使用 UTF-8。所有路径相对项目根且分隔符为 /。每个目录名为从 1 开始的十进制正整数，至少六位，左补 0。采集项目不共享坐标原点。

| 字段 | 约定 |
| --- | --- |
| project | id、name、created（ISO 8601）、sensor（lidar / trueDepth）、simulated、spacingMeters、angleDegrees |
| source | ARKit.sceneDepth、AVDepthData 或 synthetic。合成数据不能作为传感器精度证据 |
| frames / frameCount | 按采集顺序排列的完整记录和数量。每项也写入 frames/NNNNNN/camera.json |
| timestamp / depthTimestamp / exposureSeconds | 设备单调时钟秒、深度时间秒、RGB 曝光时长秒。前置允许差值绝对值不超过 0.034 s |
| w, h, fl_x, fl_y, cx, cy | 彩色原图宽高、像素焦距与主点。左上角为原点，像素中心偏移 0.5 |
| file_path | rgb.jpg，原始传感器方向的 sRGB JPEG，未叠加取景器辅助线 |
| depthFile | depth.f32，小端 IEEE 754 Float32，按行无填充，深度单位米。字节数为 4 × depthWidth × depthHeight。忽略非有限或非正值 |
| confidenceFile | 可选 confidence.u8，深度同宽高，逐像素一个字节。0 低、1 中、2 高，缺失表示未知 |
| centerDepthMeters / validDepthFraction | 可选中心 5×5 的有效深度中位数、全图有限正深度比例。两者均未经置信度筛选 |
| manual | 手动补拍标志 |
| sessionID | 1.3 起写入的会话 UUID。缺少该字段的旧帧归入同一个初始会话 |
| motionPixels | 可选，曝光期间因旋转产生的估计拖影像素数 |
| qualityTiles | 可选，原始图像按 24 列 × 18 行分块，行优先。0 未知、1 缺测、2 暗、3 过曝、4 疑似模糊、5 可用。仅为采集参考 |
| transform_matrix | 相机到项目世界坐标的 4×4 刚体矩阵，按行序列化，平移在最后一列，单位米，列向量计算 |
| viewLandscapeRight | 项目世界到横向视图的矩阵，供独立核验。不能直接当做第二个相机到世界矩阵 |
| calibration | 前置可选。包含 3×3 内参、标定分辨率、畸变中心、可选径向正逆查找表、3×4 外参（平移毫米）及深度滤波标志 |

## 跨次补扫

按帧 id 读取完整项目。补扫从原末帧后追加，时间戳只在同一 sessionID 内单调，设备重启后可能重置。轨迹线和速度估计应在会话边界断开。历史帧保持原样。

设 A 为本次会话到原项目的刚体变换。导出的 transform_matrix 已等于 A × 本次 ARKit 相机位姿，viewLandscapeRight 已等于本次横向视图矩阵 × inverse(A)。电脑端无需再次应用 A，可按会话复核重投影并优化残差。跨项目仍需独立配准。每次新导出均包含全部帧。若导入同一项目的多个包，按 project.id 和帧 id 去重。定位地图仅存本机，ZIP 不能直接用于手机恢复定位。

## 后置反投影

相机坐标为右、上、后，朝负 Z 观察。世界坐标右手系，正 Y 向上。矩阵按行读取后无需转置。对深度索引 i（列）、j（行）和深度 z，使用当前帧内参。

```python
import numpy as np

def rear_points(frame, raw):
    dw, dh = frame["depthWidth"], frame["depthHeight"]
    z = np.frombuffer(raw, dtype="<f4").reshape(dh, dw)
    j, i = np.nonzero(np.isfinite(z) & (z > 0))
    d = z[j, i]
    u = (i + 0.5) * frame["w"] / dw
    v = (j + 0.5) * frame["h"] / dh
    xyz1 = np.vstack(((u-frame["cx"])*d/frame["fl_x"],
                      (frame["cy"]-v)*d/frame["fl_y"], -d, np.ones_like(d)))
    return (np.asarray(frame["transform_matrix"]) @ xyz1)[:3].T
```

OpenCV 相机坐标使用右、下、前。令 S = diag(1, −1, −1, 1)，则 T_world_from_cv = transform_matrix @ S，T_cv_from_world = S @ inverse(transform_matrix)。对齐 RGB 和深度前不要根据竖屏预览旋转 JPEG。若训练器做缩放或裁切，应同步变换内参。

前置 TrueDepth 为 AVDepthData 的公制输出。其可用标定、畸变和时间差应单独验证。不能默认为后置针孔模型。AR 预览是采集辅助，原始深度、照片和位姿为电脑端重建依据。ZIP 不包含手机预览网格。
