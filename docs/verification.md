# Verification and provenance

Run commands from the repository root. Use a fresh checkout for a clean build; `disk.img` can contain persistent guest documents, so do not run a clean that removes it in a live working copy. See the [README](../README.md#build-and-run) for the reference host and VM profile, and [Architecture](architecture.md#verification) for subsystem acceptance criteria.

| Scope | Command |
| --- | --- |
| Production image and bundled demo inputs | `make all disk.img` |
| Host tests, generated tables and layer audit | `make check-host OPUS_VECTORS=/path/to/opus_newvectors` |
| Guest integration, serialized against other VM probes | `timeout 2400 flock /tmp/aa_qemu.lock make check-qemu` |
| Threaded correctness | `make av1-thread-check av2-thread-check fs-concurrency-test` |
| Assembly sharing example | `sh research/fasm-sharing/run.sh` |

A result applies only to the source, toolchain, VM profile and inputs used. Record the command and outcome, including failures and skipped checks; keep performance observations separate from correctness results.

## Host test inputs

The Opus conformance test uses the original RFC 8251 bitstreams and raw PCM references. Download and extract the archive described in [the Opus source notice](../assets/spec/opus/SOURCE), then set `OPUS_VECTORS` to its `opus_newvectors` directory. This is required by `make check-host`; it is not used by `make all` or the guest. The test checks the inputs against the RFC's committed checksum list before decoding.

To regenerate font subsets with `make font-fixtures`, supply the pinned source fonts listed in the [Makefile](../Makefile). Put the source files in the checkout at the listed default filenames or pass their paths via the corresponding `FONT_*` make variables. `make all` uses the tracked subsets and does not require the source fonts to be installed.

## Historical results

The [architecture record](architecture.md#research-method-and-decision-record) describes the earlier research and build evidence.

- Before the final display/default-profile integration change, `make -k -j16 check-host` exited 0 and `make check-app` passed. `make check-guest` both passed and timed out waiting for the scheduler-share result under heavy host load; this is not a clean guest-suite pass for the integration snapshot.
- The [AV1 threading record](architecture.md#video-timelines-coding-and-presentation) documents `make av1-thread-check` comparing 256 streams across the worker/context matrix and checking corrupt-input completion, plus `make av1-dav1d-check`.
- AV1 performance was accepted at the measured implementation level. The controlled background-load campaign of ten consecutive realtime runs was skipped; neither that campaign nor idle-host speed-gate compliance is claimed.
