#!/usr/bin/env bash
# Produce a tiny, intentionally failing installer for test-installer.ps1 ONLY.
set -euo pipefail
if [[ $# != 1 || -e "$1" ]]; then
    echo 'Supply one new output file for the isolated startup test.' >&2
    exit 2
fi
script_dir=$(cd "$(dirname "$0")" && pwd)
output=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
tmp=$(mktemp -d)
trap 'rm -r -- "$tmp"' EXIT
makensis -V2 "-DARTIFACT=$tmp/Zvukopis.exe" "$script_dir/../installer/test-early-exit.nsi"
for file in Zvukopis.dll zvuk-worker.exe zvuk_ffi.dll ffmpeg.exe ffprobe.exe coreclr.dll; do
    printf 'test only' > "$tmp/$file"
done
makensis -V2 '-DVERSION=99.1.2' "-DPAYLOAD=$tmp" "-DARTIFACT=$output" "$script_dir/../installer/setup.nsi"
if command -v sha256sum >/dev/null; then sha256sum "$output"; else shasum -a 256 "$output"; fi
