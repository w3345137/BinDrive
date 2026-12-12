#!/bin/bash
# 构建 iOS 端 Mobile.xcframework；Android 端见 build-android.sh（同一 Go 模块）。
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$(go env GOPATH)/bin:$PATH"
# Build both commands from the same version already pinned in go.mod.
go install -mod=readonly golang.org/x/mobile/cmd/gomobile golang.org/x/mobile/cmd/gobind
OUTPUT=../BinDriveiOS/Frameworks
mkdir -p "$OUTPUT"
gomobile bind -target=ios,iossimulator -iosversion=17.0 -o "$OUTPUT/Mobile.xcframework" .
