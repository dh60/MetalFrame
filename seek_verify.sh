#!/usr/bin/env bash
# Seek-shortcut regression (dev-only; needs Homebrew ffmpeg to make the clips).
#
# A seek skips frames nothing references and releases frames from the reorder
# buffer as early as the stream allows. This checks, on H.264 / HEVC / AV1
# clips built to stress both (deep B-pyramids, temporal layers, 16 B-frames),
# that the frames shown are pixel-identical to a full decode and in order.
# Optional: ./seek_verify.sh movie.mkv 10,600.5,1234 checks a real file.
set -euo pipefail
cd "$(dirname "$0")"
FF=${FF:-/opt/homebrew/bin/ffmpeg}
[ -x "$FF" ] || { echo "dev ffmpeg not found at $FF"; exit 1; }

WORK=$(mktemp -d /tmp/seekverify.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
cp tests/SeekRegression.swift "$WORK/main.swift"
swiftc -O MKVDemuxer.swift HDRDynamicMetadata.swift VideoDecodePipeline.swift "$WORK/main.swift" \
    -module-cache-path "$WORK/module-cache" -o "$WORK/verify"

if [ $# -ge 1 ]; then
    "$WORK/verify" "$1" "${2:-10,60.5,300,601.25}"
    exit
fi

fail=0
clip() { # name encoder-args...
    local name=$1; shift
    "$FF" -y -v error -f lavfi -i "testsrc2=size=1280x720:rate=24,noise=alls=12:allf=t" -t 12 "$@" "$WORK/$name.mkv" 2>/dev/null
    printf '%-10s ' "$name"
    "$WORK/verify" "$WORK/$name.mkv" 0.5,2.1,3.97,5.5,7.33,9.9,11.2 || fail=1
}
clip hevc-pyr  -c:v libx265 -preset fast -x265-params "bframes=8:b-pyramid=1:keyint=96:log-level=error"
clip hevc-tl   -c:v libx265 -preset fast -x265-params "temporal-layers=3:bframes=4:keyint=96:log-level=error"
clip hevc-nob  -c:v libx265 -preset fast -x265-params "bframes=0:keyint=96:log-level=error"
clip h264-pyr  -c:v libx264 -preset fast -bf 8 -b-pyramid normal -refs 6 -g 96
clip h264-bf16 -c:v libx264 -preset fast -bf 16 -b-pyramid strict -b_strategy 2 -refs 4 -g 96
clip av1       -c:v libsvtav1 -preset 8 -g 96

[ $fail = 0 ] && echo "ALL CLIPS PASS" || { echo "FAILURES"; exit 1; }
