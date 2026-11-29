#!/usr/bin/env bash
# AV1 decoder conformance over assets/spec/av1-conformance.
#
# usage: tools/av1_conformance.sh md5|dav1d [stream.ivf ...]
#   md5    decode each stream with tests/av1_decode_probe and compare every
#          output frame with the libaom per-frame MD5 list (<stream>.md5).
#   dav1d  additionally decode with the host dav1d (`--alllayers 0`, the
#          one-frame-per-temporal-unit rule of AV1 spec 7.18.1) and require
#          the raw outputs to be byte-identical (cmp); then decode every
#          shown frame (av1_decode_probe --all-layers against
#          `dav1d --alllayers 1`) and require identical outputs too.  Fails
#          when dav1d is not installed.
# Prints one result line per stream and a summary; exit status 1 when any
# stream fails.
set -euo pipefail

cd "$(dirname "$0")/.."
mode=${1:-}
shift || true
case "$mode" in
    md5|dav1d) ;;
    *) echo "usage: $0 md5|dav1d [stream.ivf ...]" >&2; exit 2 ;;
esac
if [ "$mode" = dav1d ] && ! command -v dav1d > /dev/null; then
    echo "av1 conformance: dav1d is not installed; the dav1d comparison cannot run" >&2
    exit 1
fi
if [ $# -eq 0 ]; then
    set -- assets/spec/av1-conformance/*.ivf
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0
for ivf in "$@"; do
    name=$(basename "$ivf" .ivf)
    ok=1
    if ! ./tests/av1_decode_probe ${AV1_THREADS:+-t "$AV1_THREADS"} ${AV1_FC:+-f "$AV1_FC"} -m "$ivf.md5" -o "$tmp/ours.yuv" "$ivf" \
            > "$tmp/log" 2>&1; then
        ok=0
    fi
    if [ $ok = 1 ] && [ "$mode" = dav1d ]; then
        if ! dav1d -q --alllayers 0 -i "$ivf" -o "$tmp/ref.yuv" > /dev/null 2>&1; then
            echo "dav1d failed to decode $ivf" >> "$tmp/log"
            ok=0
        elif ! cmp -s "$tmp/ours.yuv" "$tmp/ref.yuv"; then
            cmp "$tmp/ours.yuv" "$tmp/ref.yuv" >> "$tmp/log" 2>&1 || true
            ok=0
        elif ! ./tests/av1_decode_probe --all-layers -o "$tmp/ours.yuv" "$ivf" \
                >> "$tmp/log" 2>&1; then
            ok=0
        elif ! dav1d -q --alllayers 1 -i "$ivf" -o "$tmp/ref.yuv" > /dev/null 2>&1; then
            echo "dav1d --alllayers 1 failed to decode $ivf" >> "$tmp/log"
            ok=0
        elif ! cmp -s "$tmp/ours.yuv" "$tmp/ref.yuv"; then
            echo "all layers: $(cmp "$tmp/ours.yuv" "$tmp/ref.yuv" 2>&1 || true)" >> "$tmp/log"
            ok=0
        fi
    fi
    if [ $ok = 1 ]; then
        echo "PASS $name"
        pass=$((pass + 1))
    else
        echo "FAIL $name: $(tail -n 1 "$tmp/log")"
        fail=$((fail + 1))
    fi
done
echo "av1 conformance ($mode): $pass passed, $fail failed"
[ $fail = 0 ]
