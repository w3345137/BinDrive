#!/bin/bash
# 构建 Android 端 mobile.aar，供 client/BinDriveAndroid 引入（待创建）。
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$(go env GOPATH)/bin:$PATH"
go get -tool golang.org/x/mobile/cmd/gobind
go install golang.org/x/mobile/cmd/gomobile@latest
go install golang.org/x/mobile/cmd/gobind@latest
OUTPUT=../BinDriveAndroid/app/libs
mkdir -p "$OUTPUT"
gomobile bind -target=android -androidapi=26 -o "$OUTPUT/mobile.aar" .
