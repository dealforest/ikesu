#!/usr/bin/env bash
# 作った Ikesu.xcodeproj に、Swift パッケージも arm64e で作る指定を書き足す（xcodegen の postGenCommand が、作るたびに呼ぶ）。
# Enhanced Security を入れたアプリは arm64 と arm64e の2つで作る。パッケージは、この指定が無いと arm64 だけになり、実機向けの組み立てが落ちる。
# xcodegen には、この設定を書く項目が無い。
set -euo pipefail
cd "$(dirname "$0")/.."
dir=Ikesu.xcodeproj/project.xcworkspace/xcshareddata
mkdir -p "$dir"
plutil -create xml1 "$dir/WorkspaceSettings.xcsettings"
plutil -insert iOSPackagesShouldBuildARM64e -bool YES "$dir/WorkspaceSettings.xcsettings"
