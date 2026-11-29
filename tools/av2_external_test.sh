#!/usr/bin/env bash
# External cross-check of the AV2 encoder (lib/media/av2_enc*.asm) against
# the AVM v1.0.0 reference decoder.
#
# tests/av2_encode_probe -M writes the encoder's stream matrix (Annex B
# length-delimited OBUs, the AVM tools' --obu format) together with each
# stream's reconstruction in avmdec's --rawvideo layout.  Every stream is
# decoded with
#   $AVMDEC -v --codec=av2 --rawvideo -o <name>.avm.yuv <name>.obu
# and avmdec's output must equal the reconstruction byte for byte (cmp).
# Prints the probe's per-stream bits/frame and PSNR and PASS/FAIL per
# stream; exit status 1 when avmdec is missing, the probe fails or any
# stream mismatches.  AVMDEC defaults to avmdec on PATH.
set -euo pipefail

cd "$(dirname "$0")/.."
avmdec=${AVMDEC:-avmdec}
if ! command -v "$avmdec" > /dev/null; then
    echo "av2 external check: avmdec ($avmdec) is not available; set AVMDEC to the AVM v1.0.0 avmdec" >&2
    exit 1
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

make tests/av2_encode_probe > /dev/null
if ! ./tests/av2_encode_probe -M "$tmp" > "$tmp/probe.log"; then
    cat "$tmp/probe.log"
    echo "av2 external check: the encoder failed" >&2
    exit 1
fi
cat "$tmp/probe.log"

version=
pass=0
fail=0
for obu in "$tmp"/*.obu; do
    name=$(basename "$obu" .obu)
    if ! "$avmdec" -v --codec=av2 --rawvideo -o "$tmp/$name.avm.yuv" "$obu" > "$tmp/$name.log" 2>&1; then
        echo "FAIL $name: avmdec rejected the stream: $(tail -n 1 "$tmp/$name.log")"
        fail=$((fail + 1))
    elif ! cmp "$tmp/$name.yuv" "$tmp/$name.avm.yuv" > "$tmp/$name.cmp" 2>&1; then
        echo "FAIL $name: $(head -n 1 "$tmp/$name.cmp")"
        fail=$((fail + 1))
    else
        version=$(head -n 1 "$tmp/$name.log")
        echo "PASS $name ($(stat -c %s "$obu") bytes, reconstruction == avmdec output)"
        pass=$((pass + 1))
    fi
done
echo "av2 external check ($avmdec${version:+: $version}): $pass passed, $fail failed"
[ $fail = 0 ] && [ $pass -gt 0 ]
