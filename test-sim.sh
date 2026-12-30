#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
xcodebuild -project RoomAtlas.xcodeproj -scheme RoomAtlas -derivedDataPath .build/Xcode \
    -destination "platform=iOS Simulator,id=${1:?Pass a simulator UDID}" -parallel-testing-enabled NO test
