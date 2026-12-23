#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=9.1
dist="$PWD/.build/media-$version"
mkdir -p "$dist"
if [[ -x "$dist/bin/ffmpeg" && -x "$dist/bin/ffprobe" ]] &&
  "$dist/bin/ffmpeg" -version | grep -F -- '--prefix=/usr/local ' >/dev/null &&
  "$dist/bin/ffmpeg" -hide_banner -muxers | grep ' f32le ' >/dev/null; then exit 0; fi
cd "$dist"
if [[ ! -f source.tar.xz ]]; then
  curl --fail --silent --show-error --location --retry 2 "https://ffmpeg.org/releases/ffmpeg-$version.tar.xz" -o source.tar.xz
fi
echo '1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433  source.tar.xz' | shasum -a 256 -c -
tar -xJf source.tar.xz
cd "ffmpeg-$version"
export MACOSX_DEPLOYMENT_TARGET=14.0
./configure --prefix=/usr/local --arch=arm64 --cc=clang --disable-autodetect \
  --extra-cflags=-mmacosx-version-min=14.0 --extra-ldflags=-mmacosx-version-min=14.0 \
  --disable-doc --disable-debug --disable-network --disable-ffplay --disable-everything \
  --enable-videotoolbox --enable-audiotoolbox --enable-zlib --enable-bzlib \
  --enable-protocol=file,pipe --enable-demuxer=mov,matroska,ogg,mp3,wav,aac,flac,avi \
  --enable-muxer=mp4,ipod,pcm_f32le,null --enable-parsers --enable-decoders \
  --enable-encoder=h264_videotoolbox,aac,pcm_f32le,pcm_s16le,wrapped_avframe \
  --enable-filter=scale,format,aformat,aresample,null,anull,transpose,hflip,vflip,rotate,trim,atrim,setpts,asetpts \
  > "$dist/configure.log"
make -j "${JOBS:-6}" ffmpeg ffprobe > "$dist/make.log" 2>&1 || { tail -30 "$dist/make.log"; exit 1; }
mkdir -p "$dist/bin"
cp ffmpeg ffprobe "$dist/bin/"
cp COPYING.LGPLv2.1 "$dist/FFmpeg-LICENSE.txt"
