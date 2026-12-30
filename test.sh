#!/bin/bash
set -eu
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc -module-cache-path "$work/modules" App/Dataset.swift App/SurfaceCoverage.swift Tests/main.swift -o "$work/check"
archive=$("$work/check" "$work")
unzip -t "$archive"
python3 - "$archive" <<'PY'
import json, zipfile, sys, struct
with zipfile.ZipFile(sys.argv[1]) as z:
    name, = [p for p in z.namelist() if p.endswith('transforms.json')]
    root = name[:-len('transforms.json')]
    frames = json.loads(z.read(name))['frames']
    assert len(frames) == 2
    for f in frames:
        assert struct.unpack('<4f',z.read(root+f['depthFile'])) == (1,2,3,4)
        assert f['transform_matrix'][0][3] == .2
        assert len(z.read(root+f['confidenceFile'])) == 4
        assert z.read(root+f['file_path'])
PY
