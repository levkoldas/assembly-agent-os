#!/bin/sh
set -eu
proof_src=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
proof_out=$(mktemp -d "${TMPDIR:-/tmp}/fasm-sharing.XXXXXXXX")
trap 'rm -rf -- "$proof_out"' EXIT HUP INT TERM
for unit in span_sum cursor app_a app_b probe; do
    fasm "$proof_src/$unit.asm" "$proof_out/$unit.o"
done
ld -m elf_x86_64 -z noexecstack -e _start -o "$proof_out/probe" \
    "$proof_out/probe.o" "$proof_out/app_a.o" "$proof_out/app_b.o" \
    "$proof_out/span_sum.o" "$proof_out/cursor.o"
"$proof_out/probe"
for failure in negative_size negative_alignment; do
    if fasm "$proof_src/$failure.asm" "$proof_out/$failure.o" > "$proof_out/$failure.log" 2>&1; then
        cat "$proof_out/$failure.log"
        echo "Expected assembly rejection: $failure" >&2
        exit 1
    fi
    if ! grep -q 'assertion failed' "$proof_out/$failure.log"; then
        cat "$proof_out/$failure.log"
        echo "Failure did not come from the intended assertion: $failure" >&2
        exit 1
    fi
done
nm --defined-only "$proof_out/probe" > "$proof_out/symbols"
test "$(awk '$3 == "span_sum_u32" {n++} END {print n+0}' "$proof_out/symbols")" -eq 1
test "$(awk '$3 == "span_sum_u64" {n++} END {print n+0}' "$proof_out/symbols")" -eq 1
test -z "$(nm -u "$proof_out/span_sum.o" "$proof_out/cursor.o" | awk '/ U / {print}')"
readelf -l "$proof_out/probe" > "$proof_out/segments"
if grep -Eq 'INTERP|DYNAMIC' "$proof_out/segments"; then
    echo 'Unexpected runtime loader dependency' >&2
    exit 1
fi
echo 'PASS: concrete specializations, shared linkage, caller state, include guard, layout assertions'
