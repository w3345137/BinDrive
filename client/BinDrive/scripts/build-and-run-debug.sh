#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

xcodegen generate
xcodebuild \
  -project BinDrive.xcodeproj \
  -scheme BinDriveTests \
  -configuration Debug \
  -derivedDataPath .build/DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  test

# Running an unsigned second host can contend with the installed provider.
# This entry point builds and tests only; installation uses the signed updater.
echo "构建及测试完成；安装请使用签名更新流程"
