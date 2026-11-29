#!/usr/bin/env bash
# AV1 decoder conformance over the AOM Argon suite (profile 0).
#
# usage: ARGON_DIR=/path/to/argon tools/av1_argon.sh [subdir ...]
#   ARGON_DIR   suite root holding profile0_core/, profile0_core_special/,
#               profile0_not_annexb/ and profile0_not_annexb_special/, each
#               with streams/*.obu and md5_ref/*.md5.  The suite (about 5 GB)
#               is not part of the repository.
#   subdir      directories to run (default: the four profile0 directories).
#   ARGON_JOBS  most decodes at once (default: nproc).
#   ARGON_MEM_BYTES  bound on the summed decoder work areas of the decodes
#               running at once (default: MemAvailable).  A header-only pass
#               (av1_decode_probe --work-size) gives each stream's work area;
#               the largest Argon frames (16640x8960) need about 9.5 GB, and
#               a stream above the bound runs alone.
# Every streams/X.obu is decoded by tests/av1_decode_probe --all-layers
# (operating point 0, every shown frame of every layer, film grain applied;
# --annexb unless the directory name contains "not_annexb", the suite's
# naming of its Section 5 streams) and the MD5 of the whole raw output
# (dav1d's layout) is compared with md5_ref/X.md5: the check dav1d's
# tests/dav1d_argon.bash makes with `dav1d --filmgrain 1 --verify`.
# Prints a FAIL line per failing stream, a summary per directory and a total;
# exit status 1 when any stream fails, 2 on a usage error.
set -euo pipefail

cd "$(dirname "$0")/.."
if [ -z "${ARGON_DIR:-}" ]; then
    echo "av1 argon: set ARGON_DIR to the Argon suite root (the directory holding profile0_core/)" >&2
    exit 2
fi
if [ ! -x tests/av1_decode_probe ]; then
    echo "av1 argon: tests/av1_decode_probe is missing (make tests/av1_decode_probe)" >&2
    exit 2
fi
if [ $# -eq 0 ]; then
    set -- profile0_core profile0_core_special profile0_not_annexb profile0_not_annexb_special
fi
jobs=${ARGON_JOBS:-$(nproc)}
budget=${ARGON_MEM_BYTES:-$(awk '/^MemAvailable:/ { print $2 * 1024 }' /proc/meminfo)}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

annexb_flag() {
    case $1 in *not_annexb*) ;; *) echo --annexb ;; esac
}

# argon_one DIR STREAM: one "PASS dir/name" or "FAIL dir/name: reason" line.
argon_one() {
    local dir=$1 stream=$2 name ref want log
    name=$(basename "$stream" .obu)
    ref="$ARGON_DIR/$dir/md5_ref/$name.md5"
    if [ ! -f "$ref" ]; then
        echo "FAIL $dir/$name: no $ref"
        return
    fi
    want=$(cut -d' ' -f1 "$ref")
    # shellcheck disable=SC2046  # the flag is empty or one word
    if log=$(./tests/av1_decode_probe $(annexb_flag "$dir") --all-layers --verify "$want" \
            "$stream" 2>&1 > /dev/null); then
        echo "PASS $dir/$name"
    else
        echo "FAIL $dir/$name: $(printf '%s\n' "$log" | tail -n 1)"
    fi
}

missing=0
: > "$tmp/list"
for dir in "$@"; do
    if [ ! -d "$ARGON_DIR/$dir/streams" ]; then
        echo "FAIL $dir: no $ARGON_DIR/$dir/streams"
        missing=$((missing + 1))
        continue
    fi
    for stream in "$ARGON_DIR/$dir"/streams/*.obu; do
        # A stream the header pass rejects gets 0 bytes; its decode then
        # reports the error.
        bytes=$(./tests/av1_decode_probe $(annexb_flag "$dir") --all-layers --work-size \
                "$stream" 2> /dev/null | cut -d' ' -f2) || bytes=0
        printf '%s %s %s\n' "${bytes:-0}" "$dir" "$stream" >> "$tmp/list"
    done
done

# Largest work areas first; start a decode when fewer than $jobs run and its
# work area fits the remaining budget (or nothing runs).
declare -A held
running=0
used=0
: > "$tmp/results"
while read -r bytes dir stream; do
    while [ "$running" -gt 0 ] &&
          { [ "$running" -ge "$jobs" ] || [ $((used + bytes)) -gt "$budget" ]; }; do
        wait -n -p done_pid "${!held[@]}" || true
        used=$((used - held[$done_pid]))
        unset "held[$done_pid]"
        running=$((running - 1))
    done
    argon_one "$dir" "$stream" >> "$tmp/results" &
    held[$!]=$bytes
    used=$((used + bytes))
    running=$((running + 1))
done < <(sort -k1,1nr "$tmp/list")
wait

grep '^FAIL' "$tmp/results" | sort || true
total_pass=0
total_fail=$missing
for dir in "$@"; do
    [ -d "$ARGON_DIR/$dir/streams" ] || continue
    pass=$(grep -c "^PASS $dir/" "$tmp/results" || true)
    fail=$(grep -c "^FAIL $dir/" "$tmp/results" || true)
    echo "av1 argon $dir: $pass passed, $fail failed"
    total_pass=$((total_pass + pass))
    total_fail=$((total_fail + fail))
done
echo "av1 argon: $total_pass passed, $total_fail failed"
[ "$total_fail" = 0 ]
