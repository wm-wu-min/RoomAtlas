# RoomAtlas

[简体中文](README.md) · [MIT license](LICENSE)

RoomAtlas records multi-view RGB-D datasets on an iPhone for desktop reconstruction and 3D Gaussian splatting. Walk through a room and the app automatically captures photos as you move or turn. Each image is paired with a camera pose, intrinsics, timestamps and metric depth. You can review the path, compare each image with its depth map and export one ZIP from the Files app.

<p align="center">
  <img src="docs/home.png" width="30%" alt="Project library">
  <img src="docs/pit.png" width="30%" alt="Synthetic recess inspection">
  <img src="docs/review.png" width="30%" alt="Review and export">
</p>

The screenshots use simulated data. The app interface is in Simplified Chinese.

## Run on iPhone

1. Open `RoomAtlas.xcodeproj` in Xcode and select the RoomAtlas scheme. Choose your signing team. For local overrides, copy `Local.xcconfig.example` to `Local.xcconfig` and set your own team and bundle ID.
2. Select an iPhone running iOS 17 or later. For rooms, use a rear LiDAR device with ARKit scene depth. Front TrueDepth close-ups require absolute depth and simultaneous world tracking. Keep the rear camera unobstructed during front capture.
3. Tap **新建项目** to create a project. Pick **标准** for standard spacing or **密集** for denser views. Move slowly, keep adjacent photos overlapping and change position to create parallax.
4. Blue triangles need another viewpoint. Teal triangles have support from multiple positions and usable imagery. Tap **检查结构** to pause and orbit the accumulated preview mesh. White dashes indicate missing coverage. Orange crosses suggest a retake due to exposure or possible blur. Gray dots indicate unreliable depth. These are estimates. Tap the grid button to dim or hide them.
5. Tap **结束** and open **查看三维模型** to inspect the saved mesh. Return to the project, choose a reference frame on the timeline and tap **继续补扫**. Rear scans can restore a local world map when available. Legacy and front scans use three corresponding points. Check the mesh against fixed features after the depth check, then confirm to append frames. Exit if misaligned.
6. Tap **导出 ZIP 到本机**. A new export after a resumed scan keeps the previous ZIP and includes all frames. The local relocalization map stays outside the ZIP. Open Files → On My iPhone → 空间图册 or use the share button.

[Format specification](docs/FORMAT.md) · [JSON Schema](docs/transforms.schema.json) · [Synthetic ZIP](examples/synthetic-v1.1.zip) · [Windows development prompt](docs/Windows-Codex.md)

## Read the data

Find `transforms.json` inside the ZIP. Paths are relative to its directory. Every `frames/NNNNNN/` folder holds `rgb.jpg`, `camera.json`, `depth.f32` and, when supplied, `confidence.u8`. Each archive includes an English format guide and a rear-camera unprojection formula in `README.txt`.

- Depth is row-major little-endian Float32 in meters. Ignore nonpositive and nonfinite values. Confidence runs from 0 (low) to 2 (high).
- Each 4×4 `transform_matrix` stores the camera-to-project matrix as rows for use with column vectors. The last column contains position in meters. Every project has its own local origin. Order by frame id. Timestamps are monotonic seconds within each sessionID. Treat frames without this field as a single legacy session.
- Rear RGB and depth share a frame timestamp. Front depth uses a separate timestamp within 34 ms of RGB. Check front calibration, distortion and axes before fusion.
- Use poses as initial estimates. Verify scale, refine alignment and adapt the format for your desktop trainer. The app does not train or repair models.

## Check an archive

```sh
python3 Tests/check_zip.py YOUR_SCAN.zip
```

This check uses the Python standard library. Simulator builds include a synthetic capture option for testing the workflow. Use a real device to evaluate sensor accuracy and timing.

## Privacy

The app stores data locally and does not upload scans. Front capture uses ARKit face tracking for depth and pose without saving face anchors or expressions. Photos and depth maps can reveal private spaces and faces. Obtain consent, and keep personal scans out of public issues and commits.
