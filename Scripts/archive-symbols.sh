#!/bin/bash
# Private archive. Keep different binaries for the same version/build distinct.
set -euo pipefail
umask 077
app=${1:?app bundle}
bin=${2:?SwiftPM release directory}
root="$HOME/Library/Application Support/Zvukopis Release Symbols"
plist="$app/Contents/Info.plist"
version=$(plutil -extract CFBundleShortVersionString raw "$plist")
build=$(plutil -extract CFBundleVersion raw "$plist")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[0-9]+$ ]]
uuid() {
    xcrun dwarfdump --uuid "$1" | awk '$3 == "(arm64)" {print $2}'
}
id=$(uuid "$app/Contents/MacOS/Zvukopis")
[[ "$id" =~ ^[0-9a-fA-F-]{36}$ ]]
folder="$root/$version-$build"
mkdir -p "$folder"
chmod 700 "$root" "$folder"
stage=$(mktemp -d "$folder/.symbols.XXXXXX")
trap 'rm -rf "$stage"' EXIT
for entry in MacOS/Zvukopis Helpers/ZvukopisUpdater; do
    name="${entry##*/}.dSYM"
    expected=$(uuid "$app/Contents/$entry")
    [[ -n "$expected" && "$expected" = "$(uuid "$bin/$name")" ]] || {
        echo "dSYM does not match $entry" >&2
        exit 1
    }
    if [[ -d "$folder/$id" ]]; then
        [[ "$expected" = "$(uuid "$folder/$id/$name")" ]]
    else
        ditto "$bin/$name" "$stage/$name"
        [[ "$expected" = "$(uuid "$stage/$name")" ]]
    fi
done
if [[ ! -d "$folder/$id" ]]; then mv "$stage" "$folder/$id"; fi
echo "Archived arm64 symbols for $version ($build), UUID $id"
