#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dist="${ZV_DIST_DIR:-$PWD/dist}"
dist=$(cd "$dist" && pwd)
app="$dist/Звукопись.app"
codesign --verify --deep --strict "$app"
stage=$(mktemp -d "$PWD/.build/installer.XXXXXX")
mounted=0
cleanup() {
  if [[ $mounted == 1 ]]; then hdiutil detach "$stage/volume" -quiet || return; fi
  rm -rf "$stage"
}
trap cleanup EXIT
swift Scripts/dmg-background.swift "$stage"
uv run --no-project --with dmgbuild==1.6.7 dmgbuild \
  -s Scripts/dmg-settings.py -D "app=$app" -D "background=$stage/Install.png" \
  "Звукопись" "$stage/Zvukopis-arm64.dmg"
hdiutil verify -quiet "$stage/Zvukopis-arm64.dmg"
mkdir "$stage/volume"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$stage/volume" "$stage/Zvukopis-arm64.dmg"
mounted=1
[[ "$(readlink "$stage/volume/Applications")" == /Applications ]]
[[ -s "$stage/volume/.DS_Store" && -s "$stage/volume/.background.tiff" ]]
codesign --verify --deep --strict "$stage/volume/Звукопись.app"
cmp "$app/Contents/MacOS/Zvukopis" "$stage/volume/Звукопись.app/Contents/MacOS/Zvukopis"
hdiutil detach -quiet "$stage/volume"
mounted=0
mv "$stage/Zvukopis-arm64.dmg" "$dist/Zvukopis-arm64.dmg"
echo "$dist/Zvukopis-arm64.dmg"
