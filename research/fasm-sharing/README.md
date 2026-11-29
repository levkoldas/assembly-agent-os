# FASM shared source and static linking proof

These small host executables verify the FASM 1 mechanisms used by [the shared assembly design](../../docs/architecture.md#fasm-sharing-and-concrete-specialization). They are design evidence, not production containers or a performance benchmark.

Run from the repository root:

```sh
sh research/fasm-sharing/run.sh
```

Requirements are FASM 1, GNU binutils (`ld`, `nm`, `readelf`), a POSIX shell, and an x86-64 Linux host for the probe's exit syscall. The pure assembly library objects contain no syscall or external runtime dependency. Output objects/executables are built in a fresh temporary directory and removed by the runner.

| File | What it verifies |
|---|---|
| `layouts.inc` | `match` include guard, `struc`, `virtual at 0`, derived offsets/size, alignment assertions |
| `span_sum.asm` | One macro produces u32 and u64 concrete functions, with fixed load widths/strides and local labels |
| `cursor.asm` | State is passed in a caller-owned cursor, with no mutable module data |
| `app_a.asm` | Repeated header inclusion and a direct reference to the shared u32 routine |
| `app_b.asm` | A second application references the same u32 routine and the concrete u64 routine |
| `probe.asm` | Independent expected results, empty span, a value wider than 32 bits, interleaved cursors, exhaustion |
| `negative_size.asm` | A deliberately wrong size assertion must fail assembly |
| `negative_alignment.asm` | An actual misaligned instance must fail assembly |
| `run.sh` | Assembly, static link, execution, expected failure causes, single symbol definitions, library imports, loader absence |

The successful run ends with:

```text
PASS: concrete specializations, shared linkage, caller state, include guard, layout assertions
```

The deliberate failure sources are fixtures: successfully assembling either is a test failure. An unrelated syntax failure is also a test failure. The runner requires the expected assertion diagnostic.

The arithmetic sums are modulo 2^64. The cursor returns `edx=1` with a value and `edx=0` at end; exhausting it leaves its position unchanged. The probe demonstrates independent state by interleaving calls, not by claiming a concurrent memory-order proof. FASM does not enforce pointer types; concrete names/layouts and these tests are the mechanism demonstrated.

The layout header emits no instance storage. The sum macro is instantiated only in its implementation object, so including declarations in two applications does not duplicate the library routine. The example deliberately omits allocation, runtime element sizes, operation tables, dynamic symbols, and compatibility machinery.
