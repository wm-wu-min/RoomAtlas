#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
args=(-project RoomAtlas.xcodeproj -scheme RoomAtlas -derivedDataPath .build/Xcode)
case "${1:-device}" in
    sim) args+=(-configuration Debug -destination 'generic/platform=iOS Simulator') ;;
    device) args+=(-configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO) ;;
    *) echo "Usage: ./build.sh [device|sim]" >&2; exit 2 ;;
esac
xcodebuild "${args[@]}" build
