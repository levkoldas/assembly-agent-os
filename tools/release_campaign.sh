#!/usr/bin/env bash
# Release acceptance campaign: correctness, ownership, guest boot, and
# representative native benchmark families.  Benchmarks print raw timings;
# this script preserves them for the release record rather than asserting
# machine-specific thresholds.
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ $# -eq 0 ]]; then
  out=$(mktemp "${TMPDIR:-/tmp}/assembly-agent-release.XXXXXX")
else
  out=$1
  (umask 077; : > "$out")
fi

stage() {
  local name="$1"
  shift
  printf '\n== %s ==\n' "$name" | tee -a "$out"
  "$@" 2>&1 | tee -a "$out"
}

environment() {
  local changes
  date -u
  git rev-parse HEAD
  changes=$(git status --porcelain)
  if [[ -z $changes ]]; then
    printf 'worktree: clean\n'
  else
    printf 'worktree: dirty\n'
  fi
  uname -srm
  nproc
  qemu-system-x86_64 --version
}

stage "environment" environment
stage "build image" make -j"$(nproc)" all
stage "layer audit, host tests, and guest probes" make -j"$(nproc)" check
stage "external AV1 decoder validation" make av1-external-check
stage "FASM sharing proof" sh research/fasm-sharing/run.sh
stage "same-feature and native benchmark gate" make bench-gate

printf '\nrelease campaign complete: %s\n' "$out" | tee -a "$out"
