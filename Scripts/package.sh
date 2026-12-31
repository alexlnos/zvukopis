#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
config=${1:-release}
[[ "$config" = release || "$config" = debug ]] || exit 2
[[ "$(uname -m)" = arm64 ]] || { echo "Apple Silicon required" >&2; exit 1; }
bash Scripts/build-media.sh
swift build -c "$config" --product Zvukopis -j "${JOBS:-6}"
swift build -c "$config" --product ZvukopisUpdater -j "${JOBS:-6}"
bin=$(swift build -c "$config" --show-bin-path)
output="${ZV_DIST_DIR:-$PWD/dist}"
app="$output/Звукопись.app"
if [[ "$config" = debug ]]; then app="$PWD/.build/Звукопись Debug.app"; fi
stage=$(mktemp -d "$PWD/.build/bundle.XXXXXX")
trap 'rm -rf "$stage"' EXIT
bundle="$stage/Звукопись.app"
contents="$bundle/Contents"
mkdir -p "$contents"/{MacOS,Frameworks,Resources,Helpers}
cp Resources/Info.plist "$contents/"
if [[ "$config" = debug ]]; then
  plutil -replace CFBundleIdentifier -string ru.zvukopis.mac.debug "$contents/Info.plist"
fi
cp "$bin/Zvukopis" .build/media-9.1/bin/{ffmpeg,ffprobe} "$contents/MacOS/"
cp "$bin/ZvukopisUpdater" "$contents/Helpers/"
ditto "$bin/CTranscribe.framework" "$contents/Frameworks/CTranscribe.framework"
cp Resources/Transcribe-LICENSE.txt Resources/Silero-LICENSE.txt .build/media-9.1/FFmpeg-LICENSE.txt "$contents/Resources/"
cp Resources/Cover-*.jpg "$contents/Resources/"
for lang in ru en; do
  mkdir "$contents/Resources/$lang.lproj"
  cp "Resources/$lang.lproj/"*.strings "$contents/Resources/$lang.lproj/"
done
cp .build/checkouts/FluidAudio/LICENSE "$contents/Resources/FluidAudio-LICENSE.txt"
cp .build/checkouts/FluidAudio/ThirdPartyLicenses/{fastcluster,vbx}-LICENSE.md "$contents/Resources/"
cp .build/artifacts/*/CTranscribe/TranscribeCpp.xcframework/LICENSE.{ggml,miniz} "$contents/Resources/"
icons="$stage/AppIcon.iconset"
mkdir -p "$icons"
for n in 16 32 128 256 512; do
  sips -z "$n" "$n" Resources/AppIcon.png --out "$icons/icon_${n}x${n}.png" >/dev/null
  sips -z "$((2*n))" "$((2*n))" Resources/AppIcon.png --out "$icons/icon_${n}x${n}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$contents/Resources/AppIcon.icns"
exe="$contents/MacOS/Zvukopis"
if [[ "$config" = release ]]; then
  strip -S "$exe" "$contents/Helpers/ZvukopisUpdater"
fi
while IFS= read -r entry; do
  case "$entry" in
    /*/PackageFrameworks|/Applications/Xcode*.app/*)
      install_name_tool -delete_rpath "$entry" "$exe" ;;
  esac
done < <(otool -l "$exe" | awk '/cmd LC_RPATH/ {getline; getline; sub(/^ *path /,""); sub(/ \(offset .*$/,""); print}')
for component in "$contents/Frameworks/CTranscribe.framework" "$contents/MacOS/ffmpeg" "$contents/MacOS/ffprobe" "$contents/Helpers/ZvukopisUpdater" "$bundle"; do
  codesign --force --sign - "$component"
done
codesign --verify --deep --strict "$bundle"
if [[ "$config" = release ]]; then bash Scripts/archive-symbols.sh "$bundle" "$bin"; fi
mkdir -p "$(dirname "$app")"
if [[ -d "$app" ]]; then mv "$app" "$stage/previous.app"; fi
mv "$bundle" "$app"
echo "$app"
if [[ "$config" = release ]]; then
  version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
  zip="$output/Zvukopis-$version-arm64.zip"
  ditto -c -k --sequesterRsrc --keepParent "$app" "$stage/app.zip"
  mv "$stage/app.zip" "$zip"
  echo "$zip"
  if [[ "${ZV_BUILD_DMG:-0}" = 1 || "${ZV_SIGN_UPDATE:-0}" = 1 ]]; then
    ZV_DIST_DIR="$output" bash Scripts/dmg.sh
  fi
  if [[ "${ZV_SIGN_UPDATE:-0}" = 1 ]]; then swift Scripts/sign-update.swift "$zip"; fi
fi
