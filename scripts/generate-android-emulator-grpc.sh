#!/bin/sh
# Regenerates the Android Emulator gRPC client sources checked into
# Sources/Platforms/Android/TrailAndroidEmulatorControl/Generated. Needs `protoc` plus the `protoc-gen-swift`
# (swift-protobuf) and `protoc-gen-grpc-swift-2` (grpc-swift-protobuf) plugins at the versions
# pinned in Package.swift, passed through PROTOC, PROTOC_GEN_SWIFT and PROTOC_GEN_GRPC_SWIFT.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
module="$root/Sources/Platforms/Android/TrailAndroidEmulatorControl"
: "${PROTOC:=protoc}"
: "${PROTOC_GEN_SWIFT:=protoc-gen-swift}"
: "${PROTOC_GEN_GRPC_SWIFT:=protoc-gen-grpc-swift-2}"
mkdir -p "$module/Generated"
"$PROTOC" \
    --plugin=protoc-gen-swift="$PROTOC_GEN_SWIFT" \
    --plugin=protoc-gen-grpc-swift="$PROTOC_GEN_GRPC_SWIFT" \
    -I "$module/Proto" ${PROTOC_INCLUDE:+-I "$PROTOC_INCLUDE"} \
    --swift_out="$module/Generated" --swift_opt=Visibility=Package \
    --grpc-swift_out="$module/Generated" \
    --grpc-swift_opt=Visibility=Package,Server=false,Client=true \
    "$module/Proto/emulator_controller_subset.proto"
