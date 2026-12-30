"""Check a RoomAtlas archive in place with Python 3. No extraction or dependencies."""
import argparse
import json
import math
import struct
from zipfile import ZipFile


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def check(path):
    with ZipFile(path) as archive:
        manifest, = [p for p in archive.namelist() if p.split("/")[-1] == "transforms.json"]
        root = manifest[:-len("transforms.json")]
        data = json.loads(archive.read(manifest))
        project = data["project"]
        frames = data["frames"]
        require(data["schemaVersion"] == 1 and frames, "Unsupported or empty dataset")
        require(len(set(archive.namelist())) == len(archive.namelist()), "Duplicate member")
        if "formatVersion" in data:
            require(data["format"] == "org.roomatlas.rgbd" and data["formatVersion"] == "1.1", "Format")
            require(data["frameCount"] == len(frames), "Frame count")
            require(data["units"]["depth"] == "m" and data["units"]["translation"] == "m", "Units")
            require(data["coordinates"]["pose"] == "camera_to_world", "Camera convention")
            require(data["depthEncoding"]["endianness"] == "little", "Byte order")
        previous = {}
        depths = 0
        for number, frame in enumerate(frames, 1):
            folder = f"frames/{number:06}/"
            require(frame["id"] == number, folder)
            require(frame["file_path"] == folder + "rgb.jpg" and frame["depthFile"] == folder + "depth.f32", folder)
            require("confidenceFile" not in frame or frame["confidenceFile"] == folder+"confidence.u8", folder)
            require(json.loads(archive.read(root + folder + "camera.json")) == frame, folder)
            session = frame.get("sessionID", "legacy")
            require(frame["timestamp"] > previous.get(session, -math.inf), folder + "timestamp")
            previous[session] = frame["timestamp"]
            require(abs(previous[session] - frame["depthTimestamp"]) <= 0.034, folder + "depthTimestamp")
            matrix = frame["transform_matrix"]
            require(len(matrix) == 4 and matrix[3] == [0, 0, 0, 1], folder + "pose")
            for row in matrix:
                require(len(row) == 4 and all(map(math.isfinite, row)), folder + "pose")
            require(min(frame[k] for k in ("w", "h", "fl_x", "fl_y")) > 0, folder + "intrinsics")
            image = archive.read(root + frame["file_path"])
            require(image.startswith(b"\xff\xd8") and image.endswith(b"\xff\xd9"), folder + "JPEG")
            count = frame["depthWidth"] * frame["depthHeight"]
            raw = archive.read(root + frame["depthFile"])
            require(len(raw) == count * 4, folder + "depth size")
            valid = sum(math.isfinite(z) and z > 0 for z, in struct.iter_unpack("<f", raw))
            require(valid and math.isclose(valid/count, frame["validDepthFraction"]), folder + "depth")
            depths += valid
            if "confidenceFile" in frame:
                confidence = archive.read(root + frame["confidenceFile"])
                require(len(confidence) == count and max(confidence) <= 2, folder + "confidence")
        print(project["name"], project["sensor"], "SIMULATED" if project["simulated"] else "CAPTURE")
        print(f"{len(frames)} frames, {depths} valid depth samples, file checks passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("zip")
    check(parser.parse_args().zip)
