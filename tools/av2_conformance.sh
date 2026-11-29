#!/usr/bin/env bash
# AV2 decoder conformance over assets/spec/av2-conformance.
#
# usage: tools/av2_conformance.sh md5|avm [stream.obu ...]
#   md5    decode each Annex B stream with tests/av2_decode_probe and compare
#          every output frame with the per-frame MD5 list (<stream>.md5) of
#          the AV2 reference decoder AVM v1.0.0.
#   avm    additionally decode with avmdec (AVMDEC, default avmdec on PATH)
#          and require byte-identical raw output (cmp).  Fails when avmdec
#          is not available.
# AV2_THREADS=N decodes with tests/av2_decode_probe -t N (staged decoding
# on N host exec workers).  Prints one result line per stream and a summary;
# exit status 1 when any stream fails.
set -euo pipefail

cd "$(dirname "$0")/.."
mode=${1:-}
shift || true
case "$mode" in
    md5|avm) ;;
    *) echo "usage: $0 md5|avm [stream.obu ...]" >&2; exit 2 ;;
esac
avmdec=${AVMDEC:-avmdec}
if [ "$mode" = avm ] && ! command -v "$avmdec" > /dev/null; then
    echo "av2 conformance: $avmdec is not available (set AVMDEC); the AVM comparison cannot run" >&2
    exit 1
fi
if [ $# -eq 0 ]; then
    set -- assets/spec/av2-conformance/*.obu
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0
for obu in "$@"; do
    name=$(basename "$obu" .obu)
    ok=1
    if ! ./tests/av2_decode_probe ${AV2_THREADS:+-t "$AV2_THREADS"} -m "$obu.md5" -o "$tmp/ours.yuv" "$obu" \
            > "$tmp/log" 2>&1; then
        ok=0
    fi
    if [ $ok = 1 ] && [ "$mode" = avm ]; then
        if ! "$avmdec" --codec=av2 --rawvideo -o "$tmp/ref.yuv" "$obu" > /dev/null 2>&1; then
            echo "avmdec failed to decode $obu" >> "$tmp/log"
            ok=0
        elif ! cmp -s "$tmp/ours.yuv" "$tmp/ref.yuv"; then
            cmp "$tmp/ours.yuv" "$tmp/ref.yuv" >> "$tmp/log" 2>&1 || true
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
echo "av2 conformance ($mode): $pass passed, $fail failed"
[ $fail = 0 ]
