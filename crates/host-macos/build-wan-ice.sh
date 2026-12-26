#!/usr/bin/env bash
# Build the in-process ICE and gateway mapping libraries for macOS 14.2+.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=${1:-"$root/target/wan-probe-macos"}
mkdir -p "$work"
work=$(cd "$work" && pwd)

cmake -S "$root/tools/wan-probe/native" -B "$work/build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.2
cmake --build "$work/build" --target ice_lab test_ice_relay test_router_mapping --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-$(sysctl -n hw.ncpu)}"
"$work/build/test_router_mapping"
echo "Set FLASHLINK_ICE_NATIVE_DIR=$work/build and build the macOS host with --features native-ice."
