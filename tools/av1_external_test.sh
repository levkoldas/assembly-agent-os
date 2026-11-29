#!/usr/bin/env bash
# External cross-check of the AV1 encoder (lib/media/av1_enc*.asm).
#
# tests/av1_encode_probe -M writes the encoder's stream matrix (IVF) together
# with each stream's reconstruction in dav1d's raw layout, after checking
# that the repository decoder reproduces the reconstruction.  Every stream is
# then decoded by the host dav1d in its default strict mode (no --strict 0)
# with --alllayers 0 (one output frame per temporal unit, AV1 spec 7.18.1),
# and dav1d's YUV must equal the reconstruction byte for byte (cmp).
# Prints PASS/FAIL per stream; exit status 1 when dav1d is missing, the probe
# fails or any stream mismatches.
set -euo pipefail

cd "$(dirname "$0")/.."
if ! command -v dav1d > /dev/null; then
    echo "av1 external check: dav1d is not installed; the external decoder comparison cannot run" >&2
    exit 1
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

make tests/av1_encode_probe > /dev/null
if ! ./tests/av1_encode_probe -M "$tmp" > "$tmp/probe.log"; then
    cat "$tmp/probe.log"
    echo "av1 external check: the encoder self-check failed" >&2
    exit 1
fi

pass=0
fail=0
for ivf in "$tmp"/*.ivf; do
    name=$(basename "$ivf" .ivf)
    if ! dav1d -q --alllayers 0 -i "$ivf" -o "$tmp/$name.dav1d.yuv" > "$tmp/$name.log" 2>&1; then
        echo "FAIL $name: dav1d rejected the stream: $(tail -n 1 "$tmp/$name.log")"
        fail=$((fail + 1))
    elif ! cmp "$tmp/$name.yuv" "$tmp/$name.dav1d.yuv" > "$tmp/$name.cmp" 2>&1; then
        echo "FAIL $name: $(head -n 1 "$tmp/$name.cmp")"
        fail=$((fail + 1))
    else
        echo "PASS $name ($(stat -c %s "$ivf") bytes)"
        pass=$((pass + 1))
    fi
done
echo "av1 external check (dav1d $(dav1d --version 2>&1)): $pass passed, $fail failed"
[ $fail = 0 ] && [ $pass -gt 0 ]
