#!/usr/bin/env bash
# TrueHD decoder conformance harness (dev-only; needs Homebrew ffmpeg as the
# reference oracle — never a runtime dependency of the app).
#
# Encodes test vectors with ffmpeg's truehd encoder, decodes them with our
# TrueHDDecoder, and requires the PCM to be bit-identical to ffmpeg's decode
# with every lossless check word in the stream passing. Then feeds the decoder
# randomly corrupted streams, which must be rejected without crashing.
# Optional: ./truehd_verify.sh movie.mkv [seconds] checks a real TrueHD track.
set -euo pipefail
cd "$(dirname "$0")"
FF=${FF:-/opt/homebrew/bin/ffmpeg}
[ -x "$FF" ] || { echo "dev ffmpeg not found at $FF"; exit 1; }

WORK=$(mktemp -d /tmp/truehdverify.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/main.swift" <<'SWIFT'
import Foundation
import CoreAudioTypes
// thd <in.truehd|in.mka> <out.s32le>   decode; prints "<layout> <verified> <failed> <damaged> <rate>"
// thd --fuzz <in.truehd>               corrupt every access unit a few ways; must not crash
let args = CommandLine.arguments
let names: [AudioChannelLabel: String] = [
    kAudioChannelLabel_Left: "FL", kAudioChannelLabel_Right: "FR", kAudioChannelLabel_Center: "FC",
    kAudioChannelLabel_LFEScreen: "LFE", kAudioChannelLabel_LeftSurround: "SL", kAudioChannelLabel_RightSurround: "SR",
    kAudioChannelLabel_VerticalHeightLeft: "TFL", kAudioChannelLabel_VerticalHeightRight: "TFR",
    kAudioChannelLabel_LeftCenter: "FLC", kAudioChannelLabel_RightCenter: "FRC",
    kAudioChannelLabel_RearSurroundLeft: "BL", kAudioChannelLabel_RearSurroundRight: "BR",
    kAudioChannelLabel_CenterSurround: "BC", kAudioChannelLabel_TopCenterSurround: "TC",
    kAudioChannelLabel_LeftSurroundDirect: "SDL", kAudioChannelLabel_RightSurroundDirect: "SDR",
    kAudioChannelLabel_LeftWide: "WL", kAudioChannelLabel_RightWide: "WR",
    kAudioChannelLabel_VerticalHeightCenter: "TFC", kAudioChannelLabel_LFE2: "LFE2",
]
func accessUnits(_ stream: Data) -> [Data] {
    var units: [Data] = [], offset = 0
    while offset + 4 <= stream.count {
        let length = ((Int(stream[offset]) << 8 | Int(stream[offset + 1])) & 0xFFF) * 2
        guard length >= 4, offset + length <= stream.count else { break }
        units.append(stream.subdata(in: offset..<offset + length))
        offset += length
    }
    return units
}
if args[1] == "--fuzz" {
    let units = accessUnits(try Data(contentsOf: URL(fileURLWithPath: args[2])))
    var seed: UInt64 = 0x2545F4914F6CDD1D
    func random(_ n: Int) -> Int {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Int(seed >> 33) % n
    }
    var samples = 0, rejected = 0
    for round in 0..<6 {
        let decoder = TrueHDDecoder()
        for unit in units {
            var bytes = unit
            for _ in 0..<(1 + random(3)) where random(4) == 0 || round == 0 {
                bytes[random(bytes.count)] ^= UInt8(1 << random(8))
            }
            if random(50) == 0 { bytes = bytes.prefix(random(bytes.count) + 1) }
            samples += decoder.decode(packet: bytes).count
        }
        rejected += decoder.damagedUnits
    }
    print("fuzz: \(units.count * 6) corrupted units fed, \(rejected) rejected, \(samples) samples decoded")
    exit(0)
}
let url = URL(fileURLWithPath: args[1])
let decoder = TrueHDDecoder()
var out = Data()
func feed(_ packet: Data) {
    decoder.decode(packet: packet).withUnsafeBufferPointer { out.append(Data(buffer: $0)) }
}
if ["mkv", "mka"].contains(url.pathExtension.lowercased()) {
    let demuxer = try MKVDemuxer(url: url)
    guard let track = demuxer.tracks.first(where: { $0.codecID == "A_TRUEHD" }) else {
        FileHandle.standardError.write("no TrueHD track\n".data(using: .utf8)!); exit(2)
    }
    while let packet = try demuxer.readNextPacket() {
        if packet.trackNumber == track.number { feed(packet.data) }
    }
} else {
    for unit in accessUnits(try Data(contentsOf: url)) { feed(unit) }
}
try out.write(to: URL(fileURLWithPath: args[2]))
let layout = decoder.channelLabels.map { names[$0] ?? "?" }.joined(separator: "|")
print("\(layout) \(decoder.verifiedIntervals) \(decoder.failedIntervals) \(decoder.damagedUnits) \(decoder.sampleRate)")
SWIFT
swiftc -O TrueHDDecoder.swift MKVDemuxer.swift "$WORK/main.swift" \
    -module-cache-path "$WORK/module-cache" -o "$WORK/thd"

fail=0
# check <name> <stream or mkv> <reference input args...>: ours vs ffmpeg, in our channel order.
check() {
    local name=$1 input=$2; shift 2
    local layout verified failed damaged rate
    read -r layout verified failed damaged rate < <("$WORK/thd" "$input" "$WORK/$name.out")
    local map="" i=0 ch
    for ch in ${layout//|/ }; do map+="|c$i=$ch"; i=$((i + 1)); done
    "$FF" -y -v error "$@" -af "pan=${i}c$map" -f s32le "$WORK/$name.ref"
    if cmp -s "$WORK/$name.out" "$WORK/$name.ref" && [ "$verified" -gt 0 ] && [ "$failed" = 0 ] && [ "$damaged" = 0 ]; then
        echo "$name: $rate Hz $layout, bit-exact, $verified lossless checks passed  PASS"
    else
        echo "$name: $rate Hz $layout, verified=$verified failed=$failed damaged=$damaged  FAIL"; fail=1
    fi
}

if [ $# -ge 1 ]; then
    "$FF" -y -v error -t "${2:-120}" -i "$1" -map 0:a:0 -c copy "$WORK/real.mka"
    check real "$WORK/real.mka" -i "$WORK/real.mka"
    [ $fail = 0 ] && echo "REAL FILE PASSES" || { echo "REAL FILE FAILS"; exit 1; }
    exit 0
fi

# Program material: per-channel pink noise + a distinct tone, so a channel
# mix-up cannot pass.
vector() { # name channels rate
    local name=$1 ch=$2 rate=$3 filter="" i
    for ((i=0; i<ch; i++)); do
        filter+="anoisesrc=r=${rate}:color=pink:seed=$((42+i)):a=0.25[n$i];"
        filter+="sine=r=${rate}:frequency=$((220*(i+1)))[s$i];"
        filter+="[n$i][s$i]amix=inputs=2:weights=1 0.4[c$i];"
    done
    for ((i=0; i<ch; i++)); do filter+="[c$i]"; done
    filter+="amerge=inputs=${ch}[out]"
    "$FF" -y -v error -filter_complex "$filter" -map '[out]' -t 6 \
        -c:a truehd -strict -2 -f truehd "$WORK/$name.truehd"
    check "$name" "$WORK/$name.truehd" -f truehd -i "$WORK/$name.truehd"
}
vector mono48     1 48000
vector stereo44   2 44100
vector stereo96   2 96000
vector stereo192  2 192000
vector s5148      6 48000
vector s5196      6 96000

"$WORK/thd" --fuzz "$WORK/s5148.truehd" || { echo "fuzz: decoder crashed  FAIL"; fail=1; }

[ $fail = 0 ] && echo "ALL VECTORS PASS" || { echo "FAILURES"; exit 1; }
