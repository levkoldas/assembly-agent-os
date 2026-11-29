# Assembly OS research design and implementation

The initial architecture research dates to 17 November 2026. Target designs are implementation requirements; source observations and historical test results are identified separately.

This design covers the complete normal capability set: native applications, shared assembly libraries, hardware ownership, persistent storage, media, language tools, lifecycle and independent verification. Zstandard provides transparent storage compression; Brotli and gzip provide web content coding. Encrypted storage and backup payloads, screen reading and speech synthesis, and zoom are excluded. All other retained capabilities are release requirements, including the complete reusable algorithm catalog.

Source paths in prose and commands are relative to the repository root. See the [roadmap](roadmap.md) for open overhaul work and [verification notes](verification.md) for check scope and historical provenance.

## Direction and scope

Build a coherent, fully privileged, QEMU-only operating system in assembly. Use direct calls, shared data, compact representations, and globally coordinated changes. Implement the algorithms and device protocols in this repository; link no pre-existing implementation libraries into the OS.

The recommended architecture is one native system image with a shared address space. It supports concurrent execution, persistent documents and other data, graphics, sound, networking, interactive applications, and development tools without adopting the process model or software interfaces of Unix, POSIX, Windows, or a microkernel.

These are binding design constraints, including the clarifications made during this research:

- All project-owned guest executable code remains assembly, including applications, codecs, cryptography and the native development environment. Host-side build tools, generators, test runners and test peers are C (see below); the repository contains no Python.
- Every guest execution context runs at ring 0. There is no user/kernel transition or process isolation boundary.
- QEMU is the permanent platform. Physical hardware, UEFI boot, native GPU drivers, USB host controllers, Wi-Fi hardware, and physical-device compatibility are outside this design.
- Direct calls and direct access to known shared records are normal. Do not build IPC, RPC, message brokers, service daemons, object factories, opaque interfaces, or forwarding wrappers to separate code that can be changed together.
- A queue must correspond to an actual ordering, buffering, or scheduling requirement. A hardware virtqueue, pending disk request, audio sample ring, and runnable list meet that test. Routing an ordinary function call through a queue does not.
- No processes, fork/exec, file-descriptor universe, inherited environments, signals, device files, generic VFS, socket ABI, or Unix shell are required.
- Development effort is unlimited; runtime memory, CPU time, I/O bandwidth, and complexity still require justification.

Ring 0 does impose a concrete limit: any executing code can alter shared memory, page tables, interrupt state, and device registers. Ownership rules, bounds checks, guard pages, checksums, and disciplined calling conventions improve correctness; they cannot isolate malicious native code. Network packets and stored data remain untrusted inputs even though all executing code is trusted. A faulty decoder can compromise the whole guest. The host and QEMU are also trusted.

The design below is an engineering synthesis under those constraints. Published results motivate choices, but are not performance measurements of this OS. Complexity bounds describe the selected representations, including allocation and synchronization qualifications. Target routines and file organization are implementation requirements, distinct from the audited source baseline.

FASM, GNU ld, QEMU, a host C compiler and host inspection tools are external development equipment. Guest-side executable components, including the kernel and guest applications, are assembly; host-side test runners, test peers and native build tools are C. Makefiles, linker descriptions, test vectors, fonts and declarative data are not implementations of OS routines. The design does not require rebuilding external QEMU or host development tools.

## Contents

1. [Direction and scope](#direction-and-scope)
2. [Project orientation and completeness map](#project-orientation-and-completeness-map)
3. [Research conclusions](#research-conclusions)
4. [Native execution and direct interfaces](#native-execution-and-direct-interfaces)
5. [Assembly engineering](#assembly-engineering)
6. [Shared source organization](#shared-source-organization)
7. [FASM sharing and concrete specialization](#fasm-sharing-and-concrete-specialization)
8. [Boot CPU and platform initialization](#boot-cpu-and-platform-initialization)
9. [Data structures and algorithm choices](#data-structures-and-algorithm-choices)
10. [Other reusable operations](#other-reusable-operations)
11. [Linear algebra and related numerical algorithms](#linear-algebra-and-related-numerical-algorithms)
12. [Memory](#memory)
13. [Time scheduling and synchronization](#time-scheduling-and-synchronization)
14. [Ownership and synchronization](#ownership-and-synchronization)
15. [Asynchronous execution and device I/O](#asynchronous-execution-and-device-io)
16. [QEMU devices and asynchronous I/O](#qemu-devices-and-asynchronous-io)
17. [Disk and persistent storage](#disk-and-persistent-storage)
18. [Filesystem and transactions](#filesystem-and-transactions)
19. [Networking](#networking)
20. [Cryptography and input safety](#cryptography-and-input-safety)
21. [Graphics](#graphics)
22. [Audio](#audio)
23. [Media formats and bounded computation](#media-formats-and-bounded-computation)
24. [Compression and numerical primitives](#compression-and-numerical-primitives)
25. [Web content coding and streaming compression](#web-content-coding-and-streaming-compression)
26. [Input and interaction](#input-and-interaction)
27. [Text fonts and document algorithms](#text-fonts-and-document-algorithms)
28. [Applications and the native environment](#applications-and-the-native-environment)
29. [System lifecycle](#system-lifecycle)
30. [Host integration and QEMU tooling](#host-integration-and-qemu-tooling)
31. [Resource budgets and performance](#resource-budgets-and-performance)
32. [Verification](#verification)
33. [Capability coverage](#capability-coverage)
34. [Implementation sequence](#implementation-sequence)
35. [Verified FASM examples](#verified-fasm-examples)
36. [Research method and decision record](#research-method-and-decision-record)
37. [Research references](#research-references)
38. [Shared architecture research sources](#shared-architecture-research-sources)

## Project orientation and completeness map

The repository establishes the implementation language, boot path, and device direction. It is not a compatibility contract. This design describes the intended completed system and uses current source files only as places to begin coherent implementation.

| Existing source group | Responsibility to develop |
|---|---|
| boot/boot.asm, boot/ap_tramp.asm, platform/smp.asm, boot/linker.ld | PVH entry, long mode, secondary CPUs, image layout |
| platform/cpu.asm, platform/time.asm, platform/acpi.asm, platform/memory_ranges.asm, platform/console.asm, platform/spinlock.inc | CPU state, the one GDT, exceptions, interrupt delivery, time, boot memory map, serial console, platform discovery and shutdown, the single ticket lock |
| system/kernel.asm, defs.inc | Early initialization order, composition and diagnostics; shared assembly layouts |
| platform/pci.asm, drivers/virtio.asm, runtime/irq.asm | PCI discovery, modern virtio transport, descriptor ownership and completion, MSI-X vector routing |
| drivers/blk.asm | Block transfers, capacity, ordering, errors and flush semantics |
| drivers/gpu.asm, runtime/display.asm, runtime/render.asm, runtime/glyph_cache.asm, lib/graphics/{image,path,raster,font}.asm, graphics.inc | Device, presentation, drawing, image, path and glyph implementations under single owners |
| drivers/net.asm, runtime/net/*.asm, runtime/tls.asm, lib/net/*.asm, lib/crypto/*.asm (including lib/crypto/asym.asm) | virtio-net, the layered protocol runtime, secure transport and the cryptographic implementations |
| apps/app.asm, apps/ui.asm, lib/text/text.asm, lib/text/piece_tree.asm, system/toolchain/ | Native applications, interaction, document algorithms and development tools |
| Makefile, tools/*.c | Generated assembly dependencies (`.d` from FASM `.fas`), table generators, layer audit and static whole-image construction |

Completeness means that the following user operations work together under load and survive the relevant failures:

| User capability | Required underlying work often omitted from an OS plan |
|---|---|
| Boot to a usable workspace | Boot-map ownership, CPU features, stack/vector state, clocks, input, display, persistent settings |
| Type, point, select, drag and navigate | Input report framing, held-key state, layout/composition, focus/capture, hit testing, clipboard and accessibility |
| Render text, images and scenes | Glyph shaping and rasterization, color/alpha rules, clipping, damage, resource retirement and display resizing |
| Play and record media | Stream negotiation, period ownership, conversion, resampling, drift, scheduling budgets, capture and error recovery |
| Save and recover documents | Space reservation, atomic edits, flush ordering, snapshots, reclamation, checker and verified backup/restore |
| Communicate with other systems | Packet ownership, address/neighbor lifetimes, transport flow and congestion control, naming, entropy, wall time and authenticated peers |
| Inspect and develop the OS | Symbol/layout metadata, tracing, native assembler/linker, debugger, deterministic device fixtures and numerical reference tests |
| Pause, resume, update and shut down | Device quiescence, clock-domain changes, secure-state renewal, known-good images, incomplete-operation reporting |

The intended reference machine is x86-64 QEMU 11.1.3 on KVM, `pc-q35-11.1`, `-cpu host`, four vCPUs and 2 GiB (raised from 512 MiB for 1080p AV1 decode work memory of about 150 MiB plus media caches). The host must provide a working KVM implementation with VMX/SVM, x2APIC, and invariant TSC; the QEMU profile enables the emulated HPET and the KVM in-kernel irqchip. The release manifest records the host CPU model, CPUID feature set, KVM module parameters, QEMU executable, firmware, machine version, and backend selections. These are reproducible engineering conditions within that recorded contract, not an instruction to assume that all available RAM or CPU time belongs to one subsystem. A machine-version name does not pin the executable, firmware blobs, backend configuration or CPU feature set; the release manifest records those as well.

```mermaid
flowchart TB
    U[Workspace, documents and native tools]
    C[Direct calls and shared application state]
    A[Rendering, audio, storage and network algorithms]
    R[Memory, execution, clocks and synchronization]
    D[Concrete PCI and virtio drivers]
    Q[QEMU devices and host backends]
    U --> C
    C --> A
    A --> R
    A --> D
    R --> D
    D --> Q
```

The boxes group responsibilities for explanation. They do not require forwarding layers, opaque handles, serialized commands between guest components, or separate services. A renderer can read known view records directly; a storage operation can submit directly to its disk.

### Consolidation findings in the current source

The production image (`OBJS` in the Makefile) links 180 assembly translation units. It links applications, codecs, crypto, storage, graphics, the web stack, and the native toolchain. Earlier consolidation removed the module-global sentinel and scratch described in the original findings; newer work added the reusable library catalog and caller-owned workspaces.

| Area | Current source | Design consequence |
|---|---|---|
| Crypto hashes | `lib/crypto/*.asm` owns every hash, MAC, AEAD and DRBG; [lib/crypto/asym.asm](../lib/crypto/asym.asm) owns X25519, P-256, Ed25519 and Argon2id; boot known-answer checks live only in the diagnostic image ([tests/crypto_boot_checks.asm](../tests/crypto_boot_checks.asm)) | One implementation and constant table per algorithm, with one context layout |
| Curve arithmetic | [runtime/tls.asm](../runtime/tls.asm) calls `x25519_scalarmult`, `p256_ecdh`, `p256_ecdsa_verify` and `ed25519_verify` from `lib/crypto/asym.asm` | Transport composes shared primitives; no private curve implementation in transport |
| Secure-channel integration | [system/web_client.asm](../system/web_client.asm), the single HTTP/1.1 client, imports `tls_connect`, `tls_read`, and `tls_write` and exports `web_get` (plain or TLS by argument) | Integrated HTTPS transfers exist; keep transport ownership at the web layer |
| Crypto workspace | `argon2id_hash` in `lib/crypto/asym.asm` takes a caller-owned workspace pointer and size | Memory-hard work remains admitted and exclusively owned by its caller |
| Compression | [lib/compression/deflate.asm](../lib/compression/deflate.asm) exports dynamic and fixed DEFLATE encoders; `zstd*.asm` owns Zstandard; [lib/media/dsp_audio.asm](../lib/media/dsp_audio.asm) uses the shared cores (`lib/numeric/fft_f32.asm`) | One implementation per format, with independent tests and no audio-specific copy |
| Storage compression | [runtime/fs.asm](../runtime/fs.asm) imports and calls `zstd_compress` and `zstd_decompress` | Storage uses the shared codec; extent layout and cache ownership remain part of the durable design |
| Web boundary | [system/web_server.asm](../system/web_server.asm) parses requests in place in borrowed TCP receive spans (`net_tcp_peek`), serves static bodies whose gzip/Brotli representations are encoded once at init, and formats the negotiated header straight into a send-ring span with `http_response_header_build` from `lib/web/http_response_build.asm` | Static representations are precomputed; no request runs an encoder |
| Device waiting | [drivers/virtio.asm](../drivers/virtio.asm) owns every virtqueue: two queue modes ([drivers/virtio.inc](../drivers/virtio.inc)): request queues with VREQ records embedded in each driver's request and MSI-X drain into waiter completion; ring-owner queues whose driver owns every descriptor as a fixed slot, whose MSI-X handler only completes the owner `WAIT`, and whose owner task takes used (slot, length) pairs and republishes slots in one batch (`virtio_ring_take`/`virtio_ring_republish`); one used-ring parser and one deadline/abandon/device-reset rule. MSI-X vectors route through [runtime/irq.asm](../runtime/irq.asm) with direct calls | Common completion/timeout rules with per-device records |
| Execution coupling | [runtime/sched.asm](../runtime/sched.asm) (per-CPU EEVDF plus a CBS deadline class) has no render or application imports; [system/work_dispatch.asm](../system/work_dispatch.asm) spawns four owner tasks pinned to the BSP (`net_task`, `input_task`, `ui_task`, `lifecycle_task`), an unpinned `media_task` and one pinned `exec_worker` on every CPU (the work-stealing task-graph runner, [runtime/exec.inc](../runtime/exec.inc)) | Whole-image composition stays above the shared scheduler |
| Idle composition | Each BSP owner task parks on its own `WAIT`, completed only by its event sources: `net_task` by the virtio-net queues, TCP timer expiries (`TK_WAIT_EVENT`), TCP kicks and net requests, bounded by `net_poll`'s earliest protocol deadline; `input_task` by the virtio-input queues and the COM1 receive interrupt; `ui_task` by `input_task`, `net_task` and the GPU queues and configuration interrupt, bounded by the pending shell command's deadline (background players refill as `media_task` jobs); `audio_task`, a CBS deadline task present when a sound output stream exists, by the sound period queues and capture/close requests (runtime/audio.asm); `lifecycle_task` by the SCI (the power button, and the VM generation change: QEMU raises GPE0 bit 5, `\_GPE._E05`, which the SCI handler masks and `lifecycle_task` clears and re-arms), by lifecycle requests from other tasks and by owners reaching the lifecycle gate. `sched_idle` halts when the run queue is empty and one steal attempt fails; [system/lifecycle_coord.asm](../system/lifecycle_coord.asm) coordinates transitions on `lifecycle_task`, which runs a transition step only while every other owner is parked at its lifecycle-gate safepoint | Platform idle, runnable work, and lifecycle coordination are separate owners; no owner polls on a period |
| Allocators | [runtime/mem.asm](../runtime/mem.asm) supplies buddy, slabs, TLSF, arenas, and mapping | Caller policy and lifetime rules consolidate use; no second general allocator |
| Text library | [lib/text/piece_tree.asm](../lib/text/piece_tree.asm) implements the persistent B+ piece tree over immutable chunks with a caller-filled pool and retained-root history; [lib/text/text.asm](../lib/text/text.asm) runs the Pike regex over its span cursor | Chunk/node paging through storage, edit mappings for anchors, and the 256/1,024-byte layout benchmark remain the target |
| Editor state | [apps/app.asm](../apps/app.asm) owns one document pool, its root history and one view's selection, scroll and visible-line cache | Multiple views per document and anchor transformation remain the target |
| Native toolchain state | [system/toolchain/toolchain.asm](../system/toolchain/toolchain.asm) keeps every `lnk_*` field in a caller workspace | Parallel builds and independent tests use separate workspaces |
| Persistence | `runtime/fs.asm` has CoW trees, anchors, snapshots, transactions, and an S3-FIFO clean-block cache | Durable semantics live in the filesystem, not in applications |
| Video scope | [lib/media/codec_video.asm](../lib/media/codec_video.asm) is the frame layer and API of the standard AV1 Main decoder (module set in [lib/media/av1_dec.inc](../lib/media/av1_dec.inc)); the AV1 encoder runs over it; [lib/media/av2_headers.asm](../lib/media/av2_headers.asm) is the frame layer and API of the standard AV2 `Main_420_10_IP0` decoder (module set in [lib/media/av2_dec.inc](../lib/media/av2_dec.inc)), with the AV2 intra key-frame encoder over it; the media commands reach AV2 through [apps/media_av2.asm](../apps/media_av2.asm) | Coding engines and native names describe the implemented capability |
| Accessibility | [apps/access.asm](../apps/access.asm) binds native view records and labels with a single-owner shell context | One semantic action model with explicit workspace ownership |
| Graphics scratch | [lib/graphics/path.asm](../lib/graphics/path.asm) strip builds take a caller-owned `STRIP_WORK` record with a caller buffer and an explicit clip (no module scratch or global clip); [lib/graphics/font.asm](../lib/graphics/font.asm) uses a caller-owned `FONT_WORK`; the glyph cache is [runtime/glyph_cache.asm](../runtime/glyph_cache.asm), owned by the render coordinator | Caches and scratch have named owners |
| Catalog | [lib/catalog/catalog.asm](../lib/catalog/catalog.asm) and the modules under `lib/` provide independently tested pure operations | Every catalog family is compiled and checked without a runtime registry |
| Tests | [tests/gfx_probe.asm](../tests/gfx_probe.asm) and the host `*_test` programs provide independent assertions | Adversarial inputs and reference models remain part of each module's gate |
| Build dependencies | [Makefile](../Makefile) includes `.d` files generated from each FASM `.fas` by [tools/fas_deps.c](../tools/fas_deps.c); [tools/layer_audit.c](../tools/layer_audit.c) enforces layer direction, unique symbols and reachability, and (`make irq-sse-audit`) the absence of vector instructions reachable from the IRQ roots | Every include and generated table triggers a rebuild |

An earlier production image measured with `size kernel.elf` had 2,098,322 bytes of text, 5,120 bytes of data and 10,071,416 bytes of BSS. These totals include production buffers; they are not an estimate of removable memory. Section flags and reservations are audited separately from executable text.

## Research conclusions

### Adopt ideas according to this machine and this OS

| Research direction | Finding relevant here | Decision |
|---|---|---|
| Microkernels and seL4 | Privilege separation and capability enforcement require protection boundaries; seL4 also states explicit proof assumptions | Learn from small invariants and proof accounting. Do not import its service topology or claim its isolation properties. [seL4 FAQ][R04] |
| Barrelfish and multikernels | Explicit inter-core communication addresses heterogeneous and large multicore systems | Shared-memory direct calls fit this coherent four-vCPU target better. Do not build a distributed OS inside one guest. [Multikernel paper][R05] |
| Caladan and low-latency runtimes | Contention and changing workload phases matter to tail latency | Measure mixed workloads and prompt preemption. A dedicated polling/scheduler core would consume too much of this reference machine. [Caladan][R06] |
| EEVDF | Eligibility separates fairness debt from virtual deadlines used for latency | Use a compact implementation for ordinary competing execution contexts; omit Linux process and policy interfaces. [EEVDF][R07] |
| EDF with CBS | Deadline ordering plus replenished budgets handles periodic work without an unbounded privileged priority | Use for audio and admitted periodic work; QEMU/host scheduling prevents unconditional physical-time guarantees. [Deadline scheduling][R08] |
| Slab allocation and TLSF | Fixed objects and variable-size buffers have different fragmentation and timing needs | Use compact pools for repeated records, TLSF for genuine variable allocations, and lifetime arenas for temporary bulk data. [Slab][R10], [TLSF][R11] |
| Modern cache replacement | SIEVE and S3-FIFO keep hits to a bit or counter update; their evaluations focus on cache workloads, not this filesystem | One concrete policy, S3-FIFO ([lib/containers/s3fifo_cache.asm](../lib/containers/s3fifo_cache.asm)), chosen on the bench trace below (52,939 vs 48,027 hits for published SIEVE); validate on native storage traces. [SIEVE][R17], [S3-FIFO][R18] |
| Shadow paging and transactional storage | CoW trees support atomic root replacement; filesystem durability must reach the application contract | Use a native transactional CoW filesystem with explicit commit completion. [Rodeh][R19], [Crash consistency][R20] |
| Internet transport evolution | CUBIC, SACK, adaptive retransmission and RACK-TLP solve different parts of reliable transport | Implement their algorithms directly where they solve required networking behavior; do not import a socket API. [TCP][R24], [CUBIC][R26], [RACK][R27] |
| Virtual graphics | Virtio 2D supplies display operations; accelerated capsets expose much larger host protocols | Make a complete software renderer the reference; pursue acceleration only through a defined, measured capset implementation. [QEMU GPU][R32] |
| Verified assembly | Vale demonstrates that optimized assembly can carry machine-checked correctness and side-channel arguments | Apply the method to arithmetic and parsers; do not reuse a C/assembly crypto library. [Vale][R44] |

The latest available specification is not automatically the implemented device contract. OASIS publishes **virtio 1.4 Committee Specification 01, 8 April 2026**. The QEMU web documentation inspected identifies itself as 11.1.90, while the installed binary is 11.1.3. Feature discovery and local behavior are authoritative for this build. [Virtio 1.4][R03]

Native secure communication uses the fixed paired-key construction in the shared native architecture design. BBR is still an active Internet-Draft in the inspected November 2026 revision, not a demonstrated superior default for this guest. [BBR draft][R28]

### Boundaries that are worth keeping

A file split, an assembly label, and a shared record layout are enough to organize most of this system. Keep a boundary only when it protects a real invariant: ownership across asynchronous device access, transaction durability, task preemption, or validation of an untrusted representation.

Do not turn every resource into an object with a vtable. Do not add a handle table to a local direct call that can safely use a pointer. Stable numeric identifiers are useful for on-disk objects and for externally retained references that can outlive an allocation; they are unnecessary for every internal temporary.

## Native execution and direct interfaces

### Execution state without processes

An execution context exists only when work must suspend or be preempted while retaining its stack. Its irreducible state is saved registers, stack bounds, scheduling/accounting fields, and the condition on which it waits. This is the scheduler's record, not a renamed process: it has no private address space, PID hierarchy, credential set, file table, namespace, or inherited environment.

Most functions run directly on the caller's stack. A document operation, network parse, widget layout, or allocator call does not create a context. Use a small number of persistent contexts for independent latency requirements and a bounded worker set for genuinely parallel computation. Do not allocate one stack per packet, connection, widget, file, or timer.

The native environment consists of operations on shared application data: edit a document, render a scene, play a stream, commit a change, send data on a connection. An application is code and its own state within the same system image. Multiple views may share a document. Closing a view releases its state after pending work completes; it does not invoke process teardown.

### Direct asynchronous work

A disk read should directly call the disk submission routine with a caller-owned request record and buffer description. If the caller needs the result immediately, it waits on that same request and yields its execution context. The completion path updates the record and wakes the waiter. No service queue sits between those calls and the device queue.

Use the same concrete lifecycle for outstanding device work:

1. The caller fills an idle request and establishes buffer lifetime.
2. The driver validates it, allocates descriptors, and publishes it.
3. The device owns its buffers until completion or a fully acknowledged reset.
4. Completion records result/length once, releases descriptors, and wakes the waiter.
5. The caller consumes the result and reuses or releases the record.

The record is necessary lifetime state. It should not contain a generic message envelope, serialized copy of arguments, or a chain of forwarding callbacks. Dispatch known device work by direct labels. Use a function pointer only where runtime choice is real, such as an operation selected from a fixed native table; prefer a static table or branch for the fixed device set.

Cancellation means requesting cancellation, not permission to immediately free a device-owned buffer. Deadline expiry records a timeout and initiates device-specific recovery. Reclamation follows proof that DMA or emulated device access has stopped.

### One consistent ownership model

Use unique ownership by default. Borrow pointers across direct calls; document whether a callee may retain them. At asynchronous boundaries, transfer ownership or keep one explicit pin/reference until completion. Reference counting is reserved for actual concurrent sharing, such as a surface used by presentation and an application, not added to all records.

Every shared mutable field has one of three rules: one context owns it, a named lock protects it, or a precisely specified atomic protocol protects it. Global visibility does not remove races. A globally aware coding agent still needs a mechanically checkable rule for interleavings.

## Assembly engineering

### Calling and machine state

Adopt one repository-wide assembly convention and migrate all callers together:

- Arguments in RDI, RSI, RDX, RCX, R8, R9; an explicit record pointer for larger argument sets.
- RBX, RBP, R12–R15 and RSP are preserved by ordinary functions. Other general registers and arithmetic flags are caller-clobbered unless a leaf contract says otherwise.
- RAX carries the documented result, or an explicit status with RDX carrying a value. Choose per operation and write it above the label; do not infer errors from an unrelated condition flag.
- RSP is 16-byte aligned immediately before CALL. There is no red zone. Direction flag is clear at all public entry and return points.
- A tail jump is legal only after restoring the complete local frame.
- All interrupt entry paths preserve every interrupted register that the handler may change, irrespective of the ordinary calling convention. Establish known direction state before using string instructions; restore interrupted RFLAGS through the architectural return.
- No SIMD in interrupt handlers. Context switching saves/restores the complete enabled floating-point/vector state and MXCSR. Establish CR0/CR4/XCR0 and CPUID-derived state size before using SIMD.

Use the Intel instruction and system manuals for interrupt frames, IST behavior, XSAVE alignment/state components, paging, APIC operations, and memory ordering. The software convention above is our choice; those machine requirements are not. [Intel manuals][R01]

Do not enable AVX-512 merely because the host CPU exposes it. It increases saved-state size and broadens the verified instruction surface. Select a measured instruction baseline for the pinned host feature manifest. SSE2 is enough for the first compositor and mixer; a task that can invoke their routines must carry the corresponding state.

### Layout and error discipline

Use FASM structures or centralized offset definitions with assembly-time size/alignment assertions. A queue count and record allocation must come from the same definition. Keep hardware wire layouts distinct from host-order working fields when their representations differ; do not duplicate an entire packet just to change byte order.

For every exported label, state inputs, outputs, clobbers, whether it can block, ownership retained, and the lock/interrupt context required. These are comments and checks, not runtime wrappers.

All lengths use checked addition/multiplication before pointer arithmetic. Prefer the invariant `remaining >= required` and then subtract; avoid checking an already-overflowed end pointer. Parse nested inputs with explicit end pointers and depth/work budgets. An unsupported feature returns a clear status; a corrupt invariant stops the responsible operation and escalates only if global integrity is lost.

Do not panic on routine disk-full, network timeout, unsupported media, or allocation failure. Do not continue after a corrupted allocator or impossible virtqueue ownership transition. Diagnostic output must distinguish these cases.

### Build and native tools

Keep a static whole-system image while native application code is globally coordinated. This removes dynamic symbol resolution, shared-library state, plugin registries, and binary-compatibility obligations. Development updates rebuild the image.

The in-guest assembler, linker/image writer, debugger, and filesystem inspector are first-party assembly programs within that same environment. They build and inspect the complete native image. Applications remain statically linked; no application loader or separately deployed module contract is part of this design.

## Shared source organization

### Requirements and concrete consequences

| Requirement | Implementation consequence | Completion evidence |
|---|---|---|
| No upward dependencies | Every shared module imports only declared lower modules; `lib/` has no runtime/device imports, and runtime/drivers have no app/composition imports | Include/import graph check, object-symbol check, and isolated library linking |
| Caller-owned mutable state | Stateful library entry points take their context and work memory explicitly | Interleaved and concurrent calls using independent records |
| Explicit singleton lock | Every runtime singleton names its lock, protected fields, interrupt rules, and lock ordering | State ownership inventory and contention tests |
| Shared layout header | One `.inc` owns each shared representation and derives offsets from a single declaration | Positive and deliberately failing size/alignment builds |
| Independent library tests | Separate executables exercise actual library objects with external assertions and reference results | Tests do not call a module self-test as their sole oracle |
| Static whole image | Every native application and used library specialization is linked in the image build | Link map, no runtime symbol resolver, no loader dependency |
| Concrete types | Element width, comparison, hashing, summary arithmetic, and ownership operations resolve during assembly | Disassembly contains no per-element dispatch or runtime element-size calculation |
| Code and memory reuse | One owner for each implementation and immutable table; mutable capacity allocated for actual concurrent use | Symbol, section, allocation, and resident-memory accounting |
| No performance loss from sharing | Compare equivalent native workloads before replacing a path | Latency, throughput, instruction, cache, allocation, and memory gates |
| Complete capability scope | Every retained capability has concrete structures, bounded memory, integration, and tests | Capability coverage table and mandatory release gates |


### Dependency direction

```mermaid
flowchart TD
    Boot[Boot entry] --> System[Whole-image composition]
    System --> Apps[Statically linked native applications]
    System --> Run[Runtime ownership and scheduling]
    System --> Drv[Concrete hardware drivers]
    System --> Platform[Platform mechanics]
    Apps --> Run
    Apps --> Lib[Concrete pure libraries]
    Run --> Drv
    Run --> Platform
    Run --> Lib
    Drv --> Platform
    Drv --> Lib
    Platform --> Base[Base layouts and pure primitives]
    Lib --> Base
```

`lib/` contains no imports from `runtime/`, `drivers/`, `apps/`, `system/`, or boot/platform code. Runtime modules never import applications or the composition root; drivers never import their runtime callers. Within each directory, declare an acyclic module graph as well: putting two mutually dependent modules in `runtime/` does not solve their dependency problem. A higher-level library may directly call a lower-level library: shaping can use Unicode lookup, compression can use checked bit readers, and signatures can use hashing. Avoid converting an upward import into a function-pointer callback that still reaches the same higher-level machinery.

Allocation and execution composition are explicit. A parser reports its workspace requirements to its caller; the caller acquires memory and invokes it. A render library produces concrete tile work descriptions. Shared execution code schedules contexts and moves fixed-width job references, without inspecting application-specific payloads. The whole-image worker entry selects the concrete job and calls its render/decode/build routine. Drivers accept already acquired queue and DMA memory; they do not call upward into the memory runtime. IRQ vector routing sits above platform: `platform/cpu.asm` owns entry mechanics and hands MSI-X vectors to [runtime/irq.asm](../runtime/irq.asm), which jumps directly to the driver's queue or configuration handler; that handler completes the waiter's or ring owner's `WAIT` in the wait runtime. This removes upward dependencies without imposing per-pixel or per-packet callbacks.

A finite build-time job-kind branch is acceptable in `system/work_dispatch.asm`, the composition file. It calls known concrete routines directly once per meaningful job. The scheduler saves/restores an execution context whose initial entry was supplied when that context was created; it does not import the dispatcher or invoke an application callback registry. Shared queues only manipulate their declared reference/header fields. Application-specific payload layouts belong above them, and a queue operation never includes an application header.

The same rule governs UI actions and shutdown. Interaction code returns an action to its workspace caller, which invokes the application operation directly. Lifecycle runtime owns the locked transition state and request gate; the whole-image coordinator makes ordered calls to known subsystems. These are ordinary call/return boundaries and concrete records, not an event bus. Enforce the dependency allowlist on includes, symbol imports, and indirect calls, not merely directory names.

### Target directories

```text
boot/                 entry, bootstrap mappings, AP trampoline
platform/             CPU, interrupt entry, ACPI, firmware, clock hardware
system/               whole-image wiring, worker entry, lifecycle coordination
drivers/              PCI, virtio transport, GPU, block, net, input, sound, RNG
runtime/              memory, execution, I/O ownership, storage, media,
                      documents, interaction, diagnostics, lifecycle state
lib/base/             checked arithmetic, bytes, spans, bit readers, layouts
lib/containers/       concrete heaps, trees, maps, rings, bitmaps, vectors
lib/crypto/           hashes, field arithmetic, AEAD, signatures, KDFs
lib/compression/      Zstandard, Brotli, gzip/zlib/DEFLATE, LZ4, entropy kernels
lib/optimization/     discrete SAT, expression rewriting and constraint search
lib/coding/           systematic erasure coding and checked field kernels
lib/numeric/          scalar/matrix/solver/tensor kernels, transforms, FIR, sample conversion
lib/media/            audio, image and video codecs
lib/text/             Unicode, document pieces, search, text layout
lib/graphics/         images, paths, raster operations, font geometry
lib/language/         lexing, assembly, linking, disassembly, source maps
apps/                 workspace, editor, media tools, inspector, native IDE
tests/                independent library, concurrency, device, crash tests
research/             design evidence and experimental comparisons
```

Every shared callable module has a matching `.inc` for its public layouts/constants and a `.asm` for its implementation. A declaration-only or macro-only header does not need an empty object file. Separate a large public layout header from optional macro-instantiation source when useful. Import declarations may live in a dedicated `*_imports.inc`; a module must not accidentally declare its own exported symbols as external. Private helpers and layouts stay private unless a second real consumer needs them.

### Current source mapping

| Current source | Responsibility | Key boundary |
|---|---|---|
| `boot/boot.asm`, `boot/ap_tramp.asm` | Boot | Early machine contract only |
| `system/kernel.asm` | `system/` composition, diagnostics | Algorithms live with their owners; top-level wiring remains explicit |
| `platform/cpu.asm`, `platform/smp.asm`, `platform/console.asm`, `platform/memory_ranges.asm`, `platform/spinlock.inc` | Platform | IRQ/context mechanics, serial output, boot memory facts and the one ticket-lock macro set; no app/lifecycle policy |
| `platform/acpi.asm`, `platform/fwcfg.asm`, `platform/pvpanic.asm`, `platform/vmgenid.asm`, `drivers/rtc.asm` | Platform/device readers, lifecycle state, system coordinator | Discovery reports facts; the coordinator applies policy |
| `platform/pci.asm`, `drivers/virtio.asm`, `runtime/irq.asm` | PCI discovery, virtio transport and MSI-X routing | One descriptor owner and used-ring parser (`virtio_submit`/`virtio_await`, `virtio_ring_take`/`virtio_ring_republish`); `irq_device` reaches `virtio_queue_irq` or `gpu_config_irq` by direct jump |
| `platform/time.asm`, `runtime/sched.asm`, `runtime/wait.asm` | Platform clock, per-CPU timers, scheduler and wait records | Timer heap in `lib/containers`; wake/admission in runtime |
| `runtime/mem.asm` | Memory runtime and every page-table write | Mapping/page ownership separate from pure indexing |
| `drivers/blk.asm`, `runtime/fs.asm` | Block driver and storage runtime | Physical I/O separated from tree transformation |
| `drivers/net.asm`, `runtime/net/*.asm`, `lib/net/*.asm`, `system/web_server.asm` | virtio-net, IPv4/IPv6/ARP-ND/UDP/TCP/DHCP/DNS runtime, pure packet helpers, HTTP service | Packet ownership, packet algorithms, connection state separated |
| `drivers/rng.asm`, `lib/crypto/*.asm`, `runtime/tls.asm`, `system/web_client.asm` | RNG driver, crypto libraries, secure-channel runtime, web transport | Entropy and transport never called by arithmetic cores |
| `drivers/snd.asm`, `runtime/audio.asm`, `apps/player.asm`, `lib/media/dsp_audio.asm`, `lib/media/audio_stream.asm`, `lib/media/peaks.asm` | Sound driver, playback engine (owner task, sources, clock, capture requests), streaming players (media_task jobs), mixer/resampler library, container-to-PCM decode pipeline, waveform peak pyramid | Device periods separated from mixing and from producers; LZ4 lives in `lib/compression` |
| `lib/media/codec_audio.asm`, `lib/media/opus_*.asm`, `lib/media/codec_png.asm`, `lib/media/codec_gif.asm`, `lib/media/codec_webp.asm`, `lib/media/webp_*.asm`, `lib/media/sniff.asm`, `lib/media/codec_video.asm`, `lib/media/av1_*.asm`, `lib/media/av2_*.asm` | Concrete media codecs and reusable kernels | Common workspaces and primitives, codec-specific state retained |
| `lib/text/text.asm`, `lib/text/piece_tree.asm`, `lib/text/shape.asm`, `system/toolchain/` | Text and language libraries; build tools and debugger | Pure algorithms separated from work ownership and UI |
| `drivers/input.asm`, `apps/access.asm`, `apps/ui.asm`, `apps/app.asm` | Input driver, interaction, app components | One action/state source; per-app views and commands |
| `lib/input/mt_contact.asm` | Pure multitouch contact frame and gesture state | Caller-owned state; driver supplies device ranges and frame timestamps |
| `drivers/gpu.asm`, `runtime/display.asm` | GPU driver and display runtime | Device and presentation lifetime remain concrete |
| `lib/graphics/{image,path,raster,font}.asm`; `runtime/render.asm`, `runtime/glyph_cache.asm` | Graphics libraries and runtime-owned render/cache contexts | Pure code takes caller work; the runtime owns dispatch and cached masks |
| `tests/cache_policy_bench.asm` | Bench-only published-SIEVE comparison against the production `lib/containers/s3fifo_cache.asm` | No production bag of interchangeable algorithms |
| `defs.inc`, graphics/font headers | Small shared base and module-specific headers | No new all-system dependency header |

## FASM sharing and concrete specialization

### What FASM actually provides

The tested assembler is FASM 1.73.35. Its native `include`, `macro`, `struc`, `virtual`, `assert`, `match`, `rept`, `irp`, `local`, token concatenation `#`, `extrn`, and `public` are sufficient for this design. FASM 1 is distinct from fasmg; do not copy fasmg namespace or instruction-definition features into this build. The authority is the [FASM manual][S01], particularly sections 2.2, 2.3, and the ELF output chapter.

| Mechanism | Use here | Cost or limit |
|---|---|---|
| `include 'x.inc'` | Share declarations and macro definitions | Text inclusion; it does not link a module or deduplicate emitted bytes |
| `macro` with literal parameters | Generate a concrete operation, comparator, or fixed transform | Every invocation that emits instructions increases code size |
| `local` inside a macro | Unique labels for repeated expansions | Prevents label collisions, not type or ownership errors |
| `#` concatenation | Compose concrete symbol/field names | `layout.data` is one token; use `layout#.data` when substituting `layout` |
| `struc` | Declare fields once and instantiate named fields | A layout macro, not a runtime object system or type checker |
| `virtual at 0` | Derive offsets and sizes without allocating output bytes | Does not align actual instances in a section or caller buffer |
| `assert` | Enforce computed field offsets, sizes, alignment, capacities | Assembly-time values only; pointers and external lengths still need runtime checks |
| `match` | Conditional preprocessing and include guards | Distinct phase from assembler `if` |
| `rept` / `irp` | Emit known repetitions or finite concrete instances | Can bloat instruction/data footprint if used indiscriminately |
| `format ELF64`, `extrn`, `public` | Relocatable objects with direct cross-object calls | Static linking resolves symbols; no dynamic loader is required |
| `file` | Embed one immutable asset/table in its owning object | Including it in several emitters duplicates the data |

Use paths relative to the including file. FASM searches that directory, then its `INCLUDE` environment path list, then the main source directory. Do not invent a `-I` option. Hermetic builds control `INCLUDE` and the source root explicitly. FASM command-line `-d` supplies an assembly symbol; it is useful for a measured build specialization, not a runtime compatibility selector.

Assembler `if` does not prevent the preprocessor from reading an `include` or defining a macro. Use a preprocessing guard where preprocessing must be conditional. The working example uses `match` with an initially undefined sentinel and escapes nested structure braces. Keep guard names unique and do not expose them as application options.

Use `rept`/`irp` for preprocessing concrete instances and `repeat`/`while` for assembly-time numeric construction. Keep generated loops and tables bounded. FASM's multiple passes resolve forward values and instruction sizes; set a pass limit and treat non-convergence as an error. `if used` can inspect references inside an assembly unit but cannot discover uses in another object that will be linked later. It is not a whole-image dead-code mechanism.

### Separate sharing from instantiation

There are three deliberate patterns:

1. **One shared routine.** All callers of `span_sum_u32` link the same object and call the same label. A common checksum, decoder, or tree operation belongs here.
2. **One specialization per concrete representation.** `heap_timer`, `heap_audio_deadline`, `ring_input_event`, and `ring_pcm_stereo_f32` have independently named layouts and code. A macro may share their source mechanics, but element widths and comparisons disappear into the assembled instructions.
3. **A local fused kernel.** A codec or renderer can embed a short operation when eliminating intermediate stores or calls improves the measured loop. Its local implementation must preserve the relevant semantic tests. Do not split a fused multiply/accumulate loop into one call per arithmetic operation merely to increase nominal reuse.

The type is expressed by the symbol, layout, contract, and instantiation site. FASM does not prove that an arbitrary register contains a pointer to the right type. Tests, optional debug assertions, and restricted macro call forms catch mistakes; they do not create a C++-style type system. Never promise compile-time type safety that the assembler cannot enforce.

Prefer concrete 32-bit indices in bounded arenas when all references fit and index zero can encode absence. Prefer pointers when objects cross pools or arithmetic would add costly address reconstruction. Make that choice per representation, with checked capacity/overflow. A single universal pointer-sized handle can waste memory; a single universal compact handle can introduce lookups everywhere.

### Layout example and assertions

The executable proof lives in [research/fasm-sharing](../research/fasm-sharing/README.md). The core layout pattern is:

```asm
struc CursorU32 {
    .data rq 1
    .count rq 1
    .position rq 1
}
virtual at 0
    CU32 CursorU32
    CURSOR_U32_SIZE = $ - CU32
end virtual
CURSOR_U32_ALIGN = 8
assert CURSOR_U32_SIZE = 24
assert CU32.position = 16
assert CU32.position mod 8 = 0
assert CURSOR_U32_SIZE mod CURSOR_U32_ALIGN = 0
```

For a real instance, assert section-relative alignment and request at least the required section alignment. Caller-allocated instances need checked alignment and capacity at initialization. Asserting only `RECORD_SIZE = 64` after defining `RECORD_SIZE = 64` proves nothing about the field extent. Derive size from the declaration, assert the last field ends inside it, and assert array stride and embedded-record alignment. Also assert power-of-two capacities where mask arithmetic depends on them.

Packed hardware/persistent bytes and natural in-memory structures have different alignment needs. Do not turn unaligned device fields into naturally aligned native pointer objects by casting. Decode a bounded span into the concrete native representation or use explicit unaligned loads where hardware permits them and the bounds permit the access.

### Machine state and linkage

Use the existing register-oriented conventions as a starting point: documented argument/result registers, preserved RBX/RBP/R12–R15, and explicit vector/MXCSR effects. A module may use a private leaf convention inside a measured kernel. No red-zone storage may survive interrupts. Maintain stack alignment at calls, bounded stack frames, and complete enabled vector-state preservation on context switch. Every CPU requires XSAVE and XSAVEOPT, sets CR4.OSXSAVE and programs XCR0 = x87 | SSE, plus AVX when CPUID reports it; `ctx_switch` saves with `xsaveopt64` and restores with `xrstor64` into a 64-byte-aligned `T_XSAVE` image of `XSAVE_MAX` = 832 bytes at the end of the TASK record, and boot panics if CPUID.(0Dh,0).EBX exceeds that size. `cpu_caps` (`CAP_AVX2`) records whether AVX2 kernels may be selected. A new task's image has a zero XSAVE header, so its first restore loads the init state. IRQ entry saves no vector state: interrupt handlers and everything they call use integer code only, the interrupted task's vector registers stay live, and `ctx_switch` saves them with the task if the IRQ exit switches. `make irq-sse-audit` (part of `layer-audit`) walks the linked images' control flow from the IRQ roots and fails on any reachable x87/MMX/SSE/AVX instruction.

Code and immutable tables have one emitting owner. Export only required entry points; keep internal labels local. Link explicit objects into the image. If section garbage collection is introduced, separate independently removable functions/data and test all entry roots and assembly-only references. Do not assume GNU ld performs link-time optimization of assembly or merges arbitrary duplicate routines. Whole-image linking makes addresses and dependencies direct; it does not automatically inline code.

Build a declared target instruction set. Select a concrete accelerated kernel during the image build and validate its CPU requirements at boot. This permits AES-NI, CLMUL, BMI2/ADX, or wider vectors where the actual target and saved-state policy support them. It avoids a permanent dispatch layer in hot arithmetic. A rebuild for a different hardware target is a deliberate native build, not a legacy fallback. Current source: `lib/` may not assume CPU features without a check, so [lib/crypto/aes_gcm.asm](../lib/crypto/aes_gcm.asm) runs CPUID once at key expansion and records `AESK_IMPL` (AES-NI) and `AESK_CLMUL` (PCLMULQDQ) in the key context; each seal/open branches on them once per call, never per block.

### Extending shared algorithms

A caller may add a concrete specialization when key comparison, element width, summary fields, ownership, or layout differs. Put it in `lib/` when its semantics are broadly useful; keep a fused application-specific kernel local. Add a test for the new semantic behavior, record its code/data size, and compare it with the unfused shared path. If two instances ultimately have identical representations and behavior, use one routine instead of retaining duplicate object code under different names.

Do not add optional operation tables, allocator vtables, opaque `void*` containers, runtime element sizes, or “custom comparator” calls inside loops. A source macro may accept a comparator *macro* whose instructions expand at assembly time. A caller-provided memory region is ordinary ownership, not dependency injection machinery.

## Boot CPU and platform initialization

### Boot contract and ownership

Keep one PVH ELF entry path. QEMU consumes the image and hands the guest the architectural PVH entry state; the guest establishes its own stack and CPU tables. The ELF boot note names the 32-bit entry even though the ordinary system is 64-bit. PVH is selected because it is an effective QEMU loader contract, not because this OS adopts Xen services or an external application ABI. [PVH entry specification][R02]

Treat startup as a sequence of ownership transfers:

1. Enter with interrupts disabled, set DF to the required state, establish an owned bootstrap stack, and retain the boot-information pointer before repurposing its register.
2. Validate the version and lengths of the boot information. Record all loader-owned ranges, memory-map storage, modules, command bytes, firmware tables and the loaded image before exposing memory to allocation.
3. Install the guest's GDT and early exception vectors. Establish the temporary mappings needed to reach the image, stack, boot records and page-table pages.
4. Enable the required architectural state in the documented order, enter long mode, clear uninitialized storage according to the image layout, and switch to the final initial stack.
5. Normalize the memory map, create the reusable allocator, and move any boot data needed indefinitely into owned records. A later allocator must never reclaim a table that another CPU still reads.
6. Discover ACPI/platform data, initialize a reliable monotonic counter, then discover PCI and allocate interrupt vectors.
7. Start secondary CPUs only after their stacks, CPU records, GDT/TSS/IST, page tables and publication barriers are ready.
8. Establish the bootstrap execution record, scheduler and timed waits before device initialization that can suspend. Initialize each device's rings, buffers and completion paths before enabling it. Enter the native workspace once its input, display and data dependencies are ready.

Publish each boot phase with a small phase identifier and result. Early diagnostics use the serial path and a fixed buffer. Allocating a formatted diagnostic through an allocator that is still being initialized is not a valid dependency.

Check CPUID before using NX, x2APIC, XSAVE or any vector instruction above the selected baseline. Record physical/virtual address widths and XSAVE sizes. The OS may reject a mismatched declared machine; it need not contain several untested CPU personalities. The linker must keep the initial entry, early tables and transition targets reachable in the mode in which they are used. [Intel architectural requirements][R01]

### CPU records and interrupt entry

Keep a dense CPU array sized from the accepted topology. Store the architectural APIC ID as a field; do not use it as an unchecked array index. Each CPU record contains only actual local state: current execution pointer, runqueue, timer heap, interrupt/preemption nesting, vector-state configuration, emergency stack, trace cursor and online state.

Use separate known stacks for exceptional entry paths that must survive a damaged ordinary stack, particularly double fault. NMI and machine-check entry must not depend on locks or allocators used by normal work. Record whether an exception includes a hardware error code and normalize the frame in assembly before common diagnostics. Do not invent a single push/pop pattern for architecturally different frames.

Normal preemption saves all state needed to resume at the exact interrupted instruction. A voluntary switch may save a smaller ordinary-call frame, but both paths must produce a precisely specified resumable record. Eagerly preserve the enabled SIMD state when switching between contexts that can use it. A small whole-system SSE2 baseline avoids a variable-sized collection of undocumented vector states.

Separate the meanings of the two APIC actions: acknowledging an interrupt at the local APIC and clearing the condition in the device. Acknowledgement does not consume a virtqueue completion. The interrupt may arrive after another CPU already drained the queue; an empty drain is valid. All vectors allocated to devices must have installed entry stubs and a defined dispatch target before unmasking.

Current source: `irq_common` in [platform/cpu.asm](../platform/cpu.asm) saves only the general registers (no `XSAVE`; the header states the no-SSE/x87 contract that `make irq-sse-audit` enforces), aligns RSP and calls `irq_dispatch`, writes the x2APIC EOI, then calls `sched_irq_exit`, which may switch tasks through `ctx_switch`. `irq_dispatch` branches directly: the timer vector to `time_tick`, COM1 to `serial_rx_irq`, the SCI to the power-button/GPE handling that completes the lifecycle task's `WAIT`, and MSI-X vectors to `irq_device` in [runtime/irq.asm](../runtime/irq.asm). There a compare against the GPU's `PCI_CONFIG_VECTOR` selects `gpu_config_irq`, and otherwise one load from `virtio_vector_queue` (written by the virtio driver at queue setup) yields the queue state for `virtio_queue_irq`; a vector with no target is ignored. There is no handler-pointer table or registration call.

### Secondary CPU startup and shared mappings

Use the APIC INIT/SIPI mechanism for this q35 machine. Keep the startup trampoline in the required low-memory placement, with a startup record identifying the destination stack and CPU record. Give every AP a finite startup deadline and report its failure explicitly. A partially online CPU cannot join allocation or scheduling until initialization is acknowledged.

The integrated local APIC startup path uses 10 ms after INIT and 200 µs after each SIPI, measured with the monotonic clock rather than host-speed-dependent `PAUSE` loops. All APs share one one-second acknowledgement budget after the final delay. x2APIC has no delivery-status bit to poll; `MFENCE; LFENCE` orders the previously published CPU records or render work before the ICR write. Startup timing follows [Intel MP Specification 1.4, Appendix B](https://www.cs.cmu.edu/~410/doc/intel-mp.pdf), with x2APIC ordering from the [Intel SDM][R01]. On the same four-vCPU KVM profile, three interleaved runs reduced median host launch to workspace readiness (including scratch disk copy) from 2,290 ms to 632 ms.

For mapping changes, publish page-table writes before sending invalidation IPIs. Each target acknowledges the relevant invalidation generation after performing the required architectural invalidation. Retire a physical frame only after all CPUs that could have cached its mapping have acknowledged. Protect against an offline CPU rejoining with stale state by loading the accepted page tables and generation during online entry.

Keep IPIs for actual machine operations: rescheduling, TLB invalidation and controlled stop/debug. Shared-memory updates carry the data; the IPI asks the destination CPU to observe it. This does not require inter-core message queues or a service protocol.

### ACPI and q35 support

Implement the ACPI subset demanded by the selected virtual hardware. Validate table signatures, declared lengths, checksums, record lengths and address arithmetic before following pointers. Prefer the boot-provided RSDP when valid. If the selected loader leaves discovery to the platform scan, implement that exact documented discovery path once; it is a boot-environment requirement, not a second OS boot architecture.

| Data | Why this OS uses it | Lifetime |
|---|---|---|
| RSDP and XSDT/root table | Locate the platform descriptions | Copy validated locations; preserve any referenced table still needed |
| MADT | Discover CPUs, interrupt controllers and relevant interrupt overrides | Compact owned CPU/controller records |
| MCFG | Locate PCI ECAM regions and segment/bus ranges | Owned descriptors used for enumeration/configuration |
| FADT and related fixed registers | Power-button delivery, reset and selected shutdown procedure | Validated register descriptors |
| HPET table | Locate the reference counter that calibrates the TSC clock at boot | One validated counter descriptor |
| VM generation SSDT | Locate generation data and notification needed for coordinated restore | Preserve the backing memory and the narrowly required ACPI behavior |

The ACPI specification defines tables and register access semantics; it does not require this OS to implement every AML feature or physical-device policy. AML parsing must be bounded by actual object/package lengths. If VM generation or power support needs AML evaluation, implement the concrete expression/object subset emitted by the pinned QEMU firmware and validate it, rather than searching arbitrary AML bytes for a magic pattern. A changed firmware contract requires a coordinated update. [ACPI 6.6][R64]

Read/write fixed registers using their advertised address space, width and access constraints. For shutdown, the selected q35 sleep encoding must be an explicit verified platform constant or the result of the supported ACPI interpretation. Reset is a separate operation. A normal shutdown first completes the guest's storage/audio/device procedure; an emergency reset cannot make an incomplete write durable.

### Firmware configuration and startup data

Add a small first-party `fw_cfg` reader for the QEMU-specific data actually selected by the platform. The x86 selector/data ports and the optional DMA interface are different transports from virtio. Their byte-order rules also differ: parts of fw_cfg, including DMA fields, are big-endian. Do not route them through a virtqueue wrapper or assume all virtual-device structures are little-endian. [QEMU fw_cfg][R65]

Read the signature and feature information, enumerate the bounded file directory, then copy only named items needed by this image. Validate each name length and item length and cap total early allocations. The firmware file directory is boot data, not a generic guest filesystem. Use ordinary direct calls for selection/read. Serialize accesses because the selected item and read cursor belong to the device, not the caller.

Use boot/module data for immutable built-in fonts, an initial workspace and recovery resources when useful. Persistent user content belongs on the native filesystem. Loading a 100 MiB asset into both a boot module and a second heap copy is wasteful: retain a validated immutable span or transfer ownership once.

## Data structures and algorithm choices

No paper establishes a universally fastest data structure across all sizes, CPUs, lifetimes, and access patterns. The selections below fix the architecture and the relevant representation. Native measurements select concrete fanouts, block sizes, and kernel schedules. A losing implementation is replaced; it does not become another production strategy behind a selector.

Let `n` be live entries, `p` pieces, `B` node fanout, `L` key bytes, `b` processed bytes, `Q` ring capacity, `k` returned/changed entries, and `P` physical pages. Bounds exclude device latency, lock waiting, page acquisition, zeroing, and output work unless explicitly included. Fixed capacity must still be reported as a memory budget.

### Containers and indexing

| Workload | Selected structure | Time and memory | Alternatives and reason |
|---|---|---|---|
| Tiny CPU/device lists | Packed concrete arrays | O(n) scan, O(n) storage | Hash/tree metadata and pointer chasing do not help a few entries |
| Reusable small slot IDs | Hierarchical bitmap plus concrete slot array | O(log-word-base Q) search; fixed-depth operations for bounded Q; O(Q) bits | Free stack for pure pop/push; bitmap when membership and first-free queries matter |
| Queue descriptor return | Descriptor-head indexed request array plus free stack | O(1) lookup; O(d) reclaim for d descriptors; O(Q) | No hash lookup for a dense hardware ID |
| Exact map lookup | Concrete Swiss-style open-addressed table with 16-byte control groups | Expected O(1) probes, worst O(n); hash O(L); O(n) slots/control bytes | Chaining costs allocations/locality; Robin Hood shifts cost deletion work; benchmark load and tombstone policy [S02] |
| Ordered byte-prefix lookup | ART with Node4/16/48/256, path compression | O(L) traversal plus output; space follows live prefixes and node capacities | Hash cannot answer prefix/range queries; 256-way nodes everywhere waste space [S03] |
| Static dense property lookup | Generated two-level block table or deduplicated property blocks | O(1) fixed indexing; bytes determined by unique blocks | Use for Unicode classes; no runtime hash or ART needed |
| Sparse static numeric search | Sorted array with binary search; Eytzinger only if measured beneficial | O(log n), O(n); no mutable-node overhead | Eytzinger may improve larger searches but is not a blanket replacement [S04] |
| Exact cancelable deadline | Indexed binary min-heap | Peek O(1); insert/remove/cancel O(log n); O(n) | Handles cancel by stored index; no linear remove or stale-entry accumulation |
| Very numerous coarse expiries | Four-level 64-bucket timing wheel with occupancy summaries | Fixed-level insertion/cancel; expiration O(k) plus cascade work; O(n + 256) | Different precision contract from exact deadlines; never call cascades worst-case O(1) [S05] |
| Disjoint ordered mutable ranges | Concrete intrusive augmented red-black tree | Insert/remove O(log n); locate then enumerate O(log n + k); O(n) | Good for coalesced gaps, mappings, reservations; arbitrary overlapping sets do not inherit this reporting bound |
| Persistent ordered objects | Concrete CoW B+ trees | O(log_B n) page visits; copied path O(B log_B n) CPU work; O(n) plus retained roots | LSM favors write ingestion but adds compaction/read amplification; WAL complicates retained snapshots [R19] |
| Editable shared text | Persistent high-fanout piece tree over immutable chunks | Seek O(log_B p); edits copy touched paths plus bytes; O(p + retained text/nodes) | Gap buffer excels at one local cursor but moves data for distant edits and snapshots; mutable RB pieces have more pointer/ownership overhead [S07][S08] |
| Clean cache eviction | Concrete S3-FIFO policy (small, main and ghost FIFOs, 2-bit frequencies) over caller-owned slots, with hold and per-epoch pins | Lookup/insert/remove O(1) expected; eviction amortized O(1) without pins, O(n) worst case with pins; O(n) records plus a load-1/2 index | `tests/cache_policy_bench.asm`: 52,939 hits for S3-FIFO against 48,027 for published SIEVE on its 1M-access trace at capacity 1024 (+10.2%), at 174-215 against 109-126 TSC cycles per access over five runs (about 1.7x on that 95%-miss trace: the ghost queue costs extra index work per miss); no production policy registry or claim that web-cache results prove filesystem superiority [S48] |
| Event and sample transfer | Concrete bounded SPSC rings for actual one-producer/one-consumer edges | O(1) slot operation; O(Q); bulk spans amortize index publication | MPSC/MPMC semantics require another implementation, not a renamed SPSC ring |
| Parallel compute jobs | Bounded owner/thief deque with proven last-element race handling | Owner operations O(1) absent contention; steals may retry; O(Q) | Avoid one globally contended worker queue; no per-job heap allocation [S10] |
| Stable bulk ordering | Concrete mergesort for stable records; integer radix sort for large fixed keys | Merge O(n log n), O(n) scratch; radix O(w n), O(n + radix) | Introsort for in-place unordered records; insertion sort for tiny local runs; select by actual semantics |

Swiss tables supply a useful metadata/SIMD search design, not a dependency on Abseil or its C++ interfaces. ART supplies a useful prefix index, not a database runtime. Persistent text and filesystem trees share some source mechanics but retain distinct node layouts, summaries, lifetime rules, and leaf operations.

### Execution and memory

| Workload | Selection | Bound and qualification |
|---|---|---|
| Weighted interactive execution | EEVDF using a deadline-ordered augmented RB tree that tracks subtree eligibility | O(log n) updates and eligible selection; virtual-time arithmetic uses checked wide intermediates [S11] |
| Periodic audio/display work | Per-CPU EDF with CBS reservations | Heap O(log n); budget/admission accounts for interference; guest reservations cannot guarantee host physical-time service [S12] |
| Physical pages | Buddy allocator over usable extents | O(log P) metadata; contiguous power-of-two spans trade internal waste for predictable coalescing |
| Repeated records | Typed slabs with bounded per-CPU magazines | O(1) local metadata hit; refill/reclaim includes page work; bounded stranded capacity [S13] |
| Variable buffers | TLSF over explicitly committed arenas | O(1) metadata for fixed size universe; refill, locks, clearing and mapping are extra [S14] |
| Short shared lifetime | Caller bump arena with checked alignment | O(1) reserve/reset metadata; initializing/releasing contents remains real work |
| Cross-CPU freeing | Owner-local allocation with a bounded remote-return path | Batch reclaim to owner; no unbounded accumulation or allocator recursion [S15] |
| Short uncontended runtime lock | Ticket lock with bounded critical section | FIFO service; waiting cost depends on holders and CPUs |
| Contended shared allocator/cache lock | Concrete MCS lock with caller waiter node | O(1) remote synchronization references per acquisition, not O(1) elapsed time [S16] |
| Long storage/document ownership | Sleeping lock integrated with scheduler wait records | Never hold spinlocks through I/O or context suspension |

### Text and compute

| Workload | Selection | Bound and qualification |
|---|---|---|
| Exact streaming byte search | KMP over piece/chunk cursor | O(b + pattern length), O(pattern length) scratch; no flattening |
| Bounded regular expressions | Thompson/Pike NFA with deduplicated active states | O(b × states), O(states) live state; captures add explicit tag storage [S17] |
| Project content search | Trigram posting index with exact verification | Candidate intersection proportional to postings examined; verification scans candidate text; arbitrary short regex may require full scan [S18] |
| Document comparison | Myers divide-and-conquer edit script over line IDs, then changed spans | O(N*(D+1)) time, linear-space variant; budget large unrelated inputs [S19] |
| Grapheme/word boundaries | Generated property lookup and state-machine rules | O(b) scan, cached restart state; boundaries may cross chunks [S20] |
| Bidirectional text | Paragraph analysis, directional runs, shaping, visual caret map | Work proportional to processed paragraph/runs with bounded expansion; no assumption that logical and visual offsets coincide [R58][S22] |
| Native syntax analysis | Incremental lexer checkpoints and deterministic grammar/parser for native assembly | Local edits often reprocess a region; worst case O(document bytes); no universal sublinear promise [S23] |
| Resampling | Polyphase windowed-sinc FIR with precomputed coefficients | O(output frames × channels × taps), O(phases × taps + history) [S24] |
| Spectral transforms | Concrete mixed-radix FFT kernels and fixed-size MDCT/DCT kernels | FFT O(n log n), O(n) twiddles/work; direct small transforms may win [S25] |
| Compression | Zstandard storage/archive; Brotli/gzip web bodies; shared DEFLATE/zlib for PNG; concrete LZ4 | Bounded streaming progress, input/output and search; frame/table/window memory included [S51][S52][S112][S113][R93][S27] |
| Entropy coding | Canonical Huffman tables where required; separate range/ANS kernels where appropriate | Table space and normalization bounds explicit; no universal “entropy object” [S28] |

The selected structures are part of the implementation even when current arrays are small. ART, coarse expiry wheels, work stealing, persistent document snapshots, project search, mixed-radix transforms, and contended locks have concrete destinations here. Their implementation is tied to those capabilities, rather than shipping unused general frameworks.

### Concrete container contracts

The following declarations are implementation requirements, not a runtime container API. Each named family gets its own `.inc`/`.asm` and tests. Share rotations, sift mechanics, or probing source only through literal assembly specialization.

| Family | State and operations | Critical invariant |
|---|---|---|
| `heap_timer` | Caller slot array, count/capacity; record deadline, stable tie ID, heap index; insert/change/remove/min | Every swap updates both stored indices; inactive entries have an explicit nonmember state |
| `heap_cbs` | Concrete reservation references and deadline comparison | Budget/deadline arithmetic belongs to CBS, not a generic heap comparator callback |
| `ring_input_event` | Fixed event stride, power-of-two capacity, monotonic producer/consumer counters | Occupancy never exceeds capacity; publishing a slot happens after its payload |
| `ring_pcm_stereo_f32` | Concrete frame stride and bulk readable/writable spans | Counts are frames; wrap may expose two spans; no per-sample metadata |
| `map_connection` | Fixed connection key/value, control bytes, count/tombstone/capacity, caller seed | Fingerprint hit still compares the complete key; deletion cannot break a probe chain |
| `map_glyph` | Concrete font/glyph/size/render-parameter key and cache-entry reference | Key includes every parameter that changes pixels; borrowed font data remains pinned |
| `art_symbol` | Concrete node classes, key lengths, terminal value, compressed prefix, caller pools | A key can end at an internal prefix; no accidental NUL-terminated-key assumption |
| `range_vm` | Intrusive interval node, subtree maximum end, owner/allocation reference | Mapped ownership ranges are disjoint; rotations recompute augmentation |
| `range_tcp_gap` | Concrete sequence interval and payload references | Sequence wrap and overlap/coalescing policy are transport-specific |
| `range_catalog` | Packed B-tree nodes with range endpoints and subtree gap/extent summaries | Parent summaries change with split/merge; first-fit queries do not require scanning every range |
| `piece_tree` | Fixed concrete piece/child node forms and byte/newline summaries | Published payload immutable; old roots retain exact text and summaries |
| `bitset_slots` | Word array and summary levels | Tail bits beyond capacity are unavailable; zero and full words update ancestors correctly |

For hash tables, use 16-byte control groups and a 7-bit fingerprint with empty/deleted states. Start from a maximum occupied-plus-deleted load of 7/8, then benchmark a lower limit when tail latency matters more than slot density. Probe sequences must cover the whole table; duplicated control-tail bytes or split loads must not overrun the allocation. Insert reserves capacity before mutation, and every operation has a bound for detecting corrupt/full tables. A tombstone does not terminate lookup. Rebuild tombstones or resize at an owning operation boundary; account for both arrays while rehashing and publish the replacement only when complete. [S02]

Use SipHash-2-4 for hostile variable-length keys, with a seed supplied by runtime at table construction. A pure table never calls the RNG. Dense trusted integer IDs can use a concrete integer mixer where adversarial collision resistance is unnecessary. Hashing remains O(key bytes); interning can replace repeated byte comparisons with stable IDs only after the intern table has established identity. [R42]

ART expands/shrinks among four concrete node forms; Node16 can use SIMD key comparison, Node48 uses a byte-to-child-index array, and Node256 indexes directly. Check full compressed prefixes, including portions not stored inline. Store terminal-key membership explicitly. Prefix enumeration costs traversal plus returned keys and cannot promise O(1) completion for large result sets. Node pools and key bytes belong to the caller's index lifetime. [S03]

An intrusive RB tree is appropriate when records already have stable addresses and frequent ordered mutation. A packed range tree is appropriate when dense scanning and reduced pointer overhead dominate. Their shared requirement is correct augmentation after every structural update, not identical record layout. Native tests must exercise rotations, root replacement, split/merge, empty/full transitions, integer boundaries, and mutation during failed allocation.

### Disposition of existing alternatives

The former `ds_alt` research collection and its test are deleted; each family below has one destination.

| Former alternative | Destination or decision |
|---|---|
| Hierarchical bitmap | Descriptor/slot/free-ID specializations ([lib/containers/bitset_slots.asm](../lib/containers/bitset_slots.asm)), with exact capacity and tail-bit tests |
| Timing wheel | Coarse expiry ([lib/containers/timing_wheel.asm](../lib/containers/timing_wheel.asm)); exact per-CPU heaps ([lib/containers/heap_timer.asm](../lib/containers/heap_timer.asm)) for precise time |
| Ticket and MCS locks | One ticket-lock macro set, [platform/spinlock.inc](../platform/spinlock.inc) (`ticket_lock`/`ticket_unlock` and IRQ-saving variants, Mellor-Crummey & Scott 1991), serves the memory runtime's buddy/depot locks, the timer heaps, the serial console, filesystem, lifecycle, input, virtio queue state and the network runtime; MCS locks own the scheduler run queues |
| SPSC ring | [lib/containers/ring.asm](../lib/containers/ring.asm), only where producer/consumer counts match |
| ART | Symbol, candidate, and catalog prefix indexes ([lib/containers/art_u64.asm](../lib/containers/art_u64.asm)) |
| Range B-tree | Requirement: a dense native range catalog with summaries tailored to its queries |
| Stride scheduler | Deleted; per-CPU EEVDF is the only fair class |
| SIEVE | Bench only: [tests/cache_policy_bench.asm](../tests/cache_policy_bench.asm) runs published SIEVE (new objects at the head unvisited; the hand walks from the tail toward the head clearing visited bits and evicts the first unvisited object), implemented only in the bench, against the production S3-FIFO on one trace and index scheme. S3-FIFO scored 52,939 hits against 48,027 and became the single policy; the former `lib/containers/sieve_cache.asm` behaved like CLOCK (30,733 hits) and is deleted [S09] |
| Learned-score cache | Deleted: it used a fixed score `2*hits - age`, scanned all entries and had no training phase |

Actual learned indexes are a separate researched idea: prediction models can narrow search in suitable ordered datasets, but dynamic/adversarial native names, intervals, and connections still need bounded exact correctness and maintenance. They are not selected for those workloads. Large immutable numeric datasets use the bounded PGM specialization in the algorithm catalog; mutable adversarial maps retain their exact structures. [S49]

## Other reusable operations

The following catalog is part of the library implementation scope, including operations without a current application caller. Each family receives concrete `.inc` layouts, assembly kernels, independent tests, memory formulas, and representative benchmarks. Applications call selected kernels directly. A source-level family does not imply a runtime generic object, an algorithm-provider registry, or an allocation at boot.

The selection criterion is a workload's correctness contract and measured time/space frontier. Modern techniques such as PtrHash, binary fuse filters, PGM indexing, Roaring, BiWFA, and blocked numerical kernels complement algorithms whose guarantees remain valuable, including KMP, radix sorting, Fenwick trees, and Householder QR. A publication's best result on its benchmark is not a universal ranking. Implement distinct useful contracts; do not keep multiple identical production paths merely to expose a menu.

The catalog subdirectories are `lib/bits`, `lib/index`, `lib/sequence`, `lib/graph`, `lib/geometry`, `lib/numeric`, `lib/statistics`, and `lib/language`. They obey the same downward dependency rule as the existing library design. A scientific plot, catalog query, debugger, or media tool can use them without importing the application that first motivated them.

### Packed sets succinct sequences and static indexes

| Operation and concrete form | Selected mechanism and cost | Memory and correctness contract |
|---|---|---|
| `bits_u64` boolean sets | SIMD AND/OR/XOR/AND-NOT, popcount, first/next bit; O(words touched) | `ceil(universe/64)*8` bytes; clear unavailable tail bits; rank/count overflow checked |
| `rank_bits` immutable rank | Absolute counts every 4,096 bits and u16 counts every 512 bits, followed by at most eight word popcounts | Directory overhead approximately 4.6875% of bit storage before alignment; rank uses a half-open prefix |
| `select_bits` and sparse select | Select9-style indexed/broadword selection with explicit sparse long-block positions | Count its index bytes separately; long zero runs cannot fall into an unbounded scan [S109] |
| `roaring_u32` set algebra | Sorted high-16-bit containers; low parts use sorted u16 arrays, 8 KiB bitmaps, or run pairs; intersect by concrete container pair | Array/bitmap break-even is 4,096 values before headers; select runs by actual encoded bytes; O(input containers plus local set work) [S56] |
| `elias_fano_u64` monotone sequence | Split each value into packed low bits and unary-coded high bits; indexed select reconstructs positions | Approximately `n*floor(log2(U/n)) + 2n` bits plus indexes for `U>=n`; handle empty, repeated, and full-width values explicitly [S58] |
| `streamvbyte_u32` posting block | Separate control bytes from 1–4-byte integers; SIMD decode and checked differential prefix sums | About `ceil(n/4)` control bytes plus payload; include block restart/skip positions; never require an undocumented vector overread [S57] |
| `wavelet_u32` immutable sequence | Levelwise bitvectors and zero partitions; access/rank/range-count in O(log alphabet) rank steps | `n*ceil(log2 alphabet)` bits plus rank directories and level totals; optional compressed levels have separately measured costs [S59] |
| `static_hash_ptr` immutable exact map | PtrHash-style partitioned construction, compact pilots, and remap data; direct lookup followed by key verification | MPHF metadata is additional to key/value storage; hashing is O(key bytes); unknown keys must never be accepted solely by their returned slot [S61] |
| `static_hash_compact` space-focused map | ShockHash/recursive-splitting construction for build-time immutable sets | Measure construction scratch/time separately from compact resident bits; fixed seeds and full-set verification precede publication [S62] |
| `filter_fuse8` and `filter_fuse16` | Binary fuse approximate membership for immutable runs; constant number of fingerprint reads | Allocate by actual constructed table length, not an asymptotic slogan; positive results require exact lookup; rebuild on set change [S60] |
| `filter_bloom_blocked` mutable admission filter | Cache-line-blocked Bloom with concrete hash count and bit masks | Size by target false-positive rate and measured skew; deletion is unsupported; never use an approximate filter as an ownership or security authority |
| `pgm_u64` numeric predecessor | Piecewise bounded-error position models, ordered segment index, exact search in the certified interval | O(segment lookup + log candidate width); record segment/error bytes and key storage; certify rounding/duplicate-key behavior [S63] |

Roaring is selected for document/candidate sets, not for a contiguous PCM buffer. Posting builders choose a concrete immutable block representation from cardinality, range, runs, and measured decode work; the block tag is checked once per operation, never once per integer. u64 object identities are mapped to dense u32 IDs within a pinned catalog shard when that reduces space; the mapping belongs to the shard and cannot outlive it accidentally.

Use Elias–Fano for monotone offsets and navigation, Stream VByte for fast sequential gap decoding, and Roaring for repeated set algebra. A wavelet matrix serves immutable sequence rank/range queries and the FM-index; it does not replace a mutable editor tree. Their source shares checked bit packing, rank, and span primitives, while their representations remain distinct. Expose complete build/query/release operations with construction scratch included in admission.

Perfect hashes and approximate filters do not store the same fact. An MPHF gives each known key a unique position but cannot establish that an arbitrary input belongs to the set. A filter rejects most absent keys but permits false positives. Keep stored keys or collision-safe exact identity checks at the authoritative lookup. Compare binary fuse with Ribbon's more compact retrieval/filter construction when resident bits dominate; retain the selected concrete build result, not a runtime policy chooser. [S60][S98]

For PGM, certify the model's allowed integer interval against every construction key and the required predecessor semantics. Use checked wide/rational evaluation or a proved outward rounding rule; a floating-point prediction alone is not a correctness bound. Keep a scalar exact search oracle for gaps, duplicate runs, extreme u64 values, and adversarial distributions. Mutable connection keys continue using the keyed hash table; a learned numeric index is not a hash-flooding defense.

### Ordering selection range queries and column operations

| Operation | Native algorithm | Work and memory |
|---|---|---|
| Stable record ordering | Natural-run mergesort with concrete key comparison and bounded merge buffers | O(n log n) worst case; O(n) scratch upper bound; preserve equal-key order |
| Unstable parallel comparison sort | IPS4o: branchless splitter-tree classification with equality buckets, in-place block permutation through atomic per-bucket pointers, serial O(parts*buckets*block) cleanup; each level is classify and permute phases of the `lib/base/parts.inc` contract, small buckets a sequential-IS4o phase, large buckets further parallel levels | O(n log n) work with high probability; shared work is one 2 KiB buffer block per bucket per stripe (128 KiB per part) plus stripe records, part work 139 KiB; no O(n) scratch [S64] |
| Fixed integer key ordering | Stable LSD radix with fixed digit width; MSD/in-place distribution for the separate low-scratch contract | O(passes*n); histogram bytes `workers*radix*counter_size`; output scratch is `n*record_stride` for LSD |
| Exact kth/top-k | Introselect with a work cap and median-of-medians bound; bounded heap for streaming top-k | O(n) selection with the guarded algorithm; streaming O(n log k), O(k) storage; tie rules explicit |
| Sorted set intersection | SIMD merge for similar lengths, galloping search for a much shorter input | O(n+m) merge; galloping work follows searched gaps; output capacity and duplicate semantics fixed |
| Mutable prefix sums | Fenwick tree with concrete u64 or f64 accumulation | O(log n) update/prefix/rank selection, O(n) words; rank selection requires nonnegative weights and monotone prefixes; integer overflow and f64 error contracts differ [S103] |
| Dynamic range aggregate | Iterative segment tree with literal sum/min/max/interval-summary operations | O(log n) update/query; less than twice the rounded leaf capacity in summary records; no runtime reducer callback |
| Static range min/max | Block summaries plus a selected sparse table on block minima/maxima | Account `blocks*log2(blocks)` summaries; idempotent min/max permits overlapping query blocks |
| Selection and projection | Typed column spans, optional validity bitmap, SIMD predicates and compacted row IDs | O(rows*columns read); one result mask/selection vector, not materialized copies of every column |
| Group/join/aggregate | Radix-partitioned summed grouping (`partitioned_aggregate_u64`, one `hash_aggregate_u64` table per partition) and bucket-chained radix join (`hash_join_u64`) as `lib/base/parts.inc` phases: per-block histograms, (partition, part) prefix sums giving every part disjoint output ranges, scatter, per-partition aggregate or build+count, copy or emit (radix-cluster, Manegold/Boncz/Kersten VLDB 2000; parallel radix join, Balkesen et al. ICDE 2013); ordered merge join | Expected O(n + output + partitions*blocks) work; partitions (top hash bits, fan-out from the table-side count) and output order depend only on the input, never on parts or schedule; shared work: join 16(nb+np) record bytes + 12nb table bytes, aggregate 84n bytes, plus histograms; output cardinality is admitted exactly: an undersized output returns the required count before any output write |
| External sorting/index build | Sorted runs, bounded k-way loser-tree merge, sequential output | O(n log n) comparisons and merge-pass I/O; `k*input_buffer + output_buffer + heap/tree` memory |

Choose a record's field layout before selecting sort digits or SIMD lanes. Sorting eight-byte IDs through a generic sixteen-byte key/value wrapper wastes bandwidth when callers need only IDs. For large payloads, sort compact `{key,index}` records and permute once if the consumer requires physical reordering. Stable and unstable routines have separate names and tests. Floating-point ordering defines signed zero and NaN placement; it is not obtained by reusing an unsigned comparator without the required transformation.

Column operations use known predicates and aggregators emitted or selected when the query plan is constructed. Execute batches over concrete arrays to keep intermediates in cache. The X100 work motivates this locality and removal of per-row interpreter overhead; no SQL engine, foreign column format, or database protocol is introduced. [S105] An inspector can aggregate its typed trace records with these kernels, while a catalog can use the same hash/join source specialized for its own keys. Result cardinality is admitted separately: even a fast join can legitimately produce quadratic output.

### Strings dictionaries search and sequence comparison

| Operation | Concrete algorithm | Bound and representation |
|---|---|---|
| Contiguous single-pattern search | Two-Way search with a SIMD first/last-byte prefilter where useful | O(text + pattern) worst-case search, constant algorithm workspace after preprocessing; prefilter cannot alter matches [S65] |
| Chunked/streaming search | KMP over the piece cursor | O(text + pattern), O(pattern) prefix table; retains only automaton state across chunks |
| Many fixed patterns | Aho–Corasick failure automaton with compact sparse edges and bounded output lists | O(text + matches) with constant-time byte transitions; sparse edge search adds its actual lookup cost; construction storage follows total pattern bytes [S66] |
| Immutable dictionary and prefix completion | Minimal acyclic word automaton/FST with packed arcs, plus ART for mutable additions | Traversal proportional to key/arc work; enumerate only admitted candidates; build minimization and arc storage explicitly |
| Full-text static index | SA-IS construction, BWT, wavelet/rank FM-index, sampled suffix positions; `sa_u8_build` and `sa_u8_lcp` follow the `lib/base/parts.inc` contract: text-block type/histogram/LMS parts with merge prefix sums, libsais-style block induction (parts gather (bucket, suffix) targets per SA block, serial merge assigns slots in scan order, parts scatter), parallel naming; LCP by Phi/PLCP with per-text-block restart | SA-IS O(n) time/space for an integer alphabet, shared work align8(n)+8n+O(parts*(256+8192*8)) bytes, serial merge work one bucket step per induced suffix; LCP O(n + parts*max LCP) with 4n bytes; index count is pattern-length times rank cost; locating adds sampling/walk work [S67][S68] (libsais, KMP CPM 2009 Phi/PLCP cited in `suffix_array_u8.inc`) |
| Exact edit script | Myers divide-and-conquer for ordinary line/text diff | O(N*(D+1)) time bound including the D=0 scan; linear-space reconstruction; retained output script is additional |
| Affine-gap alignment | BiWFA for concrete integer scoring | O(N*(s+1)) time and O(s+1) auxiliary space, excluding input/output, under its scoring assumptions [S89] |
| Bounded approximate matching | Banded dynamic programming and word-parallel bit-vector edit distance for fixed alphabets | Band work O(length*band); reject the requested bound when exceeded; do not silently report an exact global distance |
| Normalization and case mapping | Generated decomposition/composition/property tables and explicit UTF-8 cursors | O(input plus bounded expansion/reordering work); long combining runs need admitted scratch and cancellation [R60] |
| Text line opportunities | Generated line-break state/rules plus shared grapheme and shaping maps | Opportunity detection precedes width-based wrapping; a break opportunity does not itself choose the displayed line [R59] |

An FM-index is for a published immutable corpus. Source editing continues on the persistent piece tree and searches unsaved changes directly. Publish complete index runs with their exact source-root set, merge query results with changed documents, and verify original text before presenting an exact match. Never silently normalize stored source code; a normalized/case-folded search key needs a byte-range mapping back to the original source. A source index larger than the resident budget is partitioned and page-backed, not exempted from accounting because it is “read-only.”

Dictionary construction sorts source words and minimizes an acyclic word automaton by identical terminal status and outgoing labeled targets. [S110] Compute accepted-suffix counts and arc rank increments after minimization; a lookup accumulates the word's lexicographic rank and uses it to index a separate payload/cost table. This yields a concrete dictionary FST without preventing suffix sharing merely because complete words have different payload IDs. Check rank overflow and all packed offsets. The input-method model uses a separate concrete weighted candidate DAG; it does not instantiate a general semiring interpreter. Aho–Corasick and FST transitions may share immutable symbol tables, but a mutable trie node is not disguised as a serialized FST state.

### Graphs scheduling and compiler analysis

Use typed compressed sparse row graphs for published adjacency: `offsets:u64[V+1]`, `targets:u32[E]`, and separately named concrete weight/edge-data arrays. Build mutable graphs in caller-owned edge batches, sort/deduplicate under the graph's semantics, and publish a compact snapshot. Graph traversal workspace is per operation, with bitsets or generation-stamped visitation arrays whose rollover is handled explicitly.

| Operation | Selected mechanism | Bound and important condition |
|---|---|---|
| Reachability and dependency traversal | Iterative BFS/DFS over CSR | O(V+E), O(V) work arrays; explicit stacks avoid guest-stack overflow |
| Topological order and cycle report | Kahn indegree queue plus iterative DFS witness | O(V+E); a partial order is not success for a cyclic graph |
| Strong components | Iterative Tarjan lowlink/stack algorithm | O(V+E), O(V) work; preserve DFS return-state invariants [S69] |
| Connectivity during construction | Union by size/rank with path compression | Amortized inverse-Ackermann operations; O(V) parent/rank storage; not a decremental-connectivity algorithm |
| Nonnegative shortest path | Dijkstra with concrete indexed heap; A* with a consistent heuristic for target queries | O((V+E) log V) heap work; check path-sum overflow and stale ownership |
| Monotone integer priorities | u64 radix heap for integer shortest paths/events with monotone extracted keys | At most 65 buckets; redistribution is charged to key bits, not a blanket O(1) operation claim [S70] |
| Minimum spanning forest | Kruskal using integer radix/comparison sorting and union-find | O(E log E) comparison bound plus union-find; disconnected input returns a forest |
| Flow and cut | Concrete residual-edge push–relabel with FIFO active vertices and current arcs | O(V^3) for the selected FIFO baseline; count added gap/global relabel work separately, including O(V+E) per full distance rebuild; O(V+E) storage [S70] |
| Dominators and loop analysis | Lengauer–Tarjan with balanced link/eval, then dominance-frontier/loop analysis | Dominators O((V+E)*alpha(V+E,V)) for the sophisticated variant; frontier output/analysis is additional; O(V) work arrays plus graph [S111] |
| Register allocation | SSA liveness intervals, splitting, parallel-copy resolution, concrete linear scan | Work depends on intervals/splits and register count; spill storage and move cycles are explicit [S93] |
| Incremental build invalidation | Reverse dependency CSR/adjacency, dirty closure, content-hash reuse | O(affected vertices+edges) plus hashing; rebuild published dependency snapshots atomically |

The assembler/linker does not require SSA just to encode hand-written instructions. Dominators, liveness, register allocation, and fixed-expression optimization are complete reusable compiler-analysis capabilities for the native optimizer and generated numeric kernels. They have independent small-graph oracles and execute on concrete instruction/operand records. Existing assembly stays directly inspectable; optimization may not reorder volatile I/O or introduce a memory-model assumption the source did not permit.

A graph job returns concrete ready vertices or requested residual evaluations to its caller. Shared graph code does not call into an application through visitor callbacks. For compiled media/build graphs, composition resolves operation kinds and buffer offsets once, then the worker directly invokes the known routine. Reusable prefix scans and stable compaction can build CSR and job batches without per-edge allocation.

### Geometry images and spatial queries

| Operation | Concrete design | Memory and correctness |
|---|---|---|
| Orientation/incircle tests | Fast bounded-error floating-point filter followed by adaptive expansion arithmetic | Caller work; exact sign when the filter is uncertain; controlled rounding/FMA behavior [S71] |
| 2D rectangle/point search | Packed STR R-tree over bounds; small changed-object overlay between rebuilds | O(n log n) sort/build and O(n) resident nodes; query worst case O(n+k); exact geometry/z-order still decides the hit [S72] |
| Ray and mesh search | Packed BVH, binned SAH build (Wald, IEEE RT 2007) split per `lib/base/parts.inc`: parallel root bounds, top levels as data-parallel binning and stable out-of-place partition phases, lower subtrees as independent parts; depth-first smaller-child-first layout reserved then compacted in merge; explicit traversal stack | O(n) nodes, O(n) work per level; the tree is a function of the boxes and leaf size only (bit-identical for every schedule and parts count); shared work 4n bytes plus O(parts) records; no worst-case logarithmic ray-query claim [S39] |
| Triangle intersection | Watertight edge/vertex treatment with declared numeric policy | Shared edges must not create cracks; triangle ownership/tie rules resolve double hits [S99] |
| Convex hull and planar subdivision | Sorted monotone-chain hull; Delaunay (`delaunay_i32`) by randomized incremental cavity insertion with exact i32 orientation/incircle, split per `lib/base/parts.inc`: a serial setup part (hull sort, Chew's randomized hull triangulation), parallel point location, then rounds of deterministic reservations over a prefix of the random order (smaller than the mesh): reserve (write-min of (round, rank) into each point's cavity), check (a winner holds its whole cavity and no earlier point holds a triangle of its outside ring, so winners' cavities neither overlap nor share an edge) and insert (split plus strict Lawson flips into per-point preassigned slots); location hints refreshed in parallel at every 4x mesh growth | Hull O(n log n), O(n) memory; expected O(n log n) triangulation work for a random order [inference, measured not proven]; shared work 33n + 136·min(n, 65536) bytes, no part work; points and triangle array bit-identical for every schedule and parts count; cocircular, collinear and duplicate input exact [S215][S216] |
| Distance/morphology | Separable squared-Euclidean distance transform; monotone deque min/max filters | O(pixels) per fixed dimension; line scratch plus image output; exact integer ranges or bounded float error [S73] |
| Image reduction and pyramid | Separable low-pass/resample kernels, summed-area tables, typed min/max levels | Account pyramid levels explicitly; a 2D half-resolution full pyramid approaches 4/3 of base pixels |
| Layer compositing and color | Concrete premultiplied linear-light blend/conversion kernels | Color space, transfer, alpha convention, range and rounding belong to the type/key; share conversion tables once |

Use fast predicates when their error bound proves the result and expansion arithmetic for uncertain geometry. That is one exact algorithm with a fast path, not a compatibility mechanism. Ordinary raster antialiasing remains coverage computation; it must not substitute an approximate orientation result where topology depends on the sign. Test collinear/coincident points, extreme coordinates, NaNs, empty shapes, edge-touching regions, and consistent transformations.

STR is the normal 2D canvas hit index because its queries concern rectangles and points. Keep BVH traversal and SAH as concrete 3D/ray operations in the catalog; do not assume a ray surface-area heuristic minimizes pointer-query work. A small edited-object overlay avoids rebuilding a huge immutable packed index on every drag. Bound the overlay, rebuild in a worker against a retained root, and publish only if its base and overlay reconciliation remain valid.

### Integer arithmetic and scalar floating point

| Operation | Algorithm and specialization | Memory and accuracy contract |
|---|---|---|
| Checked scalar arithmetic | u32/u64/u128 add, multiply, divide, shifts, alignment and fixed-point conversion | Explicit overflow; two-instruction operations can be header macros; no hidden error globals |
| Division by a fixed integer | Proved reciprocal multiply/shift with any required correction | Generate constants at build time; signedness, full input range, and divide-by-zero preconditions fixed [S102] |
| Variable-precision integers | Concrete little-endian u64 limbs; schoolbook, Karatsuba, Toom, and NTT/FFT multiplication size domains | Caller capacity and scratch; O(n²), O(n^log2(3)), and measured large-size domains; CRT/reconstruction exactness proved [S100] |
| Decimal conversion | Ryū-style shortest round-trip binary32/binary64 output; Eisel–Lemire-style parsing with exact correction for ambiguous cases | Shared power tables; full difficult inputs handled, including long significands, subnormals and ties; formatting grammar explicit [S92][S101] |
| Elementary functions | Range reduction and polynomial/rational kernels with declared rounded/approximate contracts | Correctly rounded f32 kernels can use RLIBM-style synthesis; f64 needs its own proof and hard-case handling [S95] |
| Sum/dot/norm | Pairwise or compensated reductions; separate reproducible binned accumulator | O(n), bounded per-worker accumulators; reproducibility and error accuracy are distinct guarantees [S79] |

Variable precision is an explicit library family for scientific tools, exact geometry support, and build-time arithmetic. It does not replace fixed-modulus cryptographic fields or add a boxed numeric runtime. Thresholds between multiplication algorithms are build-target measurements, and every threshold boundary is tested. Secret arithmetic stays in its separately audited fixed-size implementation; a faster variable-time big-integer routine is not a valid substitute.

Matrix kernels, factorizations, solvers, sketches, derivatives, optimization and exact modular algebra share these primitives. Their consolidated layouts, selection rules, complexity, error contracts and implementation gates are in [Linear algebra and related numerical algorithms](#linear-algebra-and-related-numerical-algorithms).

### Signal processing transforms and analysis

Complete real/complex FFT families for power-of-two and mixed 2/3/5 sizes. Prime/awkward sizes use explicitly selected Bluestein convolution with `m >= 2n-1` and checked padding, or Rader for suitable primes after target measurements; state the additional O(m) complex storage. Small direct DFT/DCT kernels remain useful when packing and table loads cost more than their arithmetic. Twiddle plans are immutable build products or caller-owned prepared plans for genuinely variable analysis sizes, never allocations in audio service. [S25]

Provide polyphase FIR, biquad cascades in a specified numerically stable form, short direct and long partitioned FFT convolution, autocorrelation/cross-correlation, cepstral/spectral summaries, window functions, and STFT analysis/synthesis with an explicitly verified reconstruction window. Shared kernels consume typed f32/f64 blocks and passed history. Phase-vocoder time scaling preserves phase relationships and tests transients/stereo coherence; WSOLA supplies a separate waveform-similarity contract for speech-like material, with bounded candidate search and overlap memory. Neither method is universally transparent for every signal. [S24][S87]

Envelope/min/max hierarchies, rational resampling timestamps, histogram/exposure statistics, and bounded spectral tile caches are reusable analysis data. Integer transforms used inside a codec preserve that codec's exact rounding, while scientific FFTs meet numeric error criteria. GPU compute is not presumed from the presence of a virtio display device; these kernels execute natively on the declared CPUs unless an actual selected device interface and implementation provide the required computation.

### Statistics sampling and approximate retrieval

| Operation | Selection | Bound and limits |
|---|---|---|
| Streaming moments | Welford updates and Chan-style pairwise merge for count/mean/variance/covariance | O(1) per scalar update, O(dim²) covariance state; checked counts and error tests |
| Rank quantiles | Fully mergeable KLL compactors with explicit epsilon/failure probability | Select the O((1/epsilon)*log²log(1/delta)) retained-item construction for its single-rank guarantee; an all-rank guarantee needs its corresponding probability setting [S80] |
| Relative-value quantiles | DDSketch logarithmic bins | O(log(max/min)/relative_error) bins over a bounded positive range; handle zero/negative values separately; collapsed bins change guaranteed ranges [S81] |
| Distinct-count estimate | HyperLogLog++ sparse/dense registers | O(2^p) registers, O(1) update, registerwise merge; measured estimator bias and hash width matter [S82] |
| Frequency/heavy hitters | Count-Min sketch, and a mergeable Misra-Gries summary (Agarwal et al., "Mergeable Summaries", TODS 2013) split per `lib/base/parts.inc`: per-block 2k-counter tables reduced by the (k+1)-th largest counter, merged in part order | Sketch overestimates with declared probability under its update model; Misra-Gries counts satisfy c(x) <= f(x) <= c(x) + floor((N - sum c)/(k+1)), so every key above N/(k+1) is kept; counters are not authoritative counts; output depends on input and parts, never on schedule [S107][S108] |
| Sampling without replacement | Reservoir sampling, including Vitter's skip method for long streams | O(k) retained samples; distinguish stream-scan cost from random-selection work; unbiasedness tested [S84] |
| Reproducible parallel random input | Philox counter-based noncryptographic generation | Constant state per stream/counter block; partition counter domains by job/sample, no global lock [S83] |
| Weighted sampling | Alias tables for static distributions; Fenwick prefix selection for mutable weights | Static O(n) build, O(1) sample, O(n) storage; mutable O(log n); zero/negative/non-finite weights checked |
| Exact vector similarity | SIMD f32 dot/L2 and packed Hamming distance | O(n*dimensions); exact baseline with a declared numeric error rule |
| Approximate vector search | HNSW bounded neighbor graph; IVF with residual product quantization (IVFADC) for smaller resident codes, built and batch-searched as deterministic parts | Recall/latency/bytes are measured together; no universal logarithmic query guarantee [S85][S86] |

The statistics APIs state whether their error is in rank, value, cardinality, or frequency. KLL and DDSketch cannot be exchanged merely because both return a percentile. The KLL paper's smaller O((1/epsilon)*log log(1/delta)) construction does not preserve its full mergeability guarantee; do not attach that bound to the selected mergeable implementation. A fixed DDSketch bin cap that collapses extremes cannot retain an unrestricted relative-error promise. Exact admission, storage allocation, deadlines, and corruption checks never depend on approximate estimates.

For a concrete vector catalog, account HNSW's stored vectors (`4*n*d` bytes for f32), every neighbor edge, levels, and each concurrent search's workspace (visited marks and its ef-entry beam). Under a tighter memory contract, split a vector into `m` product-quantized subspaces: 8-bit codes use `m` bytes per vector plus identity/list metadata; codebooks and per-query distance tables are additional. Query candidate/rerank counts are capped, and exact vectors are read only for the admitted shortlist. Train codebooks on a representative training partition, evaluate recall/distortion on separate held-out data, and publish the codebooks with their immutable index. This is a native approximate search capability for image/asset/scientific records, not a dependency on a foreign inference runtime.

HNSW (implemented: `lib/index/hnsw_f32.asm` + `.inc`, test `tests/hnsw_test.c`, target `hnsw-test`). The caller-owned index record (`HNSW_SIZE`) names the f32 vectors, `u8` levels, `u32` link rows (`n*7*m0`) and their counts; after the build it is immutable and any number of searches read it concurrently. All per-search state lives in a caller-owned search workspace: `u16` visited generations per id (hnswlib's VisitedList scheme, cleared when a part starts or the generation wraps) and a sorted `ef`-key beam with expanded flags (DiskANN GreedySearch form), equivalent to the paper's candidate/result heaps but bounded by `ef` instead of the visited set; workspace bytes `16 + 8*ef + 2*n`. Keys are (squared distance bits, id), so every tie breaks by id. Both operations follow `lib/base/parts.inc` with one workspace as the part work. `hnsw_search_batch_plan/part/merge` splits queries into blocks; each query writes its own output slots and count, so results are bit-identical for every split and schedule. `hnsw_build_plan/part/merge` is ParlayANN's prefix-doubling batch insertion [S207]: batches `[s, min(2s, s+n/50, n))` starting from point 0 alone; an insert phase (parts = batch blocks) runs each point's sequential HNSW insertion search against the graph frozen at batch start and writes only that point's rows; a link phase (parts = id ranges of existing nodes) scans the batch rows in id/layer order and applies each reverse edge to the target it owns — append, or re-select a full row by the heuristic — replacing the paper's semisort by target with an O(parts*batch edges) scan and no shared memory; merge advances the entry point (lowest id of the highest level). Neighbor selection is the paper's SELECT-NEIGHBORS-HEURISTIC with hnswlib's occlusion test [S85][S208]; nearest-cap selection plateaued at 0.65 recall@10 on a 24-cluster corpus where the heuristic reaches 1.0. Batch boundaries depend only on `n`, so the graph is a function of the vectors and parameters alone: identical for every `parts` and schedule (verified bit-for-bit against an independent sequential C model with the paper's heap-based SEARCH-LAYER, serial/permuted/threads W=1..8). Measured on the loaded development host (n=20000, d=32, m=12, m0=24, efConstruction=64, 24 clusters): build 3.69 s with one thread vs 1.16 s with eight (×3.2), 2000-query batch 0.29 s vs 0.068 s (×4.2), recall@10 0.996 at ef=64; prefix doubling costs about 2 points of recall@10 against the sequential insertion order at equal ef (0.957 vs 0.975 at ef=40, 0.966 vs 0.984 at ef=80, n=20000).

IVF-PQ (implemented: `lib/index/ivf_pq_f32.asm` + `.inc`, test `tests/ivf_pq_test.c`, target `ivf-pq-test`). The caller-owned index record (`IVFPQ_SIZE`) names the retained f32 vectors, `nlist` coarse centroids, the `m*256` codebooks of the residual `x - c(x)`, the `n*m` code bytes stored in inverted-list order and the CSR offsets/vector ids; it is immutable after the build and shared read-only by concurrent searches. Build and search follow `lib/base/parts.inc`. `ivf_pq_build_plan/part/merge` runs a range phase, `iters` coarse Lloyd phases, an assignment phase (coarse list per vector, per-part list histograms), `iters` codebook Lloyd phases (all subspaces at once) and an encode phase that scatters ids and codes to list positions through per-part cursors from the (list, part)-ordered prefix sums; every phase splits contiguous point blocks. Shared work is `4n` + `4*parts*nlist` + `parts*max(8*nlist*d + 4*nlist, 2048*d + 1024*m)` bytes (assignment, histograms, per-part k-means partial sums); part work is one `4d` residual. `ivf_pq_search_batch_plan/part/merge` splits queries into blocks; part work is the per-query search workspace (query residual, `m*256` distance table rebuilt per probed list, probe/candidate/rerank heaps). The optional shortlist reranks that many approximate candidates by exact L2. Determinism follows the ParlayANN principle (Manohar et al., PPoPP 2024): k-means sums pre-round each coordinate to a fixed-point grid chosen from the largest training magnitude and add in i64 (reproducible summation by pre-rounding [S79]), so the trained centroids, codebooks, codes and lists are bit-identical for every part count and schedule; lists hold ids in ascending order (stable counting sort); results are the k smallest (distance, id) pairs. Verified: the fixture's known exact top-5 through full-probe rerank, approximate recall at least the previous 24/40, a double-precision Lloyd reference for the coarse centroids, nearest-list/nearest-codeword properties of every entry, distances recomputed from the codebooks, bit-identical indexes and results across serial, permuted and W=1..8 threaded runs and part counts 1-16, and errors (arguments, non-finite inputs, residual overflow). Measured on the loaded development host (load average 77-101) with n=12000, d=32, nlist=64, m=8: recall@10 0.616 from PQ distances with nprobe=8 and 0.983 after a 100-candidate rerank; one 8-part build 1.0 s at W=1 and 0.35 s at W=8, 400 queries 0.09-0.19 s at W=1 and 0.04-0.05 s at W=8. Distances use the SSE `vec_f32_l2sq`; there is no AVX2/FMA path.

### SIMD byte processing and structured data

These operations work on concrete byte/word spans and passed cursors. Bulk classification, parsing and extraction share their safe-load/tail machinery; an application does not acquire a separate string runtime to use them. A fixed grammar or payload type is selected at assembly time. A streaming parser returns tokens or completed concrete records to composition rather than invoking application callbacks.

| Operation | Selected algorithm and bound | Memory and correctness contract |
|---|---|---|
| UTF-8 validation | SIMD lookup/classification and continuation masks; O(bytes) | Carry the incomplete prefix and cross-vector constraints between spans; reject overlongs, surrogates and out-of-range scalars; scalar error localization uses the same validity rules [S125] |
| Structural byte scanning | simdjson-style classification, escaped-quote masks and prefix parity | O(bytes); emit offsets in bounded batches, with quote/backslash state crossing each batch; never assume every quote toggles string state [S124] |
| JSON document ingestion | Structural scan followed by validating grammar, numeric and string decoding | O(input plus materialized output); nesting stack and token batches are admitted; a structural scan alone is not a validating parser [S124] |
| Base64 and hexadecimal | SIMD classification/shuffle with checked scalar tails | Base64 output bound `4*ceil(n/3)`; decode validates alphabet, padding and final unused bits under its concrete grammar; no automatic whitespace repair [S126] |
| Prefix sums and compaction | Per-block scans, scan of block totals, offset adjustment; typed stable compaction | O(n) work, O(log n) ideal tree span; sequential block work and worker count still matter; count output plus O(blocks) totals [S144] |
| Batched ordered lookup | Eytzinger layout for immutable scalar keys, with bounded prefetch; sorted-array search for small tables | O(log n) comparisons, O(n) key storage; measure cache-line traffic and extra layout bytes; a prefetch address is still range-checked [S04] |

The selected JSON representation is a cursor and bounded token batch by default. A fully materialized tape is an explicit output allocation, not unavoidable parser scratch. A whole-document u32 structural index can approach four times the input byte count on punctuation-dense data. Use concrete u16 offsets inside 64 KiB source windows: at most 65,536 entries consume 128 KiB, with a u32 count and a separate end-of-window value. Track the global byte position separately in u64; cross-window tokens retain explicit continuation state. At 16 bytes per nesting frame, a 256-frame initial parser stack costs 4 KiB; exceeding the admitted depth is an explicit limit result. Retained strings pin input spans or copy into a named destination arena.

JSON duplicate-name handling, exact versus rounded numeric conversion, decoded-string ownership and invalid-scalar behavior are fixed consumer contracts. Native configuration continues to use its own typed records. Parsing a web JSON body does not make JSON the system's storage schema. A partial token or escape at the end of a service span is continuation state, while the same partial token at the declared body end is an error.

For parallel scans and partitioning, give each worker disjoint output offsets before publication. Histogram updates use per-worker counters followed by a bounded reduction; sharing one hot cache line can erase vectorization gains. One predicate pass can produce both a mask and compacted row identifiers. Do not allocate or dispatch a generic function for every selected element.

### Constraints matching and expression optimization

| Operation | Concrete mechanism | Bounds and acceptance |
|---|---|---|
| Maximum bipartite matching | Hopcroft-Karp layered BFS and blocking augmenting paths over typed CSR | O((V+E)*sqrt(V)) work, O(V+E) storage; return and independently verify a matching and corresponding cover/witness [S136] |
| Boolean satisfiability | CDCL with two watched literals, implication reasons, first-UIP learning, activity ordering, phase saving and bounded restart/reduction schedules | No polynomial runtime promise; resource exhaustion returns unknown with resumable state, never UNSAT [S133][S134] |
| Incremental Boolean queries | Retained clause database plus explicit assumption literals and result ownership | Learned facts must remain valid under the declared assumption lifetime; tests interleave independent solver contexts and contradictory assumptions [S134] |
| Algebraic expression optimization | Hash-consed e-nodes, union-find e-classes, batched congruence rebuilding and cost extraction | Node growth and rewrite matches can be enormous; explicit arena/iteration bounds, checked equality rules and a valid extracted expression [S135] |

The SAT representation uses u32 literal identities, an offset-addressed clause arena and two concrete watch records per ordinary clause. With `L` stored literals, `C` clauses, 16-byte clause headers and 8-byte watch records, the initial accounting is `4L + 16C + 16C` bytes, before alignment/slack, variable state, trail, reasons, ordering heap and learned-clause retention. Every live reason keeps its clause alive. Clause compaction remaps all live offsets under the solver's ownership; it cannot silently invalidate a trail entry. Record independent satisfiability witnesses and check UNSAT derivations with a separate checker for release workloads; exhaustive small formulas are the test oracle.

Use the solver for explicit finite constraints in native analysis and tooling. It does not replace deterministic device ownership or decide whether memory can be safely freed. Restarts and clause reduction each have accounted work and correctness conditions. A failed allocation is a capacity result. The implementation includes a complete incremental solver and its checker, rather than an API that returns an unverified Boolean answer.

Each learned clause carries checkable reverse-unit-propagation hints. The independent checker negates that clause, validates the indicated unit implications against retained clauses and accepts the addition only after deriving a conflict. Query assumptions are explicit proof inputs; UNSAT requires a checked final empty clause. Clause identities and deletion/lifetime rules are checked, and the proof can stream in bounded batches. Its work follows the validated hinted literal visits, with active clauses, assignments and proof buffers accounted. LRAT research motivates the hint-based check; the native proof records do not require an external proof-file ABI or a runtime theorem-prover dependency. [S145]

The e-graph operates on a fixed, typed native expression language. For binary nodes, a 16-byte record can hold u16 operator/type tags, two u32 child-class identifiers and a u32 owning-class identifier. Count hash-table capacity, parent-use lists, class data, analysis facts and rewrite queues separately; compact nodes do not establish a small total graph. Rewrite kernels are compiled, with preconditions for integer overflow, floating-point rounding, aliasing and effects. Volatile operations and device I/O are not ordinary algebraic terms. Extract the lowest admitted cost among represented valid alternatives; a bounded run cannot claim a globally optimal program. [S135]

### Polygon arrangements and exact constructed geometry

Add complete polygon union, intersection, difference and containment over explicitly oriented rings and holes. Select regularized area semantics: a boundary-only touch can have an empty area result while a separate contact query still reports the touch. These are different answers to different geometric questions. The native library owns its ring/half-edge arrays and exact coordinate construction; CGAL's documented algorithms and predicates are research oracles, not a C++ dependency. [S137]

Use a plane sweep with an ordered event queue and active-edge ordering to construct intersections and a planar arrangement, then classify faces for the selected operation. The O((n+k) log n) sweep bound describes the ordinary event model with `k` reported intersections; exact-number arithmetic, collinear overlaps, repeated endpoints and output subdivision are additional work that must be measured and bounded. Bundle equal-position events and define endpoint/intersection order before changing the active set. Exact predicate signs alone are insufficient if an inaccurately constructed intersection later changes topology.

Store constructed rational coordinates or an equivalent certified exact representation until the consumer requests a rounded raster/display result. The rounded geometry is derived output. Count coordinate limb growth, event records, half-edges, faces and result rings; `k` can be quadratic. A caller can cancel before exhausting its arena and receive a precise incomplete result. Tests cover coincident edges, nested holes, zero-area contours, multiple segments meeting at one point, adversarial near intersections and invariance under input permutation. Rasterization consumes the resulting geometry through the shared path/image pipeline.

### Matrix sketches derivatives and quantized kernels

These required catalog families are specified together in the numerical chapter: [randomized decomposition and Frequent Directions](#randomized-decompositions-embeddings-and-kernel-factors), [derivatives and checkpointing](#derivatives-optimization-and-inverse-problems), and [quantized products and tensor contractions](#tensor-contractions-quantized-algebra-and-streaming-attention). Their common matrix kernels, work records, precision rules and admission policy have one owner. No sketch, derivative engine or quantized application introduces a parallel matrix runtime.

### External memory similarity search and modern quantization

Include a disk-backed graph search derived from DiskANN/Vamana alongside the resident HNSW and IVF/PQ contracts. Build a bounded-degree graph with robust pruning; store immutable adjacency/vector pages and retain only admitted routing data and quantized codes in RAM. Querying uses a bounded best-first beam, a visited structure and batched asynchronous page requests. The pure search returns exact page identities it needs; runtime fetches them through the ordinary storage cache and resumes the search. The library does not import the block driver. [S127]

Vamana (implemented: `lib/index/vamana_f32.asm` + `.inc`, tests `tests/vamana_f32_test.c` and `tests/vamana_paged_test.c`, targets `vamana-f32-test` and `vamana-paged-test`). The index is a caller-owned context whose graph view (vectors, `u32` rows `[count][R ids]`, start point) is immutable after the build; resident and paged graphs have the same bytes, a page being `page_rows` consecutive rows. All per-search state lives in a caller-owned workspace of `align8(40 + 8*L + n)` bytes: `u8` visited marks with a 127-search generation (cleared at workspace init and on wrap) holding seen/expanded per id, and DiskANN's sorted `L`-key GreedySearch beam (keys are squared-distance bits and id, so ties break by id). Batched search (`vamana_search_batch_plan/part/merge`, query blocks, one workspace per part) and the page-resumable search (`vamana_paged_begin/step/results`, which returns the page it needs and resumes) run the same beam code and return identical results. `vamana_build_plan/part/merge` follows ParlayANN's prefix-doubling batch insertion [S207] on DiskANN's two passes (alpha 1, then alpha): a one-part PREP phase rejects non-finite vectors, takes the vector nearest the f64 centroid as start point and draws a seeded Fisher-Yates insertion order; batches `[lo, lo + min(lo+1, n/50))` then run a SEARCH phase (batch blocks: GreedySearch on the graph frozen at batch start, robust prune of beam plus current row into a shared slot) and a LINK phase (id ranges: commit owned new rows, heapsort the reverse edges the serial merge counting-sorted into the range, append or robust-prune each target). Robust pruning occludes `c` when `alpha*D(s,c) <= D(p,c)` on squared distances as in the DiskANN and ParlayANN codes; candidates are the final beam plus the current row rather than the unbounded expanded set. The graph and start point are a function of the vectors, `R`, `L`, `alpha` and two fixed constants: identical for every `parts` value and schedule, verified bit-for-bit against an independent C model of the build and search under serial/permuted/threads W=1..8. Measured on the loaded development host (load average ~90; n=5000, d=32, R=24, L=48, 32 parts): build 3.40 s with one thread vs 1.40 s with eight (×2.4), 400-query batch at ef=64 0.036 s vs 0.008 s, recall@10 0.97; at n=160, d=24, R=16, L=40 recall@10 is 200/200 against 194/200 for the replaced sequential build, whose prune test was inverted (it pruned more as alpha grew).

For `N` vertices and maximum degree `R`, u32 neighbor IDs alone need at most `4*N*R` bytes before offsets, alignment, vectors and metadata. At `N=1,000,000` and `R=64`, that is 256 MB; it is not a resident index on the reference machine merely because the graph has compact IDs. Quantized codes, entry points and the active beam have separate ceilings. Construction can use partitioned runs and bounded merge/prune jobs, but build time and scratch must be measured independently of query residency. Immutable publication keeps query roots consistent while a replacement index is built.

Add RaBitQ's one-bit randomized quantization and the researched multi-bit extension as concrete native index formats. The payload needs approximately `ceil(d*b/8)` bytes per vector for d dimensions and b bits, plus norm/estimator factors, identity, block alignment and any inverted-list metadata. Use the specified distance estimator and normalization; plain Hamming distance is not a substitute. Store a reproducible orthogonal transform once per shard and account its O(d²) coefficients when using the dense construction. Do not transfer the dense-random-rotation error theorem to a faster unproved transform. [S128][S129]

Report estimator confidence under its assumptions and adjust the failure budget for all comparisons claimed by a query. A fixed-pair probability bound is not automatically valid for queries chosen adaptively from the quantized index. ANN recall is still an end-to-end measurement involving routing, pruning, quantization and reranking. Queries return candidates and their quality contract, not an exact-neighbor assertion from an approximate distance. Retain original vectors in immutable storage for exact shortlist reranking. Compare PQ, RaBitQ and resident/disk graph layouts on the actual native dimension, corpus and memory envelope; each compiled layout serves a concrete contract rather than becoming a runtime plugin choice.

### Parallel tree hashing and erasure coding

Include a complete BLAKE3 family for local parallel content analysis and build identities. Its tree uses 1,024-byte chunks and separate root/chunk/parent domain semantics; an intermediate chaining value is not the final digest. Sequential hashing needs a logarithmic stack of 32-byte chaining values plus fixed chunk state; parallel hashing adds bounded worker chunks and completed subtrees. Keyed and key-derivation entry points have distinct concrete contexts and domain rules. Source identities must encode field boundaries unambiguously. SHA-256 remains the chosen native backup identity and channel-transcript primitive; do not calculate both hashes on every object without an actual consumer. [S140]

Provide systematic Reed-Solomon erasure coding over GF(256), with a verified Cauchy parity matrix and concrete vector multiply/XOR kernels. Choose distinct field elements for matrix construction, assert the finite-field polynomial and invertibility properties, and precompute immutable nibble multiplication tables where the selected ISA benefits. With k data and m parity shards of L bytes, parity work is O(k*m*L); recovery includes O(k³) coefficient inversion and O(r*k*L) work for r recovered shards. The storage overhead is `m/k`, not free repair. [S138][S139]

The included 8-data/2-parity specialization uses 64 KiB shards: 512 KiB of data plus 128 KiB parity per stripe. Encoding streams one data shard into two parity accumulators, requiring 192 KiB of shard buffers rather than retaining all ten shards. The repair path uses the same bounded accumulation idea after coefficient inversion. Matrix/table storage, I/O pins and immutable stripe descriptors are additional. Exhaustively test all 45 choices of eight surviving shards out of ten, plus missing, repeated and corrupt shard identities.

The caller's immutable stripe descriptor records source identities, exact unpadded lengths, coding matrix identity and per-shard integrity information. Verify available shards before treating them as valid equations, then verify reconstructed data before publication. Erasure recovery requires enough independently stored valid shards; a checksum alone supplies no lost bytes, and parity on one failed medium does not create another failure domain. Coding operates on already encoded immutable payload bytes when used by backup tools, so it does not create a second compression or storage-encryption path.

### Catalog implementation and acceptance

Each family has a named concrete payload and caller-owned build/query work; there is no universal `AlgorithmContext`. Build artifacts such as Unicode tables, perfect hashes, transform coefficients, dictionary automata, and quantizer codebooks have one immutable owner and a verified identity. Sharing an input span does not imply sharing mutable cursors or accumulators.

Compile every catalog module in independent test targets. Link the concrete specializations needed by the normal image and its native tools; unused source capabilities do not need dormant state, constructors, or forced execution during boot. Keep object granularity small enough to account for unused machine code explicitly. A whole-image build remains the only application deployment mechanism.

Tests compare against deliberately simple references: sorted vectors for sets/maps, exhaustive strings for matching, dense small matrices and high-precision arithmetic for numerics, enumerated paths/cuts for small graphs, exact rational predicates for geometry, and exact distributions/counts for sketches. Cover maximum capacities, adversarial collisions, duplicate keys, NaNs, failed construction, input mutation, two independent workspaces, and retained snapshots. Measure construction peak memory and published resident bytes separately; a tiny immutable index can still require a large build workspace. Acceptance includes an error/quality contract, not just a cycle count.

## Linear algebra and related numerical algorithms

This chapter expands the reusable catalog into a complete native numerical subsystem. Every family below is part of the normal design, including operations without a current application caller. The scope includes real and complex dense algebra, sparse algebra, matrix-free computation, structured operators, randomized methods, tensors, differentiation, optimization, and exact finite-field computation. It does not introduce an external BLAS/LAPACK ABI, a numerical interpreter, a GPU compute service, or a second allocator.

`cpu_load` in [platform/cpu.asm](../platform/cpu.asm) establishes SSE2 and MXCSR; an accelerated numerical image must establish and preserve any additional vector state before using it. `lib/numeric/` holds over one hundred concrete kernels and solvers; a family named below that has no module there is a requirement, not an existing solver. The 2026 numerical literature provides a useful wider map, but algorithm selection here follows actual matrix access, numerical guarantees, and guest resource limits. [S148]

### Numerical selection and the research frontier

There is no single best linear algebra algorithm independent of the problem. Select the semantic operation first: solve a system, estimate a subspace, compute eigenpairs, apply a matrix function, differentiate a model, or produce an exact algebraic certificate. Then select by structure, data access, conditioning, requested error, number of repeated queries, and admitted memory. A newer algorithm earns a place through a stronger guarantee or a measured improvement for that domain.

| Research result | Decision for this system | Qualification that remains part of the contract |
|---|---|---|
| SPIR and FOSSILS, 2024 preprint with revised 2025 analysis | Include stable randomized overdetermined least-squares methods; SPIR is the main sketch-and-refine contract | Numerical full rank, sketch quality, inner-solver accuracy and rounding assumptions must hold; certify the returned answer [S153] |
| MAGNUS, 2025 | Include chunked sparse multiplication for rows whose intermediate products overflow useful cache capacity | Count histogram, reorder and intermediate storage; CPU paper speedups are not guest measurements [S159] |
| Accelerated RPCholesky, 2025 journal publication | Use block proposals and rejection sampling for PSD kernel approximation with entry/submatrix access | Preserve the intended pivot distribution; a block greedy approximation is a different algorithm [S194] |
| RPCholesky analysis, August 2026 preprint | Record the stronger rank/error analysis and separate expectation from high-probability guarantees | An expected trace-error bound does not certify an individual run or a spectral relative error [S195] |
| CQRRTO, October 2026 preprint | Include preconditioned matrix-free Q-less QR when repeated operator use justifies preparing R | Operator application error and transpose consistency enter the theorem; Q-less storage does not eliminate operator work [S151] |
| Mixed-precision randomized Cholesky QR, June 2026 preprint | Include a concrete lower-precision sketch/high-precision factorization specialization | Its H100 timings and precision thresholds do not transfer to SSE2; verify dimension-dependent bounds and native crossover [S152] |
| Randomized block Gram–Schmidt and randomized reorthogonalization, 2025 publications | Include sketched orthogonalization for large block Krylov jobs | Sketch conditioning, retained full vectors, reorthogonalization and true residuals remain explicit [S197][S198] |
| Alternative-basis fast multiplication, 2026 journal publication | Include bounded-depth subcubic multiplication for admitted large dense products | Basis transforms, temporary arrays and normwise error are charged; classical componentwise accuracy is a different contract [S157] |

Published algorithms, repository implementations, and guest benchmark results are distinct evidence. New preprints above are identified as such. Their native implementations must satisfy the same independent verification gate as established methods before their advertised guarantee becomes a callable contract. These are current implementation requirements, not a deferred capability list.

| Matrix and requested result | Normal algorithm family | Important reason |
|---|---|---|
| Tiny fixed-shape transform or batch | Unrolled/register-blocked product, specialized small factorization | Packing and task creation can cost more than arithmetic |
| General dense product | Packed GEMM; bounded-depth fast multiplication in a separately validated size/error domain | Reuse the same packing and leaf microkernels |
| Dense SPD solve | Cholesky and triangular solves | Exploit definiteness; reject a failed positive pivot |
| Dense symmetric indefinite solve | Pivoted LDLᵀ with 1×1/2×2 pivots; Aasen for the measured large-matrix domain | Preserve symmetry without pretending the matrix is SPD |
| Dense general solve | Equilibrated partial-pivot LU with growth and residual checks | Reuse factors for multiple right-hand sides; no implicit inverse |
| Tall full-rank least squares | Householder/TSQR; stable sketch-and-refine for sufficiently tall inputs | Avoid an unqualified normal-equations solve |
| Rank-deficient least squares or pseudoinverse action | Rank-revealing QR/complete orthogonal decomposition or SVD | Define the rank cutoff and minimum-norm requirement |
| Sparse repeated solves with affordable fill | Symbolic analysis plus supernodal/multifrontal factorization | Amortize symbolic work and exploit dense updates |
| Large sparse or operator-only solve | Structure-appropriate preconditioned Krylov method | Bound retained vectors and evaluate original residuals |
| Few eigenpairs or singular triplets | Restarted/block Krylov, LOBPCG, or Golub–Kahan methods | Avoid computing a full dense decomposition |
| Approximate kernel/covariance structure | Randomized SVD, Nyström, RPCholesky, or Frequent Directions | Access model and approximation metric decide the method |
| Toeplitz, banded, separable, hierarchical or tensor structure | The corresponding concrete representation and structured algorithm | Avoid materializing a larger dense matrix |

### Numeric contracts and error evidence

Use separate concrete f32, f64, complex-f32 and complex-f64 entry points. Complex elements occupy 8 or 16 bytes respectively; transpose and conjugate-transpose are different operations. Formulas below use real data unless stated otherwise; complex specializations state their corresponding adjoint and inner-product conventions explicitly. Vector dimensions, strides and leading dimensions are checked values. Matrix extent calculations use checked arithmetic before pointer formation. The full touched span, permitted overlap, triangular half, diagonal convention and destructive-input policy are stated by each operation.

Set round-to-nearest ties-to-even for these contracts; preserve the caller's declared floating-point state at the agreed call boundary. Gradual underflow is required for algorithms whose error analysis assumes it. A separately named approximate kernel can use a different denormal policy only with a documented error domain. Record whether FMA contraction and reduction order are fixed. NaNs, infinities, overflow and invalid scaling produce specified outcomes; they are not successful convergence. Scaled sum-of-squares avoids overflow in a norm even when the final norm is representable.

Each solve reports the original-system residual, a stated backward-error measure, an available condition estimate, iteration/refinement counts, numerical-rank evidence, and a reason for termination. For a square system, use a normwise measure such as

```text
r = b - A*x
eta = norm(r) / (norm(A)*norm(x) + norm(b))
```

A zero denominator with a zero numerator is exact satisfaction; a nonzero numerator is failure. A componentwise check additionally examines each `abs(r_i)/(abs(A)*abs(x)+abs(b))_i`, with safe scaling and zero-denominator rules. Compute these against retained or reread original data, not the overwritten factor. An estimate of `norm(A)` must be identified as an estimate; it cannot turn a heuristic residual into a rigorous bound. Error-bounded accumulation is required when reporting a certified upper bound.

Least-squares residuals can be large at the optimum. Check stationarity through `Aᵀr`, use a justified least-squares backward-error estimator, and preserve the requested rank/minimum-norm semantics. Small backward error alone does not promise small forward error for an ill-conditioned problem. A truncated or regularized solution solves an explicitly changed problem. Never silently change the rank cutoff, damping or regularization to make a convergence flag pass.

Keep three numerical result contracts distinct: ordinary error-controlled floating point; reproducible floating point using a fixed reduction schedule or the catalog's binned accumulator; and exact algebra over integers/finite fields. Reproducibility does not prove accuracy. Higher-accuracy f64 reductions may use compensated, double-double or exact-accumulator work where justified, without making an extended-precision boxed runtime the default.

### Matrix representations and reusable work records

The matrix representation carries data facts; it does not carry an algorithm vtable. The following are separately named layouts, instantiated with fixed element/index widths. In this table, s is bytes per stored scalar. Representation conversion is an explicit operation with its own capacity and error contract.

| Representation | Resident payload before headers/alignment | Native use and restriction |
|---|---|---|
| Dense strided matrix | Touched extent of the backing span, not merely `m*n*s` when padded | Nonowning view plus retained owner; rectangular subviews preserve leading dimension |
| Packed GEMM panels | `s*(mc*kc + kc*nc)` per independent packing domain | Layout matches a concrete microkernel; reuse according to actual liveness |
| Compact Householder QR | `s*m*n` overwritten matrix plus O(n) reflector scalars | Apply Q/Qᵀ without constructing the full `m*m` orthogonal matrix |
| Triangular or band storage | Triangle `s*n*(n+1)/2`; band O(s*n*(w+1)) for half-bandwidth w | Use panel-friendly storage when packed indexing would defeat vector access; LU pivot fill expands a band |
| Canonical CSR with u32 indices/offsets | `(s+4)*nnz + 4*(m+1)` | Strictly increasing column IDs per row; one owned value per coordinate |
| Canonical CSC with u32 indices/offsets | `(s+4)*nnz + 4*(n+1)` | Column-oriented operations; a logical transpose view is distinguished from a new reordered copy |
| BSR with p×q blocks | `blocks*(s*p*q+4) + row_offsets` | Useful when block occupancy amortizes stored zeros and block work |
| SELL-C-σ | `(s+4)*sum_chunks(C*max_row_length) + chunk_offsets + permutations` | Local row-length sorting reduces padding; exact permutation/inverse ownership [S158] |
| Hypersparse row/column index | O(nonempty_rows + nnz) indices rather than O(all_rows + nnz) | Explicit nonempty-row IDs and offsets for huge empty coordinate domains |
| Sparse accumulator | Dense values, generation stamps and touched IDs, or a bounded hash/merge structure | Scratch is per active worker; clearing and ordering costs are visible |
| Elimination tree and supernode panels | Parent/postorder arrays, column counts, row maps and numeric panels | Symbolic and numeric versions have separate identity and lifetime |
| Krylov basis | `s*N*(j+1)` for j retained Arnoldi steps, plus projected problem | Flexible preconditioning also retains j preconditioned vectors |
| Low-rank factors | `s*(m+n)*r`, or `s*N*r` for a PSD factor | Includes basis, normalization and any coefficient matrix; rank growth is charged |
| Hierarchical block tree | Node arrays, ranges, dense leaves, low-rank factors and nested transfers | Store node IDs/ranges in compact arrays; count every rank and dense near-field leaf |
| Tensor train | `s*sum_i(r_(i-1)*n_i*r_i)` | Boundary ranks are one; no assumption that useful internal ranks stay small |

Canonical sparse assembly uses COO tuples, deterministic sort, and explicit duplicate reduction. Distinguish a structural zero from an absent entry where masks or graph semantics need that distinction. Dropping a small value is an approximate transformation with a stated tolerance. For deterministic floating-point assembly, preserve a defined order for equal-coordinate contributions. Input validation checks monotone offsets, final counts, bounds, value/index extents and duplicate policy once at publication, not once per multiply.

A u32 offset is valid only while the final entry count fits, independently of whether row and column IDs fit. Larger external objects use a separate concrete wider-offset representation or page-local offsets with global block identities. A CSR view of A can be interpreted as a CSC view of Aᵀ without copying, but it does not magically become a row-oriented representation of Aᵀ. Cache both orientations only when reuse pays for both allocations.

For a 4×4 f64 BSR block, values plus one u32 block-column ID cost 132 bytes. CSR values and column IDs cost 12 bytes per stored scalar, so the block must contain more than 11 actual nonzeros to beat that portion of CSR storage; row offsets and headers change the complete comparison. This is a storage crossover, not a speed prediction. Similarly, SELL padding and permutation traffic are measured rather than assumed negligible.

A prepared factor records dimensions, source numeric version, source structural version, permutation/scaling identities, numeric precision and factor-specific state. Changing values can reuse a valid symbolic pattern; it invalidates the old numeric factor. Changing the structure invalidates symbolic counts and scheduling. Prepared sketches and bases additionally record random-counter identity, normalization and approximation parameters. Mutable data cannot masquerade as the immutable source of a retained factor.

### Dense kernels communication and fast multiplication

Build one family of packed GEMM, GEMV, triangular solve, symmetric/Hermitian rank-k update, transpose/pack, norm and reduction kernels. Dense factorizations, block sparse operations, FFT-adjacent transforms and tensor contractions reuse these leaves. Specialize packing for transpose/conjugation and element width; use caller-supplied panels and disjoint output tiles. A small matrix/batch kernel bypasses packing when its complete cost is lower. [S74][S75]

For classical `m*k` by `k*n` multiplication, arithmetic is O(mkn), with approximately `2*m*n*k` real floating-point operations for the usual multiply-add count. Data movement is not described by that count. Tune register tiles, cache panels, TLB reach, alignment, tails and prefetch distances on the declared QEMU/host configuration. A larger panel that reduces loads but creates TLB misses or steals an audio working set is not automatically better. Benchmark packing and the consumer together, including first use and reused packed weights.

Implemented f64 GEMM ([lib/numeric/packed_gemm_f64.inc](../lib/numeric/packed_gemm_f64.inc)): `gemm_packed_f64_plan/part/merge` on the parts contract. Plan splits C into at most `parts` disjoint macro-tiles on 6-row/8-column micro-tile boundaries, choosing among the grids with the most tiles the one that packs least. Each part runs the Goto/BLIS loop nest over its own tile (nc ≤ 512, kc = 256, mc = 72), packing its own B panels and A blocks into part work: 8·(kc·(mc+nc)+48)+64 bytes, at most 1,196,480. It does not pack all of B into shared work in a first phase, which would keep k·n·8 bytes live; the cost is repacked B, 1/(tile rows) of the tile's multiply-adds. [S74][S75] Caps with AVX2 and FMA select the 6×8 ymm FMA microkernel (the BLIS haswell dgemm shape); otherwise an SSE2 kernel runs the same packed tile as two 6×4 halves. The kernel reloads its C tile when pc > 0, so every element is the left-to-right sum over l from +0. Without FMA that sum uses rounded multiply then add, bit-identical to the plain C loop; with FMA it uses fused steps. For one caps value the bits are independent of parts, tiles and schedule. Both forms satisfy the γ_k dot-product bound. The earlier serial 64×64-block API and its separate B pre-pack entry had no callers and are removed. `make packed-gemm-f64-test` checks both caps classes bit for bit against C models of that order and a long-double bound, and checks bit identity over parts 1..9 and 16 in serial, permuted and W=1..8 threaded runs. Measured on 26 November 2026 on the i7-1370P host at load average ≈ 90, so the numbers are noisy. At n = 1024, single-thread thread-CPU time pinned to a P-core whose SMT sibling was busy gave 1.6 GFLOP/s for the removed kernel, 5.3 for SSE2 and 19.9 for AVX2+FMA. At n = 2048, unpinned wall time went from W=1 to W=8 parts/threads as SSE2 4.2 → 15.5 GFLOP/s and AVX2+FMA 5.7 → 46.4 GFLOP/s.

Implement Strassen/Winograd and the researched alternative-basis scheme as concrete bounded-depth products with the same classical leaf kernels. Full recursive rank-seven square multiplication has arithmetic exponent `log2(7)`; stopping after a fixed number of levels instead reduces the cubic leading cost. Count input/output basis transforms, extra additions, padding or fringe peeling, and every live temporary. Depth-first scheduling can keep scratch O(n²), but the constant and parallel live branches must be explicit. Fast multiplication needs a normwise error domain and scaling tests; it cannot silently substitute for a componentwise dot-product guarantee. [S157]

No asymptotic exponent record by itself establishes a useful kernel on a 512 MiB guest. The release decision is a measured shape/size/depth domain with an error bound, a workspace formula, and comparisons against the native packed product. The library contains no runtime search for arbitrary multiplication schemes. When no admitted workload wins after all costs, that scheme has no production call site; its verified comparison target remains available as evidence.

### Orthogonalization rank detection and tall matrices

Blocked Householder QR is the general dense reference implementation. Compact WY blocks turn trailing updates into GEMM while retaining reflectors in the input storage. For m≥n, full factorization costs O(m*n²), with leading work about `2*m*n² - 2*n³/3`; applying the resulting Q to a small right-hand-side block has its own cost. Forming Q explicitly is a separate output request.

Use TSQR for tall matrices and row-streaming datasets. Factor bounded row tiles, then reduce their triangular factors through a tree. With p tiles/work partitions, the leading local work is O(m*n²), and a straightforward reduction adds O(p*n³) work; each tree edge carries O(n²) factor data. An R-only sequential tree needs a row tile and O(n² log p) retained reduction data. Retaining all reflectors for later Q applications is O(mn) data, even when RAM residency is bounded by external storage. CAQR uses this mechanism inside general blocked QR where reduced movement justifies its extra bookkeeping. [S149] `tsqr_f64` implements the R-only tree with an optional least-squares right-hand side carried as an extra column under the `lib/base/parts.inc` contract: leaves are fixed `tile`-row blocks and the tree is the binary pairing of leaves in row order, so it depends only on m and the tile height, never on the parts count. The leaf phase gives each part whole aligned subtrees (at most 4×parts of them, reduced by a binary counter in O((log L)·n²) part work); every later phase reduces one tree level with structured QR of stacked triangles, and the final merge normalizes R to a nonnegative diagonal and back-solves. R and x are bit-identical for every parts count and schedule; shared work is O(parts·n²).

Include CholeskyQR2 and shifted CholeskyQR3 for their explicitly proved domains. Forming `AᵀA` squares the condition number: two passes do not erase the possibility of Cholesky breakdown. The familiar thresholds around `u^(-1/2)` and `u^(-1)` are only scale indicators; the dimension, norm, shift and rounding conditions in the analysis are binding. The theorem for explicitly materialized shifted QR3 must not be transferred unchanged to a matrix-free Q-less implementation. [S150][S151]

CQRRTO prepares a triangular preconditioner from a sketch, then orthogonalizes the preconditioned operator without retaining a full Q. Implement A, Aᵀ and triangular applications with the operation-error model used by the proof; arbitrary inexact application routines do not inherit its guarantee. Charge sketch generation, repeated operator passes, the n×n triangular factors and validation probes. Its useful domain is repeated projections/solves with expensive explicit Q storage, not every small dense QR. [S151]

The MRCQR specialization computes the sketch/preconditioner at a lower precision and the final operations at the result precision. In this guest, f32/f64 is the first concrete pair to validate. Do not copy the paper's rounded condition-number thresholds as universal acceptance tests, or assume FP16 tensor-core throughput exists. Quantify sketch rounding, scaling and triangular-solve conditioning, then measure orthogonality and factor residual. [S152][S156]

Use column-pivoted QR for rank-sensitive work and strong RRQR when the requested subset/interpolation quality requires its bounds. Strong RRQR controls the relation between the selected block, the trailing block and singular values; the swap/search work belongs in the operation count. A diagonal drop in R alone is a heuristic rank indicator. Return the threshold and condition evidence, or compute an SVD when the answer depends on a delicate rank boundary. [S166]

For incrementally generated bases, use modified Gram–Schmidt with reorthogonalization or a verified blocked orthogonalizer. Randomized block Gram–Schmidt keeps a small sketch of the basis to reduce inner-product/synchronization work; the full vectors are still needed for the represented subspace. The 2025 reorthogonalization work motivates a separate accuracy-controlled sketched variant. Check full-space residuals and sampled/full orthogonality as appropriate; do not use a sketched norm as an unlabelled exact stopping test. [S197][S198]

### Dense solves and mixed precision refinement

Provide Cholesky for SPD/Hermitian positive definite matrices, pivoted LU for general square matrices, and pivoted LDLᵀ/LDL* for symmetric/Hermitian indefinite matrices. Cholesky costs approximately n³/3 real operations and LU approximately 2n³/3 before solves. A symmetric indefinite factor must represent 2×2 diagonal blocks and permutations correctly. Include Aasen's one-/two-stage organization for the large-matrix domain where its dense updates win; its band intermediate and band factor are additional storage. [S76][S189]

Scaling and pivoting are numerical operations, not input cleanup. Partial-pivot LU can exhibit large element growth; monitor it and certify the result. Equilibration metadata is retained so residuals and solutions can be interpreted in original units. Multiple right-hand sides reuse a valid factor through blocked triangular solves. Compute a full inverse only when the caller explicitly needs its entries; `inverse(A)*b` is not the solve implementation.

Mixed precision separates factorization, iterate storage/update, residual formation, preconditioner application and Krylov arithmetic. GMRES-IR5 analyzes these roles separately; five roles do not require five distinct machine formats. The initial native contract uses f32 factors with f64 iterates/residuals and selected f64 inner operations. Higher-accuracy residual accumulation uses the shared reduction primitives. Preserve the original matrix or a repeatable source for every residual. [S155]

The refinement loop forms a reliable residual, approximately solves the correction equation, updates the iterate, and checks original-system error. Detect stagnation, overflow, loss of useful correction and inner-solver failure. Escalating precision or rebuilding a factor is an explicit part of an accuracy-controlled operation, with peak memory admitted beforehand. Returning a precision/conditioning failure is preferable to inventing accuracy the input or arithmetic cannot support.

Neither `condition(A)*u_factor < 1` nor its failure is a universal GMRES-IR success criterion. The preconditioned operator, pivot growth, residual precision and the selected theorem matter. Conversely, a highly accurate residual cannot repair an arbitrarily bad correction operator by itself. Record actual refinement history and compare against the all-f64 factorization at equal requested accuracy.

### Sparse products assembly and masks

CSR SpMV costs O(nnz+m) including row traversal/output, not simply O(nnz) when many rows are empty. Charge indirect vector reads, row imbalance and actual bytes per useful multiply. Multiple right-hand sides use SpMM with a small dense column block; BSR reuses register-blocked dense kernels where occupancy supports it. SIMD-friendly SELL is a measured representation for repeated multiplication, not a mandatory conversion of every sparse input. [S158]

Current f32 CSR SpMV (implemented: `lib/numeric/csr_f32.{inc,asm}`, test `tests/csr_f32_test.c`). Decision: merge-path parts of the `lib/base/parts.inc` contract with reproducible row sums. `spmv_csr_f32_plan` splits the m+nnz merge path (row ends merged with nonzero indices) into P = min(parts, m+nnz) equal segments; each part finds its two boundary coordinates by the 2-D diagonal binary search in O(log m), so work per part is balanced to one item whatever the row lengths, including one row longer than the whole share. A part writes y for the rows it completes and puts the products of a row entering or leaving its segment into its head/tail carry slot; the serial merge adds the carries in part order and rounds each split row once (O(P log m)). Every row sum goes through `repro_reduce_f64` (exact 128-bit exponent bins, header hull of touched bins so reset/merge/value cost O(touched bins)): f32 products are exact in binary64, so y[r] = f32(value(bins)) depends only on the row's products, never on P, the split point or the schedule. Alternatives rejected: row-block parts (one long row serializes a part; Merrill and Garland show merge path removes that imbalance), a sequential f32 sum per row (bits would change with the split), atomics on y (schedule-dependent). Memory: part work 8,736 bytes (one accumulator plus a 64-product buffer), shared work 2*(P-1)*8,224 bytes of carries; the single-call `spmv_csr_f32` (kept for cg/bicgstab/gmres/lsqr/minres) runs plan, one part and merge in an 8.6 KiB stack frame. Validation is fused into the parts (each checks the offsets of rows it completes and the column order of nonzeros it consumes, across part boundaries); plan rejects matrices whose invalid offsets would make segments overlap. Result change: y is the binned sum rounded once (half an f32 ulp plus the accumulator's conversion error) instead of the former sequential f32 accumulation; the Krylov solver tests use tolerances and pass unchanged. Measured 26 November 2026 on the host (load average about 7, 200,000 rows, 5.34 M nonzeros with one 100,000-nonzero row): former sequential f32 single call 15.4 ms; reproducible single call 47 ms; 64 parts on 1 thread 47-53 ms, on 8 threads 8.5-8.9 ms (about 5.5x over one thread, 1.8x faster than the former serial kernel), every configuration bit-identical. [S209] [S210]

For `C=A*B`, define the intermediate scalar-product count

```text
F = sum over stored A(i,k) of nnz(B row k)
```

F, output nnz and peak accumulator size are different quantities. The product can become dense even when both inputs are sparse. Perform a symbolic count/pattern phase when exact allocation is valuable, followed by numeric accumulation into an admitted output; repeated products with unchanged structure can reuse the pattern. An approximate count can guide admission but cannot authorize an unchecked write.

Use Gustavson row accumulation with a dense accumulator for bounded column domains and a flat hash accumulator for genuinely sparse wide rows. A dense f64 accumulator with u32 stamps and u32 touched IDs costs up to 16 bytes per column per active worker. Generation wrap requires a real reset. A hash accumulator has a declared load factor, occupied-slot bound and collision behavior; its expected O(F) insertion work is not a worst-case guarantee. A heap merge of sorted contributing rows uses O(F log d) comparison work for d active row streams and O(d) heap state. Sort output coordinates when the numeric accumulator does not naturally emit canonical order. [S201]

For oversized rows, MAGNUS-style column chunking uses histogram, prefix sum, reorder and accumulation to improve locality. Bound the intermediate row/chunk capacity from F for that row; duplicate products are not free because they later merge. Include all chunk passes and reuse the catalog's scan and sort primitives. Select chunk sizes from a measured cache/workspace envelope, with an explicit coarse partition when a single row exceeds it. [S159]

Concrete Boolean OR/AND, Boolean XOR/AND over GF(2), min-plus, max-plus and numeric plus-times products share source-generation mechanics but have separate semantics and assembled loops. Boolean reachability OR is not GF(2) addition. Masks define structural versus value-based selection, complement, accumulation and replacement precisely. Bound min-plus infinities and overflow. Floating-point addition is not mathematically associative; a semiring description does not justify arbitrary reassociation. GraphBLAS is an algorithmic reference, not an imported API or a runtime operator registry. [S160]

### Sparse direct factors and fill control

Build symbolic analysis once per immutable pattern: structural matching where needed, ordering, elimination tree, postorder, column counts, supernodes, frontal assembly maps and a dependency DAG. Use AMD for suitable irregular symmetric structure and nested dissection for separator-rich geometry/graphs; QR ordering works from the column-intersection structure without materializing a potentially huge dense `AᵀA`. Numerical pivoting and rank decisions remain separate from structural rank. [S77]

For Cholesky, factor storage depends on `nnz(L)`, and a useful scalar work estimate is proportional to the sum of squared active column lengths. Supernodal/multifrontal implementations turn groups of updates into the shared dense kernels. Do not describe arbitrary sparse factorization as linear time or linear space: fill can approach a dense factor. On regular separator-friendly 2D grids, nested dissection gives the familiar O(N log N) factor storage and O(N^(3/2)) work; 3D grids can require O(N^(4/3)) storage and O(N²) work. Those are geometric-family bounds, not claims about arbitrary graphs. [S77]

Symbolic Cholesky counts can give an exact structural allocation for a fixed SPD pattern. Indefinite LU/LDLᵀ with delayed pivots can enlarge fronts beyond the initial symbolic prediction. Reserve an explicit growth envelope and an external-front spill schedule or return a capacity failure before overwriting memory. Maximum front size alone is insufficient: concurrently live child contribution blocks, active fronts, factor output, row maps and worker panels determine peak live bytes.

Store frontal tasks and dependencies in compact arrays; schedule only work whose output/contribution space is admitted. A completed factor owns its arrays and source version. Do not recompute ordering, duplicate the elimination tree, or copy a factor into each analysis tool. Selected inverse entries, log-determinants and uncertainty estimates reuse the factor with a new bounded work context.

Low-rank frontal compression is an approximate factorization domain. Hierarchical/BLR compression must carry a local error budget, rank cap and factor residual; low-rank structure is not guaranteed in every front. Using it as a preconditioner is a different accuracy contract from advertising the compressed factor as a direct high-accuracy solution. Dense leaves remain necessary where compression is ineffective.

### Iterative solves and preconditioners

Let `C_A` and `C_M` denote one operator and preconditioner application, including requested I/O or model work. Iteration counts depend on spectrum, conditioning, nonnormality and preconditioning; a workspace cap cannot imply convergence. The table gives retained scalar-array orders before operator/preconditioner storage.

| Problem | Selected iteration | Per-step or per-cycle work and retained state |
|---|---|---|
| SPD/Hermitian positive definite | Preconditioned CG | O(C_A+C_M+N) per step; O(N) vectors; positive curvature and fixed SPD preconditioner |
| Symmetric indefinite | MINRES | O(C_A+C_M+N) per step; short recurrence; symmetry and SPD preconditioning required |
| Symmetric singular/minimum-length | MINRES-QLP | O(N) vectors plus operator work; declare the norm affected by preconditioning [S162] |
| General nonsymmetric | Restarted GMRES(j) | j products and O(N*j²) orthogonalization per cycle; O(N*j+j²) basis/projected state [S164] |
| Changing/nonlinear preconditioner | FGMRES(j) | Retain both Arnoldi and preconditioned directions; approximately `(2j+1)*N` basis scalars [S202] |
| Memory-limited nonsymmetric solve | BiCGStab | O(N) vectors and normally two operator products per step; irregular convergence and breakdown are explicit [S164] |
| Rectangular least squares | LSQR/LSMR | A and Aᵀ products plus O(m+n) vector work/state; optional damping changes the objective [S78][S163] |
| Related right-hand sides | Block or recycled Krylov/GCRO-style methods | Stored block/recycle bases, rank deflation and small dense solves; recompute operator images when reusing a basis for changed coefficients [S205] |

MINRES-QLP can produce a minimum-length solution for singular symmetric problems; a nontrivial preconditioner generally changes which norm is minimized after transformation. Do not promise the original Euclidean pseudoinverse without the corresponding conditions or an unpreconditioned minimum-norm contract. LSMR's monotone residual/normal-residual properties describe exact arithmetic; recompute trustworthy norms in floating point. [S162][S163]

Restart length is a capacity/quality decision, not a hidden constant. Full Arnoldi basis storage grows with every retained direction. Deflation of dependent block directions must update the projected problem, mappings and convergence tests together. Pipelined and communication-avoiding recurrences are justified only by measured synchronization savings after accounting for extra vectors and rounding sensitivity; four shared-memory vCPUs do not inherit a distributed-cluster latency result.

Preconditioning is the main workload-specific choice:

- Diagonal or block-Jacobi scaling is cheap and parallel; blocks reuse tiny factors. It does not remove arbitrary global ill-conditioning.
- Incomplete Cholesky serves SPD problems when its positivity conditions hold. ILU with a specified level or drop/fill budget serves nonsymmetric problems. Numeric breakdown, fill limits and threshold semantics are explicit.
- Geometric multigrid uses known grids and matrix-free stencils. Smoothed-aggregation/algebraic multigrid uses a graph, suitable near-nullspace information and compatible smoothers. Charge every coarse operator, interpolation and level vector. Track grid complexity `sum N_l/N_0` and operator complexity `sum nnz(A_l)/nnz(A_0)`, plus interpolation storage. Symmetric application and positive definiteness are required when AMG is used inside PCG. [S161][S204]
- Domain/block Schwarz and Schur-complement preconditioners serve known partitions and saddle-point structure. A Schur action uses solves and products; explicitly forming it can destroy sparsity. A variable inner solve requires an outer method whose theory permits that variability.
- Nyström-PCG serves regularized PSD operators `A+mu*I`, with `mu>0`. The effective dimension `sum lambda_i/(lambda_i+mu)` explains the useful rank scale; rank selection and sketch quality control the guarantee. Setup needs block products and orthogonalization, and applying a rank-r preconditioner costs O(Nr) with O(Nr+r²) stored factors. It is not a universal low-rank preconditioner for arbitrary sparse systems. [S165]

Every preconditioner has build/apply/retire work and a numeric source identity. Report setup time separately and amortize it over the actual number of solves. A preconditioner that halves iterations while tripling setup and residency is not a general improvement.

### Eigenproblems singular values and factor updates

For dense symmetric/Hermitian problems, reduce to tridiagonal form with blocked reflectors. Use divide-and-conquer for admitted all-eigenvector jobs; eigenvalues-only and selected-range contracts avoid that output/workspace. MRRR is included for selected tridiagonal eigenpairs, with cluster handling and orthogonality tests. Mixed-precision MRRR research addresses accuracy limitations of ordinary MRRR; faster execution alone does not justify weaker orthogonality for tightly clustered eigenvalues. General nonsymmetric problems use Hessenberg reduction and multishift QR/Schur, and generalized pairs use QZ rather than explicit inversion of the second matrix. [S203][S188]

A dense n×n input already consumes O(n²) elements; requesting all eigenvectors consumes another O(n²) result unless ownership permits overwriting. The dense reduction normally dominates at O(n³). Range selection in the tridiagonal stage does not remove the cost of that initial dense reduction. Report invariant-subspace residuals for clusters, not unstable individual-vector comparisons.

Provide bidiagonalization with QR/divide-and-conquer SVD and preconditioned one-sided Jacobi SVD for the relative-accuracy-sensitive domain. For m≥n, dense work is O(m*n²+n³), with output and workspace dependent on requested vectors. Jacobi can better preserve small singular values for suitably scaled matrices; it does not make every ill-conditioned singular value recoverable from inaccurate input. Avoid `eigen(AᵀA)` as the general SVD because it squares conditioning. [S190]

For a few sparse eigenpairs, use thick/implicitly restarted Lanczos or Arnoldi with a charged basis; shift-invert requires an admitted shifted factor/solve. Use LOBPCG for a block of extremal symmetric generalized eigenpairs when a useful preconditioner exists. Its trial space contains current vectors, residual directions and prior directions, typically up to 3r columns; products, orthogonalization O(N*r²), and a small O(r³) projected solve all count. Validate B-orthogonality when the generalized problem uses SPD B. [S187]

Sparse singular triplets use Golub–Kahan/Lanczos bidiagonalization with reorthogonalization and residual checks on both `A*v-sigma*u` and `Aᵀ*u-sigma*v`. A computed invariant subspace may be valid while a chosen singular-vector orientation is arbitrary. Fix a sign/phase convention only for presentation/reproducibility, not as a mathematical uniqueness claim.

Include Givens-based QR row updates, Cholesky rank-one updates/downdates, and small-core incremental SVD. A downdate that loses definiteness fails explicitly. Repeated updates accumulate error and can trigger a factor rebuild after measured residual/orthogonality drift. The Sherman–Morrison–Woodbury identity is implemented through factor solves and its small correction system; near singularity of that correction is a real failure mode. Square-root filtering/smoothing reuses QR/Cholesky factors instead of introducing a second covariance-algebra implementation.

For `A+U*Vᵀ` with r update columns, a prepared Woodbury action uses r solves with A, O(N*r²+r³) additional setup, and O(Nr+r²) retained update data. Each right-hand side then needs one A solve and O(Nr+r²) correction work. These bounds assume the needed factors and `A^-1*U` are retained; recomputing them changes the cost. A Cholesky or QR rank-one update is O(N²) dense work, while a fresh dense factor is O(N³); update accuracy and permitted mutations still decide whether reuse is valid.

### Randomized decompositions embeddings and kernel factors

Use reproducible counter-based randomness from the catalog, with separate streams for construction and validation. Record the random distribution, dimensions, oversampling, power/block steps, failure budget and original source identity. Probability bounds are conditional on the stated sampling model; the generator and distribution transform need their own distribution checks. If a basis is chosen using validation probes, those same probes no longer provide an independent posterior test without a theorem accounting for the adaptivity.

An oversampled range finder with width l forms `Y=A*Omega`, orthogonalizes Y, and forms a smaller projected problem. Ordinary dense products cost O(m*n*l), orthogonalization contributes O((m+n)*l²), and a small decomposition adds O(l³). Stored basis/projected factors are O((m+n)*l+l²) elements. Each power iteration adds A/Aᵀ passes and reorthogonalization. For slow spectral decay, randomized block Krylov can achieve a better iteration-versus-error dependence, but retaining q expansion steps plus the initial block gives width `b=(q+1)*l`: a straightforward implementation can need O((m+n)*b) elements and O((m+n)*b²) orthogonalization work. [S131][S167]

Dense Gaussian embeddings are a clear reference: an s×m sketch of an n-dimensional subspace has the familiar `s=O((n+log(1/delta))/epsilon²)` scale under its stated concentration theorem. SRHT/SRFT sketches trade dense multiplication for transforms and sampling; padding, normalization and transform buffers count. Sparse sign/CountSketch/OSNAP-style embeddings support sparse input and streamable accumulation, but their required sketch width and sparsity differ. Do not give a one-nonzero-per-column sketch the sample bound of a dense Gaussian embedding. A fixed small oversampling ratio is a measured operating point unless a matching theorem supplies its failure bound. [S148]

SPIR is the selected stable randomized least-squares design: build a sketch-derived triangular preconditioner, initialize appropriately, solve the preconditioned problem, and refine using original residual/stationarity information. FOSSILS supplies a momentum-based inner alternative with fewer recurrence structures but requires valid distortion-dependent parameters. The published stability analysis assumes numerical full rank, a stable embedding/multiply, suitable inner-solver accuracy and a non-pathological rounding-error condition; constants depend on dimensions. Check the posterior backward error. Ordinary sketch-and-precondition, or an unguarded normal-equations solve, does not inherit this result. [S153][S154]

Frequent Directions is the deterministic streaming covariance-sketch contract. For sketch width l and comparison rank k<l, state the direction-loss bound in terms of `norm(A-A_k)_F²/(l-k)`. A batched implementation keeps O(d*l) values and O(N*d*l) amortized arithmetic for N input rows, before decomposition workspace/numeric error. With `2*l*d` f32 entries, l=64 and d=1024 consume 512 KiB for those entries alone. Merge sketches through the same shrinkage operation; do not assert a per-row reconstruction guarantee. [S130]

For a PSD matrix available by entries, RPCholesky samples pivots proportional to the current residual diagonal. The basic rank-r construction needs `(r+1)*N` entry evaluations, O(N*r²) further arithmetic, and O(Nr) factor storage. The accelerated rejection-sampling implementation batches work while preserving the original sampling mechanism. Its low-memory form retains pivot identities, a small factor and residual diagonal, regenerating kernel blocks instead of keeping the full N×r factor; account the extra evaluations and repeated solves. [S193][S194]

The August 2026 analysis improves expected trace-error rank bounds to `O(k/epsilon + k*sqrt(log k))` for comparison rank k, with additional displayed lower-order terms and separate high-probability statements. Treat this as a preprint theorem for its stated exact PSD model. It is not a guarantee that floating-point residual diagonals remain nonnegative or that a trace certificate proves relative spectral error. Tiny negative diagonals require a rounding/error analysis; substantial negativity invalidates the PSD factorization contract. [S195]

CUR/interpolative decompositions expose representative rows/columns when interpretation or entry-only access matters. Reuse strong RRQR and rank-revealing small-core solves; store selected indices, coefficient matrices and conditioning evidence. Sampling probabilities and rescaling are part of the represented approximation. An adaptive cross approximation stopping rule based only on a few small recent pivots is not a worst-case error certificate for an unseen matrix.

### Trace estimation spectral density and matrix functions

| Requested result | Selected method | Work memory and limits |
|---|---|---|
| Trace of an implicit arbitrary square matrix | Hutchinson reference and XTrace variance reduction | Hutchinson can stream O(N) vectors; XTrace retains O(N*s+s²) state for s probes and adds QR/small solves [S168] |
| Relative trace approximation for PSD matrices | Hutch++ and XNysTrace | Hutch++ reduces the fixed-confidence product scale from O(epsilon^-2) to O(epsilon^-1); confidence dependence is additional [S169] |
| Diagonal of an implicit operator | XDiag | A and adjoint applications plus sketch state; not every operator exposes its adjoint [S168] |
| `trace(f(A))`, log-determinant, spectral density | Stochastic Lanczos quadrature and Chebyshev/Jackson expansions | Sampling error and polynomial/quadrature error are separate; include reorthogonalization storage [S170] |
| Full dense matrix exponential | Scaling and squaring with selected Padé degree and power-norm estimates | O(n³) dense products/solves per selected stage, O(n²) work; avoid unnecessary overscaling [S172] |
| `exp(t*A)*B` for few columns | Scaled truncated-Taylor action or a justified Krylov action | Use operator/block products; do not form the dense exponential [S173] |
| Principal logarithm, square root, fractional powers | Schur-based algorithms; inverse scaling/squaring for logarithm | Branch/spectrum conditions and conditioning explicit; O(n³) dense work, O(n²) storage [S174] |
| Low-rank approximation of `f(A)` | Krylov-aware randomized block methods | Reuse the projection work used to approximate function applications; retained basis and inexact projection error count [S171] |
| Sylvester/Lyapunov/Stein equations | Schur/Bartels–Stewart for dense inputs; low-rank ADI/rational Krylov for suitable large problems | Dense square case O(n³); low-rank factors O(Nr) only while ranks remain controlled; each shift may require a new solve/factor [S199] |

XTrace/XNysTrace can use samples more effectively for favorable spectra, but small product budgets and expensive orthogonalization can favor a streamed estimator. Compare wall time, matvec count, peak bytes and error at equal confidence. PSD trace-relative guarantees do not carry over to an indefinite matrix whose positive and negative eigenvalues nearly cancel. For such cases, report absolute error or a justified norm-scaled bound. Error-bar estimates supplied by an algorithm are not automatically rigorous confidence intervals. [S168][S169]

For SPD A, `logdet(A)=trace(log(A))`, but log(A) need not be PSD when eigenvalues straddle one. A PSD-relative trace theorem therefore cannot be applied mechanically to the logarithm. State the positive spectral interval, approximation degree/steps, sampling confidence and accumulated function-evaluation error. A three-term Lanczos recurrence has small ideal storage; a production run requiring selective/full reorthogonalization must charge retained vectors. [S170]

Symmetric/Hermitian structure can permit a spectral function evaluation; an ill-conditioned eigenvector basis is not the general method for a nonsymmetric matrix function. Matrix square roots/logarithms have branch and existence conditions. For linear matrix equations, exploit low-rank right-hand sides where justified and check the original equation residual. Shift choices in ADI/rational Krylov affect both convergence and factor residency; shifts are not free metadata. [S199]

### Structured operators and compressed numerical data

Banded Cholesky with half-bandwidth w uses O(N*(w+1)²) work and O(N*(w+1)) stored coefficients. Tridiagonal solvers use O(N) data/work for the appropriate pivot/definiteness contract; general tridiagonal elimination still needs pivoting protection. Cyclic reduction exposes parallelism but changes work, intermediate growth and stability, so measure it against a sequential solver for the actual batch/size.

Toeplitz multiplication embeds into a sufficiently padded circulant and reuses FFTs, giving O(N log N) work and O(N) transform storage. This is a product algorithm, not a proof that a Toeplitz solve is stable. Use structure-appropriate preconditioned iteration or a separately analyzed displacement-structured solver. Kronecker products/sums apply factors through reshapes and small contractions; a reshape is zero-copy only when its strides permit that interpretation. Stencil operators retain grid/boundary/coefficient state instead of a redundant CSR matrix.

Use hierarchical representations only with an observed/proved compressibility model:

| Structure | Concrete representation and operation | Conditional scaling |
|---|---|---|
| HODLR | Binary block tree with independent off-diagonal low-rank factors and dense leaves | Balanced tree, bounded rank r: O(N*r*log N) storage/matvec plus leaves |
| HSS | Nested row/column bases, coupling/transfer matrices and dense leaves | Count `O(N*r + nodes*r² + leaf_entries)`; O(Nr) descriptions assume suitable leaf size/tree and bounded ranks [S175] |
| Geometric H/H² | Cluster tree, admissibility relation, near-field blocks and low-rank/nested far field | H² removes repeated bases; O(N) claims hold with fixed ranks and bounded interaction/leaf structure [S176] |
| Butterfly | Sparse factors across complementary spatial/frequency scales | Complementary low-rank structure, bounded rank: O(N log N) apply/storage; construction has its own larger cost [S177] |
| Separable tensor operator | Kronecker factors or tensor-train matrix cores | Sum of factor/core sizes rather than a materialized product; ranks and contraction order govern work |

For every hierarchical factor, keep per-block rank, norm/error information, cluster ranges and child IDs in packed arrays. Leaf data and factor arrays have one owner; descriptors point into it. Recompression uses the shared QR/SVD kernels. Addition/multiplication can increase ranks, and recompression error propagates across levels. A local tolerance is not automatically the same global spectral tolerance. Tree construction, geometric coordinates, ACA/sample work, resident factors and peak construction work are separately accounted. [S175][S176]

Include NUFFT type 1, 2 and 3 operations for nonuniform spectral data. A gridding-based implementation uses bounded kernel support, spreading/interpolation, an oversampled FFT, and deconvolution with a chosen accuracy contract. For M total nonuniform source/target points, grid size G, dimension d and support width w, the main work is O(M*w^d + G log G), with O(G+M) data before worker bins; type 3 grid requirements depend on the input frequency/coordinate spread. Reuse FFT plans and spatial bins rather than create another transform runtime. [S179]

### Tensor contractions quantized algebra and streaming attention

Compile a tensor contraction's index mapping to typed strided loops, packing and GEMM. Select a contraction order that accounts for both arithmetic and largest live intermediate; minimizing multiply count alone can produce an inadmissible temporary. For a fixed expression, perform this search at build time. Runtime dimensions may drive checked tile sizes and bounded loop counts without a dynamic tensor language. Store strides in elements or bytes consistently and distinguish a view, transpose copy and packed panel.

Include Tucker/HOSVD and tensor-train decomposition/rounding. TT cores have shapes `r_(i-1)*n_i*r_i`, with boundary ranks one; QR sweeps and truncated SVD control ranks. TT-SVD's truncation error can be budgeted through squared discarded singular-value errors across unfoldings. Constructing TT from an already dense tensor still touches that dense input; tensor cross/sampling needs a separate access model and error validation. No rank cap guarantees a good approximation to every tensor. [S178]

Quantized products use concrete signed/unsigned byte panels, widened sums, explicit zero points and per-tensor/channel/block scales. For affine byte quantization, a centered value can have magnitude 255, so `k*255*255` can exceed signed 32-bit accumulation. Select a proved safe block length, widen partial sums, and bound zero-point correction separately. Test rounding ties, negative scales if permitted, saturation, underflow and nonfinite scale rejection. Stored f16/bfloat16 or low-bit blocks can reduce traffic, but unpack/conversion cost and error are part of the operation; native tensor instructions are not assumed. [S141]

Quantization is a separate approximation contract. It cannot silently replace a declared f32/f64 or exact integer result. Packing can fuse dequantization or scale application into a concrete consumer kernel when that preserves the requested result and improves measured traffic.

Provide a tiled softmax-weighted product as a reusable operation for learned and similarity tools. Maintain each row's running maximum, exponential sum and weighted value sum; rescale prior sums when the maximum changes. This avoids materializing an N×N score/probability matrix while retaining the exact dense-attention algebra, subject to floating-point rounding. Arithmetic remains O(N²*d); inputs/outputs occupy O(Nd) and score scratch is a bounded tile. Masks, all-masked rows, causal boundaries and exponent underflow have explicit behavior. The IO-aware principle of FlashAttention applies; its GPU scheduling and tensor-core speedups do not describe virtio rendering hardware. [S183] Query rows are independent, so `attention_f32` is split into query-block parts under the `lib/base/parts.inc` contract; every split and schedule writes identical bits.

The same principle applies to fused pairwise distances, kernel reductions and normalized statistics: avoid a large intermediate when the consumer can be computed by a mathematically valid streaming reduction. Do not exchange exact attention for linear/kernel attention under the same entry point; that changes the operator. No foreign inference framework is introduced.

### Derivatives optimization and inverse problems

Automatic differentiation operates on known pure numeric kernels and fixed computation graphs. Forward JVPs and reverse VJPs share the primitive algebra, but each primitive defines its derivative at the requested domain, alias rules and required primal state. Reverse evaluation stores or recomputes those values; the graph's edges, adjoints and saved arrays all count. Checkpointing uses the existing Revolve/binomial scheduler with complete state, input position and random-counter identity. Optimality is limited to the scheduling model, not arbitrary unequal-cost or side-effecting programs. [S132]

For a fixed graph, traversal costs O(nodes+edges) in addition to the primitive derivative evaluations. A matrix-valued node can retain a large array, so node count alone does not bound memory. Multiple forward directions multiply directional work unless a concrete block kernel shares it. A checkpoint owns the required primal data or a valid immutable source; a pointer to overwritten input cannot support a correct reverse pass.

For a real invertible solve `A*x=b`, a scalar objective with incoming adjoint g obtains `lambda` from `Aᵀ*lambda=g`, then accumulates `db=lambda` and `dA=-lambda*xᵀ`. Reuse the primal factor where valid. For sparse A, form only derivatives for its defined parameters/pattern, or return the low-rank outer-product action; never allocate a dense gradient merely because the formula contains one. Complex derivatives declare whether the objective/parameters are real or complex and use the corresponding conjugation convention. Generalized least-squares and regularized solves have their own derivatives. Differentiating an approximate iterate is not automatically the derivative of the exact solution; primal and adjoint residuals control that distinction.

Rank changes, pivot changes and repeated eigen/singular values require particular care. Differentiate a well-defined invariant subspace, projector, matrix function or explicitly regularized objective where individual vectors are nonunique. An arbitrary sign convention does not remove the singularity of an eigenvector derivative. For sparse Jacobians/Hessians, graph coloring compresses directional evaluations only when the declared sparsity pattern is sound; verify the coloring and recovery mapping independently. A data-dependent branch that introduces a new derivative nonzero invalidates the old pattern. [S184]

| Optimization operation | Selected native method | Work and acceptance contract |
|---|---|---|
| Smooth large-dimensional objective | L-BFGS with bounded history and a checked line search | O(h*N) retained work/history plus model evaluations; validate descent and curvature [S94] |
| Hessian-vector access or indefinite curvature | Newton–Krylov with Steihaug trust-region subproblem | O(N) short-recurrence state plus Hessian/preconditioner work; detect negative curvature and boundary intersection [S200] |
| Nonlinear least squares | Damped Gauss–Newton/Levenberg–Marquardt using QR or iterative least-squares kernels | Jacobian/model costs and trust/damping decisions explicit; do not default to an ill-conditioned formed normal matrix |
| Smooth plus proximable convex objective | FISTA with valid Lipschitz/backtracking control | O(1/t²) objective-gap rate under the convex assumptions; O(N) vectors plus gradient/prox work [S191] |
| Convex saddle-point/imaging objective | Chambolle–Pock/PDHG | Operator and adjoint plus prox evaluations; basic `tau*sigma*norm(K)²<1` condition, O(1/t) ergodic gap under the theorem [S192] |
| Repeated moderate-accuracy convex QPs | OSQP-style splitting with reused quasi-definite factor | Charge factorization and any refactor from parameter changes; primal/dual residual and infeasibility evidence [S186] |
| Higher-accuracy conic QPs | Homogeneous-embedding predictor-corrector interior-point design informed by Clarabel | KKT factor/solve per step; cone scaling, chordal decomposition and certificates are explicit native kernels [S185] |
| Bracketed scalar root | Brent interpolation with bisection safeguards | Constant solver state; valid bracket and residual/interval stopping [S104] |

These are distinct problem/accuracy contracts, not a generic optimizer plugin interface. A solver returns concrete requests for values, gradients, products, entries or proximal operations; composition performs the direct operation and resumes it. A fused caller-specific specialization may eliminate the pause boundary. No per-element indirect callback is introduced.

Conic and constrained methods must distinguish convergence, infeasibility certificates, unboundedness evidence, numerical breakdown and resource exhaustion. A small iterate change is not enough. Nonconvex optimization promises a stated stationarity criterion, not a global optimum. Sparse inverse problems reuse the same operators, derivative patterns, preconditioners, factorizations and residual checks across graphics, analysis and native tools.

### Exact and finite field linear algebra

Keep exact algebra separate from numerical approximation. GF(2) matrices use packed words and XOR/AND kernels; dense multiplication/elimination use cache-blocked Four-Russians tables and selected Strassen leaves. A k-bit lookup block has `2^k` combinations, so table size is explicitly capped to useful cache capacity. Gray-code table construction reuses previous combinations. Matrix dimensions, row padding and unused high bits have exact canonical rules. [S180]

For prime fields, use concrete modular GEMM, triangular solves and PLUQ/rank-profile kernels. Deferred modular reduction is allowed only while a proved accumulator bound remains exact. With unsigned residues below p, a block of t products is bounded by `t*(p-1)²` before adding any existing accumulator; select t from the actual integer width. Exact finite-field references such as FFLAS-FFPACK supply algorithmic evidence, not a C++ dependency or foreign generic-field API. [S181]

Integer/rational solves and determinants use fraction-free elimination for suitable sizes or modular images, Chinese remaindering and rational reconstruction for large inputs. Count coefficient bit growth and prime/reconstruction work in addition to field-operation counts. Bad primes and modular rank defects cannot silently change the answer. Verify reconstructed solutions exactly against the original equations and denominators; rank/determinant claims need their own certificate or proved reconstruction bound.

For very large sparse finite-field systems, include scalar/block Wiedemann. Store current vector blocks, projection blocks and the short projected matrix sequence; compute its polynomial generator and reconstruct a candidate through another operator pass. A scalar attempt on an N×N sparse nonsingular system, using classical Berlekamp–Massey, costs O(N*nnz+N²) field operations with O(nnz+N) primary storage. Block size trades parallelism against O(N*b) vector/sequence-scale storage and polynomial-matrix work. Do not retain the full Krylov matrix, and do not quote only the sparse products as total complexity. Random projections can miss an invariant factor; residual and rank certificates determine what has actually been established. [S182]

Freivalds-style matrix-product verification checks `A*(B*r)=C*r` in O(n²) field operations per square dense trial with O(n) vector scratch. Independent uniform field vectors give a failure probability at most `1/q` per trial for a fixed incorrect product over a field of size q; t independent trials give at most `q^-t`. The candidate must be fixed before the validation randomness. This finite-field statement is not a floating-point approximate-product certificate, and testing modulo one prime cannot certify an arbitrary integer equality whose error vanishes modulo that prime. [S196]

### Numerical memory admission examples

All numerical work shares the existing 32 MiB build/search/analysis account. Library modules do not own permanent arenas. Inputs already charged to another owner are not charged twice, but retained pins still prevent that owner from reclaiming them; the combined admission test uses the complete live set. The examples below are derived layout calculations, not measured implementation peaks.

| Workload | Derived live payload | Admission implication |
|---|---|---|
| f64 GEMM, three separate 1024×1024 matrices | 24 MiB for A/B/C; four independent `(mc,kc,nc)=(128,256,256)` packing domains add 3 MiB | 27 MiB before descriptors, scheduler state and any extra copies; fit remaining work into the 5 MiB margin |
| TSQR, 1,000,000×64 f64 rows, R and one projected RHS | Input is 512,000,000 bytes externally; two 2048×64 row tiles are 2 MiB; fewer than ten 64×64 reduction levels fit below 320 KiB | Design a 4 MiB admitted R-only job including panel/RHS work; retaining/reapplying all Q reflectors requires a separate external representation |
| CSR f64, 100,000 rows and 1,000,000 nonzeros; eight live solver vectors plus diagonal | CSR `12*1,000,000 + 4*100,001 = 12,400,004` bytes; vectors 6,400,000; diagonal 800,000 | 19,600,004 bytes, about 18.69 MiB, before headers/build/extra preconditioner work; do not assume an ILU/AMG also fits |
| FGMRES, N=100,000, restart 32 | Basis/direction payload `8*N*(2*32+1) = 52,000,000` bytes, about 49.59 MiB | Exceeds the whole account before operator, residual or preconditioner; reduce admitted dimensions/restart, choose a different valid method, or explicitly borrow idle capacity |
| Implicit PSD kernel, N=65,536, rank 16 | One f64 factor is 8 MiB; keeping sketch and output factors together uses 16 MiB; four vectors add 2 MiB | Small cores, temporary blocks, kernel data and setup work must fit the remainder; “matrix-free” does not mean zero matrix-related memory |
| Order-eight tensor, each mode 16, internal TT ranks 16 | Dense f64 tensor is 32 GiB; TT cores contain 25,088 f64 values, or 196 KiB | Only the representation fits this calculation; construction work and the achieved approximation error need independent evidence |

Worker count multiplies private scratch, not necessarily immutable packed panels that can be safely shared. A useful formula is

```text
peak = retained_inputs + retained_outputs + retained_factors
     + simultaneously_live_intermediates + worker_private_work
     + descriptor_and_index_storage + pinned_io + validation_work
```

Use phase-specific liveness to reuse arenas, but never alias an input still needed for residual validation or a reverse derivative. External-memory jobs return concrete block reads/writes to runtime, with block identity, input version and completion state. No demand paging or implicit disk allocation occurs inside GEMM, a sparse factor, or a Krylov recurrence. Cancellation publishes no half-complete factor as usable.

The 32 MiB account is a simultaneous budget, not a separate allowance for each solver or worker. Large operations can be admitted when other work releases capacity, with explicit return boundaries; numerical throughput cannot consume the progress/recovery reserve. Limit tile/task granularity so foreground input, audio and device completions retain their scheduling guarantees.

### Native numerical implementation and acceptance

Use the already designated `lib/numeric/` owner. The following are its responsibility groups; modules exist for many of them, and a group without one is a requirement: scalar/reduction kernels; dense packing and products; dense factors; sparse representations/products; sparse symbolic/numeric factors; Krylov and preconditioning; spectral/functions; sketches; structured/tensor operations; derivatives/optimization; and exact modular matrices. A header states each concrete layout, workspace formula, precision/error contract and mutation rule. Do not create one source owner per application or per paper.

Continuous numerical optimization and differentiation belong here. `lib/optimization/` owns the discrete SAT, expression-rewriting and constraint-search operations; it does not implement another derivative or matrix engine. Both reuse the existing graph, bitset, indexing and memory primitives where their concrete contracts match.

Implement in this dependency order:

1. Checked views, canonical sparse assembly, scalar/complex kernels, reliable reductions, packing and workspace liveness. Establish the declared ISA and complete vector-state preservation before accelerated builds.
2. Dense GEMM/triangular/rank-k kernels, Householder/TSQR, LU/Cholesky/LDLᵀ, rank revelation, SVD and Schur/eigen cores. Establish residual/orthogonality oracles before mixed-precision and subcubic optimizations.
3. Sparse products, symbolic trees/orderings, supernodal/frontal storage, basic Krylov and concrete preconditioners. Verify fill prediction, delayed-pivot growth, restart capacity and concurrent-work admission.
4. Mixed refinement, stable randomized least squares, sketch/preconditioner construction, RPCholesky, sketched orthogonalization, trace estimators and Krylov-aware functions. Port each theorem's assumptions and failure reporting alongside its arithmetic.
5. Structured/hierarchical operators, tensor/quantized/fused reductions, derivatives and optimization, exact/modular kernels. Reuse the established factors and operator request mechanism throughout.
6. Complete standalone catalog targets, whole-image selection, resource accounting and combined interactive workloads. Remove duplicate kernels, per-tool factor caches and hidden global scratch discovered in integration.

For every family, the acceptance artifact includes a simple independent reference, adversarial cases, declared work/resident/peak-byte formulas, and measured native performance/error evidence. Use host high-precision arithmetic and independently implemented small dense/exact calculations as test oracles; none become guest runtime dependencies. Record dimensions, matrix family, numeric type, seed, condition/rank parameters, requested error, residual/error obtained, operator/pass count, work bytes, peak retained bytes, worker count and exact QEMU/host/ISA configuration.

| Verification family | Required cases and evidence |
|---|---|
| Dense products/packing | All transpose/conjugation combinations, zero/one/tail dimensions, strides, permitted overlaps, extreme scaling, cancellation, fast-multiply depth boundaries |
| Factors/solves | Singular/nearly singular, SPD failure, indefinite 2×2 pivots, LU growth, inconsistent least squares, large/small true residuals, rank-cutoff boundaries, original-system backward error |
| Orthogonalization/spectral | Clustered/repeated eigenvalues, graded columns, tiny singular values, orthogonality and invariant-subspace residuals, updated-factor drift |
| Sparse algebra | Empty/hypersparse rows, duplicate assembly, structural zeros, giant rows, dense output, stamp wrap, hash collisions, permutation round trips, symbolic-pattern changes |
| Krylov/preconditioning | Exact/happy breakdown versus failure, nonnormal stagnation, dependent blocks, variable preconditioner, singular minimum-norm semantics, false recursive-residual convergence |
| Randomized methods | Fixed reproducible seeds plus independent validation seeds, adversarial leverage/spectra, probability/error calibration, rank-growth caps, stated embedding assumptions |
| Functions/structured data | Branch boundaries, nonsymmetric nonnormal matrices, known exp/log pairs within valid domains, hierarchical/tensor rank explosion, truncation error accumulated across levels |
| Derivatives/optimization | JVP/VJP adjoint identity, symbolic and high-precision finite-difference checks away from singularities, checkpoint equivalence, primal/adjoint error, valid infeasibility certificates |
| Exact fields/integers | Exhaustive tiny fields, modular overflow limits, bad primes, reconstruction bounds, Freivalds independence, exact residuals and rank certificates |
| Ownership/resources | Two independent contexts, cancellation at every safe point, source mutation rejection, workspace under-capacity, guard pages, factor lifetime, combined 512 MiB pressure workload |

Count validation work in end-to-end timings. Warmed arithmetic-only benchmarks are useful for microkernel tuning but do not establish application improvement. A faster approximate result must be compared at equal accuracy/confidence, and an amortized factor must be compared at the actual reuse count. The numerical catalog is complete only when its native implementations, failure semantics, memory admission and independent evidence exist together.

## Memory

### Physical memory and mapping

Normalize the PVH map using checked half-open intervals. Sort and resolve overlaps conservatively, reserve all boot structures and loaded data, then expose only fully usable 4 KiB frames. Initialization is O(m log m + P) for m map records if per-page state is initialized. Allocate bootstrap page tables and AP startup structures within the range actually mapped at that stage.

The boot path validates PVH version 1 and bounds the memory-map table to 128 records within the temporary 1 GiB identity map. It consumes the loader map before enabling the allocator; no allocator or mapper retains a pointer into the table. PVH is the wire layout only ([handoff structure](https://github.com/xen-project/xen/blob/master/xen/include/public/arch-x86/hvm/start_info.h)).

One boot-owned vector serves both `mem_init` and `map_ram`. The normalizer sorts tagged endpoints using the native u64 mergesort, sweeps equal-address events together, and lets non-RAM records override RAM. It coalesces before rounding inward to complete frames. The mapper uses 2 MiB pages only where an entire aligned large page is in the vector; otherwise it uses 4 KiB pages. The buddy initializer subtracts low memory and the loaded image, clears the resulting usable runs in its own state and emits the largest aligned block that fits at each step. It does not materialize or rescan a bootstrap bitmap. The RAM ceiling and virtual allocation boundary remain 1 GiB. With \(m\) records and \(P\) frame entries, time is O(m log m + P), with two 2 KiB sweep buffers.

`make boot-memory-ranges-test` checks the assembled normalizer against a byte-coverage oracle, including disjoint and unaligned spans, adjacency, overlapping exclusions, empty intervals, clipping and overflow. `make check-guest` checks the normal QEMU handoff and subsequent boot. Extending the allocator above the temporary identity map requires an explicit bootstrap allocation domain before admitting high frames.

Keep one CR3 and a straightforward identity mapping for physical RAM, core code, and mapped device regions. Manage the usable RAM described by the accepted platform map. Extend bootstrap mappings before using high RAM. Preserve distinct cacheability for RAM and MMIO and enforce W^X/NX permissions.

Add a **single global virtual allocation window** only for large contiguous CPU-visible buffers and guarded stacks. It solves physical fragmentation and permits unmapped guards without consuming physical guard pages. Known gap: per-CPU stacks (`STACK_PAGES` in `defs.inc`, 256 KiB each, carrying boot, diagnostics and the idle task on the BSP) are not yet placed in this window and have no guard pages, so a stack overflow corrupts adjacent memory instead of faulting. It is not a per-application VM system: no process address spaces, copy-on-write fork, demand-fault pager, or implicit swap. Ordinary small allocations still return direct pointers.

Back a large surface with independent frames, map them consecutively in that window, and describe the frames to virtio with scatter/gather. A 32 MiB surface must not fail solely because RAM lacks one physically contiguous 32 MiB hole.

The virtual-window allocator rejects oversized page counts before converting them to bytes. If a backing frame or a page-table frame cannot be allocated, it releases its mapped prefix through the same unmap-before-free sequence used for normal reclamation. Page-table frames are initialized before publishing their parent entry. Required boot and device mappings still diagnose exhaustion and stop rather than proceeding without a mapping. Because map_lock holders are not preempted, `vmap_alloc` claims its run in one map_lock section (the slots read `VMAP_CLAIMED`, which other searches skip and release rejects) and maps it in sections of `VMAP_ALLOC_BATCH` = 64 pages with the lock dropped between them: a 233 MiB allocation in one section held a vCPU for 0.39-0.69 s on the reference host under host memory pressure and starved the audio deadline task on that CPU (Video playback timing).

The boot allocator regression consumes all but one data frame, attempts a two-page virtual allocation in an existing table, and verifies that rollback clears the actual PTE. It then holds the remaining frame and tries to map it where a new page table would be needed, verifying that exhaustion leaves the parent entry absent. It checks frame conservation after releasing the stress allocations.

Use 2 MiB mappings for suitable stable RAM spans and 4 KiB mappings where permissions, guards, or discontinuities require them. A page split must allocate its lower table before publishing the new entry. Any unmap, permission downgrade, or backing replacement shared by CPUs requires acknowledged TLB invalidation before frame reuse. Local INVLPG is not sufficient.

The BSP-owned VMAP window reuses virtual slots with [address-ordered first fit](https://link.springer.com/chapter/10.1007/3-540-60368-9_19) over the existing physical-frame map. Each span has an unmapped page on both sides; adjacent spans can share a guard. Selection scans at most W window slots and maps P requested pages, with O(1) additional search state. This avoids both monotonic address-space exhaustion and a second occupancy index; it trades a bounded scan for the former constant-time bump.

Release clears every PTE in the span, then invalidates locally once before broadcasting the x2APIC shootdown. The BSP uses `INVLPG` for one page and reloads CR3 for a larger span; each online AP reloads CR3 to invalidate the non-global mappings and acknowledges. Only then may the BSP return the frames and virtual slots. Failure to acknowledge stops the guest rather than exposing stale translations to reused frames. Intermediate page tables may remain allocated. The memory fixture checks exact virtual slot reuse, guard spacing and rollback PTEs; the boot resize fixture runs after AP startup and exercises the acknowledged release path on both scanout backends.

Writable aliases must not defeat read-only/executable protection: executable image frames have no writable alias. Native development emits a replacement whole image through the explicit host boot handoff.

### Allocation and reclamation

The buddy allocator manages each usable extent as aligned power-of-two blocks. Split larger free blocks on allocation; merge only with a free buddy of the same order on release. Keep order/state bitmaps compact and place free-list links in free memory. Record allocation order with the owning allocation, and check it on release.

The allocator keeps one count per order (76 bytes) so empty orders cost no search. A 64 KiB bitmap indexes only free blocks, using implicit tree positions: order \(k\) occupies bits \([n,2n)\) for \(n=P/2^k\) candidates. A 1 KiB summary marks nonempty bitmap words. The selected order takes at most \(\max(1,\lceil n/4096\rceil)\) summary word probes and one indexed bitmap word, preserving lowest-address selection without examining payloads. Verify the summary against the bitmap during the invariant sweep. [Knowlton, binary buddy allocation](https://dl.acm.org/doi/10.1145/365628.365655)

Allocation order belongs to the block head. Releasing an interior frame or using an incorrect order cannot match that ownership record. Splitting and coalescing do not read or write a byte per frame on the hot path: ownership updates after lookup are O(log P), independent of payload size. The diagnostic checker still walks frame coverage to detect overlaps, misaligned heads and missing frames.

Free heads, allocated heads, reserved frames and interiors are mutually exclusive and share one ownership byte per frame. That byte validates selected free candidates and drives release validation and coalescing. This replaces the separate 256 KiB free-order array.

The index is derived from live head state, not a second owner. The diagnostic sweep verifies that every free head has its bit set and that there are no stray bits, independently recounts each order, and checks disjoint frame coverage in scratch.

A practical metadata design uses approximately two bits per node of a binary partition tree, less than four bits per base frame, plus list heads and extent descriptors. At 512 MiB, that bitmap bound is about 64 KiB. This is a budget for the proposed representation, not a universal buddy requirement. Do not allocate Linux-sized per-page records without an actual need for their fields.

Fixed-size high-frequency records use slabs. Variable strings, layout arrays, and codec buffers use TLSF arenas. Frame construction and transaction scratch use bump arenas when their lifetime is truly collective. Never reset an arena while a device, timer, or suspended caller still references it.

Maintain a small explicitly bounded reserve for interrupt/completion progress, recovery metadata, and panic output. Interrupt paths do not refill general heaps. Audio and display deadline work preallocate their working buffers.

Under pressure: reclaim clean cache pages, trim inactive slabs, complete/write back dirty data within reserved capacity, and return resource errors to requesting operations. Reclaim must not recursively require the resources it is trying to free. There is no global “kill a process” policy in this system.

### Memory checks

Validate split/merge conservation, reserved-frame exclusion, double-free detection, alignment, exhaustion, fragmentation recovery, and cross-CPU release. Debug builds poison freed records, sample guarded allocations, and check slab/free-tree invariants. Production always retains input bounds and ownership checks where failure could corrupt global state.

Buddy release rejects a frame index outside the physical domain before touching metadata. An in-domain start aligned to its power-of-two order guarantees an in-domain end because the whole domain is a power of two and no valid order exceeds it.

### Allocation ownership

Keep the existing allocator families and make their responsibilities precise. Buddy owns physical frames; slabs own repeated typed records; TLSF owns variable-sized committed buffers; arenas own short-lived grouped scratch. Virtual mapping owns address ranges and page tables. A pure container changes links and occupancy inside supplied memory but never grows its own backing store by calling the global allocator.

Typed slab examples include `RequestSlab`, `PieceNodeSlab`, `GlyphEntrySlab`, and `ConnectionSlab`. Each has a compile-time object size/alignment and constructor/reset discipline. In [runtime/mem.asm](../runtime/mem.asm) a slab cache is a caller-owned static record emitted by the `slab_cache` macro ([runtime/mem.inc](../runtime/mem.inc)); the per-CPU magazines live inside that cache record rather than in the CPU record, and fixed stranding bounds replace Bonwick's adaptive sizing and depot reaper. A bounded per-CPU magazine gives the common path local access; the shared depot owns refill and pressure recovery. Charge cached free objects to the subsystem budget, and return inactive magazines during pressure or CPU removal. A per-CPU cache is not permission to reserve maximum capacity on every CPU. [S13]

TLSF serves variable buffers with frequent individual frees. Keep bitmap/class operations concrete, verify splitting/coalescing and checked rounded sizes, and distinguish allocation failure from uncommitted backing. O(1) allocator metadata does not make a multi-megabyte zeroing operation constant-time. Deadline work obtains and touches its buffers before admission. [S14]

Cross-CPU frees return to the allocation owner in batches through bounded queues or a short locked return list. This follows the locality motivation in sharded and message-passing allocators without introducing an OS-wide message service. If a return queue fills, take the defined depot path or apply backpressure; do not leak or allocate another queue to free memory. [S15][S32]

### Concrete buffer types

Use `ByteSpan {base, bytes}` for a synchronous bounded borrow, `ByteBuffer {base, length, capacity}` for caller-owned growable bytes, concrete `SpanU32`/`SpanGlyph` for element sequences, and device-specific DMA span arrays for physical backing. Element count and byte length are different units and receive different names. Offset-plus-length checks use subtraction or checked addition; multiplying count by stride must reject overflow before accessing memory.

Most spans need no reference count, allocator pointer, type tag, or lock. Put ownership in the surrounding operation/document/stream that already knows the allocation. A retained span carries an explicit pin to that owner when required. A DMA buffer may need noncontiguous page spans even while the CPU sees one virtual range; do not require physical contiguity merely for a convenient pointer.

Choose AoS for records consumed as a unit, SoA for wide kernels that repeatedly consume only a few fields, and separate hot/cold fields when cold metadata pollutes active cache lines. For example, PCM samples belong in contiguous numeric arrays; a codec's descriptive tags do not belong between samples. Request completion state and a large diagnostic string should not share a hot cache line.

### Arenas and retained results

Each worker owns scratch arenas for parse, decode, path coverage, transform, and compression work. Give an operation a mark and a bounded region; nested operations reserve disjoint regions or restore a mark only after all borrows end. A successful result that must outlive the call is built in a persistent owner allocation or explicitly transferred. Never retain a pointer into worker scratch in a cache or document.

Sequential stages can reuse the same scratch backing when their lifetimes do not overlap. Concurrent stages cannot. Compute peak workspace from the execution DAG: sum simultaneously live regions, take the maximum across mutually exclusive stages, and add alignment/guard requirements. This yields memory sharing without relying on a global scratch lock that serializes parallel work.

Root pins for immutable content avoid copying documents into worker arenas. Large output buffers can be segmented into owned chunks to avoid reallocating and copying an entire result. Small contiguous buffers remain preferable when their simple accesses dominate. Memory reuse is based on actual liveness, not on one universal buffer manager.

### Mapping and pressure

Keep an ordered interval representation for virtual ranges and mapping ownership. The concrete range node stores only the fields needed for overlap/space queries. Huge mappings suit stable aligned spans; guarded stacks, mutable protection, and discontinuous backing require finer pages. Changing mappings shared across CPUs requires acknowledged TLB invalidation before physical reuse. This is a hardware obligation independent of the chosen native API. [R01]

Pressure recovery follows a fixed order: reject new discretionary work, reclaim unpinned clean caches, trim idle slab/magazine capacity, finish bounded pending writeback using reserved resources, and return explicit allocation failures. Dirty storage and live document snapshots are not disposable clean cache. Audio/device progress reserves cannot be consumed by a background index rebuild.

Report committed bytes, active bytes, cache bytes, retained snapshot bytes, scratch high-water marks, and quarantined DMA bytes separately. This makes reuse measurable and exposes leaks hidden by large BSS reservations. Move substantial self-test buffers to test executables or allocate/release them during selected boot diagnostics. Keep only the small boot tests required by the launch contract.

### Application memory ownership

Large-document editing uses immutable chunks and index nodes, not one growing contiguous allocation. Video editing uses a bounded decoded-frame cache and explicit reference-frame ownership. Native builds allocate per-job arenas and a shared immutable source snapshot. Large asset catalogs use page-backed indexes whose clean pages participate in storage pressure accounting. These capacities grow from active work and explicit user budgets; they do not require preallocating maximum dormant capacity at boot.

## Time scheduling and synchronization

### A clock is not an interrupt count

Use nanoseconds in a monotonic guest time domain for deadlines. Interrupt counts are diagnostics. Wall time is a separate offset and uncertainty estimate; changing the displayed calendar must not alter retransmission or audio deadlines.

For the reference machine, **the clock source is the invariant TSC, calibrated once against QEMU's HPET at boot**, with LAPIC TSC-deadline timers for per-CPU wakeups. [platform/time.asm](../platform/time.asm) computes `time_now_ns = ns_base + ((RDTSC − tsc_base) × tsc_mul) >> 32` with a full 128-bit product (the mult/shift conversion of Linux `clocks_calc_mult_shift`; the 128-bit product removes Linux's span bound, so the shift is fixed at 32 with a 64-bit multiplier). A read is `LFENCE; RDTSC` plus integer arithmetic, with no MMIO exit; the pinned host provides `constant_tsc`/`nonstop_tsc` and KVM synchronises the TSC across vCPUs. This is one concrete clock implementation.

Discover HPET through ACPI, validate its address, counter width, and period, and map it with the appropriate device attributes. Never assume a particular period. Calibration samples HPET bracketed by two RDTSCs, assigns the HPET value to the TSC midpoint over a 20 ms window, and derives both the forward multiplier and the inverse (ns to ticks) multiplier, each rounded up so a timer at `time_ns_to_tsc(n)` never fires before `time_now_ns` reaches `n`. HPET is otherwise read only by diagnostics. HPET interrupts and legacy replacement routing remain disabled. [HPET specification][R48], [QEMU HPET implementation][R49]

Do not implement a stack of speculative clock fallbacks. The boot diagnostics check the TSC clock against HPET over one second (within ±0.1%) and cross-CPU ordering (a ping-pong between the BSP and each AP; a clock read after observing another CPU's published reading must not be earlier).

The vCPU itself is a host thread that the host can hold off a CPU while it is runnable. That time passes on the TSC but executes nothing in the guest. Under KVM it is reported per vCPU as steal time: when CPUID leaf `0x40000001` offers `KVM_FEATURE_STEAL_TIME`, each CPU's `time_cpu_init` registers its 64-byte `CPU_STEAL` line (`struct kvm_steal_time`, zeroed by `cpu_alloc`) through `MSR_KVM_STEAL_TIME`. The host then accumulates the vCPU thread's run-queue delay in that line; idle (halted) time is not steal. `time_steal_ns` reads the count with the record's even/unchanged version protocol. On QEMU the KVM leaves sit at `0x40000000` when no Hyper-V enlightenments are configured, as on the reference machine. Without the feature the line stays zero and nothing is subtracted. [KVM paravirtual CPUID and MSRs][R116]

Clock monotonicity, cross-CPU consistency, pause/resume behavior and long-duration drift are acceptance tests for this implementation. QEMU virtual time, host wall time, audio backend time, and instruction-counting time are distinct domains.

### Calendar time and virtio RTC

Use the HPET-calibrated TSC for direct reads of the monotonic guest clock and the LAPIC TSC-deadline timer for wakeups. Add virtio-rtc for wall time. These devices solve different requirements; routing every scheduler timestamp through an asynchronous RTC request would add needless latency and queue traffic.

The virtio RTC protocol distinguishes clock types, including UTC, TAI and smeared UTC, and can describe optional counter correlation and alarms. The guest discovers the actual clock type and capabilities rather than assuming that clock ID zero has universal semantics. The inspected QEMU implementation provides a host-backed read clock and does not implement the protocol's entire alarm/correlation surface. Upstream clock-type details can change independently of the locally installed release. [RTC protocol definitions][R79], [QEMU RTC implementation][R80]

The wall-time operation issues configuration/capability discovery once, validates response lengths/status, then performs bounded reads using stable request/response buffers. Read the monotonic counter immediately before submission and after completion. A midpoint associates the sample with a guest time; at least half the interval is sampling uncertainty, to which host clock error must be added. Do not report nanosecond accuracy merely because the transport field uses nanoseconds.

Store wall-clock state as an epoch value, a monotonic association, a validity state and an uncertainty bound. Refresh after known host pause/resume, at appropriate intervals, and before an operation whose explicit policy depends on wall time when the bound is too large. A backward host correction updates wall time according to the selected policy; it never moves a retransmission deadline or changes elapsed CPU accounting. If time is unestablished, the UI can still run and documents can carry an unordered revision, but time-dependent policy checks cannot silently succeed. The paired-key native channel does not acquire a certificate-time dependency.

Calendar formatting uses first-party arithmetic plus compact transition data. Importing IANA timezone data as data is useful for civil-time rules; neither its C implementation nor a POSIX environment-variable interface is required. Store an absolute instant separately from the chosen display zone. For a user-entered local appointment, ambiguous repeated times and nonexistent times need an explicit native choice. [IANA timezone data][R90]

### Minimal preemptive scheduling

Use one runnable tree per CPU and a direct lock-protected migration operation. [runtime/sched.asm](../runtime/sched.asm) implements it as a treap (Seidel & Aragon, Randomized Search Trees, 1996) keyed by `(virtual deadline, task address)` and augmented with the subtree minimum eligible time, in place of a red-black tree: the same expected O(log n) insert, remove and pick, with split/merge instead of rebalancing cases. Run-queue locks are MCS locks with queue nodes in the CPU record. A CPU keeps its current execution record, runnable root, pending-preemption flag, and timer heap. Most ordinary calls do not touch these structures.

For ordinary work, EEVDF selects the earliest virtual deadline among eligible contexts, where eligibility expresses that a context is owed service. The augmented tree described below supports O(log n) selection and modification. Recompute its augmentation on every rotation. Preserve and bound lag on sleep/wakeup; yielding repeatedly must not earn extra service. [EEVDF][R07]

Specify the scheduler's arithmetic in an executable mathematical test model before assembly: weight normalization, rounding, signed lag, deadline renewal, sleep placement, and migration between CPU virtual-time origins. Periodically rebase virtual counters under the owning lock rather than relying on eventual integer overflow. A model and tests are necessary because a correct red-black tree does not imply a fair scheduler.

Audio and other periodic operations use an EDF heap with CBS budget/deadline accounting. Admit an implicit-deadline reservation only if the sum of runtime/period fractions on its chosen CPU, plus measured interrupt/critical-section margin, stays below the selected ceiling. A starting engineering ceiling of 70% leaves ordinary work and recovery headroom; it is a proposed budget, not a schedulability proof for arbitrary workloads.

Budget exhaustion delays further work until replenishment; it does not let a nominally urgent task monopolize a CPU. Deadline admission includes worst observed blocking and interrupt costs. Under a general-purpose host, these are soft real-time guarantees in the guest's measured environment. [EDF and CBS][R08]

Migration is direct shared-memory work: take CPU locks in increasing dense-CPU-index order, detach the selected record, translate its accounting, and attach it to the destination. A wakeup may set a destination flag and send a reschedule IPI. It does not serialize a message or invoke an inter-core service.

Use bounded worker sets for rendering/encoding and occasional batch balancing. Four CPUs need neither one permanent polling core nor a distributed scheduler. A spinlock holder cannot be preempted; preemption resumes immediately after the last relevant critical section exits.

### Scheduling arithmetic and runtime budgets

For an ordinary context with weight w, advance its virtual runtime by actual elapsed execution multiplied by a fixed reference weight and divided by w. Use checked wide arithmetic with carried remainder so rounding does not systematically favor frequent short slices. Maintain the runqueue's weighted virtual-time aggregate consistently with insertions, removals and reweighting. Eligibility compares a context's virtual runtime with that queue time; its virtual deadline represents its requested slice converted into the same units.

The implementation is preemptive: a per-CPU slice timer sets the reschedule flag and the IRQ return path switches. Virtual time advances by `delta_exec * NICE0 / total_weight`; lag is kept across a block and clamped on wake. The deadline class (CBS, admission bound U ≤ 0.7) is picked before the fair class. `sched_spawn_deadline(entry, arg, budget_ns, period_ns, cpu, name)` is the only way into that class: it builds the task, admits its reservation against the global per-mille total before the first wake (so its first activation is already deadline-class), and on rejection frees the stack and returns 0. Exit releases the admitted share. The boot check `sched deadline` and `sched-test` cover admission, rejection and release. Bounded stealing tries one random victim per idle pass and takes half of its unpinned eligible tasks, holding both run-queue locks in CPU-id order. [Proportional service model][S11]

`delta_exec` is executed time, not wall time. `update_curr` subtracts the steal clock's advance over the interval since the last update (`time_steal_ns`, above) from that interval, clamped to it. Steal beyond the interval is dropped rather than billed to the next task (Linux `update_rq_clock_task` under `CONFIG_PARAVIRT_TIME_ACCOUNTING`). The steal mark also advances across idle intervals. `RQ_CLOCK` stays wall time because slice expiry and CBS deadlines are wall instants. The CBS budget is charged the same steal-free time. Without this, a host preemption of the vCPU during a task's request is billed to that task as service it never received. Measured on the reference host, with vCPU 1's thread pinned to one host CPU shared with a `SCHED_FIFO` load running 10–30 ms bursts every 50–150 ms:

- Before the change, the `BOOT_DIAGNOSTICS` weighted-share check (which then counted loop iterations) failed 7 of 8 runs; the weight-1 task got 103–170 ‰ against 143 ‰.
- An instrumented build without the subtraction showed the scheduler's charged shares exact (141/286/572 ‰). Each task's execution-time deficit equalled the steal billed to it: 67 ms billed to the weight-2 task left it 260 ‰ against 286 ‰.
- With the subtraction, the check passed 10 of 10 runs, every share within 3 ‰.

A steal update that lands between the clock read and the steal read can shift that steal by one interval; this window is a few instructions. [Linux steal accounting][R117]

A context records whether it owns its stack. A spawned entry can return normally into the exit path. Exit selects a successor before marking the current context retired. The switch changes stacks before returning the retired pages to the buddy allocator, then restores the successor's machine state; the borrowed boot stack is never reclaimed by context exit.

The tree is ordered by virtual deadline and augmented with the minimum virtual runtime of each subtree. Selection descends toward the earliest deadline whose subtree can contain an eligible record. Inactive contexts must not accumulate unlimited credit, and migrated records must be translated to the destination virtual-time origin. These are essential EEVDF accounting rules, not properties supplied by the red-black tree. Validate the integer model against long runs with varying weights, sleepers, migrations and counter rebasing. [EEVDF][R07]

For periodic work, separate the budget needed to produce a period from the amount of audio/display data buffered ahead. Increasing queue depth can hide occasional delay but also increases latency. Admission counts execution time, maximum non-preemptible delay and interrupt work. A periodic operation that exhausts its CBS budget cannot borrow unbounded time just because its device is audible. Report the miss and use its defined recovery procedure. [CBS scheduling][R08]

Program the next LAPIC interrupt for the earliest pending timer expiration, current slice/budget exhaustion or periodic release/replenishment. A CPU with eligible runnable work does not enter idle. Timer insertion or an earlier scheduling event on another CPU triggers a direct reschedule/wakeup notification. CPU utilization, device queue occupancy and host wall time remain separate counters. A paused guest has not performed useful work simply because the host clock advanced.

### Timers and waits

Use an indexed heap keyed by absolute expiration and a deterministic tie-breaker. [platform/time.asm](../platform/time.asm) keeps one 4-ary heap per CPU ([lib/containers/heap_timer.asm](../lib/containers/heap_timer.asm)) keyed by absolute TSC deadlines, so the minimum is written to `IA32_TSC_DEADLINE` unchanged (callers convert with `time_ns_to_tsc` or `time_now_tsc + ns_to_tsc_delta`; `timer_retime` re-keys a queued timer in place). The scheduler leaves a still-queued request timer untouched when the same task keeps the CPU. Entries carry a concrete timer kind dispatched directly in the tick. Embed the index in the existing owner record where possible. Avoid allocating a separate object for each recurring network timeout. A TCP connection normally needs its next relevant timer, not one independently allocated timer per segment.

Timer cancellation is O(log n); firing k due timers is O(k log n). Timer callbacks perform bounded bookkeeping and wake work that needs a stack or may block. They do not decode media, parse a network backlog, or write a filesystem transaction in interrupt context.

The wait operation must atomically combine observing the condition and publishing the waiter under the condition's lock. Completion sets the state and moves the waiter to runnable under the same protocol. This prevents lost wakeups when a device completes between a test and a sleep. [runtime/wait.asm](../runtime/wait.asm) implements it: `wait_prepare` publishes WAITING, the completer leaves WAITING with one `lock cmpxchg` and wakes the parked task, and `wait_park` returns done, timed out or cancelled; completion is safe from IRQ context.

For CPU idle, use the correct interrupt-disable, work recheck, enable-and-halt sequence. An idle CPU must not sleep indefinitely after a wake event raced with its last queue inspection.

The current ring-0 CPU record is addressed through `IA32_GS_BASE`. After EOI, IRQ entry switches if the reschedule flag is set and no ticket-lock section is open (the work-wake IPI of `sched_wake` arrives this way). No task parks on a per-CPU interrupt event: the exec workers park on their own `WAIT`s, completed by whoever queues work (runtime/exec.inc wake protocol), and the BSP owner tasks each park on their own `WAIT`, which only that task's event sources complete (a ring-owner queue's MSI-X handler completes its owner `WAIT`, drivers/virtio.inc). A nested synchronous wait on an owner's `WAIT` (`gpu_wait_req`, the sound waits) re-posts the wake when it ends, because it may have absorbed one meant for the owner's loop. `sched_idle` disables interrupts, rechecks the reschedule flag, both run queues and one steal attempt, then executes contiguous `STI; HLT`, which leaves interrupts pending through the architectural interrupt shadow until halt is reached. [Intel SDM][R01]

The wake IPI acknowledges x2APIC and returns through the scheduler exit, which runs the reschedule its sender requested; it carries no payload. It preserves only the three registers used by the EOI write. A spurious vector returns without EOI because it did not enter the APIC's in-service state. Unread interrupt counters are not maintained on any hot interrupt path; this removes a shared locked increment and 2 KiB of data.

### Synchronization

Use short ticket spinlocks for shared allocator/device/runqueue state. Disable local interrupts when the same lock is acquired by an interrupt handler. Keep sleeping/blocking locks separate; never block or wait for I/O with a spinlock held. Avoid holding two subsystem locks by restructuring ownership; where two locks are necessary, document one global order.

Implemented: [platform/spinlock.inc](../platform/spinlock.inc) is the single ticket-lock source (`ticket_lock`/`ticket_unlock` and the RFLAGS-saving `ticket_lock_irq`/`ticket_unlock_irq` macros; one `LOCK XADD` per acquire, a plain-store release under x86 store ordering; Mellor-Crummey and Scott 1991). The serial console, timer heaps, lifecycle record, memory allocator, input, virtqueue state pages, network request queue and TCP connections use it; the scheduler's run-queue MCS lock is the only other spinning lock. No ticket-lock holder is preempted: acquire increments the CPU record's `CPU_PREEMPT` (`defs.inc`) and release decrements it and, at the outermost release with `CPU_RESCHED` set, runs `sched_preempt_resched` (`preempt_enable_check`); `sched_irq_exit` defers the reschedule while the count is nonzero. This replaced the map_lock-only `sched_preempt_off/on` brackets: a preempted holder of any ticket lock leaves its contenders on that CPU spinning. A ticket lock is therefore never held across a park. The filesystem lock, which is held across block I/O, is the parking FIFO `MUTEX` of [runtime/wait.inc](../runtime/wait.inc) (`mutex_lock`/`mutex_unlock`: a short ticket lock guards the held flag and a queue of stack-resident `{next, WAIT}` nodes; release hands ownership to the head waiter). Host tests that link ticket-lock users bind a per-thread CPU record through `tests/host_cpu.asm` (`host_cpu_bind`, `arch_prctl(ARCH_SET_GS)`). Interrupt entry saves only general registers: IRQ handlers and everything they call must not execute SSE/AVX/x87 ([platform/cpu.asm](../platform/cpu.asm) header), and `make irq-sse-audit` (part of `layer-audit`) disassembles the code reachable from the IRQ roots and fails on any vector instruction; `ctx_switch` saves task vector state when the IRQ exit switches. Scheduler-aware blocking locks with inheritance (below) remain a target.

Serial console lines never interleave ([platform/console.asm](../platform/console.asm)). Each writer call (`serial_print`, `serial_print_len`, `serial_putc`, `serial_hex32/64`) is one hold of the console's ticket lock. A line built from several calls (label, number, newline) is made whole by task line assembly: once the scheduler starts (`serial_lines_start`), the running task's bytes collect in its line record (`T_LINE` in the task record, `LINE_*` in `defs.inc`; the per-CPU `CPU_LINE` points at it, set by `ctx_switch`, cleared around IRQ dispatch) and reach the UART together at the newline. Another task's line, from the same or another CPU, therefore lands before or after it, never inside it. The scheduler flushes a partial line (the shell prompt) when its task blocks or exits, not when it is preempted. IRQ handlers, the idle/boot context and the panic path write straight to the UART; panic first writes the running task's pending partial line. A pending partial line longer than `LINE_CAP` (1016) bytes is written as it fills, but a single call is never split, which is why the shell echoes an accepted line and its newline as one `serial_print_len`. Before this, the DHCP report (`net: DHCP ` then the address digit by digit) could split the shell's echoed command. That broke `tls-handshake-probe-test`'s match on the echoed line. The `console lines` boot check (three tasks on two APs writing five-call lines with yields between the parts, verified by `tests/boot_probe.c`) fails without line assembly and passes with it.

Use scheduler-aware blocking locks with priority/deadline inheritance for longer sections that admitted work can reach. A realtime audio path should instead have preallocated, owned data and no filesystem or general heap lock dependency.

For a true SPSC ring, one side writes slots then publishes the producer counter; the other observes that counter before consuming slots and later publishes the consumer counter. Distinguish x86 ordinary-memory ordering from device/MMIO ordering. An SPSC structure stops being valid the moment a second producer is added. Use a short locked queue for multiple producers instead of casually adapting it into a lock-free algorithm.

Padding is selective: separate hot producer/consumer counters or independent per-CPU counters when false sharing is measurable. Do not pad every small object to a cache line. Reference counts do not protect concurrent field mutation; atomics do not automatically make a multi-field transition atomic.

## Ownership and synchronization

### Module contract

Each public entry point documents concrete arguments/results; readable and writable ranges; overlap allowance; alignment; capacity; retained pointers; state transitions; required lock/owner; clobbered registers and vector state; allocation behavior; and work bounds. An error result identifies whether output is untouched, partially produced, or complete but not durable. The contract belongs beside the shared layout and routine, not only in a distant design file.

Use unique ownership by default. A synchronous call borrows its arguments until return. An asynchronous call either transfers ownership of a concrete record or retains an explicit pin on its backing allocation. An immutable root may be shared across views/workers; one root pin keeps its reachable content alive. Reference counts are for genuine sharing, not every span or stack-local object.

An owner is a live object or execution context, not merely the source file containing an allocation. Closing an application stops new work, then cancels/drains retained work before releasing its contexts, documents, and buffers. A context passed to a pure library remains caller-owned even when several callers share one immutable input. Its mutable scratch must be distinct for concurrent invocations.

### State inventory

| State | Owner | Synchronization and reclamation |
|---|---|---|
| Hash/curve/codec/parser work | Calling operation or worker | Exclusive workspace; no global scratch; release after return |
| Render tile/path/font work | Render worker | One work region per concurrently executing job, reset after completion |
| Document root | Document owner; pinned immutable roots for readers | Sleeping edit lock for publication; explicit root pins and bounded deferred release |
| Text view, focus, selection, composition | Workspace/view owner | Single context for ordinary edits; workspace lock for cross-context publication |
| Glyph/image decode cache | Runtime cache owner | The glyph cache has one owner (the render coordinator) and needs no lock; masks are immutable once published; S3-FIFO epoch pins (pin word = current epoch) protect tile workers until `render_begin` retires the frame by advancing the epoch |
| Virtqueue descriptors and request index | Driver queue owner | Implemented: one ticket lock per queue state page (IRQs disabled) guards descriptors, rings and the head-to-request map; ring-owner queues are consumed only by their owner task (`virtio_ring_take`/`virtio_ring_republish`, [drivers/virtio.inc](../drivers/virtio.inc)) |
| Physical allocator singleton | Memory runtime | `pmm_lock`; per-CPU magazines are fields of passed CPU records |
| Shared heap/slab depot | Memory runtime | `heap_lock`/typed depot locks; remote returns bounded and drained |
| Run queue and timers | CPU execution record | Per-CPU run/timer locks; cross-CPU wake via concrete pending list and IPI |
| Storage roots/cache/commit | Storage runtime singleton | `commit_lock` sleeping; short `cache_lock`; no spinlock across disk waits |
| Entropy/DRBG | Security runtime singleton or explicitly passed stream state | `rng_lock`; reseed/lifecycle exclusion; each consumer receives distinct output |
| Lifecycle transitions | Lifecycle runtime singleton (one static record); system coordinator advances it | A ticket lock (`platform/spinlock.inc`) serialises transitions; `life_gate` is a lock-free atomic state load; no lock is held while waiting on subsystem completion |

`pmm_lock` and `heap_lock` exist in [runtime/mem.asm](../runtime/mem.asm); `commit_lock`, `cache_lock` and `rng_lock` are target lock names, not existing symbols. The implementation must put each name and its protected fields in the relevant header. Libraries containing mutable file-static counters, sentinels, initialization flags, scratch arrays, or cached “last result” values fail this contract unless the entire module is deliberately a documented locked singleton. Pure algorithm libraries should normally have no such singleton.

Use a published lock order for the few operations that acquire more than one lock. Prefer collecting work under a short lock, dropping it, then calling another subsystem. Composition code must release a driver queue lock before invoking application work. Do not let a memory refill call into storage while storage waits for memory under its commit lock. Reserve progress memory before the operation begins.

Ticket and MCS locks solve different contention costs. Use ticket locks for brief, low-contention ownership, and MCS for measured shared depots or caches with substantial contention. Both can stall if a vCPU holding a lock is descheduled. Large work belongs outside the lock. Never use a spinlock as a substitute for a sleeping durability lock. The MCS waiter node is caller-owned and cannot be reused until release finishes. [S16]

### Atomic publication and lifetime

For a caller-owned SPSC ring, only the producer writes the producer index and slot payloads; only the consumer writes the consumer index. Producer payload stores precede publishing the producer index; consumer reads follow observing it. The consumer publishes its index after finishing the slot. Separate hot indices onto cache lines when concurrent traffic justifies the padding. Bulk reserve/commit avoids one publication per PCM sample.

Specify the memory-order proof in terms of the x86 memory type and actual instructions. Ordinary write-back RAM, MMIO, write-combining memory, locked operations, and streaming stores have different rules. CPU publication ordering does not itself define device DMA visibility or flush persistent storage. Device barriers must follow the actual transport and memory mapping. [R01][S30]

Do not free an object merely because it was removed from an index. It must also have no active reader/job/device pin. For document roots and cached immutable data, explicit pins give visible retained-memory accounting. Broad epoch/RCU reclamation is not selected for the whole OS: a paused native context could indefinitely delay reclamation. The read-mostly index specialization uses a tightly scoped epoch domain with bounded quiescent points and an explicit retained-byte limit. Stalled-reader tests must stop admission before exhausting that limit; this is not an unbounded global reclamation service. [S31]

## Asynchronous execution and device I/O

### Request organization

Use concrete `BlockRequest`, `NetTxRequest`, `SoundPeriod`, and `GpuRequest` records. Their headers share the *definition* of lifecycle operations where semantics match, but the records contain only the fields needed by that device. Dense descriptor IDs index a queue-owned request array. There is no map from opaque universal handles to another layer of request objects.

A small common logical completion core may contain a 32-bit state, 32-bit flags, 64-bit result, waiter pointer, and absolute deadline: 32 bytes at alignment 8. A concrete request can embed those fields through a source macro. Device-specific descriptor heads, scatter spans, status bytes, and retained allocations follow in its own layout. Do not force every request into a cache-line-padded 128-byte superclass. Measure contention and pad only independently written hot fields.

The lifecycle is:

```text
prepared -> queued -> device-owned -> completed -> reclaimed
                   \-> submission failed -> reclaimed
device-owned -> cancellation requested -> completed or reset acknowledged
                                             -> reclaimed
```

Completion means the relevant owner no longer uses the buffer. Network TX completion ends device ownership; it does not prove remote receipt. A storage write completion ends that command; durable publication additionally requires the defined flush sequence. A GPU command completion may not be the same event as display scanout retirement. These meanings remain concrete instead of being hidden behind one “done” callback.

Submission validates buffer bounds, alignment, writable device regions, descriptor capacity, and request state. It reserves the whole chain before publishing any part, fills descriptors and request-index entries, publishes the available index with the required ordering, and batches notification. Completion validates the used ID and length before following any pointer, removes exactly one active request, stores its result, and returns its descriptors exactly once. Queue-full is explicit backpressure; it does not allocate an unbounded staging queue.

### Waiting without lost wakeups

The scheduler provides a concrete park token. A waiter prepares the token, takes the request owner's lock, rechecks terminal state, links the token only if work remains, drops the lock, and commits parking. Completion removes linked waiters under the same owner lock and notifies them after dropping it.

Preparing, notifying, and committing the park must be a defined state machine. Notification of a still-running `PARKING` context records a pending wake; it must not enqueue that context for simultaneous execution on another CPU. Committing a park saves the context under the scheduler's switch/run-queue interlock before another CPU can run it. A pending notification causes park to abort or immediately become runnable. A terminal request discovered during registration aborts the prepared park without sleeping.

Test every interruption boundary: before prepare, after prepare, while registering, after unlocking, before context save, after save, and during cross-CPU wake. Exactly one completion detaches the wait record. Scheduler cancellation must not leave a pointer to a reclaimed stack frame in a request.

An immediate operation still uses a direct call and fast terminal-state check. It does not traverse a worker queue merely because the system supports asynchronous work. A blocking convenience routine submits the same concrete request and waits on it; it does not implement a second polling protocol.

### Timeout and cancellation

A timeout is a caller deadline, not permission to reuse DMA memory. Before publication, cancellation can remove a queued request. After publication, mark cancellation requested and retain the buffer until device completion or acknowledged queue/device reset. The virtio specification explicitly ties the end of device queue access to completed reset. [S30]

Implemented contract ([drivers/virtio.inc](../drivers/virtio.inc)): `virtio_await(request, deadline)` parks the submitting task on the request's wait record when the queue has an MSI-X vector and a task exists, and otherwise drains the used ring itself until the deadline (boot context, or the vectorless virtio-rtc queue). A request still pending at the deadline becomes ABANDONED and keeps its descriptors and buffers; the driver then calls `virtio_reset_device`, which waits for the device to acknowledge reset (bounded at 10 s), retires every request still mapped on any of its queues as CANCELED (waiters receive ECANCELED), unpublishes every ring-owner slot (the driver republishes after queue setup), and frees all request descriptors. Only then does the driver re-initialise the device and release the abandoned buffers. A device may legitimately complete requests while draining for reset; those complete normally. Verified by `tests/ring_probe` (host, deterministic retirement) and `blk-timeout-probe-test` (QEMU null-co backend slower than the deadline).

If a wait returns a deadline result before physical completion, the still-live request and pin remain owned by a runtime operation record, and the API makes that retained ownership explicit. Do not return while the device still references a caller stack buffer that is about to disappear. Closing a document or app waits for its outstanding operation owner to drain.

When queue reset is supported by the selected device, reset only that queue. Otherwise the deliberate recovery operation is whole-device reset with all affected requests failed and retained until acknowledgement. This follows actual hardware capability, not software backward compatibility. Failed reset keeps quarantined memory and marks the device unusable; no fake successful completion or speculative reuse.

### Execution queues

Ordinary execution uses EEVDF. Order runnable contexts by virtual deadline and augment each subtree with the minimum virtual start/eligibility value. Search the earliest deadline whose start is eligible, skipping ineligible subtrees. This provides logarithmic selection; simply taking the root of a deadline heap and rejecting it is insufficient when another eligible context is buried below it. Charge actual elapsed service, define join/sleep/weight-change lag rules, and normalize counters under a proven arithmetic rule. [S11]

Periodic audio and selected display work use per-CPU EDF/CBS reservations. Admission sums reserved utilization with margin for interrupt and scheduler work on that CPU. Account budgets when work is split into jobs and when it blocks; waking must not create free replenishment. Background work cannot borrow an exhausted reservation through another task. Host scheduling remains outside the guest's guarantee, so audio must handle late service without memory corruption or infinite catch-up. [S12]

Compute work uses bounded concrete deques: one owner pushes/pops locally, thieves claim from the opposite end. Use the proven Chase–Lev family ordering and last-element race protocol, adapted and verified for the chosen x86 instructions. Fixed backing storage avoids resize-array reclamation. Define counter rollover under quiescence and test it with small synthetic counters. A full deque returns backpressure or runs a dependency-safe job inline; it never silently drops work. [S10]

Rendering, decoding, hashing batches, indexing, and native compilation each have a concrete job payload. Their dispatch belongs to the whole-image worker entry, above the shared scheduler and the routines it calls. Group enough work that dispatch cost is small; tasks should not be one pixel, one sample, or one syntax token. Dependencies use a remaining-predecessor count and a concrete adjacency array. A static or constructed DAG is checked for cycles by indegree traversal in O(vertices + edges), with bounded storage. Completion publishes outputs before releasing dependents.

Implemented graph representation ([lib/containers/dag.inc](../lib/containers/dag.inc), threading program phase 2): a graph is three caller arrays, `DAG_NODE[n]` (32 bytes: `kind u16`, `flags u16` with `DAG_F_FRAME_PRIO`, `npred u32`, `succ_off u32`, `nsucc u32`, `arg0`, `arg1`), the successor indices `u32[]` and the per-run countdown `remaining u32[]`. `dag_check(nodes, n, succ, nsucc_total, work u32[2n])` validates every successor range, requires `npred` to equal the in-degree (a repeated edge counts each time) and runs Kahn's traversal, O(V+E) time and no memory beyond the caller's work: `DAG_OK`, `DAG_E_RANGE`, `DAG_E_PRED` or `DAG_E_CYCLE`. `dag_reset` copies `npred` into `remaining` before each run. `make dag-test` compares the classification with a three-colour DFS on 20,000 random graphs (self loops and repeated edges included) and covers each error and the work/reset bounds.

Implemented executor ([runtime/exec.asm](../runtime/exec.asm), contract [runtime/exec.inc](../runtime/exec.inc), threading program phase 3). One `exec_worker` task per CPU, BSP included (`system/work_dispatch.asm` spawns it pinned in `workspace_start` and `ap_main`), runs the nodes of submitted `EXGRAPH` records. Each CPU record carries two bounded Chase–Lev deques of 256 `EXREF`s (`slot << 32 | node`): frame priority (`DAG_F_FRAME_PRIO`) and bulk, with top and bottom on their own cache lines. The x86-TSO ordering follows Lê et al. (PPoPP 2013): plain stores publish a push, pop stores bottom with `XCHG` before loading top, and steal and the last-element race decide through `LOCK CMPXCHG` on top. Fixed storage means no reclamation. A retiring node decrements each successor's `remaining` with `LOCK DEC`. The first successor that becomes ready runs next on the same worker (work-first bypass, as in oneTBB and Taskflow); the others are pushed, and a full deque runs the node at once. The node that retires the graph's last pending node frees the table slot (64 graphs, claimed with `LOCK BTS`) and completes the owner: `wait_complete` for `EXO_WAIT`, `media_submit` for `EXO_MEDIA`. `EXG_ERR` keeps the lowest failing node index with its status (atomic minimum); after the first failure the remaining nodes retire without running.

Submission never touches a deque from outside its worker. `exec_prepare` gives every root one start token. `exec_start` queues a single start-token `EXREF` on a lock-protected injector, which holds at most one entry per table slot and so cannot overflow; the worker that takes it releases the roots. Cross-graph dependencies (`exec_add_external_dep`) are continuation cells from the dependent graph's pool, pushed with `LOCK CMPXCHG` onto the source node's head in `EXG_CONT` (futures/continuations as in Taskflow and folly). Retirement swaps the head with a sealed value, and a registration that finds the seal reports the source already retired. Idle workers spin up to 64 steal rounds, frame deques of every victim before any bulk deque, from a random victim. They then park on their `WAIT` with a sleeper bit, using a Dekker-style fence on both sides so no wakeup is lost; the last spinner that finds work wakes another sleeper. Expected time is T1/P + O(T∞) for a greedy work-stealing scheduler (Blumofe and Leiserson, JACM 1999). Two deliberate departures from a central design:

- Each graph names its own node runner (`EXG_RUN`) instead of one `EXK_*` jump table in `system/`. Runtime submitters (render, image cache, filesystem) may not import `system/`, and the runner is the graph owner's fixed concrete dispatch.
- Joining parks the submitter (`exec_run`) instead of helping. Only workers run nodes, so participant scratch is `base + cpu * stride` with no extra slots for owner tasks; the joiner's CPU is not lost because its own worker runs there.

`exec_run_serial` runs a graph in index order (builders emit topological indices) when the table is full. `make exec-test` runs `tests/exec_test.c` at 2, 4 and 8 host threads, each thread a CPU through its GS record. It checks:

- random DAGs from four concurrent submitters: exactly-once, predecessor order, and no shared scratch;
- a 1,000,002-node ladder whose every level races owner pop against steal for the last element;
- a 1,000-way fan-out past the deque capacity;
- the lowest-failing-node rule;
- 20,000 small graphs with injected `sched_yield` in nodes and in the `WAIT` double;
- continuation registration racing retirement;
- the `EXO_MEDIA` owner;
- the full-table fallback.

120 consecutive runs at 2, 3, 8 and 16 threads passed.

**Components that stay serial (threading program phase 10.5).** Each of these keeps one task or one caller thread; none emits executor nodes. The reason is one of two: the work per natural unit is smaller than a node's dispatch (graph submit, a worker wake when one sleeps, the join), or each step depends on the previous step's result, so there is nothing to split without changing the output.

- Audio mixing (`runtime/audio.asm` `audio_fill`). One period is 256 frames for at most 16 sources (`SND_PERIOD_FRAMES`, `AUDIO_SOURCES`), inside `audio_task`'s 1 ms CBS budget every 5.333 ms. Waking even one worker and joining it would put a cross-CPU wake on the device deadline path in exchange for a few microseconds of SSE work. The deadline task, not throughput, is what protects playback. Reason: dispatch cost exceeds work.
- Opus decode (`lib/media/codec_audio.asm`, `opus_range.asm`, `opus_celt.asm`, `opus_silk.asm`). A packet is at most 120 ms and normally 20 ms. The range decoder's state after each symbol is the input to the next symbol (RFC 6716 §4.1 [R95]). Across packets, the CELT overlap-add, the SILK LPC/LTP histories and the packet-loss concealment carry state from one packet into the next. Reason: inherently serial within a stream, and one packet's work is too small for a node.
- FLAC decode (`lib/media/codec_audio.asm` `flac_decode`). Frames are independently decodable (RFC 9639 §9 [R39]), but frame starts are found only by a sync-code scan validated by the header CRC-8, so a split needs a serial scan pass first. A frame (typically 4,096 samples) decodes in microseconds, and playback decodes only `PLAYER_STEP_FRAMES` ahead of a 1 s watermark. Reason: dispatch cost exceeds work.
- Media analyze (`apps/media_cmds.asm` `app_media_analyze`, the `audio-analyze` command). It is a one-shot shell command over at most `MEDIA_SPAN_BYTES` (8 MiB) of input: FLAC decode (above), a mono fold, then an STFT whose spectral summary accumulates running sums in frame order. Running the STFT frames as parts would change the floating-point summation order, unless `repro_reduce_f64` were introduced for a diagnostic command. Reason: dispatch cost exceeds work at this size, and the serial order is the output contract.
- CDC gear hash (`lib/compression/cdc_u8.asm`). The recurrence `hash = (hash << 1) + table[byte]` restarts at every boundary, and where the next boundary can occur depends on where the previous one fell: the minimum-size skip and the normalized mask switch at the average (FastCDC [S43]). Boundaries found in parallel from arbitrary offsets would differ from the serial ones. The parallel work in backup is the per-chunk hashing after the boundaries are known (phase 8.8). Reason: inherently serial.
- SAT (`lib/numeric/sat_u32.asm`, CDCL). Unit propagation over the implication graph is P-complete (Horn-SAT [S212]). Each conflict's learned clause and backjump level determine the next decision (Eén and Sörensson [S133]), and a portfolio of solvers would not give the deterministic result the library contract requires. Reason: inherently serial.
- A* (`lib/graph/astar_u32.asm`). Node expansion order is defined by the open-set priority queue: each pop depends on the relaxations of every earlier pop, and with a consistent heuristic that order is what makes the first goal pop optimal (Hart, Nilsson and Raphael [S213]). Target queries on the graphs this OS builds expand few nodes, so a parallel open set would cost more in synchronization than it saves. Reason: inherently serial, and dispatch cost exceeds work.
- Dominators (`lib/graph/dominators_u32.asm`, Lengauer–Tarjan [S111]). The algorithm requires a DFS numbering, and lexicographic DFS order is P-complete (Reif [S214]). The semidominator pass then walks vertices in reverse DFS order through link/eval forests. Control-flow graphs from the toolchain are small; the toolchain parallelizes across objects (phase 10.4), not inside one. Reason: inherently serial.

### Timers and network growth

Use one indexed exact timer heap per owning CPU for wakeups, precise deadlines, and the next device watchdog. Timer nodes contain their heap index, owner, deadline, and a concrete event kind. Cancellation removes the real entry. Monotonic nanoseconds are independent of wall-clock adjustment.

The coarse wheel serves large neighbor-cache, idle-connection, and cache-expiry populations with an explicit tick quantum. A 64-by-4 wheel has 256 bucket heads; occupancy bitmaps skip empty buckets. Nodes embed links for O(1) cancellation after bucket lookup. Advancing after a long pause processes actual occupied buckets/expired records with a bounded work budget and schedules continuation. It does not spin through every missed millisecond. A precise timer arms the next wheel service; audio deadlines never enter the coarse wheel. [S05]

Network connections stay local to an owning CPU where possible. Batched RX processing, per-owner packet pools, a concrete connection hash, and a range tree for reassembly/TCP gaps reduce shared-state traffic. RX buffers retained above the driver are replaced from a bounded reserve before posting capacity disappears. Retransmission pins immutable payload bytes until acknowledgement, independently of device TX completion. No generic stream wrapper is inserted around each packet header.

### Connection and CPU scale

The normal network design admits many concurrent connections under shared byte credits. A starting 512 MiB configuration allows 2,048 connection slots and an 8 MiB packet/reassembly budget within device/runtime allocations. A 512-byte base connection record would use 1 MiB; its actual header must prove that bound or the slot count must be adjusted explicitly. Payload is charged separately. Advertising a 64 KiB receive window on every connection without reserving backing would already promise 128 MiB, so each window reflects granted credit rather than a per-connection maximum copied blindly across the table.

Use 2 KiB receive slots for the selected normal-MTU path, concrete ownership lists for RX/retained/retransmit states, and bounded coalesced gap nodes. Large immutable sends retain source spans and replenish a bounded descriptor window. Per-peer and total caps limit fragmented input, handshakes, unacknowledged bytes, and coarse-timer work. Do not let a quiet connection pin an entire packet pool. Expiry/cancellation removes the actual index/timer nodes and releases each pin exactly once. Batch ingress work under a service quota, then return to scheduling; a full network queue cannot monopolize a CPU.

Per-CPU run queues, timer heaps, worker deques, magazines, and trace buffers are allocated from one CPU-record layout, with frequently written producer/consumer fields on separate declared cache lines. Cross-CPU wakes and remote frees use bounded transfer records. The work owner remains responsible for its payload after a steal; the thief owns execution scratch. Test one, two, four, and higher selected vCPU counts, including a descheduled lock holder and a stopped thief. Per-CPU capacity contributes `CPU_count * local_capacity`, so increasing CPUs never silently multiplies an uncapped cache.

## QEMU devices and asynchronous I/O

### Complete selected device inventory

Use modern PCI transport for the selected virtio devices. The table is the implementation scope, including the less visible devices that a complete environment needs. Queue counts describe this selected configuration; feature negotiation still validates what the device actually exposes.

| Function | QEMU device | Concrete guest work | Queues used |
|---|---|---|---|
| Persistent disk | virtio-blk-pci-non-transitional | Read/write/flush, capacity, discard/zero policy, independent request lifetime | One request queue; more only after measured contention |
| Display | virtio-gpu-pci, modern enabled | Resource creation/backing, transfers, scanouts, cursor, resize and fences | Control and cursor |
| Network | virtio-net-pci-non-transitional | RX/TX buffers, link/configuration, chosen offloads and protocol handoff | One RX/TX pair; control queue only with selected control features |
| Keyboard | virtio-keyboard-pci | Capability discovery, complete reports, held keys and LED status | Event and status |
| Absolute pointer | virtio-tablet-pci | Axis limits, coordinate mapping, buttons and wheel | Event and status |
| Relative pointer and touch tests | virtio-mouse-pci / virtio-multitouch-pci | Shared input decoder with actual advertised axis/contact behavior | Event and status per instantiated device |
| Playback and capture | virtio-sound-pci | Stream discovery, format/period negotiation, control lifecycle and PCM | Control, event, transmit and receive |
| Entropy | virtio-rng-pci-non-transitional | Refillable seed buffers, short completions, seed gating and rate limits | One request queue |
| Calendar time | virtio-rtc-pci | Discover clock semantics and read wall time asynchronously | Request queue; no alarm feature selected |
| Fatal notification | pvpanic-pci | Report supported panic/shutdown events to the host | Small MMIO register, not virtio |
| Restore detection | vmgenid | Generation tracking and coordinated resume procedure | ACPI/shared data, not virtio |
| Monotonic time and wakeups | TSC (HPET-calibrated) and local APIC | TSC conversion and TSC-deadline wakeups | Registers, not virtio |
| Bootstrap diagnostics | Existing q35 serial device | Bounded text and binary diagnostic records | Port/register access, not virtio |

The installed QEMU 11.1.3 binary exposes these device models, including virtio-rtc and virtio-multitouch. A paused machine containing the main disk/display/network/input/sound/entropy/RTC/panic/generation set was constructed and enumerated successfully while revising this design. This validates device availability and the selected launch properties; it does not establish completed guest drivers.

Do not instantiate both relative and absolute pointing devices for ordinary desktop use unless the UI has a real reason to distinguish them. The reference desktop uses a keyboard and absolute tablet. Relative pointing and multitouch have dedicated functional fixtures and use the same concrete input implementation.

**Pointer decision.** The reference desktop keeps the absolute tablet as its
pointer: its advertised `ABS_X/ABS_Y` range is mapped once into scanout pixels
with checked integer arithmetic, clamping, and floor division, so the cursor is
independent of device-specific coordinate units. A relative virtio mouse is a
dedicated fixture using the same pointer snapshot; it is mapped with a fixed
one-count-to-one-pixel gain and saturating accumulation. Dynamic control-display
gain can improve pointing performance, but the published functions depend on
device resolution, event timing, and display geometry that virtio input does not
provide; adopting one without those inputs would make behavior arbitrary.
Buttons and wheel are decoded once in the input driver and consumed from the
snapshot; the UI owns the mapped cursor position and submits coalesced moves to
the virtio-gpu cursor queue with a zero hotspot matching the arrow tip.
Complexity is O(1) per event and per snapshot; storage is one fixed snapshot and
one device record. [Virtio GPU][R103] [Input event codes][R104]
[QEMU virtio input][R105] [Casiez and Roussel, UIST 2011][R106]

### PCI discovery and register access

Enumerate only the segment/bus ranges described by validated MCFG records. Calculate ECAM addresses with checked segment, bus, slot, function and register bounds. Inspect the proper header type to determine multifunction enumeration. Record vendor/device IDs, revision, class, BARs, capability locations and the chosen interrupt assignments.

Firmware-assigned BARs are the starting allocation. Determine their actual apertures during a quiescent discovery phase or verify them against the pinned machine's declared apertures; never infer an aperture from a convenient mapping length. If size probing writes a BAR mask, save and restore the complete BAR pair and command state while decoding/bus mastering is disabled. Handle 64-bit BAR pairs as one resource. Do not probe a live driver-owned BAR.

Walk conventional capability chains with a visited-offset bitmap and a maximum count. Validate each capability's complete byte range and its embedded BAR index before mapping. A virtio capability names a range inside a BAR; that range, not the entire PCI address space, bounds common, notification, ISR and device-specific accesses. Read/write widths and field offsets come from the modern transport layout. [Modern virtio PCI definitions][R66]

Keep RAM cacheable and device register pages appropriately uncached. Device-visible buffer addresses are guest physical addresses. A pointer in the global virtual allocation window is not automatically a DMA address. Convert each backing span explicitly and combine adjacent physical spans when legal.

The reference machine has no IOMMU and all executing guest code is trusted. Do not negotiate address-translation requirements that the guest has not implemented. This is a concrete DMA address model, not a claim that the device has been isolated from guest memory.

### Initialization state machine

Implement one auditable initialization routine whose device-specific portions are direct calls:

| Phase | Required action | Exit condition |
|---|---|---|
| Quiescent | Mask delivery, reset status and wait with a real deadline | Device acknowledges reset |
| Identified | Establish transport and driver ownership | All required capability ranges are valid |
| Negotiated | Read offered feature banks; write only the selected supported intersection | Required bits present and feature acceptance confirmed |
| Configured | Read coherent configuration; allocate queues and persistent buffers | All addresses, lengths, indices and device limits validated |
| Routed | Install dispatch state and program usable vector/table entries | Every unmasked source has a live handler |
| Ready | Publish initial RX/event buffers and enable device operation | Driver-ready status accepted; owned queues are live |

The status handshake is concrete: write zero and observe reset, set ACKNOWLEDGE (1), add DRIVER (2), write the negotiated feature banks, add FEATURES_OK (8), and read back acceptance before configuring queues. Add DRIVER_OK (4) only when queues and completion handling are ready; notify published work afterward. Preserve accumulated bits during this progression. FAILED (0x80) reports initialization failure; DEVICE_NEEDS_RESET (0x40) enters the defined recovery path. Do not continue normal I/O after failed feature acceptance. [Status and transport feature definitions][R102]

Feature numbers can exceed 63. Size the feature representation for the highest feature this implementation understands and read the corresponding selector banks; do not assume every selected feature bit fits two words. Unknown offered features stay unselected. Device-specific config reads use the generation protocol where required, with a bounded retry rather than a torn mixed-version configuration.

On setup failure, unwind only resources the device cannot still access. A partially enabled device goes through acknowledged reset before freeing published memory. Ordinary device absence is a profile-validation error with an identifiable device/function; it is not an invitation to try legacy virtio or an unrelated emulated controller.

### Feature policy

Select split rings for the reference implementation and require VERSION_1, feature 32. ACCESS_PLATFORM (33) remains unselected under the declared direct guest-physical address model. Implement EVENT_IDX (29) for interrupt and notification suppression, accepting it only when offered. INDIRECT_DESC (28) stays unselected: no request in the selected device set needs more than three chained descriptors, so indirect tables would add an allocation per request without relieving ring pressure. The fixed release profile records the selected result. A bit numbered f is in selector bank floor(f/32), at position f modulo 32; transport and device features share this negotiated space. [Transport features][R102], [Ring features][R67]

Leave packed rings, in-order completion assumptions, notification-data extensions, administration queues, device suspend and queue-local reset unselected in this profile. Whole-device reset is the defined recovery path. A measured replacement can change the selected protocol globally. Supporting a feature bit changes ownership and ordering obligations; setting it without those algorithms is incorrect.

A split queue with Q entries uses approximately `26Q + 12` bytes for its three wire areas including event fields, before alignment. Packed format uses approximately `16Q + 8`. At Q=256 the raw difference is 2,564 bytes. Request records, payloads, indirect tables, alignment and active-head lookup remain additional memory in either design. The selected split format is not an assertion that packed rings are universally slower. [Ring layout definitions][R67]

### Queue and request representations

Use one shared queue record for wire mechanics and concrete containing records for each device. Do not reserve four queues in every tiny device merely because sound uses four.

| Queue field group | Stored because |
|---|---|
| Transport/device pointer, queue index, size and mask | Locate the exact device and bounded ring |
| Physical wire addresses and CPU pointers | DMA and CPU views may differ |
| Next available index, last consumed used index, free descriptor count/head | Track ownership and modular progress |
| Active-head lookup | Map a completed descriptor head to the caller-owned request in O(1) |
| Notification address and selected suppression state | Kick the actual queue with correct ordering |
| Owner CPU, lock and interrupt assignment | Serialize mutation and bound concurrent drains |
| Reset generation and draining state | Prevent software work from a retired queue touching a reused record |

A device request contains its result state, wait attachment if any, buffer spans, descriptor ownership and device-specific header/status. The caller retains it through completion. No generic heap allocation is required for a synchronous read whose request fits in the waiting caller's preserved stack. Such a stack cannot be destroyed while the request is live. Recurring streams and event buffers use stable preallocated records.

Implemented ([drivers/virtio.inc](../drivers/virtio.inc)): each queue has one of two completion modes. `VQ_MODE_REQUEST` (blk, rng, rtc, sound control) allocates descriptors from a free stack plus bitmap and maps the used head to its embedded `VREQ` in O(1); the MSI-X handler or a polling `virtio_await` completes it. `VQ_MODE_RING_OWNER` (input events, GPU control and cursor, sound periods, net RX/TX) gives the driver every descriptor as a fixed slot that is never allocated or freed: the MSI-X handler only completes the owner task's `WAIT`, the owner reads (id, length) pairs with `virtio_ring_take` and handles each slot in place, and `virtio_ring_republish` puts a batch back in the avail ring under one lock acquisition with one notification. Both modes parse the used ring in `vqs_used_next`, which checks `used.idx - last <= size` and validates every id. The GPU control queue holds 31 inline command records plus one large-attachment record, each owning a fixed two-descriptor slot, so all 32 fit QEMU's 64-entry control queue (`GPU_REQ_MAX`, [drivers/gpu.asm](../drivers/gpu.asm)).

Allocate descriptor indices from an intrusive free chain in the descriptor table or a compact companion index array. Reserve the whole chain before publishing any part of it. Roll back all unexposed indices if reservation fails. Ordinary descriptor reservation/release is O(d) for d descriptors, not O(1) merely because finding a completed head is O(1). Indirect descriptors reduce consumption of main-ring slots; filling and reclaiming their d entries still costs O(d).

For split rings, descriptor, available and used regions require 16-, 2- and 4-byte alignment respectively, with each region physically contiguous as required by the device. Payloads may be scattered. Select a nonzero power-of-two queue size within the advertised maximum; the slot mask is size minus one. Keep driver-written and device-written hot regions separate enough to avoid unnecessary cache-line ownership traffic. [Ring layout][R67], [Virtio transport specification][R03]

### Submission and completion algorithm

Under the queue's ownership lock, submission reserves descriptors, fills all readable/writable spans with correct direction flags, records the active request, writes the available head and advances the 16-bit publication index. A device-readable header must precede any writable status area as required by that command. Zero all reserved wire fields. No published descriptor may point to a parser scratch buffer whose lifetime ends on return.

The publication order is data, descriptors, available entry, available index, notification decision, notification write. Use explicit assembly barriers justified for coherent x86 RAM and the selected MMIO accesses. Event suppression requires ordering before inspecting the peer's event threshold, not merely a compiler barrier. The notification address is the capability base plus the queue notification offset multiplied with checked width; verify the final register width fits inside the capability range.

Completion observes device progress before reading its elements and modified buffers. Compute the index difference modulo 2^16 and reject impossible progress beyond the queue's outstanding bound. Validate the descriptor head is active, its result length fits device-writable storage, and the command status is meaningful. Detach completion bookkeeping under the lock, then wake or directly continue work after releasing it. Callback reentry must not encounter the request half-removed from the queue.

Use the specified modular event-threshold rule when event-index suppression is selected. Tests must cover index wrap with a threshold on each side of the wrap, not just a long steady run. Completion order is not presumed to match submission order. The active-head table supplies identity without scanning all requests.

For ordinary coherent write-back RAM on this x86 profile, use aligned ordinary stores for payload/descriptor/publication fields; x86 store ordering preserves their relative order. After publishing the available index, a store-to-load barrier is required before reading suppression state and deciding whether to notify: an explicit MFENCE is a conservative selected implementation. Completion's ordinary aligned used-index load precedes consumption of its data under the x86 acquire-order argument. Device/MMIO operations remain separate from ordinary RAM. Non-temporal stores are not used for device-owned buffers in this profile; introducing them requires an additional ordering proof.

The event-index decision is the unsigned 16-bit comparison `(new - event - 1) < (new - old)`, with both sides reduced modulo 2^16 and progress bounded by queue capacity. Notification rearming similarly stores the desired event threshold, orders that store before a fresh progress read, and resumes draining if work raced with the rearm. This closes the otherwise possible lost-notification window. [Event index arithmetic][R67]

### Interrupt routing and bounded draining

Provision one configuration vector plus the required queue vectors when the device supports that arrangement. A queue's MSI-X field contains a table-entry number, not an x86 interrupt-vector number. Program entries while masked, install IDT/dispatch state, validate readback, and unmask only after the queue is ready. Configuration-change events must remain observable even when RX is idle.

Implemented routing: [platform/cpu.asm](../platform/cpu.asm) passes vectors `MSIX_FIRST..MSIX_LAST` to `irq_device` in [runtime/irq.asm](../runtime/irq.asm), which compares the vector with the GPU's `PCI_CONFIG_VECTOR` (direct `gpu_config_irq`) and otherwise loads the queue state page from `virtio_vector_queue` (written at queue setup) and jumps to `virtio_queue_irq`. There is no handler function-pointer table and no registration call from drivers. The range is 96 vectors (0x40-0x9F, `defs.inc`) so per-CPU multi-queue devices fit. `virtio_setup_queue(pci, queue, r8d = cpu)` programs each queue's MSI-X entry with the x2APIC id of the named logical CPU (`CPU_APIC` of `cpu_data[cpu]`); every current queue targets CPU 0, and configuration-change vectors stay on the BSP.

The intended counts are block 2, GPU 3, network 3 for one RX/TX pair, keyboard 2, tablet 2, sound 5 and entropy 2. Input status completions can share the input device's assigned drain. Check the actual table size; a default count of two on a four-queue sound device is not a four-vector allocation.

RTC is low-frequency control work. The inspected QEMU RTC PCI wrapper does not expose the same configurable vector property as the selected high-throughput devices. Use bounded used-ring polling from the wall-clock operation, with scheduler waits between polls and INTx disabled. This is the selected RTC behavior, not a legacy interrupt fallback for other devices. Never spin for milliseconds in an interrupt-disabled section. [RTC PCI binding][R81]

Network and bulk completion drains use a packet/descriptor count and a time budget. After the budget, wake the existing worker and let urgent work run. To rearm notifications, publish the threshold/enable state, perform the required ordering and recheck progress. If more work raced with rearming, continue or schedule another drain. This applies the useful interrupt/polling principle without importing a Linux execution layer. [Bounded network polling][R23]

Input completions are handled in place: each event queue is ring-owner, slot i is descriptor i naming the 8-byte event i of a fixed event page, and `input_poll` on the input owner task handles each taken event and republishes the batch ([drivers/input.asm](../drivers/input.asm)). Audio completions make the next preallocated period available. Neither path waits for a compositor, codec, disk write or formatted log. Per-CPU queue duplication is introduced only if measured traffic justifies the extra descriptors, buffers and synchronization.

### Reset removal and resource retirement

For reset, stop new submissions, mask completion delivery, record which requests have uncertain outcomes, reset the device and wait for acknowledgement. Then reclaim buffers, descriptor tables and software completions from that generation. Requests blocked on a retired device receive explicit errors. A generation number protects against stale software references; only device quiescence protects against continued device access.

GPU recovery uses one acknowledged whole-device reset. Queue setup then reuses and clears the guest ring storage before enabling it; issuing queue resets after the full reset would add handshakes without retiring any additional device work.

Configuration changes such as display resize, link state, stream availability or block capacity must be handled at the operation boundary. A shrinking disk cannot silently truncate a mounted volume. A disconnected audio input cannot keep returning fabricated samples. A removed input device releases held state and capture before its record is reclaimed.

Whole-machine hotplug policy is not required for this static reference machine. Device reset and configuration changes are still required: a static PCI slot does not make its state immutable for the lifetime of the OS.

## Disk and persistent storage

### Block transfer design

Retain virtio-blk: it is the direct, purpose-built disk path on this platform. NVMe emulation would add another protocol without a demonstrated benefit to the guest's required behavior. Multiple disks can use a small array of the same concrete records.

Read capacity and negotiated block geometry. Keep a checked translation between native filesystem block numbers and the device's sector units. Validate start, count, byte length, alignment, descriptor limits, and overflow before submission.

Use scatter/gather, independent request/status records, and a bounded depth. Start measurement at 32 outstanding block requests, then tune from throughput and tail latency. Merge adjacent operations only when it preserves ordering and deadlines. SSD-style virtual storage does not justify a mechanical-disk seek elevator.

Interactive reads and metadata commits must not sit indefinitely behind bulk writes. Use small bounded batches and a simple deadline/order rule on the concrete pending requests. Never reorder a flush past the writes whose persistence it establishes.

### Block command implementation details

Use one command header, the data spans and a writable completion status per block request. Reads give the device writable data buffers; writes give it readable data buffers. The capacity and command sector positions use the protocol's 512-byte units even when a larger logical block size is advertised. Translate the native 4 KiB block index with overflow checks before submission. [Virtio block definitions][R73]

A request may be split by segment count, segment size, queue capacity or native scheduling budget. The caller sees one concrete operation with an actual completed length and status, while its constituent device requests retain their own ownership. A failed partial write is not reported as atomic; filesystem CoW supplies atomic publication above it. Do not add a second copying block buffer merely to gather noncontiguous input when descriptors can describe it directly.

Serialize a durable flush after all writes belonging to the commit have completed. The next commit must not make the prior commit's flush ambiguous through uncontrolled parallel publication. A single filesystem commit writer makes this straightforward while unrelated reads remain concurrent. Record errors from both data writes and flush completion.

Enable discard only with a defined relation to filesystem reclamation. An extent is discardable after its last durable owner and active-reader pin are gone; snapshot-retained data is not free. Discard is a space-management hint, not proof of secure erasure. A later read of discarded space must not be assumed to return zero unless the selected device contract guarantees that behavior. WRITE_ZEROES is a distinct operation whose limits and unmap behavior are validated.

The synchronous driver borrows the caller's physical data span without copying. An uncertain completion closes admission and acknowledges a transport device reset before the span can return to its caller; inability to establish DMA quiescence is fatal. The discard and write-zeroes paths carry the sector only in their single range descriptor, with a zero sector in the command header. Command construction is constant time with fixed storage.

Before publication it rejects empty or out-of-capacity ranges by subtracting the start from capacity, checks read/write length against the split-ring descriptor's 32-bit byte count, and checks the single range against the device's advertised discard or zero limits. Those admission checks take constant time and require no allocation.

Native sparse objects represent holes in extent metadata; reading a hole synthesizes zeros without disk I/O. Preallocation reserves actual physical blocks and reports its effect on free capacity. Distinguish sparse length, allocated bytes and snapshot-retained bytes in the user-facing inspector.

### Durable completion

A successful write completion means the virtual device has accepted the write according to its cache contract; it does not necessarily mean power-loss durability. The filesystem's durable commit waits for the appropriate flush completion. A CPU memory fence cannot flush host storage.

Pin a QEMU cache configuration that honors guest flushes, record the host storage arrangement, and test injected flush failures. `cache=unsafe` is unsuitable for durability validation. QEMU's snapshot mode is useful for disposable fixtures, but is not evidence of durable writes to the base image. [QEMU block options][R22]

Claim durability only under an explicit storage failure model: completed flushes persist earlier required writes; unflushed writes may be lost/reordered/torn; flushed sectors do not later change unless media corruption is injected separately. A host filesystem or device that lies about flushes defeats that model.

### One cache

Maintain one ownership system with concrete metadata-page and decoded-content caches for persistent data. A document view can borrow or pin its data; do not keep an untracked second “file cache” and then a third identical storage cache.

Use keyed block lookup and S3-FIFO eviction metadata ([lib/containers/s3fifo_cache.asm](../lib/containers/s3fifo_cache.asm)) for clean eligible blocks. A cache hit increments a 2-bit frequency without moving a list node. Dirty, pinned, or device-owned pages are ineligible (held pins); writeback operates separately with its own memory reserve. An eviction scan is bounded and returns "no reclaimable entry" to the caller when everything is pinned.

Sequential scans receive limited admission/read-ahead so a large export does not evict all interactive documents. Cap speculative read-ahead and cancel it when the access pattern changes. S3-FIFO's small probationary queue already removes one-hit blocks after about a tenth of the capacity of newer inserts; the web-cache results that motivate it are not an assumption that it is already the best filesystem cache for this workload. [S3-FIFO][R18]

### Cache identity and writeback control

Index cached data by volume identity, physical block/range and the relevant immutable version identity. Never satisfy a new allocation's read from a cache entry left behind by a different previous owner of the same disk block. Retiring or reusing a block invalidates the appropriate stale entry under the same ownership protocol.

CoW dirty pages belong to a particular transaction. A reader of an older immutable root cannot observe a half-modified cache page merely because its logical object offset matches. Keep clean shared data and privately constructed transaction pages distinguishable in the existing page records, without a second general caching framework.

Use high/low dirty-memory thresholds and reserve enough descriptors and clean buffers to finish the oldest admitted commit. Bound background writeback batches. A bulk import yields when it reaches its admitted dirty budget so an interactive save can acquire its reserved progress resources. Flushing every tiny metadata modification separately would defeat the purpose of an atomic change set.

## Filesystem and transactions

### Native persistent objects

Implement one filesystem with native object IDs, named collections, byte streams, typed attributes, and explicit atomic change sets. A document is a persistent object; its title and placement are metadata. Views retain its stable ID across renames.

Use 64-bit monotonic object IDs that are not reused within a volume's identity. An in-memory pointer is not an on-disk identifier. Keep names as validated UTF-8, normalized to a selected NFC rule, with case-sensitive equality. UI search may offer different matching; it must not silently change identity or cause ambiguous overwrites.

Expose direct operations such as reading an object range, replacing content, enumerating a collection, and committing a group of edits. Names are resolved by native routines; no per-process file descriptor table or universal “everything is a file” interface is needed.

Ordinary content, metadata, names, allocator state, and retained snapshot roots participate in the same commit. An editor can atomically publish the new content, title, and collection placement. It should not need a Unix-specific temporary-file/fsync/rename recipe. Research shows why leaving persistence ordering implicit at the application boundary is fragile. [Application crash consistency][R20]

### Filesystem design comparison

| Candidate | Strength | Runtime and correctness tradeoff | Decision for this OS |
|---|---|---|---|
| In-place trees plus write-ahead log | Local updates and explicit replay | Log/data ordering, checkpointing and retained snapshots become separate mechanisms | Useful alternative, not selected for native document snapshots |
| CoW extent trees with atomic root publication | Natural immutable reads, snapshots and multi-object edits | Path copying, fragmentation and delayed reclamation must be budgeted | Selected common persistence mechanism |
| Append-only log-structured storage | Sequential construction and simple append path | Cleaning can amplify writes and compete with interactive work near full capacity | Do not make cleaning the foundation of every document save |
| LSM-style indexes | Batched insert-heavy indexing | Read/space amplification and compaction scheduling | Not selected for the primary object/extent store |
| Flat tables/bitmaps only | Compact direct lookup for fixed bounded universes | Global movement/scanning and poor growth for variable names/extents | Use where bounded, not as the whole filesystem |

This is an architectural comparison, not a claim of benchmark superiority. CoW is selected because one coherent mechanism can serve document revisions, explicit transactions and recovery. Its allocation/reclamation proof is mandatory; snapshots are not a justification for hidden unbounded metadata. [Shadowing and clones][R19]

### Selected structure

Use 4 KiB checksummed metadata pages and extent-based data allocation with CoW B+ trees. High fanout reduces device reads; packed entries reduce pointer overhead. Organize actual indexes for objects by ID, names by collection/name, content extents by object/logical offset, and allocation/reference state. These are concrete indexes, not a generalized database plugin API.

Use full ordered keys on disk; do not make a randomized in-memory hash the only persistent identity. Variable-length names use packed leaf records with bounded lengths. Choose node occupancy and split/merge rules once and test adversarial insertion/deletion patterns. The selected rules: a 4 KiB page holds at most 62 leaf entries (16-byte key, 48-byte value) or 160 internal children; insertion splits a full node into halves; deletion borrows one entry from an adjacent sibling that holds more than half, otherwise merges with it, and replaces a one-child root by its child, so every non-root node stays at least half full and a delete costs O(B log_B n) entry moves and O(log_B n) page writes (Bayer and McCreight 1972; Comer 1979). Internal entry i bounds child i from below for i >= 1; slot 0 is never a bound and lookups binary-search only slots 1..count-1. `fs_check` verifies page checksums, levels, key order, separator bounds and occupancy on every live and retained tree; the host `fs-fuzz-test` drives 100,000 random insert/delete operations against a model, including ascending, descending and random emptying of three-level trees.

For CoW trees, update the path from the changed leaf to the root. Do not maintain mutable sibling pointers that accidentally modify an older snapshot. Ordered iteration can keep a traversal stack and visit successor leaves through the immutable tree. Search takes O(log_B n) page visits; scanning k records adds proportional output work.
Internal search must return the selected child slot, not a key-comparison result: returning the comparison sends keys between separators into the wrong subtree. Structural checks must read each root's actual level, because a split root is no longer at level zero. These invariants are verified by creating, listing, reading, checking and deleting a full page of files.

Implemented ([runtime/fs.asm](../runtime/fs.asm)): tree walks borrow cached pages instead of copying them. `fs_page_borrow` returns the resident cache slot (CRC checked once per cache fill, without writing the shared page) pinned with an S3-FIFO held pin, and `fs_page_release` unpins it; published and transaction-written pages are never rewritten in place until a collection frees them, so a borrowed page is stable while its root set is pinned (see "Concurrent readers, writers and unit graphs"). `bt_lookup_root` descends holding at most one borrow and returns a pointer to the 48-byte value inside the borrowed leaf plus that leaf for release; only a writer stages the value into its operation record's `FO_VALUE` for `bt_insert`. Ordered iteration uses a caller-owned cursor (`bt_cursor_seek`/`bt_cursor_next`/`bt_cursor_prev`/`bt_cursor_close`, `BTC_SIZE` = 8 + 16 × `FS_MAX_DEPTH`) holding the root-to-leaf path of borrowed pages, so a full scan borrows each page once: O(n) entries over O(n/B) pages instead of O(n log_B n) for a root lookup per entry. Extent reads, dictionary reference checks, the extent checker, shrink and name-tree scans use cursors; the only remaining callback is the public `fs_scan_tree` name-tree visitor, itself a cursor loop. The garbage collector and the checker copy no page either: `gc_mark_tree` and `check_tree` borrow each tree page and hold it while visiting its children (one pin per level, at most `FS_MAX_DEPTH`), GC borrows the anchor and the checker borrows the allocation bitmap (`fs_block_borrow`, a pinned unvalidated cache page), and all borrows are released before the GC commit; only `bt_insert`/`bt_delete` copy pages, because they edit the copy into a new block. Extent validation has one owner per check: `fs_extent_check` (record bounds, representation and dictionary field) serves the read batches, `fs_unit_load` and the checker; `fs_unit_load` adds dictionary preparation, the payload read and the stored CRC (read batches stage payloads and their decode nodes check the stored CRC the same way); `fs_frame_decode` owns the frame, decoded-length and decoded-CRC checks; and `check_extent_entry` adds only the checker's allocation-bitmap and duplicate-run checks. Each failure stores a distinct `FS_ERR_*` in the operation record's `FO_ERR`. Host tests (`fs-check-test`, `fs-fuzz-test`) assert zero copied bytes (`fs_copy_bytes`) and no pinned slot after `fs_check`/`fs_gc`, and that each extent corruption is rejected by its owning check, with reads reporting the same stage.

Copy-on-write storage has real costs: write amplification, fragmentation, free-space accounting, retained versions, and space needed to finish an update. It is selected for explicit atomic changes, recovery, and document snapshots, not because CoW magically makes every write atomic. [B-trees and shadowing][R19]

### Disk representation

The new format should define these fields before the first formatter is implemented:

| Record | Required content |
|---|---|
| Volume header | Format identity, volume identity, block size, capacity, fixed checksum definition, immutable format parameters |
| Commit anchor | Generation, transaction-root location and checksum, anchor checksum, volume identity |
| Transaction root | Generation, roots of all indexes, allocation/reference accounting root, retained snapshot catalog, commit metadata |
| Tree page | Type, level, generation, entry count, used length, checksum, bounded packed entries |
| Data extent | Logical offset, physical block range, stored/logical lengths where different, checksum reference, encoding identifier if applicable |
| Persistent object | Stable ID, content root/extent reference, collection/name metadata reference, length, type and revision |

Use fixed endian encoding and explicit offsets. Never persist raw pointers, allocator headers, incidental FASM padding, or a memory dump of a live record. CRC32C is appropriate for accidental corruption detection; it is not authentication against an attacker who can rewrite checksums.

Two separately located, checksummed commit anchors retain the latest two recoverable roots. A generation is accepted only after structural and checksum validation, not just because its integer is largest. A 4 KiB anchor write is not assumed atomic.

### Byte layout and transaction working state

Use fixed little-endian integers on disk, independent of in-memory structure padding. A metadata page has a fixed header followed by a bounded slot directory and packed entries. The header identifies volume/page kind, level, generation, used bytes, record count and checksum coverage. Every offset is relative to its containing page or an explicitly named extent, never an absolute guest pointer.

Select CRC32C for metadata-page and stored-extent corruption checks, with exact byte order, initialization/finalization and checksum-field exclusion frozen in the format. Implement the algorithm in assembly and compare independent vectors. SHA-256 supplies content/backup identities where stronger collision resistance is needed. Authentication of native transport remains a separate cryptographic property. A CRC is not an authenticity check, and a checksum stored next to damaged data cannot prove provenance. [CRC32C definition][R100]

For a 4 KiB metadata page with a proposed 64-byte header and 32-byte fixed internal entries, the raw internal fanout ceiling is 126. Variable keys, slot arrays and minimum occupancy reduce real fanout; measure those layouts rather than claiming 126 for every node. With two 126-way internal levels and the selected seventy-two-record extent leaves, the full tree indexes 1,143,072 extent records. Minimum occupancy and other tree layouts change this illustrative capacity; the extent leaf layout is derived separately below.

Use separate ordered indexes for object IDs, collection/name pairs, logical data ranges, free extents and sharing state. A stable object ID is persistent identity, not a mandatory handle lookup for every in-memory access. Open native views can retain a direct pointer to an owned in-memory object record plus its revision.

The transaction working set contains its reservation, modified nodes, new data ranges, reference deltas, retired ranges and root candidates. Group edits to the same node before final page construction. A batch changing k adjacent keys can share upper path copies; worst-case unrelated updates still incur O(k log_B n) tree-page work. Scratch buffers are released together only after device writes and commit completion no longer reference them.

### Commit protocol

1. Validate the change set and reserve its worst-case data/metadata capacity, including tree splits, allocator changes, and reference updates. Perform overflow checks before reservation.
2. Build new data extents and metadata pages in previously free space. Existing committed roots stay immutable.
3. Write all new data and dependent metadata, including the new transaction root. Wait for successful completion and flush.
4. Write the older anchor slot with the new root and generation. Wait for successful completion and flush again.
5. Publish the committed root to live readers under a short lock and report durable success.
6. Retire superseded allocations only after they are unreachable from both retained anchors, all snapshots, and all pinned read roots.

This ordering is the proposed design, derived from shadow-paging principles. Its correctness depends on the flush model above. It deliberately separates “new root prepared” from “commit acknowledged.”

If power fails before the anchor commit, recovery chooses the previous valid root. A torn new anchor fails validation while the other remains available. If power fails after the second flush, the acknowledged commit must survive. If the caller loses the response after durability, the outcome may be committed; a transaction identifier lets the caller query that outcome instead of blindly replaying a non-idempotent edit.

Never free a block merely because the newest root stopped referring to it: the older anchor is still a valid recovery root. Updating an anchor releases its old reference only in a later safe accounting step. Transaction roots must describe a conservative allocation state that includes all still-retained roots.

### Reclamation and snapshots

Use transactional reference accounting for shared tree blocks and data extents, with delayed updates batched inside the committing change set. Durable references from retained anchors and snapshots count in that persistent state. Active-reader pins remain in RAM and delay reclamation; reading does not write a persistent reference count. Snapshot creation retains a root; overwriting a shared tree node produces a new node rather than mutating it.

Deleting a snapshot can traverse many records and is not O(1). Make reclamation resumable with a persisted cursor and bounded work per commit. Releasing the last reference to a node schedules bounded examination of its children. Apply the same accounting to reflinked extents; checksums alone cannot tell whether an extent is still owned.

The free-space tree itself uses blocks. The bounded reservation and allocation-closure construction below accounts for those blocks before publication. A transaction must finish within its admitted reservation or abort without altering a committed root, including when the volume is nearly full.

Begin with one commit writer holding a sleeping lock while necessary; readers pin an immutable root. This gives coherent multi-object transactions without a general MVCC engine. The commit lock must never be required by audio/display deadline work. Group small edits into a bounded durability batch with an explicit maximum wait; do not delay a requested durable commit indefinitely.

### Reclamation without allocator recursion

The allocator and sharing metadata must account for the blocks that hold their own updated representation. Make this explicit with an allocation closure step: reserve a bounded extent, build the prospective metadata including allocations taken from that reserve, and iterate only within a proven upper bound until the representation's own block needs are covered. Any unused reservation remains allocated to the reserve until a later safe commit releases it. Abort before publication if the proven capacity cannot be met.

The selected scheme is the bounded reservation/closure construction. A fixed separately accounted metadata arena was considered, but would impose another capacity/growth mechanism on the format. The reservation bound and termination argument must be established against the frozen node layouts before the first writer is accepted. A generic “emergency pool” without exact accounting is insufficient. Do not make the implementation discover the circularity by failing on a nearly full disk.

Durable reference counts describe persistent edges and retained roots. Reader pins live only in RAM and delay physical reuse after persistent reachability ends. Track both conditions before returning an extent to free space. Deletion cascades are processed in bounded resumable batches; a shared extent is not freed merely because one snapshot was removed.

### Concurrent readers, writers and unit graphs

Implemented ([runtime/fs.asm](../runtime/fs.asm), contract [runtime/fs.inc](../runtime/fs.inc), test `fs-concurrency-test`). Writers (every operation that commits) serialize on `fs_wlock`, a parking MUTEX held across device I/O. Readers (`fs_read`, `fs_stat`, `fs_find`, `fs_list`, `fs_scan_names`, `fs_snapshot_list`, `fs_space`, `fs_check`) never take it: each pins the published root set for the whole call, so one read returns bytes of exactly one committed generation, and a long read, scan or check never blocks a save.

Publication. The root set `{generation, object/name/extent roots, bitmap, next id, snapshot catalog}` is an immutable 832-byte `FS_RS` record in a four-entry ring (slot = generation mod 4) with a reader count per slot on its own cache line. A reader loads `fs_generation`, increments the slot's count with `LOCK INC`, and keeps the pin only when `fs_generation` is unchanged; otherwise it drops the count and retries. A commit, after its anchor flush, waits until the next slot's count is zero (its previous occupant is four generations old), copies the transaction's root set into it, and publishes the generation with `XCHG`. The locked increment orders the count before the recheck and the exchange orders publication before the writer's later count loads, so either a reader's recheck fails or the writer sees its count. A seqlock was rejected: readers hold their root set across device I/O and decoding, so a retry-on-change reader could repeat whole reads under a steady writer, and it would still need a separate pin to delay reclamation.

Reclamation is epoch based (Fraser, "Practical lock-freedom", Cambridge UCAM-CL-TR-579, 2004, section 5.2.3) with the commit generation as the epoch. Blocks are freed only by `fs_gc`, whose new bitmap keeps everything reachable from the current generation and the retained snapshots. Before committing it, `fs_gc` waits until the counts of every slot except the current generation's are zero; a reader of the current generation reaches only kept blocks, so no reader can follow a pointer into a block the commit frees and a later transaction reuses. Waits park the writer on one static WAIT armed with `XCHG`; the unpin that brings a count to zero completes it. Cost: two locked operations per read, O(1) memory, and a collection that waits at most for reads already in flight.

Block cache. `fs_cache_lock` (ticket, never held across I/O) guards the S3-FIFO context and per-slot state. A miss inserts the key as FILLING with the filler's pin and reads outside the lock; other borrowers of the block queue a waiter node and park until the fill ends, so concurrent readers share one device read. A failed fill, or a write to a borrowed block, turns the slot STALE: new borrowers wait, and the last release removes the key and wakes them. Commits no longer flush the cache: copy-on-write keeps published and transaction-written blocks immutable until collection, the drain above keeps freed blocks unreachable, and a reused block's write drops its old entry. Page validation computes the CRC with the checksum field read as zero, without writing the shared page.

Dictionaries. Prepared Zstandard dictionaries live in four cache slots keyed by the content identity of the dictionary's unit (`XV_PHYS`, `XV_ALLOC << 17 | length`; a generation never repeats within a mount), FILLING while one pinner loads them and read-only once ready, shared by concurrent decoders. Every operation pins at most one dictionary at a time (a read batch ends where another dictionary begins), so a pinner that finds every slot busy waits for an unpin without deadlock. Seals, restores and remounts need no invalidation beyond mount and format.

Operation records. All per-operation scratch is in a caller-owned `FS_OP` (`FS_OP_SIZE` = 790,528 bytes, page aligned, identity mapped because its arena and pages are DMA buffers): keys and values, the copied root-to-leaf path, page scratch, the transaction bitmap and visited set, one serial node scratch (Zstandard decoder context and a 64 KiB unit), the read batch descriptors and graph, and the 512 KiB staging arena. Entries that need it take it in R9; `fs_stat`, `fs_find`, the scans, `fs_space` and `fs_sync` use only their stack frames. ui_task owns `ui_fs_op` (the boot context uses it before ui_task exists), media_task `media_fs_op`, the backup commands `backup_fs_op`; the lifecycle task only flushes (`fs_sync`) and needs none. Helpers reached from more than one task (`player_load`, `video_next`, `imgc_load`, `imgc_media_step`, `imga_open`) take the record from their callers.

Unit graphs. Per-unit work runs on the executor ([runtime/exec.inc](../runtime/exec.inc)) as one graph per batch with owner kind `EXO_FS`. A read batch has one `FSN_DECODE` node per staged unit (EXK_FS_UNIT_DECODE: stored CRC, decode or raw copy, decoded CRC, delivery), using per-CPU node scratch shared by every filesystem graph (a worker runs one node at a time). A write batch has one `FSN_ENCODE` node per unit (EXK_FS_UNIT_ENCODE: hole test, plain and dictionary candidates, padding, both CRCs), each in its own encode-pool slot; the pool has min(participants, 8 MiB / `ZSTD_CWORK_SIZE`) = min(CPUs, 6) slots of 1.45 MiB, which is the admission cap on concurrent encodes, owned by the writer lock. Allocation, payload writes and extent-tree inserts stay serial on the writer in unit order after the join, so the image does not depend on the schedule; the host test compares a serial and a parallel run byte for byte. A single node, a full executor table, and a caller that cannot park (boot context before the scheduler, `sched_started` = 0) run the graph with `exec_run_serial` on the operation's own node scratch, never a worker's. Storage quiesce in the lifecycle coordinator waits with `exec_owner_idle(EXO_FS)` until no filesystem graph holds an executor slot before flushing.

Verification: `fs-concurrency-test` runs three reader threads (whole and random-range reads of stable objects, self-describing churn versions that fail when a read mixes generations, name lookups, scans, space and snapshot reports, and `fs_check` on pinned root sets) against a writer that replaces, creates, partially writes and deletes objects, snapshots, deletes snapshots and collects; after each collection every block the published bitmap frees is poisoned on the device double, and any later device read of one fails the test. Removing the collection's drain makes the concurrent `fs_check` reject a pinned root set within a second. Unmeasured: guest throughput of batched reads and parallel encodes, and reader latency under a draining collection.

### Recovery and maintenance

Recovery validates anchors and roots, checks the selected allocation/reference state, and mounts the last complete state. It does not automatically discard a newer damaged state and pretend no data was lost. Report corruption and expose a read-only recovery view when necessary.

Production mount checks the native header magic ("AAFS", the format identity; the header carries no version field), block size, checksum, and persisted capacity before selecting an anchor. It does not reformat an unmountable volume. A missing magic permits first-use provisioning only after the already-read header and the rest of the managed extent are proven zero by successful reads. That exceptional path streams 64 KiB batches through existing storage scratch, taking linear time in the managed capacity with no additional allocation. Mount failure stops startup before admitting workspace writes; the separate read-only recovery view remains a design requirement.

Mount reads the two fixed adjacent anchors in one request and orders the validated records by generation. It reads and validates the preferred root once, consumes that page directly, and reports when a damaged root forces fallback to the other anchor. Healthy work is constant with no additional scratch. On the same disk and KVM profile, QEMU `query-blockstats` measured total boot reads to workspace readiness dropping from 7 requests and 25,088 bytes to 4 requests and 16,896 bytes.

Before publishing root state, mount also rejects an impossible snapshot count, a zero next-object ID, and live tree or bitmap references outside the allocatable block range. This bounded validation reads no additional blocks; it is not a full reachability or allocation audit.

`device-zero-sectors` and `device-discard-sectors` operate only on sectors outside the mounted volume. `system-devices` reports the unmanaged half-open interval in 512-byte sectors. The shell checks the filesystem's exclusive end before calling the driver; the driver still checks the device capacity and negotiated limits.

First-use provisioning flushes the initial metadata and anchor before writing the volume header, then flushes the header before admitting writes. It does not rewrite the already-zero alternate anchor. An interruption before header publication leaves nonblank unprovisioned media that startup refuses rather than silently retrying.

The offline checker traverses every reachable object/tree, validates order/range/checksum/reference invariants, detects cycles and duplicate exclusive ownership, and reconciles allocation records. A full check is O(reachable blocks + metadata edges), plus index-building costs; it must not need all file contents in RAM.

Provide explicit snapshot creation/deletion, scrub, backup/export, restore, and free-space reporting. Scrub detects corruption; without a second good copy it cannot repair arbitrary damage. A snapshot on the same virtual disk is not a backup.

Restoring a retained snapshot changes the three visible tree roots without rolling back physical allocation ownership or the volume's next object ID. The restore transaction starts from the current committed bitmap, which includes pages owned by newer snapshots and by the pre-restore root needed for crash recovery. Space that is no longer reachable is reclaimed separately. A native test restores an older view, creates a document with a new ID, then restores the newer snapshot and checks its original contents and allocation.

The implemented reclaim operation uses a [rooted mark pass](https://www.cs.tufts.edu/~nr/cs257/archive/john-mccarthy/recursive.pdf) over live and retained copy-on-write metadata. It builds a new bitmap, not new trees. A visited bitmap is reused per tree kind so shared snapshot pages are expanded once for that kind. Extent leaves mark physical runs during the walk; no object or extent records are copied to collection arrays. The current anchor target and each retained bitmap remain allocated until publication. Bad addresses, unreadable metadata, impossible node bounds or invalid physical runs abort before a replacement root is written.

For fixed page size the mark takes O(W + S + V + E + P) work: W bitmap words, S retained snapshots, V visited metadata pages across the three kinds, E visited child links and P page marks from extent runs. It builds the bitmap and its visited set in the writer's operation record (`FO_BITMAP`, `FO_SEEN`), with O(tree depth) saved registers on the stack. `size runtime/fs.o` measured BSS falling from 2,754,560 to 919,552 bytes. The boot test forces a read failure on a root reachable only through a retained snapshot, verifies the generation is unchanged, then retries and checks the published filesystem.

All B-tree page reads use the same address, magic, level, node-kind, entry-count and checksum gate before a lookup, walk or mutation can interpret entries. A boot fixture recomputes a valid checksum for an oversized node and verifies lookup still rejects it.

The native space report counts valid bits in the bitmap of one pinned root set and derives free blocks from the same count. It uses one `POPCNT` per 64-bit word ([Intel SDM][R01]), masks the final partial word, and borrows the cached page without copying it into transaction scratch. Work is O(ceil(blocks / 64)) and extra scratch is constant.

Whole-volume deduplication, RAID, distributed storage and compatibility filesystems do not serve the selected native workloads and receive no permanent metadata allocation.

### Transparent Zstandard storage
Every ordinary object read/write uses the same logical-byte interface. Compression belongs between immutable logical content and physical extent allocation. Applications, document pieces, snapshots, search, media, and the backup walker observe identical decoded bytes. A compressed unit is a storage representation, not an application-visible compressed-file type.

Use 64 KiB logical units, 4 KiB physical allocation pages, and one independent Zstandard frame per compressed unit. A short final unit records its exact logical length. All-zero units are holes; absence of an extent produces zeros within the object's declared length. Metadata tree pages and boot/recovery essentials remain directly readable, avoiding a decoder dependency before storage metadata can be validated. The storage encoder emits known-size single-segment frames without a second frame checksum; the extent supplies integrity coverage. A unit of an object bound to a sealed dictionary object is stored as a frame encoded against that dictionary when this needs fewer pages than both the raw bytes and a plain frame (a tie keeps the form without a dependency). Its extent records the dictionary object ID, the frame carries the matching Dictionary_ID, and decoding uses the dictionary object of the extent's own root set, so a retained snapshot keeps every dictionary its extents need. Reject concatenated/trailing frames, skippable frames, oversized windows, and frames whose Dictionary_ID is not the extent's dictionary at this storage boundary. These are native input bounds, not an old-format compatibility policy. [S51][S52]

The extent key is the concrete pair `{object_id:u64, logical_unit:u64}`. A proposed 40-byte, 8-byte-aligned extent value contains two u64 fields (`physical_start`, `allocation_identity`) and six u32 fields (`logical_bytes`, `stored_bytes`, `physical_pages`, `representation`, `stored_crc32c`, `decoded_crc32c`). The representation is exactly raw or Zstandard; holes have no payload record. No pointer or encoder setting is persisted. A 64-byte leaf header plus seventy-two 56-byte key/value entries fills a 4 KiB extent leaf exactly. Derive these offsets and capacities in the storage `.inc`; assert size, alignment, overflow limits, and the actual page instance. Internal-node fanout is derived independently.

Physical allocation uses free runs indexed by start and augmented by largest available run. Allocate exactly `ceil(stored_bytes / 4096)` pages, split the selected run, and coalesce adjacent free runs on release. Do not round the allocation back to the logical unit size or a buddy power of two. Physical addresses identify contiguous runs; the block driver submits their pages directly with scatter/gather for memory buffers. A full 64 KiB unit requires between one and sixteen physical pages, or no pages for a hole. A single compressed extent does not cross arbitrary old allocated ranges to create an undocumented fragmented chain.

Accept compression only when it saves at least one physical page after rounding. For logical length `u`, encoded length `c`, and page size `P=4096`, select Zstandard only if `ceil(c/P) < ceil(u/P)`. For example, 65,536 bytes becoming 63,000 bytes still uses sixteen pages and is stored raw; becoming 60,000 bytes uses fifteen pages and qualifies. A tail occupying one page cannot save a page through compression alone. This rule measures allocated bytes, not a percentage of payload bytes. Btrfs provides a useful independently implemented precedent for bounded compression units and the random-write/metadata tradeoff; its mount options, on-disk format, and compatibility policies are not adopted. [S55]

The write sequence is concrete:

1. Pin the source object root and acquire a bounded preparation slot. For a partial unit, read and verify the old representation, decode once, apply all coalesced changes to that unit, and zero bytes introduced by extension. A complete overwrite needs no old read.
2. Detect a hole, or run the storage Zstandard encoder with capacity of one page less than the raw extent. An encoder capacity result at that bound selects raw bytes. Other errors abort the write; a reported success must satisfy the bound before any pages are allocated.
3. Once the representation is known, reserve its actual data pages and worst-case metadata/accounting pages. Outstanding preparations and transaction-private extents have named owners. Reserve raw capacity if allocation must be promised before encoding; compression savings cannot stand in for a capacity guarantee.
4. Write the chosen payload, zero unused bytes in its last allocated page, compute both stored and logical checksums, and construct the new extent record. Publish data, extent mapping, object length, allocation deltas, and reference deltas through the existing root/anchor commit.
5. Report success only at the operation's declared durability boundary. Retain old extents while an old root or reader can reach them. Release preparation memory after its I/O pins end.

Prepare CPU-intensive compression outside the global commit lock using pinned immutable input. Validate the edited root/operation preconditions when merging the prepared extents into a transaction; resolve a conflicting writer explicitly. Large writes stream through bounded preparation slots and transaction-private staged extents rather than retaining every decoded unit in RAM. Allocation reservations prevent different transactions from claiming the same pages. A crash before publication leaves no reachable partially compressed object; recovery reclaims unreachable private writes according to the ordinary allocation model.

A cold read locates its unit in O(log_B extent_count) page visits, validates physical bounds and the stored checksum, decodes to a bounded destination, checks exact consumption/output length and the decoded checksum, and only then publishes the bytes to consumers. The output buffer is also the frame history for a contiguous independent decode; do not allocate a second copy of it. A small read of a compressed unit can require up to 64 KiB of decoding. For a one-byte request that is 65,536 decoded bytes, not a constant-factor claim independent of access size. Adjacent reads share the decoded unit; uncached random reads and tiny rewrites are explicit benchmark cases.

The extent reader and filesystem checker submit each contiguous payload run as one virtio-blk read into the operation's staging arena (`FO_ARENA`). Payloads bypass the metadata cache. This eliminates up to sixteen cache-buffer copies and reduces up to sixteen waits to one per run. `fs_read` publishes the runs of a whole batch (up to `FS_BATCH` = 32 units whose stored payloads fit the 512 KiB arena and share at most one dictionary) with `blk_submit_deferred`, notifies the device once with `blk_kick`, then finishes the requests in order with `blk_finish`; a request the driver rejects ends the round, the submitted ones finish and the rest go out in the next round. Every completion status is checked before checksumming or decoding. The extent reader does not retain decoded units across requests.

`fs_read` seeks one cursor to the object's first unit and advances it per unit, and moves each byte once: a raw extent's verified stored bytes are copied straight to the caller, a compressed unit the request covers whole decodes straight into the caller's buffer, and only a partial compressed unit decodes into node scratch for slicing; holes and bytes past a unit's logical end read as zeros. The CRC check, decode and delivery of each staged unit is one executor node of the batch's graph. `fs-copy-count-test` (host, `BOOT_DIAGNOSTICS` copy counter) checks that a 1 MiB raw read copies each byte exactly once, and `fs-fuzz-test` reads every live object fully and at random ranges against its model.

Metadata cache replacement invalidates the victim before reading and publishes the new tag only after successful block completion. A failed fill never serves either tag, and a retry goes back to the device. Bitmap-read failures abort allocation or restore instead of using stale scratch.

Extent writes likewise submit one contiguous block request. Invalidate overlapping metadata cache entries in one pass whether the request succeeds or fails, and poison the transaction on failure before any root can be published. Flush and anchor ordering are unchanged. The crash fixture still journals and can tear each constituent block, including one in the middle of a submitted run.

A complete 64 KiB overwrite skips the old extent lookup as well as the old payload read. The replacement or hole removal still updates the tree through its normal checked mutation; only partial writes need to look up and merge the old bytes first.

Shrinking a sparse object seeks to its last retained unit in the committed extent tree, walks only stored mappings for that object, and applies normal CoW updates to the private root. Only an unaligned boundary can require a payload read and rewrite. With tree height $h$ and $k$ affected mappings, this uses $O((k+1)h)$ page visits, existing bounded cursor scratch, and constant extra stack state; cost does not depend on the length of holes. Compared with rebuilding the full tree or maintaining a second index, the seek preserves unrelated subtrees and adds no resident index. [B-trees and shadowing][R19]

Buffered document saves and replacement commands publish new bytes, exact length and distant tail removals in one `fs_replace` transaction. A partial final replacement unit starts zeroed rather than reading content being replaced. Existing objects need one anchor publication and its two flushes rather than separate truncate and write publications. The operation reuses the write-unit buffers and sparse extent cursor; for input size $b$, $u$ written units and $k$ removed mappings, it uses $O(b)$ byte processing plus $O((u+k+1)h)$ tree page visits, excluding compressor-specific work. New-name creation and streamed backups remain separate operations.

The boot filesystem and backup checks share a transient RAM-disk fixture. Its 4 MiB disk, 2 MiB crash baseline and 512 KiB journal data occupy one rounded 8 MiB allocation, released before production storage mounts. The RAM backend bounds requests by its mounted volume size. Self-test payload buffers are released on failure as well as success.

`fs_unit_read`, used only by callers that edit or keep a whole unit (partial overwrite, truncation, dictionary content), stages the logical unit in a buffer and clears only its unwritten suffix, which partial rewrites need for sparse gaps. For raw extents the stored and decoded byte domains are identical. The writer computes one CRC, and both reader and checker verify it once and require both recorded CRCs to agree. The checker does not copy raw payload bytes. The compressor initializes only the final block padding after compression; it does not pre-clear the output workspace.

The resident content cache owns the decoded immutable unit. Its key includes physical allocation identity and exact representation metadata, so reused disk addresses or two snapshot mappings cannot alias. Metadata retains its concrete page cache. Compressed input buffers are transient I/O pins by default; do not retain compressed and decoded copies indefinitely in separate unaccounted caches. Deduplicate concurrent misses with one loading record and the shared wait mechanism. A direct read into a caller's long-lived immutable chunk can transfer that allocation into the cache/document ownership model instead of copying it again.

Do not compress memory because storage is compressed. No page fault may allocate an unbounded decoder workspace. File-backed document chunks and media pages are brought in by explicit bounded storage jobs. Dirty data, pinned decoded units, input DMA, encoder/decoder scratch, and transaction-private extents all count against the same pressure and progress accounting. At least one decoder workspace and its I/O buffers remain reserved for recovery/read progress when writers occupy other slots.

Change raw/Zstandard representation only by writing a new extent and publishing a new root. Background recompression is an ordinary low-priority transaction; it cannot rewrite bytes still referenced by snapshots. The raw/Zstandard choice describes the actual current representation and needs no codec registry, version field, migration shim, or old LZ4 storage reader. Rebuild the formatter and all storage fixtures with the new representation.

Compression has a measurable service cost. With encoding rate `E`, decoding rate `D`, device throughput `B`, logical bytes `u`, and allocated payload bytes `a`, serial write time is approximately `u/E + a/B` before metadata/flush costs; read time is approximately `a/B + u/D`. Pipelining changes overlap, not the amount of work. Measure allocated pages, write/read amplification, cold and hot random reads, single-byte rewrites, commit tails, CPU cycles, and combined audio/render interference. Transparent compression is accepted as a complete storage feature with these costs accounted, not by asserting that fewer payload bytes always mean lower latency.

### Cache and writeback
Use one storage cache ownership system with concrete metadata-page and decoded-content entry types, keyed by immutable physical identity plus the allocation identity needed to prevent stale reuse. Mutable transaction pages remain transaction-owned until published. Do not key all snapshots only by logical object offset: two roots may legitimately map that offset to different bytes.

Clean cache entries have pins, state, key, payload, and S3-FIFO metadata (queue, 2-bit frequency). Dirty transaction pages are never evicted as clean. On a hit, increment the frequency (capped at 3); eviction takes the small queue's tail (promoted to main when accessed, otherwise evicted and remembered in the ghost queue) or the main queue's tail (reinserted with one frequency unit less while nonzero), rotating pinned entries. Scan work per eviction is bounded by |S| + 4|M| per pass, and the cache reports "no reclaimable entry" if everything is pinned. A failed eviction must not loop forever or steal another consumer's pin. [S48]

Use the same S3-FIFO *library* for a concrete decoded-asset cache only when its hit/retention economics fit; its keys, entry sizes, pin rules, and memory budget remain different. The glyph cache and the block cache are separate instances (separate contexts, keys and payload owners), not one runtime global eviction object. Compare miss cost, CPU cycles, and retained bytes, not miss ratio alone.

Writeback groups adjacent physical writes and dirty nodes sharing a transaction, under a maximum publication delay. A requested durable commit is not delayed indefinitely for batching. Readers, codec jobs, and UI views pin immutable roots/pages, so their progress does not require the writer's long-held commit lock. Reservation and emergency completion memory prevent writeback/reclaim recursion.

### Snapshots backup and maintenance
Document history, filesystem snapshots, and backup catalogs retain concrete roots. They share reachability accounting while keeping different user policies: undo grouping is an edit decision, snapshot retention is a storage decision, and backup completion requires independently stored verified data. Deleting a snapshot can touch many nodes; use bounded resumable reclamation with a persistent cursor and transactionally applied reference deltas. It is not O(1) just because snapshot creation retains one root.

Backups enumerate immutable objects/chunks, verify hashes, and commit a complete native backup catalog only after its payload is verified. Interrupted work resumes from validated completed objects. Restore builds a separate root set and publishes it only after verification. Scrub checks checksums and reachability without pretending a checksum can repair data. Native exporters/inspectors share these operations; there is no additional format-version or schema negotiation layer.

Search indexes are rebuildable data derived from immutable source roots and carry those root identities. Zstandard compression, checksums, and backup content hashes integrate with the same commit and reachability accounting. Corruption detection and authenticated transport have distinct meanings; stored content is not encrypted.

### Backup chunking
For incremental backup of large changing objects, use FastCDC-style content-defined chunking with a concrete Gear hash, minimum/target/maximum chunk sizes, and a strong content hash for identity. A rolling boundary hash is not an integrity hash. Chunking costs O(input bytes), and storage/index memory is proportional to emitted chunks. Fixed storage pages and editor chunks remain fixed where their access patterns require it; backup chunking is a background stream transformation, not a new editor representation. [S43]

Begin with an experimentally compared 16 KiB minimum, 64 KiB target, and 256 KiB maximum for native backup workloads, then select one production set from change traces. Measure boundary stability, deduplicated bytes, metadata size, and CPU time. Encode backup chunks as independent Zstandard frames when they save allocated bytes; transfer them through the authenticated native channel. Index full content identity and length, verify stored payloads, and handle collisions under the store's explicit identity rule. Do not introduce a distributed dedup service, cross-user key sharing, or a versioned export schema.

The Gear boundary state and selected normalization masks reset according to the chunker's exact rule. Minimum size suppresses premature boundaries; the target changes boundary probability; maximum size forces progress. Carry state across input spans without changing chunk boundaries when a read happens to split differently. Test insertions/deletions around every boundary and compare one-span versus arbitrarily split input. The 64 KiB value is a nominal target, not a guarantee that every corpus has that mean.

The backup catalog uses a strong SHA-256 content key and exact length. A hash hit is a deduplication candidate: verify bytes against a pinned existing chunk before sharing when identity has not already been established by an unchanged retained source mapping. Distinct bytes with the same digest receive distinct payload identities in the collision bucket, never silent aliasing. A concrete 64-byte catalog record can contain the 32-byte digest, u64 payload identity, u32 logical/stored lengths, u64 archive offset, and u32 representation/flags. At 64 KiB nominal chunks, a 1 TiB data set would have about 16.8 million records and about 1 GiB of records alone; its catalog must be page-backed and built with bounded sorted runs.

Do not compress a compressed archive again through an unrelated storage layer. A prepared frame matching the 64 KiB storage-unit contract can transfer its allocation/representation into the normal storage transaction after validation. A 256 KiB backup frame is an already encoded archive payload: store its encoded bytes as a concrete raw archive-blob object and let the backup catalog own its decode semantics. The normal object API still exposes the bytes belonging to that object. This is an explicit internal representation contract, not a user-visible codec setting or an automatic file-extension guess. Restore verifies and decodes each backup chunk, then prepares the destination's ordinary storage units.

Backups reuse already verified chunk identities from unchanged source roots, stream changed content through one bounded chunker/encoder window, and publish their root only after independently stored payloads are read back and verified. Restart discovers durable completed chunks and resumes from a validated source/catalog cursor. Scrub walks checksums and reference edges in bounded batches; its visited/index work can spill to sorted runs. Snapshot browsing uses the same document/catalog readers on a pinned root. Interrupted snapshot deletion preserves a durable reclamation cursor and never frees an extent still reachable from another root or a live reader.

Restore constructs a separate root set, checks every referenced payload and required metadata relation, and publishes the result atomically. Corruption, unavailable payloads, hash collisions and space exhaustion are explicit outcomes. Neither a CRC nor a digest repairs lost bytes; repair requires a verified independent copy. These operations share storage traversal, Zstandard, content hashing, immutable root ownership and execution admission rather than growing separate backup allocators, caches or I/O loops.

## Networking

### A native API over deliberately selected wire protocols

Ethernet, IPv4/IPv6, TCP/UDP, and address/name resolution are concrete networking choices for the selected QEMU backend and routed native peers; external ecosystem compatibility is not an obligation. The native secure channel is specified in the shared architecture design. The application interface remains direct routines operating on connection records and byte ranges. There is no socket descriptor layer, poll/select/epoll compatibility surface, or one process per listener.

Separate source files by actual algorithms: virtio-net queue management, Ethernet/neighbor state, IP, UDP, TCP, address configuration, name resolution, and secure transport. Keep one shared representation of packet bounds and ownership; avoid a chain of generic protocol objects with callbacks at every header. The tree follows this: [drivers/net.asm](../drivers/net.asm) owns only virtio-net queues and buffers; [runtime/net/](../runtime/net/net.asm) holds `ip4`, `ip6`, `arp_nd`, `udp`, `tcp`, `dhcp` and `dns`; [lib/net/](../lib/net/seq_gaps.asm) holds pure checksum, identifier (RFC 6528 ISN, RFC 6056 ports) and sequence-gap code; `http_serve` is in `system/web_server.asm`. The network stack has a single owner, `net_task`: it alone runs segment input, timers, transmission, admission, freeing and the resolver. Applications on other tasks reach it in two ways. Control operations (connect, close, list, stats, resolve) are net requests ([runtime/net/net_req.inc](../runtime/net/net_req.inc)): a caller-owned record queued under one ticket lock and served at the start of every `net_poll`, which stores the result and then `NRQS_DONE`. Data moves through borrowed TCP spans under the connection's ticket lock (one per id index, IRQs disabled), which `net_task` also holds whenever it processes that connection, so a span stays valid until it is consumed or committed or the lock is released ([runtime/net/tcp.inc](../runtime/net/tcp.inc)). Commit and consume never transmit: they queue the connection on a kick list and wake `net_task`, whose `tcp_kick_run` sends the data and window updates. Lock order: connection lock, then kick lock, then driver and timer locks. Changes on connections an application opened (`NET_TCP_OPEN_APP`) and request completions are reported as application events, on which `net_task` wakes `ui_task`. Shell commands that need the network ([apps/app.asm](../apps/app.asm): connection commands, `resolve`, `transfer-send`/`transfer-receive`, `fetch-http`/`fetch-https`, `audio-stream-play`) are resumable: a handler starts the request or the resumable client ([system/web_client.asm](../system/web_client.asm), [apps/net_cmds.asm](../apps/net_cmds.asm)), `app_execute` returns `APP_PENDING`, and `app_poll` steps the command on every `ui_task` wake while the prompt stays pending. Each step moves only what the connection holds at that moment (at most one receive or send ring) and returns. Keys typed meanwhile are buffered and echoed at once (type-ahead), Ctrl-C cancels, and the buffered keys are replayed into the line editor when the command ends. `tests/responsiveness_probe.c` gates key-echo p99 below 50 ms during a 16 MiB transfer.

### Virtio network device profile

Use one RX/TX queue pair and a deliberate 1500-byte link MTU for the reference profile. Read the MAC, link status and MTU only through negotiated fields. A device-provided Ethernet frame is preceded by the selected virtio network header; strip and validate that header before passing the frame to protocol code. Modern header layout must be selected from the negotiated specification, not guessed from the absence of one offload. [Virtio network definitions][R74]

Use ordinary full-sized Ethernet frames so the protocol implementation has one explicit packet representation. Implemented checksum offload ([drivers/net.asm](../drivers/net.asm), [runtime/net/net.asm](../runtime/net/net.asm)): the driver offers `VIRTIO_NET_F_CSUM` (bit 0) and `VIRTIO_NET_F_GUEST_CSUM` (bit 1) and uses each direction only when the device accepts it. On TX an unfragmented TCP/UDP datagram carries `VIRTIO_NET_HDR_F_NEEDS_CSUM` with `csum_start`/`csum_offset` and only the folded pseudo-header sum, so `net_l4_checksum` is O(1); a fragmented datagram or an unnegotiated direction computes the sum in software. On RX a frame flagged `DATA_VALID` or `NEEDS_CSUM` skips transport-checksum verification for that frame only. Segmentation offload and receive aggregation remain unselected until their metadata, validation and buffer-lifetime consequences are defined and reduced CPU work is measured. An advertised offload is not permission to trust arbitrary checksum offsets or a giant length field. Offload support changes the packet-processing contract and all affected consumers together.

A 2 KiB RX allocation is enough for the selected ordinary Ethernet-frame envelope plus its device header and required headroom, but validate this against the precise negotiated header/MTU and alignment. At 256 buffers it uses 512 KiB per RX queue before metadata. Do not allocate a 64 KiB reassembly buffer for every received packet. IP reassembly obtains bounded storage only when needed.

RX completion validates length/status, transfers or borrows the payload, and replenishes the queue from its reserve. If the upper layer retains the original buffer, post a replacement before yielding; otherwise a slow consumer can starve the NIC. TX completion means the device has consumed the guest buffer, not that a remote peer has received or acknowledged its contents. TCP retains retransmission data according to its own acknowledgement state.

Link change invalidates assumptions explicitly: stop inappropriate new sends, preserve or fail queued operations according to their deadlines, revalidate address/route/neighbor state, and restart required discovery. Native connection records report progress and errors directly. No socket-descriptor layer is introduced by having these transport states.

### Receive and transmit ownership

Receive buffers are posted to the virtqueue from a bounded pool. After completion, validate device length before parsing. Maintain a slice consisting of base, length, and current offset. Packet dispatch calls the appropriate routine directly.

A payload consumed synchronously can remain in its receive buffer. Data that must survive reposting either transfers the buffer to a connection/reassembly owner or is copied into that owner's storage. Small copies may be cheaper than pinning a whole page and maintaining extra references; benchmark the crossover instead of requiring zero-copy everywhere.

A TX request owns its header and payload until device completion. Retransmission requires either retained immutable bytes or a stable reference to the originating content version. Never reuse a global TX scratch buffer while another frame still refers to it. Implemented: TCP keeps unacknowledged bytes in the connection's send ring, and `tcp_emit` copies the payload from that ring into the frame once, because the device needs one contiguous descriptor.

Per-connection processing is serialized by its owner/lock. If multiqueue becomes justified, assign a connection consistently and let application calls access that same record under the documented lock; do not route every operation through a messaging layer. Implemented borrowed spans ([runtime/net/tcp.asm](../runtime/net/tcp.asm)): `net_tcp_peek`/`net_tcp_consume` expose and retire contiguous receive-ring bytes, and `net_tcp_reserve`/`net_tcp_commit` expose and queue contiguous send-ring space, all under the connection's ticket lock; `net_tcp_read`/`net_tcp_send` are loops over them for callers that own a destination buffer (the DNS-over-TCP resolver, the web client and the shell). The echo service copies once, receive ring to send ring; the HTTP server parses requests in place and stages only a request straddling the ring wrap, resuming the header-terminator scan 3 bytes before the scanned end; transfer hashes received spans and fills reserved spans directly ([system/web_server.asm](../system/web_server.asm), [apps/net_cmds.asm](../apps/net_cmds.asm)). `web_server_init` encodes every static body once as gzip and Brotli; responses format the header straight into a reserved span and send the stored representation, so no request runs an encoder.

### Protocol completeness

| Area | Required implementation | Verification emphasis |
|---|---|---|
| Ethernet and neighbor lookup | Validate lengths/types, destination filtering, ARP and NDP cache lifecycle, bounded pending packets | Spoofed/unmatched replies, table full, expired entry, duplicate address |
| IPv4 | Validate IHL/total length/checksum/options policy, route and MTU decisions, ICMP errors, bounded fragment assembly | Truncated headers, overlap, gaps, duplicate last fragment, maximum size, resource exhaustion |
| IPv6 | Extension-chain bounds, ICMPv6 checksum, address scopes, neighbor discovery, duplicate-address detection, RA lifetimes, SLAAC, fragmentation and PMTU | Hop-limit/source constraints, zero-length options, extension work budget, overlap rejection, link changes |
| UDP | Length/pseudo-header validation and independent endpoint state | Truncation, IPv6 zero checksum, no-listener behavior, buffer pressure |
| DHCP | Transaction matching, offer selection, lease renewal/rebind/expiry, NAK and address loss | A lease is a timed state machine, not a permanent boot assignment |
| DNS | Multiple bounded queries, random IDs/source ports, compression-pointer checks, response matching, A/AAAA, CNAME, cache expiry, truncation handling | Pointer loops, excessive chains, mismatched question/source, negative responses |
| TCP | Active/passive open, full close states, windows, retransmission, congestion control, reassembly, resets and timeouts | Loss/reorder/duplication, wraparound, partial ACKs, zero window, invalid control segments |

IPv6 uses explicit payload/extension accounting, and routers do not fragment traffic for the sender. Implement PMTU handling and bounded reassembly rather than treating every received frame as one complete transport message. [IPv6][R30], [IPv6 PMTU][R31]

Neighbor discovery and address configuration need their own bounded state: neighbor reachability, duplicate-address detection, router/prefix lifetimes, and address expiry. A received router advertisement does not establish a permanent address. DNS must handle a truncated UDP response by completing the query over TCP, with limits on message size and outstanding queries. [Neighbor discovery][R61], [IPv6 address configuration][R62], [DNS over TCP][R63]

For small routing tables, scan a compact sorted prefix array and choose the longest matching prefix. O(number of routes × address words) is acceptable for the expected few routes. A compressed radix trie is appropriate if actual routing workloads become large; do not allocate one simply because IPv6 has 128-bit addresses.

Fragment reassembly is keyed by the protocol's datagram identity and interface context. Track received nonoverlapping intervals, expected final length, bytes held, and expiry. Reject conflicting/overlapping fragments according to a deliberately strict policy; for IPv6 overlapping datagrams must be discarded. Charge total retained bytes and work to per-peer and global budgets. The maximum IP length is a validation bound, not a reason to eagerly allocate that many bytes for every slot.

Implemented ([lib/net/reassembly.asm](../lib/net/reassembly.asm), shared by `ip4` and `ip6`): the RFC 815 hole-descriptor list, with each hole's {end, next} descriptor stored inside the hole, so per-datagram state outside the buffer is one list head; a fragment is copied with one block move per hole it fills, O(holes + fragment bytes). Identical overlap is accepted; differing overlap, a contradicting total or data past the total discards the datagram (the RFC 5722 policy, applied to IPv4 too). Payloads are limited to 65,535 bytes. `reasm_find` checks every slot for a matching key before claiming a free one, and a slot buffer is attached only when a datagram first needs it. Per-peer retained-byte budgets remain a target. `reassembly-test` checks the library against a byte-map model.

Deliver only when interval coverage is exactly [0, final_length). Remove state before invoking the upper layer, while retaining ownership of its data. Timeout and completion cannot both free the buffer.

### TCP algorithms

Use RFC 9293 for state transitions and sequence semantics. In-window ordering is modulo 2^32, with comparisons valid only within a range smaller than 2^31; ordinary unsigned comparisons break at wraparound. SYN and FIN consume sequence space. ACKs cannot acknowledge unsent bytes or move the send frontier backwards. An arbitrary RST must not destroy a connection. [TCP specification][R24]

The selected sender consists of complementary mechanisms:

- Adaptive RTT/RTO with smoothed RTT, variation, backoff, and ambiguity rules for retransmitted samples. Maintain time in real units rather than shared ticks. [Retransmission timer][R25]
- SACK state and bounded ordered segment metadata, with retained payload until acknowledgement.
- CUBIC congestion control plus pacing and a limit of the minimum of receiver window, congestion allowance, and available buffers. Slow start and loss responses still matter on a virtual network. [CUBIC][R26]
- RACK-TLP loss detection once the sender timestamps and SACK accounting are correct. It uses delivery timing and probes; it does not replace congestion control or the RTO safety net. [RACK-TLP][R27]

Implement these in dependency order: valid sequence/window state, retained sender data and RTT samples, selective acknowledgement, congestion control, then time-based loss recovery. Each mechanism has independent state and acceptance tests.

Use a balanced interval structure for receive gaps and bounded segment arrays/lists for send state. Finding k covered ranges costs O(log n + k); removing or replacing them with ordinary tree operations has an O((k + 1) log n) bound, with payload copying additional. A faster bulk splice needs its own specified algorithm. Trim duplicates against already delivered data. Enforce a real receive-buffer limit before advertising a window, and account SYN-window scaling rules separately from established traffic.

Generate unpredictable initial sequence values and ephemeral ports from the seeded random subsystem. Add per-peer admission and connection limits, finite handshakes/TIME-WAIT, retransmission caps, persist handling, and rate-limited errors. Use token buckets with saturating counters for traffic limits; do not create a programmable firewall VM.

BBR is a research alternative requiring careful delivery-rate and timing measurements; the November 2026 draft is not enough evidence to select it here. QUIC is valuable for independent multiplexed secure transfers, but entails its own crypto integration, packet-number spaces, flow control, and recovery. Add an in-house QUIC implementation when native applications require those properties, not a second mandatory transport under every operation. [BBR][R28], [QUIC][R45], [QUIC recovery][R46]

### Native transfer semantics

Expose concrete direct operations for opening a connection to an address/name, supplying outgoing byte spans, receiving into bounded storage, finishing a send direction, and cancelling an operation. Each call states whether it retains memory, can wait, and what acknowledgement its completion represents. Distinguish “queued locally,” “consumed by the NIC,” “acknowledged by the transport,” and “committed by the remote application.” A successful local send cannot imply remote durable storage.

Name lookup and connection establishment share an overall deadline and cancellation state rather than independently retrying forever. Bound simultaneous address attempts. A failed IPv6 attempt does not justify an undocumented permanent protocol bypass; the selected dual-stack connection algorithm reports and handles the actual available addresses under one policy.

Native object transfers use the selected concrete representation of object/chunk lengths, identities and checksums, decoded directly into transaction/import operations with bounded buffers. Producers and consumers change together. Do not introduce format versions, protocol schemas, negotiation, or old-peer adapters. Communication with another machine does not impose message passing between guest components that already share memory.

QEMU user networking is an external NAT/backend choice, not an implementation of the guest IP stack. Its multicast/reachability limits must not be mistaken for guest capabilities. A peer-to-peer/LAN discovery feature requires a backend that actually carries that traffic. Keep the default connection path address/DNS-based and select a LAN-capable test configuration when implementing discovery.

### Networking acceptance

Run deterministic peer scenarios for both IP versions and mixed flows. Include at least 100,000 queue completions, sequence numbers crossing 0xffffffff, ACK splitting, delayed/lost/reordered/duplicated packets, MTU reduction, lease expiry, DNS compression cycles, fragment overlap, neighbor-table saturation, and link reset with outstanding buffers.

Then run independent test peers as external oracles for the selected packet behavior. Happy-path agreement supplements the state-machine tests; it does not create a compatibility obligation or replace adversarial tests. Measure goodput, CPU work per byte, outstanding memory, fairness, and tail latency while graphics and audio run.

## Cryptography and input safety

### Entropy and primitives
Add virtio-rng and treat its host source as trusted entropy under the QEMU threat model. Block secret generation until enough seed material has arrived. Timing loops, MAC addresses, TSC values, and constant seeds are not entropy. Deterministic test seeds must be explicit test inputs and never silently enabled in a normal image.

The inspected QEMU RNG model has a small request queue and host-side byte/time quotas. Maintain a bounded seed request, accept valid short completions and gather the required seed material before opening the secure-operation gate. Wait through the ordinary request/timer mechanism when entropy is delayed; never busy-loop or manufacture replacement entropy from elapsed time. Refill and reseed happen outside media deadline paths. [QEMU RNG behavior][R78]

The current synchronous entropy path fills borrowed output directly. Valid short completions strictly advance the span; zero or oversized completions and uncertain waits close the device and acknowledge reset before returning ownership. Initial seeding and lifecycle reseeding share one private seed buffer, cleared on success and failure. [Virtio entropy device requirements](https://github.com/oasis-tcs/virtio-spec/blob/master/device-types/entropy/description.tex)

Implement a reviewed cryptographic generator construction with domain separation and reseeding; do not invent a cipher. A suitable first-party path is HMAC-DRBG with SHA-256, followed by in-house constant-time primitives for secure transport. Retain the generator's state machine and known-answer tests, not just the underlying hash. [NIST deterministic random generators][R54]

Required primitive work includes SHA-256, SHA-512 where required by signatures, HMAC/HKDF, ChaCha20-Poly1305, AES-GCM, X25519 and Ed25519, plus SHAKE/NTT for the selected ML-KEM capability. Native paired channels and HTTPS are separate consumers of shared primitives; retain only algorithms actually selected by their authenticated transport profiles. [ChaCha20-Poly1305][R41], [HKDF][R50], [X25519][R51], [Ed25519][R52]

Use fixed-width limb arithmetic with documented bounds, constant-time conditional selection, fixed control flow for secret-dependent work, and carefully audited reduction. Hardware AES instructions are usable only if enabled in the pinned host feature contract; their performance must be measured under KVM. Avoid secret-dependent lookup tables.

Current AES/GCM (`lib/crypto/aes_gcm.asm`): `crypto_aes_expand_key` (and `crypto_aes_gcm_init` for GCM) runs the module's only CPUID and records `AESK_IMPL` (AES-NI+SSSE3) and `AESK_CLMUL` in the caller-owned key context; every operation branches on that record once per call, never per block. AES-NI CTR interleaves eight counter blocks per iteration (Gueron's parallel-CTR schedule as in OpenSSL `aesni_ctr32_encrypt_blocks`) with a one-block loop and padded partial tail. GHASH uses PCLMULQDQ with Karatsuba (three multiplies) and the two-phase reduction modulo x^128+x^7+x^2+x+1, aggregating four blocks per reduction from H..H⁴ precomputed at key setup (Gueron and Kounavis, 2010); bit-serial `gf128_mul` remains the non-CLMUL kernel. The table AES kernel still exists as the unchecked-CPU path and uses secret-indexed S-box tables, so it does not meet the constant-time requirement above; the pinned target always selects AES-NI. Both AEADs (`crypto_aes_gcm_seal/open`, `crypto_chacha20_poly1305_seal/open`) take one `AEAD_*` parameter block (`lib/crypto/aead.inc`) with source→destination operands and an optional trailing `AEAD_EXTRA` byte, so TLS seals the caller's plaintext plus the inner content type directly into its record buffer. TLS expands each direction's GCM key once per key update (`tls_gcm_key` into `TC_SERVER_GCM`/`TC_CLIENT_GCM`). Throughput is reported by `tests/aes_gcm_bench.c`.

SipHash is suitable for short attacker-controlled hash-table keys; use a fresh per-boot key and always compare the actual key on a hash match. It is not a replacement for content hashing or an AEAD. [SipHash][R42]

### Consolidation boundary

Create separate concrete modules for SHA-256, SHA-512, SHA-3/SHAKE, HMAC/HKDF, ChaCha20/Poly1305, AES/GCM, field arithmetic, X25519, Ed25519, ML-KEM, and Argon2id for their selected consumers. Put constants in the owning implementation once. Remove transport-local copies after their required semantics and vectors are covered.

Do not turn this into a runtime algorithm-provider registry. A concrete caller names the selected primitive and layout. A signature operation does not need the same state record as a secure network record. A hash API can accept a concrete chunk iterator specialization to avoid flattening, while its compression loop remains the same implementation.

| Capability | Concrete design | Sharing and work |
|---|---|---|
| Content hash and transcript | Incremental SHA-256; SHA-512 where the signature/KDF needs it | One compression core and constants per hash; O(bytes), fixed context plus block scratch |
| Key derivation | HMAC/HKDF over the explicitly selected hash | Reuse hash compression; no hidden global key state |
| General software AEAD | ChaCha20-Poly1305 | Fixed rounds and bounded blocks; explicit nonce/counter bounds; authenticate before releasing plaintext [S33] |
| Native hardware AEAD | AES-GCM using AES-NI/CLMUL, selected once per key context | Implemented: 8-way CTR, aggregated 4-block CLMUL GHASH; the table/bit-serial fallback is not constant-time and is target-only to remove or harden |
| Classical exchange | X25519 Montgomery ladder with fixed field representation | Share field operations where representation/range bounds match; reject prohibited shared results [S34] |
| Signatures | Ed25519 with checked decoding and scalar rules | Share SHA-512 and compatible field operations; variable-time verification only with a documented public-input boundary [R52] |
| Web certificate signatures | P-256 ECDSA/SHA-256, RSA-PSS/SHA-256 and SHA-256 PKCS1-v1.5 issuer-signature verification | Actual HTTPS consumer; strict encoding and modulus bounds; reuse one arithmetic implementation per selected primitive [S146][S147] |
| Post-quantum exchange | Concrete ML-KEM-768 | Shared Keccak and polynomial/NTT kernels; caller-owned work; exact parameter bounds and current errata [R43] |
| Password-derived key | Argon2id | Caller-owned memory region; calibrated memory/time policy; O(passes × memory), memory intentionally substantial [R53] |

Field-element, scalar, and generic big-integer representations are not interchangeable. Document limb width, carry bounds, reduced/non-reduced states, alias rules, and whether inputs are secret. Specialize Montgomery or pseudo-Mersenne reduction by modulus. Sharing a generic division loop would be slower and harder to audit than fixed-modulus kernels. Fixed-parameter NTT code similarly uses precomputed twiddles and exact modular range proofs.

The selected HTTPS signature profile gives the shared P-256 and RSA verification routines a concrete production consumer. RSA verification supports explicitly admitted 2,048 through 4,096-bit moduli and checked public exponents; private-key RSA operations are not implied. Native paired transport and TLS records use authenticated encryption. Remove unselected CBC consumers and their code rather than carrying a second record-encryption path. Existing source presence alone does not select an algorithm.

### Secure transport and native policy

Cryptographic primitives do not constitute an authenticated channel. For native paired peers, select the fixed `Noise_IK_25519_ChaChaPoly_SHA256` construction. Compile its one handshake directly into assembly; do not implement a Noise pattern interpreter, protocol framework, suite negotiation, fallback pattern, or version field. The initiator already possesses the authenticated responder key, and the responder authorizes the initiator key against its native peer records. Pairing provisions these keys explicitly; an unauthenticated first-contact key is not silently trusted. [S50]

Send empty application payloads during the handshake and allow application effects only through authenticated transport records after handshake completion. This excludes replayable early operations. Retain separate directional keys/counters, bound ciphertext to 65,535 bytes including its tag, reject invalid lengths before allocation, and close on authentication failure. Implement authenticated close/completion semantics; transport EOF alone cannot prove a complete application transfer. Renew channels under the lifecycle gate and erase ephemeral/retired key state. [S50]

The runtime owns one concrete channel context, peer identity, buffers, request records, and the selected connection. Pure X25519, SHA-256/HMAC, and ChaChaPoly routines do not access the network or RNG. Direct submission/receive completion advances the fixed handshake or record state. Large native objects stream through bounded records into the same transactional import machinery; their expected length and content identity determine complete publication.

Use this fixed channel for native paired peers. HTTPS has a separate TLS 1.3 owner and web identity policy; it shares primitive implementations and does not speak Noise. Remove transport-local hash/curve copies, blocking transport callbacks and unselected algorithms after switching every actual consumer. Preserve independent primitive vectors in tests. The fixed construction is chosen for a small authenticated native peer relationship and reuse of reviewed cryptographic mechanisms; it does not impose interoperability with another application ecosystem. Validate transcript/key results against independent fixed-pattern vectors, unauthorized keys, malformed/truncated records, and forced cancellation/restore.

ML-KEM-768 is a complete independently callable key-encapsulation capability: key generation, encapsulation, decapsulation, checked public/ciphertext lengths, SHAKE expansion, and concrete polynomial/NTT work. The caller supplies randomness and an authenticated recipient public key, owns the resulting shared secret, and binds its use to a declared purpose. Its module has no persistent encrypted-object or key-capsule format. Test implicit rejection without exposing a secret-dependent rejection oracle. The fixed classical channel remains a separate construction; do not append a KEM ciphertext to it and claim reviewed hybrid or post-quantum authentication. [R43]

### Workspace and secret lifetime

Hash contexts, field temporaries, signature work, and password memory belong to the operation. Pool only suitably erased and exclusively owned secret workspaces. Erase key schedules, transient private scalars, password work, and unauthenticated plaintext on every relevant exit. In assembly, inspect the actual stores and bounds rather than relying on compiler-elision folklore. Do not log keys or secret-derived diagnostics.

Argon2's current 1 MiB global array is neither a concurrency design nor evidence of an adequate password-hardening policy. Select a memory/time budget using the intended unlock latency and attacker model, reserve it before work, and prevent parallel password requests from exhausting the machine. The RFC supplies parameter guidance and vectors; the chosen device budget is a separate product decision with measured cost. [R53]

For the 512 MiB reference image, use Argon2id with 64 MiB, three passes, four lanes, a 128-bit salt, and a 256-bit output as the concrete initial unlock policy, matching the RFC's memory-constrained recommendation. Admit one such operation at a time; lanes can be scheduled without monopolizing all four CPUs. Calibrate the completed native implementation against the unlock-latency and background-interference gates before fixing the final image policy. Never silently reduce memory or pass count on allocation failure. [R53]

Nonce allocation belongs to the live channel key owner. Rekey after restore, discard old sessions, and prevent external output until renewal completes. Persisting an old session counter does not make replaying an entire memory snapshot safe. Password unlock verifies a salted Argon2id result and changes the workspace lock state; it does not decrypt storage or create an isolation boundary against privileged native code.

### Cryptographic verification

Use independent known-answer vectors, negative decoding/signature cases, differential tests against independently maintained references, and instruction-level review. With unlimited development resources, apply machine-checked arithmetic and constant-time proofs to the actual assembly kernels, including their range/alias preconditions. Verified assembly projects demonstrate that performance and formal reasoning can coexist, but their proofs do not transfer to rewritten FASM automatically. [S37]

Timing tests can detect some leaks but cannot prove constant-time behavior. Check branches, memory addresses, carry/borrow paths, table accesses, error paths, and target instruction timing assumptions. Test concurrent independent workspaces and deliberate same-workspace rejection. Re-run all primitive consumers after consolidation; a hash-level pass alone does not prove transcript or AEAD composition correctness.

### Assurance
For every primitive, run published known-answer vectors, malformed-input cases, boundary lengths, randomized differential tests, and assembly-level constant-time analysis. A constant-time claim must include both memory addresses and control flow, and cannot be established by QEMU wall-clock timing alone.

Vale is evidence that assembly verification is feasible. Reuse the verification approach and mathematical specifications, not its implementation library. Prioritize proofs for bounds, limb arithmetic, constant-time selection, and state transitions before trying to prove the entire OS. [Vale][R44]

## Graphics

The rendering implementation uses one image/path/text pipeline, one device resource owner and the shared execution, allocation and lifetime rules. Graphics acceptance includes reference pixels, concurrency, damage, resize and actual device retirement.

### Display and composition

Retain virtio-gpu 2D as the reference display path. Implement all guest drawing in assembly. The device supplies resources, transfer/flush, and scanout operations; the ordinary 2D backend does not render arbitrary 3D scenes for the guest. [QEMU GPU][R32]

Host-backed 2D uses one resource and one guest backing per active output. The renderer writes directly into the backing only after previous transfers retire; the scanout reads the host resource, not this DMA source. Transfer dirty regions and flush the bound resource without rebinding every frame. This removes one full-sized guest image and all guest pixel copies on presentation. Blob scanout uses shared backing instead and requires separate backing ownership. Virtio command completion and host display presentation are different events; neither path claims tear-free physical presentation.

Boot PNG capture verification allocates its output, pixels and codec scratch for the duration of the check only. A 1280×800 check needs 3,002 pages of scratch and temporarily reserves one rounded 16 MiB buddy block; it releases that block on every capture result. No full-size capture scratch remains reserved in the image.

Keep native view/window state in compact arrays ordered by stacking. Hit testing walks visible bounds in reverse stacking order. Layout calls concrete routines directly. Do not introduce a display server, client/server drawing protocol, per-widget process, or compositor IPC.

Render a frame directly from shared view state after capturing a consistent lightweight layout/content revision. Long-running document edits publish a new revision; frame construction borrows that revision until completion. Mutating a live view and rendering it concurrently needs a short lock or immutable snapshot, not an assumption that ring 0 eliminates races.

Do not allocate a full bitmap for every widget or window. Cache a surface only when its content is expensive to regenerate or must be retained independently, such as a decoded image, video frame, or application canvas. Ordinary controls draw directly into the active render target.

### Virtio GPU resource and presentation protocol

Represent each display resource with its numeric device ID, dimensions/format, backing frames, current scanout bindings and outstanding fence ownership. These fields describe a real remote resource. Ordinary UI controls continue to use direct in-memory records; they do not each become virtio resources.

The 2D lifecycle creates a resource, attaches the exact guest-physical backing spans, fills the CPU-visible pixels, transfers the required region to the host resource, binds the chosen scanout and flushes damage. A resource remains alive while a scanout, cursor or outstanding command references it. Detaching backing and destroying a resource are ordered retirement operations, not equivalent to freeing its heap record. [Virtio GPU commands][R75]

Use monotonically assigned fence IDs with explicit request identity and wrap policy. A returned command buffer does not automatically establish every rendering completion needed for reuse; use the command's specified fenced completion semantics. Validate response type and fence identity before releasing any dependent resource. Keep only a bounded number of frames outstanding.

GPU boot, device recovery, and the host completion probe use the same control-queue epoch initialization. It validates the transport queue size before admission, retires the old software indices only after DMA has stopped, and reads negotiated features from their PCI owner rather than keeping a second queue-size field.

Synchronous GPU waits use a two-second elapsed monotonic-clock deadline, independent of LAPIC timer interrupts. Draining an available completion precedes the expiry check. On timeout the live head mapping still owns the descriptors and buffers; an attempted release cannot reclaim them before transport reset.

The GPU control queue reserves 32 ordinary command slots of 96 bytes and one 128 KiB slot for large synchronous backing commands. Slot identity and retirement also govern the wide buffer; a timed-out device cannot admit another request before reset. This preserves ordinary queue capacity without reserving maximum attachment space for every slot. `size` measured GPU BSS at 4,333,804 → 277,804 bytes. A QEMU boot inspection observed a 416-byte attach command with 24 backing entries in the wide slot.

Control response descriptors grant exactly the selected operation's wire length: 24 bytes for acknowledgement, 40 for capability-set information, or 408 for display information. The exclusive request slot owns the display-info destination, which the BSP reads without a copy once the command retires. Completion rejects a length beyond the granted buffer or a short success response. This reduced GPU BSS further to 140,268 bytes. [Virtio GPU response layouts][R75]

Attachment commands walk the live virtual backing and coalesce adjacent physical pages directly into DMA command storage. Resize and recovery build, copy and retain no parallel attachment tables. This is one linear pass over the pages with constant local scratch. The blob advertises its exact pixel byte count, but its spans cover full pages for the [QEMU udmabuf import](https://github.com/qemu/qemu/blob/master/hw/display/virtio-gpu-udmabuf.c); the 960×600 resize regression now checks this path in blob mode. Display BSS measured 530,488 → 6,152 bytes.

For shared-backing scanout, retain separate render and displayed images. A render target may contain a frame older than the displayed image, so mark damage for every backing that has not incorporated a change. Snapshot the selected damage for rendering; new damage cannot be erased by completion of a prior snapshot. For host-backed 2D there is only one pixel history: retain render and upload damage separately so retries do not lose changes.

Ordinary frame completion does not dirty the surface again. Full repaint is tied to a real invalidation such as layout replacement or device recovery; there is no periodic full upload to conceal stale damage. The 2D presentation probe crosses 60 completed editing frames and rejects unexpectedly large flush rectangles.

For blobs, successful bind completion transfers scanout ownership immediately; flush completion is not the ownership boundary. Rendering rotates to the now-unbound backing even if the subsequent flush fails. A recoverable blob failure marks both backings dirty for repaint; request slots are cleared at retirement so failure handling cannot release a stale request. The ownership transition is constant time and does not copy pixels or allocate memory.

The cursor queue supports a low-latency hardware cursor independent of full-frame transfers. Respect the selected cursor image size/format and hotspot constraints, and wait for image preparation before cursor updates that depend on it. QEMU's inspected 2D implementation uses a 64×64 cursor. A large software brush preview can remain a damaged view overlay while the normal pointer uses the cursor resource. [QEMU 2D implementation][R101]

Every cursor command, including a position-only move, must carry the live
cursor resource id. QEMU's 2D implementation interprets that field as the
hardware cursor's on/off flag; a zero value hides the pointer and forces a host
console redraw, which can appear as a brief blank frame. Keep the resource id
persistent across coalesced updates rather than treating it as a one-shot
update request.

Handle display configuration events by reading display information again, validating the requested dimensions against budgets, constructing new resources and switching scanouts only when ready. If allocation fails, keep the old usable display and report the requested mode's resource cost. Retire old resources after their last device use. Multiple scanouts use an array of these same concrete records, not independent compositing services.

The native resize and device-rebuild paths check the workspace renderer's result before uploading or binding replacement resources. Resize discards the prepared backing and restores the prior dimensions on a render failure; rebuild reports failure to the device recovery owner instead of publishing incomplete pixels.

The diagnostic build injects a resize-render error after resource preparation and verifies that the old mode and resource stay selected and that all staged image pages are unmapped. The production display object has neither that fault switch nor the boot-test entry points.

The GPU failure injector is also compiled only into the diagnostic image. Production still checks real device failures and takes the same reset/rebuild path.

Scanout retirement does not release DMA backing until the GPU acknowledges resource removal or a full transport reset. A resize error after binding can invalidate both resource sets; the coordinator retains the prior images, waits for reset, releases the prepared images, then rebuilds the prior scanout. If rebuild fails, presentation is disabled without returning the prior backing. The diagnostic image also injects a failed retirement after binding and checks that recovery preserves the prior geometry and backing with a newly created GPU resource.

`graphics-resize <width> <height>` is reachable from the shell and command palette. It admits workspace requests from 640×400 through 8192×8192 subject to the existing backing budget. The display owner pumps only the frame already in flight, allowing up to 250 ms of polling before refusing the request without taking its backing. It then runs the existing resize transaction. A successful explicit resize supersedes the startup geometry hint. The presentation probe verifies actual QEMU scanout dimensions for both shell and palette invocations.

`graphics-capture-png <path>` writes the current scanout with cursor to a new document chosen by the caller. It is available through the shared shell and palette records and does not replace existing documents. Its PNG byte count is a qword owned by the synchronous command frame, not mutable global display state. The presentation probe reads the selected document's PNG header to verify the dimensions after resize.

Capture borrows the packed BGRX scanout directly and copies it in one `REP MOVSB` before compositing the cursor on private scratch ([Intel SDM][R01]). No row walk or cursor-mode flag is needed; copying still costs O(pixels) and the live scanout is not changed. Guest diagnostics verify both the cursor pixel and the converted last pixel of the backing.

The capture command reserves one virtual span for packed pixels, PNG output and encoder scratch. None is a DMA operand: the filesystem copies the PNG into its own write staging. For RGBA input the filter workspace is exactly `(4w + 1)h + 4w` bytes: one tag per filtered row and one temporary row. At 960×600 the entire reservation uses 1,705 data pages instead of three 1,024-page buddy blocks, without allocator zeroing. This trades per-page mapping work and one unmap for exact physical usage and no high-order contiguous allocation requirement. Capture latency has not been benchmarked.

The current damage and in-flight maps share a single page-count value per mode. Allocation records it before calling the allocator; resize retirement uses that recorded count and does not depend on a caller-clobbered register. The zeroed-page allocator supplies the initial empty maps.

Resize and recovery commit a resource that has already been bound and flushed. The steady-state transfer path keeps that binding; it does not issue a second bind when the first new damage arrives. The presentation probe checks this through QEMU's scanout trace.

A flush/fence completion is not a physical-vblank timestamp or proof that a human has seen the frame. Present scheduling uses the chosen guest cadence and measured backend behavior. End-to-end latency measurements distinguish CPU render, device transfer, QEMU display update and host presentation.

The transfer comparison charges fixed command cost per rectangle and byte cost once for the aggregate uploaded bytes. Compare that with one command plus full-image bytes. The resize self-test fixes coefficients to check both sparse multi-run and near-full cases independently of timing noise.

### Rasterization and damage

Use 32×32 tiles for initial damage tracking and software raster work. At 1920×1080, a one-bit-per-tile map is 255 bytes; at 3840×2160 it is 1,020 bytes. These are proposed tile dimensions to benchmark, not a universal optimum.

Mark the union of old and new bounds when content moves. Repaint from the necessary background through intersecting layers. Merge neighboring dirty tiles into a bounded number of transfer rectangles; if metadata/command overhead exceeds a full transfer, submit the full frame. Tile clipping must handle partial right/bottom tiles exactly.

The rendering core includes clipped fills/blits, image scaling, premultiplied-alpha composition, path coverage, gradients, and text coverage. Use incremental edge functions and tiled traversal for triangles; apply a consistent shared-edge rule, subpixel representation, and overflow bounds. Work is O(primitives + visited tile/fragment work), not merely O(visible pixels) under heavy overdraw. [Pineda rasterization][R35]

Use fixed-point coordinates for predictable subpixel coverage where suitable and SIMD across pixels. Treat malformed images/fonts as untrusted data; clipping, allocation bounds and coverage arithmetic must remain valid for extreme input.

Vector coverage (implemented, plan step B1; `lib/graphics/path.asm`, records in `graphics.inc`): sparse strips (Stampfl, ETH MSc thesis 2025; vello_cpu). `strip_build` clips f32 lines to the clip (pieces left of it are projected onto x = clip x0, pieces right of it dropped), emits one 4×4 tile per touched (band, column) with the line's signed top-edge crossing, radix-sorts the packed u32 keys, merges adjacent tiles into strips, and accumulates every line once per band into a 4-row f32 buffer with exact per-pixel trapezoid areas (font-rs accumulation). The prefix sum, started at the strip's winding (the sum of earlier top crossings, constant over the edge-free gap left of the strip; horizontal lines also mark tiles so a gap never hides one), is the exact integral of the winding number over the pixel; nonzero maps it to min(|a|, 1), even-odd to |a| mod 2 folded at 1, and alpha = round(255 × coverage). Solid runs between strips are filled from the strip-level winding. Complexity O(lines + tiles) plus O(strip pixels); work memory is proportional to the boundary: clipped lines (≤ 2 per input line, 16 bytes), tiles twice (8 bytes each), 20 bytes per strip, 4 bytes per 32-pixel row of the clip, 16 × (widest strip + 2) bytes of accumulator and 16 bytes of alpha per strip tile, all carved in order from one caller buffer; a short buffer returns `STRIP_E_BUDGET`, a bad rule or a clip over `STRIP_MAX_DIM` returns `STRIP_E_INVALID`. `strip_fill_a8` stores clip ∩ mask (glyph masks); `strip_composite` finds a tile's strips through the per-32-pixel-row index and a binary search per band and blends through `image_blend_span` (solid paints as `BLEND_SRC_A8` strip spans plus solid runs, B3 paints with `BS_X`/`BS_Y`/`BS_COVER`). `path_flatten` turns a `PATHREC` (move/line/quad/cubic/close, f32, optional affine transform) into closed line contours through `path_quadratic` / `path_cubic` (Wang bound, double-precision Bernstein evaluation) at 24/256 px (0.09375 px, below Cairo's default 0.1, so flattening moves a pixel's coverage by at most 24/256 = 23.9/255; tightened from 0.25 px after the SVG comparison showed chord sagitta moving edge coverage by up to 0.11 at small radii; ~1.6× the curve lines). Coverage model limit: a pixel holding area of winding ≥ 2 next to uncovered area (a path overlapping itself on its antialiased boundary: overlapping round caps, self-crossing stars, even-odd crossings) gets min(|∫w|, 1) or the folded even-odd integral, not the exact covered area; `svg-test` measures these pixels as its 'coverage-model' class. Verification: `make strip-test` (500 random polygons × both rules against a double-precision Sutherland–Hodgman/shoelace pixel integral: max 0.50 LSB, gate 1.5 LSB; tiled composite byte-identical to one call; flattening within 24/256 px plus 24.8 rounding), `make glyph-cache-test` (max 0.122 coverage difference against hb-raster, bound 0.375) and `make gfx-test` (boot self-test). `strip_coverage` writes the coverage of any device rectangle into a caller byte grid by the same row-index binary search as `strip_composite` (O(rect pixels + log strips + strips met)); `strip_fill_a8` is that call over clip ∩ image, and the renderer extracts its tile clip masks and in-group coverage with it.

Strokes (implemented, plan step B2; `lib/graphics/stroke.asm`, API in `lib/graphics/stroke.inc`, `STROKE_STYLE`/`STROKE_WORK` in `graphics.inc`): `stroke_expand(rdi=STROKE_WORK*, rsi=PATHREC*, rdx=STROKE_STYLE*)` writes a line outline (`LINE_SIZE` f32 records, strip_build's input) whose nonzero fill is the stroke. The method is Euler-spiral stroke expansion (Levien & Uguray, HPG 2024, arXiv:2405.00127, as in vello's flatten stage). Cubics, with quadratics raised to cubics, are split dyadically without a stack until each piece fits a geometric-Hermite Euler spiral. Each side is the spiral's parallel curve, flattened with the ESPC-integral subdivision count and spacing. Lines and joins use exact geometry. The tolerance is a style field in path units; `paint_stroke` passes 0.25 px divided by the transform scale. Half of it goes to the spiral fit and half to flattening, and arcs are chords at the full tolerance. Two departures from vello, both found by the definition reference in the test:

- **Fit acceptance.** A piece is accepted when err + d·min(3·err/chord, |θ0|+|θ1|) fits its half of the tolerance. vello tests err alone, which lets a thick stroke's parallel curve exceed the tolerance by d times the tangent-angle error.
- **Strong correctness** (Nehab, SIGGRAPH 2020). Where |κ|·d > 1 the inner parallel curve folds back past the evolute. These pieces are emitted as the sweep of the normal segment instead, as per-step quads or the two triangles about the normals' crossing. A piece whose chord is below 10⁻⁶ (a cusp) emits the two sectors its normal sweeps.

Inner joins between two lines run through the intersection of the inner offset lines when it lies on both inner offset segments: the join emits p + nₐ → I → p + n_b, which cancels the bodies' overshoot past I, so the outline has winding 0 or 1 at the corner and the rasterizer's analytic coverage (min(|∫w|, 1)) equals the exact covered area there (a 1-px stroked rectangle's inner corner pixel is 0.75, not 1.0). Otherwise (a curve on either side, or a segment too short to hold I) the inner side passes through the pivot, which is correct for any lengths but leaves a winding-2 overlap whose pixels shared with uncovered area the analytic model over-covers. `stroke-test` section 3 checks closed rectangles and a zigzag at widths 1, 2.5 and 4 under every join through `strip_build` against exact area (1/255). Miter uses the SVG/Cairo limit test 2 ≤ limit²·(1+cos turn).

Dashing comes first. Arc length is 8-point Gauss–Legendre on a dyadic partition, dash ends are found by safeguarded Newton, and each dash is a blossomed sub-cubic with its own caps. The pattern restarts per subpath; odd counts repeat; a zero-length gap continues the dash, as in Cairo. A closed subpath that is dashed on at both ends joins its last dash to its first. Zero-length subpaths and dashes get round or square cap pairs, the square following SVG 2, which Cairo 1.18 omits.

Cost is O(segments + output lines), all in f64 (SSE2, plus sin/cos/atan from `lib/numeric/f64.asm`). Work memory is only the caller's line array and a fixed stack frame. Failures: `STROKE_E_INVALID` before any output for a bad style or path (count 0), and `STROKE_E_BUDGET` when the array fills, with a prefix written and count = capacity.

Verification: `make stroke-test`, 240 cases (200 random plus hairline, zero-length, cusp, U-turn and miter-boundary sets):

- **Cairo comparison.** The outline is stroked at a 1/256 px tolerance, filled exactly at 4× and box-filtered; Cairo 1.18 renders at 16×. Cairo's own scan converter measures up to 5/255 off at 4×. The comparison passes at max 2/255, with interior pixels equal.
- **Definition reference.** On the 618 pixels where Cairo's approximations (fold regions, cusps, polyline arc length, square dots) leave the gate, an independent brute-force sweep reference confirms stroke_expand within 1/255.
- **Production tolerance.** At 0.25 px, every point-sample mismatch lies within 0.25 + 1/256 px of the exact outline.

Text paint records are glyph runs (`PT_GLYPH_RUN`): `paint_utf8_label` and `paint_glyph_run` (one line of a `lib/text/paragraph` LAYOUT) resolve every glyph on the coordinator to a pinned glyph cache entry or a Cozette strike record while the frame is built, and store the run with the union of its ink boxes in the frame arena. Each tile visits only the runs binned to it and blends the masks that meet its clip, so tile workers never touch the glyph cache or the shaper. Monospace text (code, console output) is not a separate grid: it is a paragraph over the Victor Mono face, laid out by `lib/text/paragraph` like any other text and drawn as glyph runs.

Frame scheduling is driven by damage and target presentation cadence, not an unconditional busy loop. A new frame supersedes obsolete queued UI work when safe; it must not overwrite a device-owned frame. Keep a latency-oriented bound on queued frames.

### Drawing color and parallel work

Choose one surface contract: dimensions, byte pitch, storage format, alpha convention, color-space identity and ownership. The resource's supported 2D format determines how its transfer rows are interpreted; an arbitrary padded CPU pitch cannot be assumed to be a supported wire stride. Check all pitch/height/rectangle products in wide arithmetic.

Use premultiplied alpha in compositing. For source-over, linear premultiplied source and destination combine as `out = source + destination * (1 - source_alpha)`, including the corresponding alpha equation. Decode transfer functions before physically meaningful blending and encode at the output boundary. RGB stored with zero alpha must not leak uninitialized color into later operations. [Compositing model][R86]

Current blending (`lib/graphics/image.asm`): one FASM macro, `BLEND_SPAN`, generates a span loop for every destination format (BGRX, BGRA, RGBA, A8) × source kind (solid, A8 mask, premultiplied image). `image_blend_span` dispatches on format and kind once per span, not per pixel. A solid source is decoded and premultiplied once before the loop; sRGB decode/encode and the rounded 16-bit multiply are inlined macros (`GFX_DECODE`, `GFX_ENCODE`, `GFX_MUL16` in `lib/graphics/image.inc`), and the span loops use SSE2. Image views, masks, path coverage and the renderer call it per row. `image_blit` copies rows with `rep movsb` when the blit is 1:1, the formats match and the source is `IMG_FLAG_OPAQUE`. Other 1:1 blits fetch texels directly into a premultiplied span. Magnification samples whole rows with `image_sample_bilinear_row`, and minification box-filters with `image_sample_area`. `make blend-test` compares the instances with a double-precision reference.

Paints (implemented, plan step B3; `lib/graphics/image.asm`, records in `graphics.inc`): `image_blend_span` accepts paint kinds `BLEND_SRC_LINEAR`, `BLEND_SRC_RADIAL` (two-point conical, SVG 2 §14.4.3 / HTML canvas rule: largest t with r(t) ≥ 0, outside the cone transparent), `BLEND_SRC_SWEEP` and `BLEND_SRC_IMAGE`. The BS record carries the span's device pixel (`BS_X`, `BS_Y`), an optional u8 coverage row (`BS_COVER`, the strip rasterizer's alpha runs) and the paint opacity (alpha byte of `BS_COLOR`). A span runs in 64-pixel chunks: an SSE2 fetch stage (packed f64 geometry, UNORM16 lane interpolation, 4 pixels per iteration; one FASM instance per gradient kind × extend and per image filter × source format, chosen once per span) writes linear premultiplied UNORM16 into a stack chunk, coverage × opacity scale it, and the destination format's `BLEND_SPAN` PREMUL instance composites it; destination format and paint never multiply into separate span bodies. Gradients: `gradient_build(rdi=GRADIENT*, rsi=stops {f32 offset, u32 straight sRGB ARGB}, edx=count, ecx=GRADIENT_SRGB|GRADIENT_LINEAR) -> eax 0 | GRADIENT_E_INVALID` fills a 257-entry LUT (entry i = exact colour at t = i/255, straight components interpolated in encoded sRGB or linear light per SVG `color-interpolation`, then premultiplied; offsets clamped/monotonised per SVG 2 §14.3.5; x87 used for the 2.4 power); the span interpolates adjacent entries, so the error is the chord error of one 1/255 cell (within 1 LSB while a channel changes ≤ 4 codes per cell; hard stops resolve to 1/255 of t). Extend PAD/REPEAT/REFLECT per SVG `spreadMethod`; degenerate geometry paints the last stop. Sweep uses the Abramowitz–Stegun 4.4.49 atan polynomial (|Δθ| ≤ 1e-5 rad); radial roots use the cancellation-free quadratic form. Image patterns: inverse affine to texel space, NEAREST, BILINEAR (UNORM16 weights) or AREA (≤ 8×8 midpoint samples over the footprint box), PAD/REPEAT/REFLECT/NONE applied per texel coordinate. Cost O(1) per pixel for gradients (no per-pixel allocation; 1.4 KiB stack frame); records are caller-owned (`GR_SIZE` 2112 B, `IP_SIZE` 40 B). Failure contract: unsupported destination format, null record, invalid extend/filter, empty or unsupported source image → eax 0, nothing written. Verification: `make paint-test` (Cairo 1.18 for sRGB linear/radial incl. focal and cone cases over all extends; double-precision references for linear-space interpolation, sweep, coverage/opacity on all destination formats, and nearest/bilinear/area image patterns; all within 1 LSB). Pixman wraps REPEAT/REFLECT from the last stop to the first instead of holding the end colours as SVG 2 defines, so those Cairo cases use stop sets spanning [0, 1]. The former `BLEND_SRC_COV` (1/1024 path coverage rows) is removed: the strip rasterizer composites through u8 coverage.

Working-format destination (plan step B4): `IMG_FMT_PREMUL16` (8 bytes per pixel, u16 {B,G,R,A} linear premultiplied) is a `BLEND_SPAN` destination for every source kind and paint, loaded and stored without transfer or alpha rounding (render layers; tail staging grew to 32 bytes of destination). `image_premul16_mul(pixels, count, u8 coverage row | 0, opacity)` scales such pixels by mul16(coverage·257, opacity·257), the paint modulation rule, so a scaled layer composited with `BLEND_SRC_PREMUL` is source-over at that opacity through that coverage. `image_fill_view` rejects the format (no fill of the working representation). `blend-test` and `paint-test` stay green on the change; the renderer's byte-exact layer equivalences in `scene-test` exercise the new destination.

Do not force every cached image into a full float32 surface. Keep compact decoded assets in their appropriate representation and use bounded tile scratch for higher-precision color work when it earns visible correctness. Measure conversion/lookup-table costs under KVM. Gamma-correct blending, image resampling and an accurate color transform are independent requirements; setting a PNG metadata field does not implement them.

Use half-open rectangles, explicit clip intersections and checked transforms. The renderer visits damaged tiles in row order and appends each matching paint reference in source order. A dense job index selects both its geometric tile and two adjacent offsets delimiting its paint list, a [compressed-row layout](https://netlib.org/linalg/html_templates/node91.html) with an explicit tile index per active row. Scan each 64-bit damage word once; extract set bits in increasing order with `BSF` and clear each with `word & (word - 1)` ([Intel SDM][R01]). Binning is a two-pass counting sort ([CLRS 3rd ed., section 8.2](https://mitpress.mit.edu/9780262033848/introduction-to-algorithms/)) over the items rather than a dirty-tile × item intersection scan: each item's box is clipped to the tile grid once and the dirty tiles in that rectangle come from masked damage words. The first pass counts references per dirty tile and an inclusive prefix sum turns the counts into list ends; the second walks the items in reverse source order and writes each reference at its tile's decremented offset, so every list stays in source order and each offset ends at its list start. Preparation costs O(W + D + I + R + S) for W damage words, D dirty tiles, I paint items, R references and S masked words scanned inside item rectangles; scratch is one 16-bit tile-to-dense-index map, written only for dirty tiles. It ignores row padding and does not initialize clean-tile bins. `make render-bin-test` compares the bins with a brute-force O(D × I) binning on 100 random scenes per tile size, and `make render-bench` reports 1080p preparation with 2000 items. Tile ownership keeps output pixels disjoint and preserves translucent ordering inside each tile.

The renderer publishes the next ticket and its exclusive limit together in one aligned 64-bit word. `LOCK CMPXCHG` claims up to eight contiguous tickets before a worker reads frame data. The worker retires the whole run with one locked update; callers seeing an empty cursor do not mutate it. The BSP waits for all claimed tiles before preparing a new frame. This uses constant shared space and two locked operations per run, plus reservation retries under contention. Batching trades fine-grained balancing for less cache-line contention. [Intel SDM, volumes 2 and 3][R01]; [oneTBB chunk granularity discussion](https://oneapi-src.github.io/oneTBB/main/tbb_userguide/Controlling_Chunking_os.html).

UI composition explicitly prepares the frame, publishes eligible work, wakes parked APs with one x2APIC IPI, and executes and retires its own share. The IPI carries no work data; the idle path calls the existing renderer directly. There is no callback, permanent polling core, or extra image. Frames below 32 dirty tiles, single-CPU guests and path fills remain sequential. Each AP claims at most eight tiles per wake. The 32-tile cutoff is an initial policy, not a measured crossover. `graphics-report` reports actual AP retirements, and the QEMU presentation probe requires them to be nonzero.

The BSP owns the cumulative display and renderer counters. `graphics-report` reads them directly at their full 64-bit width in the same execution context; formatting the report does not schedule presentation or require a copied statistics record.

Local QEMU/KVM observation at 1280×800: seven batches of 12 serial console clears at 45 ms spacing, reading the graphics report at each batch boundary. Each batch produced 13–14 renders including diagnostics. Before run claims, median execution was 2.365 million guest TSC ticks per render with one vCPU and 2.288 million with four; after batching it was 2.236 million and 2.087 million, respectively. The single-CPU path did not change, so run-to-run variation is material; this is not a threshold-tuning or tail-latency result.

Single-pass gathering reduced renderer BSS from 1,606,200 to 1,344,052 bytes in the 32-pixel tile object (262,148 bytes fewer). With the same `render_bench32` driver, CPU 0, seven alternating runs per build, and 32 frames per sample, native medians were 412.0 → 268.5 million TSC ticks for full damage and 21.57 → 14.42 million for sparse damage. The boot graphics test also verifies a lower-row sparse map with padding bits set; the QEMU probe compares full single- and multicore frames.

Tile and paint indices use unsigned 16-bit storage, with assembly-time assertions tying the width to their admission bounds. Reference offsets remain 32-bit because the list can hold 131,072 entries. In the same 32-pixel tile object, `size` reports a further 393,216-byte BSS reduction (1,344,052 → 950,836 bytes). Across 11 paired, alternating runs pinned to CPU 0, median full and sparse timings changed by about one percent in opposite directions: 138.08 → 136.67 and 7.59 → 7.67 million TSC ticks per 32 frames. The measured gain is memory, not a demonstrated throughput improvement.

The earlier sparse host timings above used an incorrectly indexed map. At tile size 32 it marked 40 tiles in the first row, not 125 spread across the frame. The corrected benchmark selects exactly the tiles satisfying `(x+y) mod 8 = 0` and rejects render failures. With FASM 1.73.35, CPU 0 and 11 alternating pairs of 32-frame samples, the per-tile scan and the proposed register-held `BSF`/`BTR` word scan used the same 950,836 bytes of renderer BSS. Median paired changes for the word scan were +0.7% full and +5.1% sparse guest-independent host TSC ticks, so the per-tile scan was retained at that time. The counting-sort binning above superseded it: `render_prepare` now extracts dirty tiles from damage words with `BSF`, because item rectangles are resolved against masked words. These measurements do not establish a result for sparser maps or interactive tail latency.

For triangle rasterization, incremental edge functions and a consistent shared-edge rule avoid cracks/double coverage. Clip in homogeneous space before perspective division for 3D. Interpolate attributes using reciprocal homogeneous w where perspective correction requires it; define the depth representation/comparison separately. Test degenerate triangles and extreme coordinates. [Pineda rasterization][R35]

For paths, flatten quadratic/cubic curves with a measured screen-space error bound, bounded subdivision depth and correct treatment of a degenerate chord. Fill rules, joins, caps and antialiasing coverage are part of the native drawing contract. Invalid or excessively complex input returns an error/work limit rather than allocating unbounded edge lists.

Keep native view state as the authority for both drawing and hit testing. Cached layers are justified for expensive stable content, not for every button. Rebuild a temporary drawing list from the affected visible state and use a lifetime arena for that frame. The list is a local computational representation, not an IPC command stream.

### Complete graphics capability

A fully functional native desktop needs resizing, focus, multiple views, clipping, offscreen drawing, cursor control, selection, scaling, display mode change, screenshots, and text. A full 3D path also needs transforms, clipping, interpolation, depth/stencil, textures/mipmaps, sampling, blending, and a defined shading model.

Implement a tiled software 3D renderer as the correctness reference for that path. It can call the same image/triangle primitives directly. Its scope is the OS's native graphics needs, not automatic OpenGL or Vulkan conformance.

### Acceleration decision

Software rendering remains the complete deterministic reference on the declared KVM machine. Acceleration is a separate replacement of expensive rendering work through a selected virtio-gpu capset. Venus serializes Vulkan operations and has host-memory/backend requirements beyond ordinary 2D scanout. A first-party guest implementation would need resource binding, synchronization, command encoding and a shader representation; linking Mesa in the guest is excluded. [Venus protocol overview][R87]

Compare native operation workloads, not just a triangle demo: text scrolling, large images, compositing, paths and selected 3D scenes. Count host-visible memory, copies, command traffic, synchronization latency and recovery cost. Choose one accelerated protocol only when the measurements establish a worthwhile result for the target profile. A shader or command encoder is implemented as assembly code; generated wire/shader data does not make a pre-existing guest library acceptable.

### Images and fonts

The media and text sections specify first-party image codecs, shaping, font parsing and rasterization. They call the same surface/coverage routines used by the renderer. Use serial for diagnostics before graphics initialization and for panic reporting. Once graphics is available, diagnostic text is an ordinary view using the common font/coverage path; do not retain a separate graphical boot-console renderer. Layout recomputation must not clamp the live console cursor on every call: clamping `cx` to the last column hides the overflow that `console_putc` must detect to wrap. Clamp only when the display geometry actually changes; verified by a long help line that previously overwrote one cell and now wraps across rows.

Font data is an asset. Preserve provenance/licensing for retained Terminus-derived data, or create an original font if the artwork must also be original. No font library is linked into the OS.

### Image canvas ownership
The canvas stores layers and a persistent tile map keyed by concrete `{layer_id, tile_y, tile_x}` fields. Use 128×128 tiles and a canonical premultiplied linear RGBA16_UNORM editable representation: 128 KiB per full tile. A worker's f32 RGBA tile is 256 KiB and is allocated only for operations needing float work. Display/export conversion is explicit. An empty tile is implicit transparent content; a document does not allocate the area of its bounding rectangle.

Painting or an effect produces new tiles only in the affected region and required filter halo, then publishes a document root. Undo retains old tile references. Shared source images, paths, font data and immutable effect parameters remain single owned inputs. Tile compression uses the storage units, so a 128 KiB tile spans two ordinary 64 KiB logical units without a second canvas compression implementation.

Use the packed STR hit index described in the geometry catalog, with exact shape and z-order checks. The presentation job consumes a pinned document root and visible tile set, produces damage, and shares the same render/display ownership rules as the rest of the UI. There is no second global renderer, cache manager or worker pool inside the editor. Test huge sparse canvases, cross-tile filter seams, independent views, history pressure, and closing a canvas while tiles remain in presentation.

Tests cover split-block equivalence, sample-count conservation, stereo isolation, non-finite input, gain continuity, resampler alias rejection, drift, pause/resume, underrun/overrun, deadline interference, capture/playback concurrency, and audio/video synchronization. Correctness tests run independently of sound hardware; timing and end-to-end latency tests require the actual selected QEMU backend.

### Vector documents (SVG)

Implemented (plan step G1). `lib/graphics/svg.asm` (+ private `svg_xml.inc`, `svg_value.inc`, `svg_path.inc`, `svg_build.inc`, `svg_text.inc`, `svg_data.inc`; contract `lib/graphics/svg.inc`) is a pure library compiling an SVG 2 static subset into a position-independent render tree in a caller buffer: `svg_parse(SVG_IN, scratch, bytes) → SVG_OK | SVG_E_BUDGET | _XML | _ROOT | _DEPTH | _ARG | _TEXT`. Design is usvg-style normalisation (resvg): XML 1.0 tokenizer with namespaces and the five predefined entities plus character references (no DTD), an FNV-1a open-addressing id index, then one depth-first walk carrying the CSS cascade (presentation attributes, then `style=""`, `inherit`), an f64 CTM and the viewport, emitting a flat command list (FILL, STROKE, PUSH/POP_CLIP, PUSH/POP_LAYER) with resolved paths (PSEG), paints (solid ARGB with folded opacities, or per-use gradient records with the gradient→path matrix), stroke records and clip-entry arrays. Content: path data (§9.3 grammar and error rule; arcs → cubics per §B.2.4/B.2.5 in ≤ 45° pieces), basic shapes, g/a/defs/symbol/use/switch/nested svg (viewBox, preserveAspectRatio, viewport clip unless overflow is visible), transform lists, units px/%/em/ex/in/cm/mm/pt/pc, CSS Color 4 colours, currentColor, url() paints with fallback, linear/radial gradients (units, gradientTransform, spreadMethod, href inheritance of attributes and stops, sRGB interpolation via `gradient_build`), opacity (a layer, folded into a lone command), clipPath (union of children with their own clip-rule; clipPathUnits; clip-path on the clipPath intersects), stroke properties with dashes, and text/tspan through `para_layout` (x/y/dx/dy lists, xml:space, text-anchor per chunk; generic serif → SERIF, monospace → MONO, else SANS; weight ≥ 600 bold, italic/oblique italic) drawn as glyph outlines. Unsupported elements (filter, mask, pattern, marker, image, foreignObject, script, style sheets, animation, textPath, tref) are skipped and counted in `SVG_TREE_UNSUPPORTED`. Cost O(document) plus O(commands × group depth) for group insertion; scratch holds the decoded strings (n bytes), 32-byte elements, 16-byte attributes, 64-byte commands and text temporaries.

`runtime/svg_paint.asm` `svg_paint(tree, transform)` is the only SVG code that calls the renderer (runtime → runtime/library edges; a library calling `paint_*` would be an upward edge): one 2×3 product per command, gradient inverses written into the tree, clip entries pointed at tree paths, then `paint_fill` / `paint_stroke` / `paint_push_clip` / `paint_push_layer`. The tree is borrowed until `render_execute` returns.

Compositing semantics: SVG content composites in linear light like all system content. This deviates from SVG's default color-interpolation (sRGB) for compositing: antialiased edges and translucent content over other content differ from sRGB-space renderers (librsvg, browsers); opaque content over the backdrop and gradient colours (interpolated in sRGB) do not.

Verification: `make svg-test` (tests/svg_test.c) renders 80 pinned resvg-suite fixtures (assets/spec/svg, SOURCE and SHA256SUMS) through the real tile renderer against `rsvg-convert` 2.63 (five clip fixtures against the resvg suite's own PNG where librsvg violates CSS Masking; evidence in SOURCE), with only the bundled faces visible to fontconfig. Pixel classes: text (excluded from max), mixed (≥ 2 commands; linear-vs-sRGB compositing bound B + 24, B = 73 derived), coverage-model (a command's analytic coverage differs from its exact union coverage; bound 255·|model − exact| + 24) and pure (coverage-domain comparison: max ≤ 24, mean ≤ 1.0 LSB).

## Audio

### Virtio sound and direct stream handling

Use virtio-sound for both playback and capture. It matches QEMU's target and avoids an unrelated emulated HDA driver. Query stream capabilities, set parameters, prepare/start/stop/release streams, post event buffers, and retain PCM buffers until completion. The transport needs control, event, transmit, and receive queues. [Virtio sound][R03]

The transmit and receive period queues are ring-owner queues (`drivers/snd.asm`, contract `drivers/snd.inc`): period p is a fixed slot owning descriptors 3p..3p+2 (transfer header, PCM, status). The queue interrupt only completes the owner task's `WAIT`; that task takes completed periods with `virtio_ring_take` (`snd_play_take`), refills the same PCM spans from the mixer, and republishes them with `virtio_ring_republish` (`snd_play_publish`). No per-period request record, descriptor reallocation or second completion FIFO exists. Control requests stay synchronous with a deadline, and a timeout resets the device, which unpublishes every period, before any buffer is reused; `snd_reset_count` tells the owner to reopen its streams.

**Implemented: the playback engine** ([runtime/audio.asm](../runtime/audio.asm), contract [runtime/audio.inc](../runtime/audio.inc)). `audio_task` (system/work_dispatch.asm) is the single owner of virtio-snd after boot: every control request, the transmit queue and the receive queue. It is spawned with `sched_spawn_deadline` (CBS budget 1 ms, period 5,333,333 ns = one 256-frame period at 48 kHz, pinned to the BSP where the sound vectors are routed) only when an output stream exists, and it joins the lifecycle gate as `GATE_AUDIO`. The stream opens once at boot (S16, 48 kHz, stereo, three 1,024-byte periods) and runs continuously: each completion wakes the task, which credits the period, mixes the next 256 frames from up to 16 sources with `mix_process` (gain ramps, NaN/Inf sanitising, soft-knee limiter), converts to S16 once (SSE2 `cvtps2dq` round-to-nearest, `packssdw` saturation) and republishes it, so the device holds up to 16 ms of mixed audio; idle sources contribute silence. A source is a producer-owned `SOURCE` record (596 KiB: a 65,536-frame (1.365 s) stereo float32 SPSC ring, sized to hold a player's 1 s watermark plus a staged decoded block, with a 256-frame mirror so the mixer always reads one period contiguously, plus resampler state): the producer writes frames, `SFENCE`s, then stores the head; the engine stores the tail after mixing; both are plain aligned stores under x86-64 TSO. `audio_source_open` converts mono to stereo and resamples other rates (8–192 kHz) on the producer side with dsp_audio's polyphase resampler and a Kaiser-windowed sinc table (`rs_design_kaiser`: 256 phases × 64 taps, β = 8.6 ≈ 86 dB stopband, cutoff at the output Nyquist minus half the 0.17-Nyquist transition band; Kaiser 1974, Smith's bandlimited interpolation), primed with T/2−1 zeros at open and padded with T/2 zeros at end of input (`audio_source_write` count 0) so the converted length is exact and no input frame is lost. Slots are published with `LOCK CMPXCHG`; the engine reads them only inside mix sections bracketed by `LOCK INC` of a sequence word, and `audio_source_close` (`XCHG` then wait while that sequence is odd and unchanged) guarantees the engine never touches a closed `SOURCE`; sections never block. Per period the cost is O(16 + 256 × active sources). Clock: each period records every source's contribution (tagged with the source's open serial) and completion adds it to that source's played position (`audio_source_position`); `audio_now_frames` is the frames the device completed with `VIRTIO_SND_S_OK` minus its last reported latency. Periods returned unplayed (stream stop at the gate, device reset) still credit their sources, so `audio_source_pending` reaches 0, but do not advance the clock. Failure contract: `audio_source_open` returns −1 without an engine, with a bad argument or with all 16 slots taken; `audio_source_write` never blocks and returns the frames accepted; a stream that fails to open stays down and is retried on every pass; at the lifecycle gate the engine stops and releases both streams and takes back every period, and after the gate (or after a device reset) it reopens them. Capture also runs on the owner: the UI's `audio_capture_open/stop` post a request word, wake the owner and park on a persistent `WAIT` (5 s deadline, then an untaken request is withdrawn with `LOCK CMPXCHG`; a taken one is always answered), and captured periods flow through the driver's SPSC byte ring to `snd_capture_read`, dropping a period (counted) rather than overwriting unread bytes. Producers for the shell are `apps/player.asm` players (see *Streaming playback* below): `beep` (440 Hz sine, 250 ms, 5 ms linear attack/release from a renormalised rotating phasor), `audio-mix-demo` (440 Hz and 660 Hz at once, two mixed sources) and `audio-play`/`audio-stream-play` (a file streamed through the demuxers and decoders; the prompt returns at once). Verification: `make dsp-audio-test` (Kaiser table against a long-double reference, 44.1→48 kHz sine), `make audio-engine-test` (the engine against a fake transmit queue with the real mixer/resampler: exact samples across the ring wrap, position/pending, gain ramp, pause fade without lost frames, two-source sum, close/reopen without stale credit, 24→48 kHz length/phase/amplitude, clock, reset and gate recovery, the capture mailbox including withdrawal, argument limits), `make media-cmds-test`, `make check-guest` (the `sound` boot check plays 60 ms of periods and requires ≥ 4 `S_OK` completions, then captures), `make check-app`, and `make audio-engine-probe-test`, which records the guest's output through QEMU's `wav` audiodev and requires, by Goertzel detection over 20 ms Hann windows, the 440 Hz beep, the 440+660 Hz mix and a served 1 kHz FLAC in order, then a served Ogg Opus file (encoded on the host with libopus + libogg) and a 48 kHz WAV, each located in the recording by FFT cross-correlation with the host reference (libopus's decode of the same packets after pre-skip and trimming; the WAV samples) and required to reach a normalized cross-correlation of at least 0.99 over both channels, with the p99 of the `shell state` round trips timed while the three files play (53) under 50 ms. `audio_source_clock(id)` is the per-source master clock for A/V sync: the source's device-completed frames minus the last reported device latency (clamped at 0), -1 for a closed id; `apps/player.asm` `player_clock` adds the stream position of the last open/seek under a sequence count, and `apps/video_player.asm` presents against it. Underruns are counted per source: `SRC_STARVED` (engine-written) counts periods in which a playing source that has been written to, and has not marked the end of its input (`SRC_ENDED`, set by the count-0 write), holds less than one period. `player_underruns` publishes the count per player, and the video statistics line reports it as `audio-starved`, which `media-hol-probe-test` requires to stay 0.

**Implemented: streaming playback (step E2, decode half).** One pipeline from container bytes to float frames, [lib/media/audio_stream.asm](../lib/media/audio_stream.asm) (contract [audio_stream.inc](../lib/media/audio_stream.inc)), pure and caller-owned, over the demuxer window protocol of [lib/media/demux.inc](../lib/media/demux.inc): WAV s16/s24/f32 and `WAVE_FORMAT_EXTENSIBLE` (`wav.asm`), native FLAC, Ogg Opus and Ogg FLAC (`ogg.asm`, RFC 3533/7845 and the FLAC Ogg mapping), and the first Opus or FLAC audio track of Matroska/WebM (`matroska.asm`, RFC 9559), identified by `media_sniff`; 1–2 channels. Each `astream_read` decodes exactly one packet or FLAC frame and converts it to f32 with SSE2 (exact for integer PCM and FLAC: scale 2^-(depth-1)), so memory is the AST state (2.9 KiB), a 1.13 MiB work area (PCM staging, Ogg packet / CodecPrivate / SEEKTABLE buffer, Opus decoder state) and the caller's window, whatever the file length. FLAC is decoded frame-incrementally ([codec_audio.inc](../lib/media/codec_audio.inc)): `flac_meta_block` walks metadata one block at a time (only STREAMINFO and the stored part of SEEKTABLE are read; pictures and padding are skipped by length), `flac_frame_decode` decodes one frame from any byte offset and reports `FLAC_E_NEED` when it continues past the bytes given (the bit reader distinguishes a read past the end from an invalid code), `flac_frame_sync` scans for the 0xFFF8/0xFFF9 sync code and accepts a header only when its CRC-8 and STREAMINFO parameters check, the caller confirming by CRC-16 and rescanning from offset + 1 on failure (libFLAC `frame_sync_`), and `flac_seek_point` picks the last SEEKTABLE point at or before a target (RFC 9639 8.5); `flac_decode` (analyze, trim) is now the same frame decoder in a loop plus sequence checks and MD5. Opus timing follows RFC 7845: positions on the output timeline start at −pre-skip, and output begins at position 0 by the same rule that discards decoded frames before a seek target; the end is trimmed by the final page's granule (Ogg) or the last block's `DiscardPadding` (Matroska); the OpusHead output gain is folded into the s16→f32 scale. Damage is recovered and counted: Ogg CRC/sequence errors (page dropped, timing re-anchored), Opus packets the decoder rejects, FLAC frames failing a CRC (resync), a truncated last frame. Seeks: WAV exact, FLAC via SEEKTABLE then decode-and-discard (from the first frame without a table), Ogg by `ogg_seek` bisection with the 80 ms pre-roll, Matroska by Cues; positions are exact except Matroska Opus, whose packet start after a seek comes from its block timestamp and is exact to one `TimestampScale` tick (ffmpeg stores `CodecDelay` exactly but adds it to block timestamps rounded to 1 ms). Players ([apps/player.asm](../apps/player.asm), contract [player.inc](../apps/player.inc)): up to 8, each owning one engine source and, for files, one 3.4 MiB decode allocation (work area, 1 MiB file window, 1 MiB peak pyramid, AST). `player_open(fs object, flags)` sniffs and reads headers synchronously on the calling task, opens the source and publishes the player with `media_submit`; from then the `MEDIA_JOB_AUDIO` step `player_media_step` on `media_task` is the source's single producer: it keeps `PLAYER_WATERMARK` = 48,000 output frames (1 s) queued, decoding at most 9,600 input frames per step (`MJ_AGAIN` between steps so image jobs interleave), re-arms itself every 100 ms (`MJ_LATER`), refills the window with `fs_read` on `DMX_NEED` (1 MiB sequential reads), flushes the resampler at the end and reports `PLAYER_ENDED` when the device has played every frame. Control (`player_pause`, `player_seek`, `player_volume`, `player_close`) writes request fields and resubmits the job; the step applies them (a seek restarts the source, dropping queued audio) and publishes state, position (base + device-completed frames × rate / 48,000) and duration; a step that runs late (the lifecycle gate parks `media_task` and stops the device) restarts the 2 s stall clock. The waveform summary ([lib/media/peaks.asm](../lib/media/peaks.asm)) is a min/max pyramid built while decoding: level 0 holds one {min, max} per 256 frames over all channels, level k+1 merges pairs of level k (carry like a binary counter, O(1) amortized per sample); when level 0 fills its storage the levels shift down and the bucket width doubles, so any length fits (1 MiB: 65,536 buckets, 5.8 min at 48 kHz before the first doubling); `player_peaks` copies a level out under the player's ticket lock for the future waveform view. `audio-play <path>` is `app_media_play`: a one-shot playing player, printing `media status <status> <frames>` (frames the container states: FLAC STREAMINFO, WAV length; 0 for Ogg Opus and Matroska); `audio-stream-play` receives into the command workspace, stores `/stream.audio` and plays that file the same way. Verification: `make flac-stream-test` (libFLAC 1.5 encodes of 8/16/24-bit, mono/stereo, block sizes 192–16,384, plus a variable-blocking rewrite of each: metadata block by block, every frame bit-exact against the libFLAC decode with correct sample numbers and lengths, every strict prefix `FLAC_E_NEED`, corruption `FLAC_E_FORMAT`, capacity `FLAC_E_CAP`, sync from random byte offsets landing on the first true frame, SEEKTABLE seeks reproducing the reference at the target, `flac_decode` with MD5), `make audio-playback-test` (ffmpeg fixtures streamed through windows that end at a `PROT_NONE` page: WAV s16/s24/f32/extensible, FLAC 16/24-bit native, in Ogg and in Matroska bit-exact against ffmpeg's decode with exact frame counts and seeks; Ogg Opus mono/stereo with the exact libopus+libogg RFC 7845 length and every sample within 2 LSB of libopus's s16 decode, the WebM remux bit-identical to the Ogg decode, seeks within 30 dB SNR of the sequential decode; a corrupted Opus page or FLAC byte skipped and counted with every surviving FLAC block exact at its position; a truncated FLAC ending after its last whole frame; the peak pyramid equal to a direct min/max at every level with and without width doubling), `make audio-engine-test` (65,536-frame ring), `make media-cmds-test`, `make check-app` (`audio-play`, `audio-stream-play`), and `make audio-engine-probe-test` (above: Opus and WAV playback correlated against host references, shell p99 under 50 ms during playback).

Do not expose ALSA/PulseAudio/PipeWire-style guest APIs. The host may use one of those backends through QEMU; the guest uses direct native routines for stream state, mixing, and capture buffers. QEMU's documented stream restrictions must be verified for the pinned binary rather than interpreted as a requirement that the guest run Linux. [QEMU sound][R33]

Use one mixing context for the hardware playback stream and direct access to bounded source-stream rings. Capture distributes samples to actual consumers with ownership rules; do not create a daemon and IPC path between a local source and the mixer.

Choose 48 kHz as the native mix rate and float32 working samples, with format conversion at the device boundary. It offers headroom and straightforward SIMD mixing. Enable and save the required SIMD state first. Define treatment of NaN/infinity and denormals; no input sample may contaminate an entire output buffer indefinitely.

### Sound command and stream state

Discover stream count, direction, formats, rates, channel limits and supported per-stream features through control requests. The wire defines four queues, but not every optional event or shared-memory mode is implemented by every backend. The inspected QEMU implementation exposes ordinary PCM transfers and a supported format/rate set; the guest must not depend on an unadvertised XRUN event. [Sound wire definitions][R76], [QEMU sound implementation][R77]

Each concrete stream has one lifecycle: discovered, configured, prepared, running, stopping, then released. SET_PARAMS establishes the selected buffer/period shape; PREPARE establishes the ready state; START and STOP change streaming; RELEASE relinquishes it. A control request's completion and the completion of in-flight PCM buffers are separate observations. A UI pause does not authorize freeing every period immediately.

The reference mix is stereo. Negotiate a supported device format for the float32 48 kHz mixer and convert at the device boundary when necessary. A playback descriptor chain contains the stream identity, readable PCM payload and writable status; capture uses writable PCM payload with its status. Separate status bytes from PCM length before checking whole frames, and account short/error completions explicitly. Reuse a period only after the device releases it.

On start, prepare and queue sufficient silence/initial content before enabling playback so the first scheduling delay does not immediately underrun. On stop, define whether native “pause” preserves pending content, “drain” waits for it, or “discard” intentionally abandons it after safe device retirement. These are distinct user operations, not interchangeable labels.

### Timing and resampling

A useful starting operating point is 256 frames per period, giving 5.333 ms at 48 kHz. Three queued stereo float32 periods occupy 6,144 bytes and represent 16 ms of audio, before host/device latency. Queue depth and period size are tuning inputs; 16 ms is not a claimed measured end-to-end latency.

Measure submitted/completed frames, reported device latency, underruns/overruns, guest scheduling delay and host loopback latency. Sample counts define the logical stream position; the audible-time estimate also accounts for backend delay and uncertainty. Correct sustained clock drift through bounded resampling.

Use a polyphase/windowed-sinc FIR resampler, with a fractional phase accumulator and rate-appropriate low-pass cutoff. Simple linear interpolation is insufficient for general downsampling because it does not adequately remove aliasing. Tap count is chosen from measured passband error, stopband rejection, and CPU budget. [Bandlimited resampling][R34]

For S streams, C channels, F output frames and T taps, resampling work is O(SCFT), mixing is O(SCF), and filter history is O(SCT). A table of p phases with T float32 taps uses 4pT bytes; 256 phases ×32 taps costs 32 KiB. This is an illustrative budget, not a promised quality level. Sweep tones and impulses must establish the actual response.

Mix with explicit gain ramps to avoid clicks, use a bounded limiter if needed, and dither when reducing precision. A limiter's lookahead contributes to latency and must be counted. No allocator, disk access, text logging, or unbounded lock may occur in the audio deadline path.

### Clock estimates and media synchronization

Maintain submitted, completed and logically consumed frame counters. Device-reported queued latency is useful but is not necessarily the complete host/DAC delay. QEMU backend buffering and host scheduling add uncertainty. A logical sample timeline is exact for the mixer's generated samples; mapping it to audible wall time is an estimate that must be calibrated with loopback measurements.

For synchronized playback, compare video presentation timestamps with the selected audio timeline estimate and its uncertainty. Delay an early video frame and drop an obsolete late presentation when necessary, while still decoding any frame needed as a prediction reference. Do not alter filesystem timestamps or the monotonic scheduler clock to force synchronization.

For asynchronous capture/playback clocks, control a resampling ratio from slowly filtered buffer occupancy or verified timing observations. Bound the correction and its rate of change. If the stream has a genuine discontinuity, report/reset the timeline explicitly instead of slowly stretching minutes of audio to conceal it. Long tests must distinguish steady drift, host pause and a dropped period.

### Mixing effects and capture

The audio worker reads an immutable snapshot of current stream gains/routes for each period. A UI gain change becomes a short ramp; no UI lock is taken in the sample loop. Mix with sufficient headroom, specify saturation/limiting at final output, and reject or sanitize non-finite floating-point values from data/effects before they contaminate the whole mix. Configure denormal handling and preserve MXCSR across execution switches.

Capture periods are drained to owned buffers promptly. Recording consumes those buffers in bounded batches and commits chunks through the filesystem outside the deadline path. Disk pressure produces a visible recording overrun or an intentional stop; it cannot stall the capture completion handler indefinitely. Streaming and local recording may share a retained capture block with a precise lifetime count, without copying it into an object hierarchy.

Provide peak/RMS meters, per-stream gain/mute, routing, recording position and underrun/overrun counters. Effects use a known ordered list of direct routines and state records. A general dynamically loaded audio plugin ABI is unnecessary.

For spectrum displays and long convolution effects, use an in-house radix FFT implementation with O(N log N) work and O(N) working storage for the selected transform size. Overlap-save/add convolution trades CPU time for block latency, which is counted in the audio budget. Short filters stay direct FIR where that is cheaper. FFT scaling, inverse normalization, window response and numerical error need independent reference tests. [Cooley–Tukey][R99]

### Audio features and verification

Implement per-stream gain/mute, routing to the concrete playback/capture streams, pause/resume, drain, device reset, recording, underrun reporting, and synchronized media position. Accessibility/UI sounds share the same mixer rather than opening another stack.

Capture starts as native PCM. The media section specifies FLAC for lossless storage and Opus for the selected communication tools, both implemented in assembly. Encoding runs outside the device deadline path.

The current whole-file FLAC trim operation decodes into its PCM span and compacts the selected samples in place. Encoded input is dead by then, so the encoder reuses the same file-byte span for output rather than reserving a third 8 MiB buffer. Neither the encoder nor the filesystem retains the old input bytes.

The shell acquires both whole-file media spans only while a synchronous media operation is active. One uninitialized 16 MiB buddy block supplies the two spans; the file reader, decoder and capture path populate their valid bytes before use. Playback does not use the workspace at all: players stream from the file into their own pages, and the audio device uses driver-owned period buffers. A fragmented heap may reject this contiguous request; idle workspaces do not reserve the block.

Tests include silence, impulses, full-scale mixed signals, changing rates, long-duration drift, malformed compressed frames, buffer starvation, capture overrun, repeated stop/start, and load from network and storage. Record output for numerical comparison. “No crash” is not evidence that sound is correct.

### Shared execution path
The device driver owns sound commands and period buffers. Media runtime owns stream scheduling, sample clocks, gain state, and device-period assembly. Pure libraries own decoding, resampling, mixing, transforms, and conversion over supplied memory. The same path serves playback, tones, capture monitoring, recording, and editing. A test tone is an ordinary concrete sample producer, not a second drain/requeue engine inside the driver.

Use a fixed native device mix rate selected when opening the actual device; the current target is 48 kHz. The primary stereo processing path uses interleaved float32 samples, matching the existing mixer and keeping stereo frames contiguous. Multichannel effects use separately named planar float32 kernels when their access patterns justify them. Mono, stereo, and planar multichannel blocks are concrete layouts; they do not carry a per-sample format dispatch.

An audio block describes frame count, capacity, channels implied by its concrete type, origin frame/timestamp, and retained allocation owner. “Samples,” “frames,” and “bytes” are different units. FLAC s32 output converts once into the processing representation; capture S16 converts at ingress; final quantization to device S16 happens once at egress. A codec capable of producing the selected processing format directly can avoid an intermediate buffer through a specialized output kernel.

Each stream has a bounded PCM ring, decoder state, resampler history, gain ramp, and consumed/produced frame counters. Buffers are allocated before playback admission. Decoder jobs run ahead to the stream's watermark; the audio deadline task only consumes prepared samples and executes bounded DSP. It does not read disk, allocate a transform plan, parse a font, or wait for network packets.

### Capture and media editing
Capture completion moves a period into a bounded ring and immediately replenishes device capacity. Recording consumes chunks into storage transactions; playback monitoring consumes its own retained block references or an explicitly copied small block. A slow recorder cannot indefinitely pin every device period. Report overrun with a timestamped discontinuity; never splice discontinuous audio while pretending the sample clock was continuous.

An audio editor stores immutable source chunks and an edit-decision sequence of ranges, gains, and transforms. This shares document history, storage transactions, waveform summaries, and render scheduling without using text-specific pieces. Waveform previews use a concrete multiresolution min/max hierarchy: building O(samples), querying a viewport proportional to displayed bins plus boundary work. It avoids rescanning an hour of PCM for each redraw. Spectrograms use the shared window/FFT kernels and a bounded tile cache.

A video editor uses an indexed sequence of clips and explicit decode-reference graphs. Thumbnails and previews share decoded immutable frames when their color/scale semantics match, and use caller-owned conversion/scaling work otherwise. Device presentation pins end at the actual display release point. Capture/encode jobs obey the same cancellation and storage durability rules as playback.

### Audio timelines waveform indexes and effects
Use a persistent duration-augmented sequence of concrete audio clips. Each clip references immutable source-frame ranges and immutable effect parameters; edits split/join clip nodes and publish a root. A clip's sample-rate conversion and gain are timeline operations, not copies of source PCM. The source may be compressed on storage, but the preview ring contains admitted decoded frames. Cache keys include source identity, effect parameters, output rate, and channel interpretation.

Store waveform summaries on disk with the source identity. For stereo, a base summary of 256 frames holds four f32 extrema, or 16 bytes. A balanced compact binary summary tree with `L` base leaves uses `2L-1` nodes, without padding the leaf count to a power of two. One hour at 48 kHz has 172,800,000 frames, 675,000 base summaries, and 21,599,984 bytes of stereo extrema before headers and indexing. Only visible summary pages are resident. Exact range queries decompose into tree nodes and inspect boundary samples; work is O(log sample_count) summaries per display column plus bounded base-bin boundary work, not a promise of O(1) exact queries for every interval.

Spectrograms use a fixed analysis window/hop and tiled STFT output. An edit invalidates only affected source/effect ranges and overlap halos. Treat analysis output as disposable cache; it is not part of undo content. A preview effect graph is topologically compiled to concrete kernels with live-buffer reuse. The export graph can use a higher admitted work budget without changing the meaning of clip edits. Time scaling and convolution declare latency and error/quality criteria; tests include transients, near silence, stereo phase, and reconstruction across block boundaries.

Clock fitting uses a small bounded set of centered device/monotonic samples, with a rate/offset fit and rejection of discontinuities. For example, 32 pairs of 64-bit counters use 512 bytes before fit state. Limit ratio slew and validate oscillator/drift bounds against the selected backend. The frame counter remains authoritative for sample order; an estimator correction cannot duplicate or delete recorded frames silently.

## Media formats and bounded computation

### Images compression and audio codecs

Implement PNG as the first lossless exchange image format, with declared support for relevant color/alpha metadata and animation semantics. The third edition includes capabilities that an older minimal PNG decoder may not implement. Keep a native image's decoded surface and metadata separate from its encoded original so lossless save does not accidentally discard unknown required information. [PNG specification][R38]

PNG requires a first-party DEFLATE decoder/encoder. Bound the bit reader, Huffman tree/table construction, back-reference distance, total output bytes and scanline arithmetic before allocation. Reject impossible/incomplete coding trees according to the format rules. Overlapping back-reference copies must reproduce the defined byte sequence; an ordinary non-overlapping vector copy is not always correct. [DEFLATE][R94]

Use bounded decode units and a caller-supplied output/work budget across all codecs. Compressed length alone is not a reliable memory estimate. Retain the original encoded source when useful, and cache decoded regions according to actual visibility. Animation disposals/blend operations must update the correct canvas history; every frame is not necessarily a standalone full image.

Implemented GIF: `lib/media/codec_gif.asm` (contract in `codec_gif.inc`) decodes GIF87a/GIF89a as an incremental frame iterator over caller-owned memory: `gif_info` (structural O(bytes) pass: screen size, image count, raw NETSCAPE2.0/ANIMEXTS1.0 loop count, summed raw delays), `gif_begin` (header, global table, clears the canvas) and `gif_frame_next` (applies the previous image's disposal, parses extensions, LZW-decodes the next image straight onto the composed canvas). LZW is Welch's dictionary in the GIF Appendix F variant: LSB-first variable codes from min+1 to 12 bits across data sub-blocks, KwKwK, deferred Clear (a full 4096-code table keeps 12-bit codes until Clear), prefix/suffix tree expanded through a 4096-byte stack; interlace follows Appendix E. Canvas: B,G,R,A bytes with straight alpha; disposal 2 clears to transparent (browser behaviour, the background index is unused), disposal 3 restores a rectangle saved before the image was drawn, reserved methods 4-7 leave the canvas, frames are clipped to the logical screen, a Plain Text Extension consumes the pending Graphic Control block, indices past the active table are opaque black. Work memory: the 18560-byte `GIF_DEC` record plus the canvas and a 4·W·H save buffer; time O(bytes + pixels). Failures are explicit and sticky: `GIF_E_FORMAT` (signature, block, zero screen, code size outside 2..8, no colour table), `GIF_E_TRUNCATED`, `GIF_E_LZW` (a code above the next free code); an early End of Information or a missing one is accepted, leaving undrawn pixels unchanged. Delays and loop counts are reported raw; the player applies its 20 ms minimum. Verification: `make gif-test` composes 30 generated fixtures (27 written by giflib's encoder, 3 by a first-party LZW encoder for deferred Clear, missing Clear/EOI and early EOI) byte-exact against giflib `DGifSlurp` rasters composed by the stated rules, plus every truncation of a 5-frame animation and the format/LZW error cases.

Implemented JPEG (step F2): `lib/media/codec_jpeg.asm` (contract in `codec_jpeg.inc`) decodes the ITU-T T.81 Huffman processes - baseline, extended sequential and progressive with 8-bit samples - for 1, 3 or 4 components (sampling factors 1..4, interleaved and non-interleaved scans, multi-scan sequential frames, restart intervals, K.3 default tables for sequential streams without DHT) to BGRA8888 (A = 255, so the result is also a valid BGRX/premultiplied surface). `jpeg_info(bytes, len, info)` parses the segments up to the first SOS and reports size, components, colour space (libjpeg-turbo's JFIF/Adobe/component-id rules), process, the EXIF IFD0 Orientation (reported, not applied) and the exact work bytes for each scale (shared `JI_WORK`, per participant `JI_PART`); `jpeg_start(work, work_bytes, bytes, len, dst, stride, scale, simd)` binds a decode at 1/2^scale (scale 0..3) whose task graphs the caller runs with `jpeg_node` (parallel decoding below). Huffman decoding uses a 9-bit (length, symbol) lookahead with the F.16 MAXCODE walk for longer codes plus an AC table that decodes run, size and value in one lookup when they fit 9 bits; G.2 progressive decoding (DC/AC first, successive-approximation refinement with EOB runs) fills an int16 coefficient buffer, single-scan sequential images with restart groups are inverse-transformed MCU by MCU without one, and the other single-scan images use a ring of 4 iMCU rows of coefficients. The 8x8 inverse DCT is the libjpeg ISLOW (Loeffler-Ligtenberg-Moschytz) integer algorithm evaluated with PMADDWD on coefficient pairs held in a pair-interleaved block layout; the SSE2 (4 columns) and AVX2 (8 columns) kernels, chosen once per decode by the caller's `cpu_caps` (`CAP_AVX2`)-derived flag, run the identical modular operation sequence. Scaled output uses libjpeg-turbo's per-component DCT-size choice and the jidctred.c 4x4/2x2/1x1 transforms with exact 64-bit intermediates; upsampling and colour conversion follow jdsample.c/jdcolor.c (fancy h2v1/h2v2/h1v2 triangle filters with replicated edges, box replication for other integral ratios, 16-bit fixed-point YCbCr, YCCK via CMYK, CMYK mapped as Adobe-inverted ink with round(c*k/255)), with SSE2 interior loops. Time is linear in input bytes plus output pixels; shared work memory is about 22 KB of context and tables + per component the IDCT plane (blocks x DCT size squared, 64-byte rounded), plus 128 bytes per MCU-padded block in coefficient-buffer mode or for 4 iMCU rows in pipeline mode, plus two graph buffers (36 B per node, 4 B per edge; at most 3R+65 nodes and 7R+192 edges for R iMCU rows); each participant needs 1.7 KB (entropy state, IDCT scratch, 10 MCU blocks) and one upsampled row per component. Failures are explicit (`JPEG_E_ARGS/FORMAT/UNSUPPORTED/DATA/TRUNCATED/WORK`): arithmetic, lossless, hierarchical, 12-bit and DNL streams are unsupported, bits taken past a marker report corrupt data or truncation; output rows are written as they decode, so a failed decode may leave pixels inside the output rows (never outside them). Not provided: libjpeg's optional inter-block smoothing of incompletely refined progressive coefficients (complete streams are unaffected). Verification: `make jpeg-test` compares 73 fixtures (cjpeg/jpegtran from rendered gradients, noise, text-like edges and 1x1, 2x7, 17x9, 333x201, 640x480 sizes; quality 1/5/50/75/85/90/100; 4:4:4, 4:2:2, 4:2:0, 4:4:0, 4:1:1, 4:2:0-at-4x2, grayscale, Adobe RGB; restarts; progressive and multi-scan sequential; CMYK/YCCK through libjpeg's API) byte-exactly with libjpeg-turbo 3.x (JDCT_ISLOW, fancy upsampling, no block smoothing) at all four scales with both kernels, and checks exact work sizes, guard-page confinement, EXIF parsing, error statuses and SSE2/AVX2 agreement on 900 corrupted streams; every decode is repeated with its graphs in a random topological order and on 4 executor threads and must give the same bytes (and fail iff the serial decode fails). Measured on the i7-1370P host for a 1920x1080 4:2:0 q85 image: 7.5 ms baseline / 18.4 ms progressive (AVX2) against libjpeg-turbo's 6.8 / 15.9 ms.

Implemented WebP (step F4): `lib/media/codec_webp.asm` (container, alpha, upsampling, composition; contract in `codec_webp.inc`), `lib/media/webp_vp8.asm` (lossy) and `lib/media/webp_vp8l.asm` (lossless) decode RFC 9649 files - simple `VP8 `/`VP8L`, extended `VP8X` with `ALPH`, `ANIM`/`ANMF`, skipped metadata/unknown chunks - as a frame iterator over caller-owned memory, like GIF: `webp_info(src, len, info)` (structural O(bytes) pass validating every chunk, ANMF rectangle, VP8 frame tag and VP8L header; canvas, frames, loop count, background colour, flags, total duration, work bytes), `webp_begin(dec, src, len, canvas, stride)` and `webp_frame_next(dec, frame, work, bytes)`, the serial schedule of the frame's task graph (`webp_frame_start` / `webp_frame_node`, parallel decoding below). Output is BGRA8 straight alpha, byte-identical to libwebp's default decode. Lossy: RFC 6386 key frames - libwebp-compatible boolean decoder (56-bit refill, same end-of-data rule), segment/filter/quantizer headers, contextual mode and token decoding, intra prediction from unfiltered neighbours (127/129 borders, replicated above-right; TrueMotion in SSE2), exact inverse WHT/DCT, and the normal/simple loop filter per macroblock in raster order as a 16-lane SSE2 kernel (libwebp's saturating sign-flipped formulation, exact w.r.t. RFC 6386 section 15); then libwebp's "fancy" 9-3-3-1 chroma upsampling on row pairs and BT.601 14-bit fixed-point conversion (SSE2, PMULHUW, unsigned-saturating blue). `ALPH`: raw or lossless-coded planes, horizontal/vertical/gradient unfiltering (no level dithering, libwebp's default). Lossless: all four transforms applied in place over the whole image (colour-index expansion from the buffer tail), colour cache, LZ77 with the 120-code 2-D distance map, two-level (8-bit root) canonical prefix tables built as zlib/libwebp `BuildHuffmanTable` with incomplete codes rejected, entropy-image groups ranked through a 64Ki-bit used-index set so tables exist only for used groups. Animation follows `WebPAnimDecoder`: key-frame rule, dispose-to-transparent (the ANIM background colour is reported, not painted), non-premultiplied 8-bit "over" with libwebp's integer rounding, and copy (not blend) inside a disposed previous rectangle. Complexity O(file bytes + pixels); work memory per frame: lossy = luma + chroma planes + 40 B per macroblock column + 3.6 KiB context (+ alpha plane, + w*h*4 blend source in animations), lossless = w*h*4 + three w*h/4 tile images + 12.4 KiB used-group set + two worst-case prefix-table groups (2 x 20.3 KiB) + caches. `WEBPI_WORK` is exact for lossy and one-group lossless images; a lossless image needing more tables returns `WEBP_E_BUDGET` after a measure-only pass over its codes with `WEBPD_NEED` = the exact bytes and the canvas and iterator untouched (callers retry with that size); other errors (`FORMAT`, `TRUNCATED`, `BITSTREAM`) are sticky and `ARG` rejects a short stride. Measured (i7-1370P host, 1920x1080 synthetic photo, 40 runs): lossy 6.6 ms vs libwebp 6.4 ms, lossless 25.5 ms vs 21.4 ms. Verification: `make webp-test` - undefined-RFLAGS audit of the three objects, then 73 fixtures (lossy q10/75/100, methods, sharp-YUV, 1-4 segments, filter strength/sharpness/simple/strong/auto, 1-8 partitions, alpha raw/lossless x none/fast/best filters x level reduction, lossless -z 0..9, 2/3/5/16/17/200-colour palettes, near-lossless, exact, img2webp-style animations incl. mixed lossy/lossless and key-frame insertion, webpmux-style rectangles with every dispose/blend combination, two hand-built many-group VP8L streams) encoded at test time through libwebp's encoder/mux APIs (the host lacks the `cwebp`/`img2webp` front ends) and compared byte-exactly per frame against `WebPDecodeRGBA` / `WebPAnimDecoder`, with guard-page work and canvas buffers, padded strides, forced budget retries and truncated/corrupted inputs.

Implemented media type identification: `lib/media/sniff.asm` `media_sniff(bytes, len, flags)` is the one owner of type detection (the AV1/AV2 video commands in `apps/media_cmds.asm` call it). It applies the WHATWG MIME Sniffing byte patterns (PNG, JPEG, GIF, WEBP, WAV, OGG, the WebM EBML DocType scan extended to DocType `matroska`) over the 1445-byte resource header, extended with FLAC (`fLaC`), IVF (`DKIF`), the AV1 low-overhead temporal-delimiter OBU header and the AV2 Annex B temporal delimiter; then the WHATWG binary-byte rule decides text, which is MARKDOWN when the caller reports a `.md` name, SVG when an XML prolog (BOM, declarations/PIs, comments, DOCTYPE with internal subset) precedes an `<svg` root, else TEXT. UTF-16 byte-order marks are not text (the text model is UTF-8). O(min(len, 1445)), no work memory, never fails (UNKNOWN). Verification: `make sniff-test` (per-kind prefixes and negative cases, window bounds).

Implemented background media jobs and the image cache (step F1). **Media task** ([runtime/media_task.asm](../runtime/media_task.asm), contract [runtime/media_task.inc](../runtime/media_task.inc)): one owner task, `media_task` in `system/work_dispatch.asm`, runs every background media step. A job is a caller-embedded `MEDIA_JOB` record {link, `MJ_KIND`, state, completion `WAIT`, result, due time}; `media_submit` queues it (a job is never queued twice: a submit during its step marks it to rerun), and the task loop takes one step per pass, calls the concrete step for the kind (`MEDIA_JOB_IMAGE` -> `imgc_media_step`, `MEDIA_JOB_AUDIO` -> the player's refill step) directly, then `media_finish` applies `MJ_DONE` (idle, completion `WAIT` signalled), `MJ_AGAIN` (tail of the FIFO: round-robin between jobs) or `MJ_LATER` (off the queue until `MJ_DUE`; the task parks with the earliest due time). The run queue is FIFO O(1); the delayed list is scanned per take, O(d) for d delayed jobs (the active players), cheaper than a timer heap at that size. The task is pinned to the last CPU so decodes never compete with the BSP owner tasks (UI, input, net), is spawned by that AP's `ap_main` once its run queue exists (`kmain` waits for it with `media_start_wait`, so boot measurements do not see its stack appear), and joins the lifecycle gate as `GATE_MEDIA`, checking the gate before every step; a long step (one image decode) delays the gate by its duration. **Image cache** ([runtime/image_cache.asm](../runtime/image_cache.asm), contract [runtime/image_cache.inc](../runtime/image_cache.inc)): decoded still surfaces keyed by {fs object id, fs revision, decode scale k} in one S3-FIFO instance (`lib/containers/s3fifo_cache`, Yang et al. SOSP 2023) of 512 entries, which also holds per-object header entries (kind, EXIF orientation, frame count, display-oriented intrinsic size) so a layout pass gets the size without decoding pixels (`IMGC_SIZE_ONLY`). `imgc_request` never blocks: READY returns the Image record, PENDING queues the probe/decode on the media task and returns the intrinsic size as soon as the header is parsed (the media task publishes the header before decoding pixels), and every publication completes the requesters' `WAIT`s. Decode scale is the largest 2^-k (k <= 3) whose scaled size still covers the display size, so the renderer only minifies by less than 2; JPEG uses its native scaled IDCT, PNG/GIF/WebP decode at full size and are reduced by an exact alpha-weighted linear-light box filter (`out_c = encode(round(sum(decode(c) a) / sum a))`, the straight colour of the averaged premultiplied linear pixels; within 1 LSB of a double-precision IEC 61966-2-1 reduction), and a resident finer scale of the same revision serves a coarser request. JPEG EXIF orientation (TIFF 6.0 tag 0x0112, values 1-8) is applied once at decode by a strided copy. Surfaces are BGRX when every pixel is opaque, else straight-alpha sRGB BGRA, the format the renderer's sampler premultiplies in linear UNORM16 (premultiplying 8-bit sRGB in the cache would lose precision and double-apply alpha). The byte budget (128 MiB of surface pages) is enforced by reserving before allocation and evicting through the same S3-FIFO policy; queued/decoding entries and `IMGC_HOLD` surfaces carry hold pins, surfaces returned for a frame carry epoch pins that `imgc_frame_end` (called by `ui_task` after `ui_present`) releases, and when everything is pinned a decode fails with the transient `IMGC_E_BUSY`, reported once and retried on the next request. Encoded bytes, codec work and the full-size buffer of a reduced decode are transient media-task memory outside the budget (bounded by `IMGC_MAX_FILE` 64 MiB and `IMGC_MAX_PIXELS` 2^26). The file is read with `fs_read` bracketed by two `fs_stat` revision checks (`IMGC_E_STALE` if it changed). Animated GIF/WebP: the cache keeps the first composed frame as the still; `imga_open/next/rewind/close` iterate every frame on a caller-owned record (canvas outside the cache budget, WebP `WEBP_E_BUDGET` retried with `WEBPD_NEED`). `png_decode` now fills its `PNG_INFO` record, including the exact work bytes, before its budget checks, so the cache sizes PNG buffers with one query call. The notebook view is the consumer: it asks for the intrinsic size with `IMGC_SIZE_ONLY` during layout and for the box size at paint. Verification: `make image-cache-test` (orientation 1-8 at scales 1 and 1/2 against libjpeg-turbo plus an orientation reference derived from the TIFF definition; reductions 1/2-1/8 with partial blocks against the specified integer reduction and the double-precision one; scale selection; budget, S3-FIFO victim order, hold and frame pins, size/IO/stale/format/decode/arg errors, size-only headers, waiter completion; GIF and WebP iterators against giflib composition and `WebPAnimDecoder`; page-leak check; the boot fixtures' expected digests from the reference decoders) and the BOOT_DIAGNOSTICS `image cache` check, which writes the five fixtures of `assets/spec/image` (PNG, EXIF-6 JPEG, animated GIF, lossless and lossy WebP) as objects, decodes them through the running media task and compares FNV-1a digests of the surfaces. Not measured: decode latency and UI-latency interference on the guest.

FLAC is the selected lossless audio storage format. Opus supplies compact interactive speech/music transport in the native communication tools. Its prediction/transform modes, entropy coding, packet duration, pre-skip and loss behavior are real codec work, not a wrapper around the mixer. Implement the specification and applicable corrections in assembly and verify against independent bitstreams. The Opus decoder ([lib/media/codec_audio.asm](../lib/media/codec_audio.asm) packet layer over [lib/media/opus_celt.asm](../lib/media/opus_celt.asm), [lib/media/opus_silk.asm](../lib/media/opus_silk.asm) and [lib/media/opus_range.asm](../lib/media/opus_range.asm)) covers CELT, SILK and hybrid at 48 kHz output. Its CELT packet-loss concealment follows libopus's non-neural PLC but is not sample-exact: the test gates concealed output at ≥ 40 dB SNR against libopus and requires identical range state on the next received frame. The encoders are limited: [lib/media/opus_celt_enc.asm](../lib/media/opus_celt_enc.asm) is constant-bit-rate, long blocks only, with the pitch pre-filter off, tf/spread/trim fixed and no dynalloc boosts; [lib/media/opus_silk_enc.asm](../lib/media/opus_silk_enc.asm) is mono, complexity 1, with no LBRR/FEC, DTX or bandwidth switching. FLAC writes and verifies the STREAMINFO MD5 through [lib/crypto/md5.asm](../lib/crypto/md5.asm). [FLAC][R39], [Opus][R95], [Opus updates][R96]

### Video timelines coding and presentation
The normal media implementation includes complete encode/decode paths for AV1 Main (`seq_profile=0`) and AV2 `Main_420_10_IP0` (`seq_profile_idc=0`). These deliberately selected coding mechanisms cover 8/10-bit YUV420 and monochrome processing; implement their prediction, entropy, transform and loop-filter semantics faithfully. AV1 is the concrete live/interactive coding family and AV2 the higher-effort archive family, with actual rate/distortion, encode cost, decode cost and reference-memory gates for each. Dimension/rate admission is separate from coding correctness. AV1 is implemented: the decoder (`lib/media/codec_video.asm` frame layer and API, module set in `lib/media/av1_dec.inc`) reproduces the libaom per-frame MD5 of all 256 committed conformance streams (`make av1-conformance-test`; byte comparison with dav1d in `make av1-dav1d-check`), the boot diagnostics re-check two of them plus an encode/decode round trip (`video_self_test`), and the guest `video-sample`, `video-inspect` and `video-frame-export` commands use the encoder, `av1_probe` and the decoder. AV2 is implemented: the decoder (`lib/media/av2_headers.asm` frame layer and API, module set in `lib/media/av2_dec.inc`) reproduces the AVM v1.0.0 per-frame MD5 of every committed conformance stream in `assets/spec/av2-conformance` (`make av2-conformance-test`, part of `check-host`; byte comparison with avmdec in `make av2-avm-check`), and the boot diagnostics re-check `intra_64x64_10b` through the public API (`av2_self_test` in `tests/av2_boot_checks.asm`, host run `make av2-self-test`). The AV2 intra key-frame encoder (`lib/media/av2_enc*.asm`, API in `lib/media/av2_dec.inc`) drives those decoder modules for every normative step and emits Annex B closed-loop key frames whose reported reconstruction equals the AVM v1.0.0 `avmdec` output byte for byte over its test matrix (`make av2-external-check`; `make av2-encode-test` checks it against the repository decoder; `make video-flags-test` runs `tools/flags_audit.c` over the AV1 and AV2 encoder and decoder objects, a control-flow dataflow over the disassembled encoder and decoder objects that fails on any branch, SETcc, CMOVcc or carry read of an RFLAGS bit the SDM leaves undefined - such bits, e.g. ZF after IMUL, differ between the P- and E-cores of a hybrid CPU, and one such read made large encodes nondeterministic under core migration); inter frames are decoded but not produced. Both codecs are in the image: `video-inspect` and `video-frame-export` identify the codec from the first temporal delimiter (an AV1 low-overhead `obu_header` versus an AV2 Annex B `obu_length` and header; rule in `apps/media_cmds.inc`), then use only that codec's probe and decoder (AV2 through `apps/media_av2.asm`) and one shared presentation conversion; `video-sample` writes the 64x64 8-bit AV1 sample and `video-sample-av2` the 64x64 10-bit AV2 sample. [R97][S97]

The implemented AV1 and AV2 coders store every reconstruction and reference plane as u16 samples at all bit depths (`lib/media/av1_dec.inc`, `lib/media/av2_dec.inc`), which doubles 8-bit plane memory in exchange for one sample path; separate u8 plane layouts for 8-bit content remain a requirement. Use independently named u8 and u16 YUV420 plane layouts for 8-bit and 10-bit processing, checked strides/halos, and exact coded-to-display cropping. Monochrome records omit chroma allocations and pass through a concrete luma presentation conversion. Reference reconstruction stays immutable after its required filters. Display grain/color conversion produces its own output where the pixels differ from reference pixels. Share only mathematically identical transform, interpolation, scan, and bit-reader kernels; AV1 and AV2 probability/context rules are not interchangeable because their names are related.

Current post-processing and shared tables: `av1_post_frame` (`lib/media/av1_post.asm`) and the AV2 stages in `lib/media/av2_post.asm` deblock, run CDEF, upscale and restore inside the current frame's planes rather than materialising the spec's CdefFrame/UpscaledCdefFrame/LrFrame copies. AV1 first saves the unfiltered neighbours each filter still needs into per-band line buffers (`AV1D.post_lines`), following dav1d's CDEF/LR line buffers; AV2 writes CDEF+CCSO and loop restoration out of place into `AV2D.grain_out` (free during decoding: film grain fills it only at output time) with a frame-sized dirty map in `AV2D.post_lines`, then copies the dirty blocks back, so every 64-row band of a stage is independent (decoder threading below). AV2 aliases unchanged reference buffers through a per-buffer `FB.refs` count: a `bru_inactive` frame (backward reference update with every superblock inactive, so no tile data) takes the plane buffer of `ref_frame_idx[bru_ref]` in `bru_alias` instead of copying it, and `frame_setup` gives a record still on a shared buffer a free one when it becomes CurrFrame again. The AVM-encoded conformance streams `bru_inactive_8b` and `bru_inactive_alt_10b` (low delay, `--enable-bru=1`, sources that hold still for several frames; the second alternates between two reference frames) contain such frames, so `make av2-conformance-test` checks aliased output against avmdec's MD5s, and `make av2-frame-pool-test` checks that their decode shares a buffer with the pool invariant intact after every OBU. Film grain writes from the output record straight into the grain output planes. `lib/media/av_common.asm` is the single owner of the spec helpers (`av_inverse_recenter`, `av_ceil_log2`, `av_count_units`, `av_tile_log2`, `av_copy_plane`) and of the tables shared by AV1 and AV2 (`av_gaussian_sequence`, `av_mode_to_angle`, `av_subpel_filters`). The AV1 encoder borrows the caller's source interior and pads only the partial right and bottom superblock strips (`av1e_src_at`). Frame export converts u16 planes directly with `yuv420u16_to_bgrx` (`lib/media/yuv_planes.asm`), with no u8 staging.

Implemented presentation conversion (step H2): `yuv420u16_to_bgrx(dst, dst_stride, y, y_stride, u, v, c_stride, w, h, bit_depth, matrix, range, simd)` in `lib/media/yuv_planes.asm` turns decoder u16 4:2:0 planes (8 or 10 bit, or monochrome with `u = 0`) into opaque BGRX (X = 255, so also valid premultiplied BGRA). The matrix is the H.273/AV1 `matrix_coefficients` code: BT.601 (5, 6), BT.709 (1), BT.2020 non-constant luminance (9), and unspecified (2) resolved to BT.709 at height ≥ 720 and BT.601 otherwise; range is limited or full per H.273 quantisation. Chroma is left-sited (H.273 type 0, the AV1 default) and upsampled bilinearly with edge replication, giving an exact 1/8-step chroma value. The kernel evaluates `(cy·Yd + c1·D) + (c2·E + 2^13)` as two PMADDWD pairs with 14-bit coefficients computed per call from Kr/Kb; coefficient rounding adds < 0.29 LSB, so every channel is within 1 LSB of the correctly rounded exact conversion. SSE2 converts 8 pixels per step and AVX2 16; the caller selects the body once per call from the platform `cpu_caps` (`CAP_AVX2`) byte, and columns that do not fill a vector step use the scalar form of the same integer kernel, so both bodies produce identical bytes. Cost: O(w·h), no work memory beyond a 448-byte aligned stack frame, nothing written outside the w×h pixels of `dst`. Failure contract: `YUV_E_ARGS` (null pointer, size outside 1..8192, short stride, depth other than 8/10, bad range or simd flag) and `YUV_E_MATRIX` (identity, FCC, SMPTE 240M, YCgCo, BT.2020-CL, ICtCp and other codes) return before any write. `AV1_FRAME` and `AV2_FRAME` carry `matrix` and `range` (AV1: sequence header `color_config`, 6.4.2; AV2: content interpretation OBU `ci_matrix_coefficients`/`ci_full_range_flag`, unspecified/limited until one arrives). `video-frame-export` converts through it, swizzles BGRX to RGBA in place and writes an RGBA PNG (the packed-RGB888 converters and the PPM output are removed); its result reports the frame's matrix and a full-range flag. Sources: ITU-T H.273 clause 8; ITU-R BT.601-7, BT.709-6, BT.2020-2; AV1 bitstream specification 6.4.2. Verification: `make yuv-bgrx-test` checks every supported matrix code × range × depth 8/10 × colour/monochrome × 18 sizes (odd widths and heights, both sides of the 720-line rule) × 3 sample distributions against a double-precision reference (max error ≤ 1 LSB), SSE2 = AVX2 byte equality, untouched padding and all error codes; `make media-cmds-test` checks the export against an independent AV2 decode.

The timeline is a persistent duration-augmented clip sequence. A seek first finds the clip and an indexed valid restart point, then constructs the decode dependency subgraph to the requested presentation time. Keyframe/restart indexes and packet lengths are validated, never found by scanning unbounded guessed markers during a UI action. A timeline root identity accompanies each job; completion for an obsolete seek releases its references without publishing a stale frame. Cancellation cannot free a frame still needed by a decode descendant or display release.

For width `w`, height `h`, and stored bytes per component `s`, a plane allocation includes padded strides and chroma dimensions; `1.5*w*h*s` is only the unpadded even-dimension YUV420 estimate. Peak frame memory is the sum of live reference, reconstruction, reorder, preview, conversion and presentation allocations, with duplicate references counted once. Required reference count comes from the selected coding profile, not a universal constant. Bound decode lookahead and output queues. Native editing can use separately generated preview assets while export processes the full source; a preview is explicitly derived content and cannot silently replace original export data.

Offline encoding owns its lookahead, motion-search pyramid, rate-control statistics, reconstruction references and entropy work. Cap search candidates and compare rate/distortion on representative motion, screen content, noise and gradients. Tile/row jobs follow the actual context and prediction dependency graph. A faster encoder that omits selected coding tools or changes quality cannot pass by comparing only elapsed time. Independent coding vectors, reference-decoded pixels, malformed inputs, seeks across inter frames, and delayed presentation retirement are mandatory.

**AV1 encoder (implemented: `lib/media/av1_enc.asm`, `lib/media/av1_enc_rd.asm`, `lib/media/av1_enc_me.asm`, `lib/media/av1_enc_filt.asm`; API in `lib/media/av1_dec.inc`).** Decision: the encoder owns one decoder context and runs the decoder modules for every normative step, so its reconstruction is the decoded frame by construction rather than a parallel model. It writes the sequence/frame header bits, lets the frame layer parse them (`av1_frame_begin`: header derivations, reference bookkeeping, CDF init/load, current frame record), makes its decisions with `av1_predict_*`, `av1_reconstruct` and the exported CDF selection routines `av1_cdf_sel_<element>`, chooses the in-loop filter parameters by exact local trials of the decoder's own `av1_post` stages (loop filter over 64-row bands streamed from the one unfiltered reconstruction, CDEF per 64x64 block and loop restoration per block row into line buffers, no frame copies) and applies each chosen filter in place, then writes the tile in decode order (the same contexts and CDF adaptation as the decoder) and finishes with the decoder's own wrapup (`av1_frame_end`: frame-end CDF update, filters, motion field storage, reference update). Rate is the exact symbol cost from the current CDFs (mode info) and an entropy-coder estimate without adaptation (coefficients, through the shared `av1_coeffs_enc_*` body). RD cost and quantiser follow libaom (rd.c `av1_compute_rd_mult_based_on_qindex`, RDCOST with 9-bit rate units and 16x pixel SSE; av1_quantize.c dead zone and rounding). Search: 64x64 superblocks, NONE/SPLIT at every node from 64x64 to 8x8 and HORZ/VERT up to 32x32; SATD-ranked intra modes and angle deltas with full RD on the best three; CFL alphas scored exactly from `av1_cfl_luma_ac`; TX_MODE_SELECT depths; transform-type search in each superblock's final pass; single-reference LAST inter prediction with NEARESTMV/NEARMV/GLOBALMV/NEWMV (diamond integer search plus half/quarter-pel refinement with the decoder's interpolation) and skip; libaom's loop-filter level search; greedy CDEF preset selection over eight strength pairs; loop restoration from three Wiener and three self-guided candidates per unit. Policy: a grid of `min(4, ceil(w / 512))` x `min(2, ceil(h / 512))` tiles of equal superblock counts (width <= 4096, at most 2304 superblocks; job graph below), key frames per `kf_interval`, LAST refreshed every frame and GOLDEN/ALTREF holding the last key frame, CDFs carried through `primary_ref_frame = 0`. Memory is caller-owned: `av1_enc_work_size` = encoder record (about 160 KiB) + the decoder work area + per-frame decision arrays (padded source and i32 levels, MI copy and block records, two filter-trial frame copies, CDEF/LR statistics); no allocation or global state. Failures return `AV1_EINVAL`/`AV1_ENOMEM` or the decoder status, and a failed frame is dropped with `av1_frame_abort`. Rejected: a separate encoder-side model of prediction, reconstruction and filtering (two sources of truth that must be kept bit-exact); multiple tiles (no parallel worker exists to use them yet). Gates: `make av1-encode-test` (repository decoder reproduces the reconstruction for a 10-stream matrix), `make av1-external-check` (dav1d 1.5.5 strict decode byte-identical to the reconstruction) and `video-bench` (encode/decode cost). Unmeasured: rate/distortion against libaom at equal settings; the encoder is single-threaded and its encode cost is that of an exhaustive RD search over the decoder's scalar kernels.

**AV1 encoder job graph and threading (threading program phase 9, implemented: `lib/media/av1_enc.asm` driver, tiles, graph and clones; `av1_enc_rd.asm` per-superblock decisions; `av1_enc_filt.asm` split filter search; API "Encoder API" in `lib/media/av1_dec.inc`).** Decision: each frame is a pure library job graph (`lib/containers/dag.inc` nodes, indices in topological order, written into the encoder's work area by `av1_enc_begin`; `av1_enc_graph`, `av1_enc_node`, `av1_enc_part_size`, `av1_enc_finish`) that the caller runs on any executor; `av1_enc_frame` is the serial driver (every node in index order on the context itself), and every schedule gives the serial bytes and reconstruction. Nodes: one `ENK_DECIDE` per superblock in a per-tile wavefront with a 2-superblock lag - (r, c) waits for (r, c-1) and (r-1, min(c+1, last column)), the dependency set of libaom's row multithreading (`av1/encoder/ethread.c`, `av1_row_mt_sync_read`/`_write`), which covers every sample, mode-info record and context a superblock's search reads (intra edges reach the above-right superblock; the decision pass's rate model is the unadapted frame CDFs, so no entropy state flows along a row) - then the serial loop-filter search and deblocking, one `ENK_CDEF` measurement per 64x64 block (all eight candidates), the serial greedy CDEF choice, one `ENK_LR` trial per plane and restoration candidate, the serial per-unit restoration choice, and one `ENK_TILE` bitstream node per tile writing into its own equal slice of `dst`; `av1_enc_finish` packs the tiles with the fewest `tile_size_bytes` that hold every size. Greedy selections stay serial; only the measurements they read are parallel, each node writing disjoint `E.cdef_sse`/`E.lr_sse` entries. The tile grid is coded with explicit sizes (`uniform_tile_spacing_flag = 0`), because uniform spacing only yields power-of-two counts and the count rule asks for exactly three columns between 1025 and 1536 samples; `context_update_tile_id = 0`. Concurrent nodes run in participant clones (`av1_enc_priv.inc`): a copy of the E header and the whole AV1D (block and post state) refreshed when the main context's generation changed (every serial node starts a generation), private tile CDFs, CDEF line buffers and, for restoration trials, a copy of one plane's post line buffers (with the saved stripe boundary rows) and private LRU records; tile contexts are per tile (`E.tctx`) and cleared once per frame, since a superblock row's left entries are written only by that row. Two serial-only habits of the search had to go: its trial save/restore copied a fixed 16-unit span of above/left coefficient contexts past the block (reaching the c+2 superblock's chroma columns and the next superblock row), and its MI restore rewrote whole records, including the chroma `LoopfilterTxSizes` that `av1_residual.asm` keeps at chroma-unit coordinates and therefore inside other (possibly other-tile) superblocks' records; both now touch only the block's own units / fields. Clones cost `av1_enc_part_size` bytes each (about 1.5 MiB at 1080p: E 156 KiB, AV1D 920 KiB, one plane's line buffers); the serial driver needs none, so the in-OS 64x64 sample command keeps calling `av1_enc_frame` (one superblock: nothing to run in parallel). Verification: `make av1-encode-test` encodes the 13-stream matrix (now including 3x1- and 2x2-tile streams) with the serial driver, the graph in a random topological order on one participant record, and the graph on host executor threads with yield injection (`tests/host_exec.c`, `tests/graph_drive.h`, exactly `workers` participant records), requires byte-identical units and reconstructions and checks every graph with `dag_check`; it passed with 2, 3, 4 and 8 workers, and `av1-external-check` decodes all 13 streams with dav1d 1.5.5 byte-identically. Measured (host, load average about 7, `tests/av1_encode_probe -W 1920 -H 1080 -q 120 -n 1 [-w N]`, one key frame, 4x2 tiles): serial driver 11.0 s; 1 worker 11.0 s, 2 workers 6.2 s, 4 workers 3.85 s (2.9x), 8 workers 2.81 s (3.9x); a one-tile 352x288 key + inter pair (wavefront only) 1.66 s serial, 1.00 s on 4 workers. Rate/PSNR of the tile grid against the previous one-tile encoder on the synthetic probe content: 1040x72 q120 (3x1 tiles) 9884 -> 10984 bits/frame (+11.1%), Y 38.97 -> 38.96 dB; 520x520 10-bit q160 (2x2) 11928 -> 14252 (+19.5%), Y 38.11 -> 38.15 dB; 1280x720 q120, 3 frames (3x2) 48421 -> 56765 (+17.2%), Y 39.11 -> 39.16 dB. The cost is the per-tile CDF restart and the broken intra/context neighbourhood at tile edges, large on this smooth content and small frames; it is the price of the plan's tile rule, recorded rather than tuned away.

**AV2 encoder job graph and threading (implemented: `lib/media/av2_enc.asm` driver, tiles and graph, `av2_enc_rd.asm` decisions, `av2_enc_filt.asm` filter search, `av2_enc_blk.asm` block coder; API "Encoder API" in `lib/media/av2_dec.inc`).** Decision: every frame is a pure library job graph (`lib/containers/dag.inc` nodes in topological index order) that the caller runs on any executor; `av2_enc_frame` is the serial driver (`av2_enc_begin`, every node in index order on the context's own participant record, `av2_enc_finish`), and every schedule produces the serial bytes and reconstruction. Tiles: `min(4, ceil(w / 512))` columns x `min(2, ceil(h / 512))` rows; uniform spacing when the column count is a power of two (AV2 `uniform_spacing` splits the full superblocks evenly into exactly `1 << log2` tiles), explicit sizes with the same even split for 3 columns, which no uniform `log2` yields; `context_update_tile_id = 0`; `TileSizeBytes` from the actual tile sizes at finish; loop filters across tile edges. The provisional header that `av2_frame_begin` parses names tile 0 alone (`tile_start_and_end_present_flag`, `tg_start = tg_end = 0`) so the parse needs no tile sizes; the encoder takes the tile grid from that parse and `av2_frame_end` resumes the walk after the last tile. Nodes: `ENK_DECIDE` per 64x64 superblock, a per-tile wavefront where (t, r, c) follows (t, r, c-1) and (t, r-1, min(c+1, W-1)) - the 2-superblock sync range of libaom's row-based multi-threading ([av1/encoder/ethread.c](https://aomedia.googlesource.com/aom/+/refs/heads/main/av1/encoder/ethread.c) `av1_row_mt_sync_read` / `av1_row_mt_sync_write`; the same wavefront as HEVC WPP, Chi et al., "Parallel Scalability and Efficiency of HEVC Parallelization Approaches", IEEE TCSVT 22(12), 2012) - with intra availability and partition contexts on the tile bounds (`is_inside`, `MiRow/ColStart`); `ENK_DEBLOCK` (serial: deblocking search and filtering, CDEF trial state); `ENK_CDEF` per 64x64 block (all 8 strength candidates measured out of place into the participant's 8-row line buffers); `ENK_CDEF_SEL` (serial: libaom's greedy joint strength list, CDEF applied); `ENK_TILE` per tile (bitstream pass into its own slice of dst, proportional to the tile's superblocks after a header reserve and 4 bytes per tile, its own adapting CDFs; the `context_update_tile_id` tile saves the shared `cdf_saved`). Without `AV2_ENC_FILTERS` a tile's bitstream node follows that tile's last superblock directly. `av2_enc_finish` writes the final header, moves the tiles down behind each other with their `tile_size_minus_1` (each slice starts 4 bytes past the previous one's end, so every copy moves data down), ends the frame or, given the lowest-index failing node's status, drops it (`av2_frame_abort`, reference state unchanged). Determinism: a decision reads only the reconstruction and MI of its tile's left / above / above-right superblocks (final by the wavefront), the above contexts of its columns and the left contexts of its rows (per-tile arrays: tiles of one tile row share rows, tiles of one column share columns), rates on the frame's initial CDFs with a cost encoder restarted per superblock, and its search saves / restores only the coefficient and partition contexts of its own units (a fixed 16-unit span would rewrite a concurrent neighbour's); `clear_left_context` (`av2_block.asm`) clears only the current superblock row's rows, which yields the same reads (no other row is read before its own row clears it) at O(sbSize4) per row instead of O(MiRows), so superblock rows of a tile can overlap. Participant records (`av2_enc_part_size`, caller memory, executor scratch `EXG_SCRATCH + p * EXG_STRIDE`): a clone laid out as the main context (E header and search scratch 156 KB, AV2D 2.29 MB, tile CDFs 19 KB, CDEF line buffers 24 x plane width bytes), refreshed (E header and the 1.8 MB AV2D prefix before `priv_post` copied) when its (owner, stage generation) differs; `av2_enc_begin`, `ENK_DEBLOCK` and `ENK_CDEF_SEL` advance the generation, so a participant copies at most three times per frame, then binds per node to the node's tile (tile bounds, `TileNum`, the tile's 18 context pointers). Frame parallelism: every frame is a closed-loop key frame, so frames are independent; one context per frame in flight, numbered with `av2_enc_set_frame_number`, units emitted in stream order, equals one context encoding them all. `av2_dec_init` now zeroes the frame-pool records (their reference counts were read uninitialised; a garbage-filled work area made `av2_frame_begin` fail with `AV2_ENOMEM`). Verification: `make av2-encode-test` encodes 16 streams (the one-tile matrix plus 3x1, 2x1, 1x2 and 2x2 tile frames and a 5-frame stream) with the serial driver, decodes each with the repository decoder (byte-identical reconstruction), and byte-compares bitstream and reconstruction of a random topological order (`tests/graph_drive.h`), of `runtime/exec.asm` on 1, 2, 4 and 8 host workers with `sched_yield` injection and exactly `workers` participant records, and of 3 frame-parallel contexts (graphs submitted concurrently on 4 workers); every graph passes `dag_check`; a manual run with work areas filled with 0xA5 encoded the same bytes as zeroed ones (serial and 4 workers, four sizes). One-tile streams are unchanged from the single-tile encoder (identical bits/PSNR). Measured cost of the tiles (8-bit unless noted, filters on unless noted; single-tile encoder of the previous tree vs the tiled one, bits/frame and luma PSNR): 1040x40 3x1 q120 11452 / 38.11 dB vs 12172 / 38.12 dB (+6.3 %); 600x72 10-bit q90 no filters 2x1 116560 / 40.88 vs 117256 / 40.87 (+0.6 %); 72x560 mono q130 1x2 5600 / 37.83 vs 5944 / 37.80 (+6.1 %); 520x520 q180 2x2 8552 / 34.03 vs 9488 / 34.11 (+10.9 %); 1280x720 q120 3x2 96736 / 39.06 vs 116656 / 38.93 (+20.6 %, -0.13 dB): tile edges cut intra prediction and restart CDF adaptation, which costs most at low rates on this smooth synthetic content. Encode wall time of 1280x720 q120 (one frame, 3x2 tiles, 20-thread host under load average 7.5, two runs each): serial driver 5.45 / 5.58 s, graph on 1 worker 5.81 / 5.47 s, 2 workers 3.17 / 2.98 s, 4 workers 2.44 / 2.43 s, 8 workers 1.44 / 1.41 s (3.8x); one-tile 352x288 two frames: 1.44 s serial, 0.68 s on 4 workers (wavefront only). Not measured / not verified: `avmdec` is not installed here, so `make av2-external-check` did not run on the tiled streams; scaling past 8 workers, the serial filter selection's share at large sizes, and frame-parallel throughput were not benchmarked.

**AV2 decoder threading (threading program phase 6.7, implemented: `lib/media/av2_headers.asm` driver, `lib/media/av2_post.asm` stages; API in `lib/media/av2_dec.inc`).** Decision: the AV2 decoder follows the AV1 decoder's staged API rather than a per-frame task graph. `av2_dec_run` walks the OBUs; `EV_TILE` records the tile's bytes, and at `EV_FRAME_DONE` the call returns `AV2_JOBS` with one job per tile; `av2_dec_run_continue` then runs `av2_post_step`, which reports the filter stages one at a time as jobs over 64-row bands, or 64-column bands for the horizontal-edge passes: TIP_V/TIP_H (7.16), DF_V/DF_H (7.17 pass 0 by rows, pass 1 by columns), CDEF (7.18+7.19 into `AV2D.grain_out`), CDEF_STORE, LR (7.20 including GDF, into `grain_out`) and LR_STORE. `av2_dec_decode` runs every job on the caller, so serial and parallel decoding share one implementation. Each job runs on a caller-owned participant context (`av2_dec_tile_ctx_size`, about 2.4 MB). That context is an AV2D whose state below `priv_entropy` (435 KB) is copied from the decoder when its (owner, generation) pair is stale; the generation advances when a frame's tile stage and its first post stage start, as in the encoder's `part_refresh`. It also holds its own above/left context arrays and tile CDF context. Tiles write disjoint MI, sample, motion-field and filter-syntax regions. The tile CDFs that 8.2.4 exit_symbol needs (the tiles below 2^min(3, numLog2) for `avg_cdf`, or `context_update_tile_id` otherwise) go to 8 per-frame slots, and `av2_exit_symbol_cdfs` folds them in tile order after the stage; tiles keep only the trailing-bit check (`av2_exit_symbol_check`). The fold must stay in tile order because the average's tile-0 initialisation and its read-modify-write rows cannot run concurrently. The stage split is dav1d's task-type split (`src/internal.h` enum TaskType: tile tasks, DEBLOCK_COLS/ROWS, CDEF, LOOP_RESTORATION), with a stage barrier instead of row progress. Verification: `make av2-thread-check` reproduces all 58 conformance MD5 lists at 1, 2, 4 and 8 host exec workers with `sched_yield` injection. It also requires byte equality between serial and threaded decoding (2, 4 and 8 workers) of a 1920x1080 stream from the repository encoder (4x2 tiles, deblocking and CDEF). Measured on that stream, 3 frames, best of 3 runs on a host at load average 20-30: serial 2236 ms; 1 worker 2175 ms; 2 workers 1383 ms (1.6x); 4 workers 807 ms (2.8x); 8 workers 482 ms (4.6x). CDEF is 75 % of the serial profile. Small conformance streams (176x144 to 352x288) gain at most 1.6x (`inter_352x288_10b`: 356 to 220 ms at 4-8 workers); single-tile ones with few bands lose to the participant refresh and the injected yields. Frame threading (several frames in flight) is not implemented.

**AV1 decode performance (step H4, implemented: `lib/media/av1_kernels.asm` and the AVX2 entries of `av1_mc.asm`, `av1_cdef.asm`, `av1_lr.asm`, `av1_lf.asm`, `av1_itx2d.asm`, `av1_intra.asm`, `film_grain.asm`).** Decision: every hot sample process has one kernel ABI with two concrete entries, the scalar spec transcription and an AVX2 kernel, and `av1_dec_init(..., r8d = AV1_SIMD_*)` copies one immutable table into `AV1D.kt` once per context (`av1_select_kernels`); decoder modules call `[r15 + AV1D.kt + KT.slot]`, so there is no per-block dispatch and the library never runs CPUID (the OS passes `cpu_caps` CAP_AVX2, host tools `__builtin_cpu_supports`). Slots: `mc_prep` / `mc_put` / `mc_scaled` (two-pass 8-tap incl. bilinear banks; pairwise-interleaved `vpmaddwd`, i16 intermediate proven exact for BitDepth <= 10 in `av1_mc.inc`, edge-replicated copy only for blocks whose taps leave the reference, phase-0 pass shortcuts), `mc_avg` (compound average / distance weights), `cdef_block` (direction search by row shifts, 12-tap filter on a bordered work area with an unavailable-sample marker), `lr_block` (Wiener 7-tap passes, self-guided box sums with a gathered x/(x+1) table), `lf_edge4` (four lines per call in i32 lanes with per-lane masks), `itx2d` (the spec step lists of `av1_itx_ops.inc` emitted on 8 i32 lanes, 8x8 transposes around the row pass; exact for conforming streams, the 7.13.2.1 r-bit bound dav1d also relies on), `intra_pred` (the whole 7.11.2 predictor: edge derivation, edge filter / upsample and every mode), `intra_cfl` / `intra_cfl_ac` (the two 7.11.5 steps) and `film_grain` (row loops with gathered scaling LUTs). Method references: dav1d `src/x86/*_avx2.asm` layouts, cited per file. Verification: `make av1-kernels-test` compares every AVX2 slot with its scalar slot bit-exactly on random blocks (279,300 comparisons: all sizes, BitDepth 8/10, edge cases); the module tests (`av1-pred/post/intra/itx-test`) run both tables against their independent references; `av1-conformance-test` and `av1-dav1d-check` pass with the AVX2 table. Measured on the i7-1370P host (`make av1-speed`, `tests/media/bbb_1080p30_av1.ivf`, 1920x1080, 300 frames, single thread; figures vary with host load): scalar 152 ms/frame (6.6 fps) on an idle host, AVX2 14-19 ms/frame (52-70 fps). Single-thread profile before: inter prediction 38 %, CDEF 39 %, restoration 11 %, deblocking 4 %, transforms 3 %; after: CDEF 9 %, motion vector projection (scalar, not a kernel) 8 %, MC 13 %, deblocking 11 %, the rest below 5 % each.

**AV1 intra prediction kernels (threading program phase 6.1, implemented: `lib/media/av1_intra.asm` + `.inc`, KT slots `intra_pred` / `intra_cfl` / `intra_cfl_ac`).** Measured first: on `tests/media/bbb_1080p30_av1.ivf` (perf, cpu-clock) intra prediction plus CFL was about 2.5 % of the whole AVX2 decode and 14 % of its key frame (scalar `av1_intra_pred` 12.5 %, `av1_cfl_luma_ac` 1.7 %), spread over every mode, so every mode got an AVX2 form. Decision: `av1_intra_pred_avx2` shares the record check and the 7.11.2.1 edge derivation with the scalar entry (one macro source; the edge derivation now copies the available samples once and repeats the last instead of clamping every index) and evaluates the spec's integer expression lane-parallel on u16 samples in the manner of dav1d's `src/x86/ipred16_avx2.asm`: DC/V/H row fills, PAETH by |.| compares and blends, SMOOTH / SMOOTH_V / SMOOTH_H by `vpmaddwd` over (sample, corner) x (weight, 256 - weight) pairs, Z1 by two shifted AboveRow loads per row (AboveRow padded past maxBaseX with AboveRow[maxBaseX], which reproduces the spec's clamp exactly), Z2 / Z3 by `vpgatherdd` of (edge[base], edge[base + 1]) pairs where the base varies per lane (Z2 rows entirely above load contiguously), FILTER_INTRA by four `vpmaddwd` per 4x2 block with rearranged tap pairs generated at assembly time, and CFL as eight lanes of Round2Signed(alpha * ac, 6) + DC plus a vector luma average that handles the MaxLumaW / MaxLumaH clamp by computing the unclamped columns in vectors and filling the clamped ones with their single value. Samples of at most 10 bits keep every 16-bit and 32-bit intermediate exact. A gather of the strided LeftCol column was tried and dropped: on the key frame it doubled the column copy's cost (cache-miss latency serialised in one gather). Verification: `av1-intra-test` runs both entries against the independent 7.11.2 / 7.11.5 reference (142,268 cases including 30,000 random records and both CFL steps), `av1-kernels-test` compares the three slots scalar against AVX2, and the 256 conformance streams match their MD5 lists serially and with `AV1_THREADS=4`. Measured on the i7-1370P (load average 5-9): per call, 8x8 / 32x32 blocks go from 87 / 694 ns to 43 / 148 ns (DC), 233 / 2979 to 42 / 198 (PAETH), 138 / 1703 to 36 / 350 (SMOOTH), 206 / 2161 to 105 / 269 (Z1), 316 / 4239 to 123 / 865 (Z2), 267 / 2857 to 107 / 370 (Z3), 755 / 11769 to 52 / 863 (FILTER_INTRA) and the CFL step 108 / 1777 to 15 / 221; intra plus CFL fell from 14 % to 5 % of the key-frame decode, and `make av1-speed` (AVX2 table, best of 3, two interleaved rounds) went from 18.3 / 19.4 ms/frame to 17.4 / 16.9 ms/frame. The strided LeftCol copy and the Z2 / Z3 gathers are now the largest remaining intra costs.

Decoder-internal threading is not implemented yet (threading program phase 6: tile superblock-row, post-filter row and frame nodes on the executor). A dav1d-style task queue (tile superblock-row tasks on per-tile contexts, post-filter rows one superblock row behind) was built and measured, but it was not bit-exact (output diverged from serial decoding in a reproducible way whose state carry was not isolated) and the single-thread AVX2 decoder already runs the 1080p30 fixture at about twice real time, so the queue did not earn its complexity and was removed. The measured need now exists only on a loaded host: with host load average 12-22 the guest's single-thread decode averaged 25-41 ms per unit (1.4-2.4 times the host's single-thread cost, with under 1 ms of steal), and no decode-ahead depth absorbs a mean unit cost near the 33.3 ms period (Video playback timing below). A threaded decoder must start from frame-level state ownership: every field the serial tile loop carries between tiles must be enumerated before tiles run on copied contexts.

**Image decodes and animation frames off the UI and media tasks (threading program phase 5.3-5.4).** The image cache's decode runs on exec workers as a sequence of graphs on `imgc_graph` (an `imgc_decode` prologue node, the JPEG/WebP codec graphs below, an `imgc_finish` epilogue node); `media_task` keeps only the file read, the probe and the submissions, and publishes when the last graph's completion resubmits its job. An animation iterator (`imga_*`, `runtime/image_cache.inc`) owns two canvases: after each frame `imga_next` submits the next one's composition as a node that copies the shown canvas to the second one, moves the codec there (`gif_rebind` / `webp_rebind`: the codecs compose on whichever canvas they are bound to, provided it holds the previous composition) and composes; the next `imga_next` swaps the canvases, parking only if that node is still running (boot context polls). The UI task no longer decodes animation frames.

**Parallel still-image decoding: JPEG and WebP task graphs (threading program phase 8.5, 8.9).** Both codecs stay pure libraries: they emit task graphs (`lib/containers/dag.inc` layout) into the caller's work memory and run one node per call on caller-supplied participant work, so any schedule - node index order, any topological order, the executor - writes the same bytes. *JPEG* (`codec_jpeg.inc`): a decode is a sequence of graphs, each ended by a merge node that parses the following markers and emits the next graph into the other of two buffers. (1) Restart intervals: one SSE2 walk over the scan's entropy-coded segment finds the RSTn markers with the sequential decoder's own search rule, and up to 64 groups of consecutive intervals (at least 512 blocks each) decode independently from fresh entropy states; every group validates the markers inside and after it as the serial decoder does, so a stream fails under every schedule iff it fails serially (the error code of a corrupt stream may differ between schedules: the lowest-index failure among the nodes that ran). (2) Sequential single-scan streams without usable restarts cannot split the Huffman decode (self-synchronising speculative decoding, Klein and Wiseman 2003 / Weißenberger and Schmidt 2021, was not adopted: it needs a second pass and per-chunk synchronisation state for a bounded gain on CPUs) and run the row pipeline E(r) -> I(r) -> O(r) over a 4-row coefficient ring: the serial path is the entropy decode alone, the inverse DCT and upsampling/colour conversion of earlier rows run beside it. (3) Progressive and multi-scan images decode scan by scan (each scan as its restart groups, else one node), then transform and output rows in parallel; scans are not overlapped. *WebP* (`codec_webp.inc`, `webp_priv.inc`): a lossy frame is an alpha node, a canvas-clearing node (after the alpha node, so a work-memory shortfall there leaves the canvas untouched), the VP8 macroblock-row wavefront (libvpx `vp8/decoder/threading.c`: row r reads tokens from partition r mod N; chunks of 8 macroblocks; chunk (r,c) after (r,c-1), after (r-1,c+1) - the above-right lag, which also orders every loop-filter overlap since reconstruction reads only unfiltered copies of its neighbours - and after the last chunk of row r-N; chunk (r,0) parses row r's modes from the first partition; N row slots hold the left-to-right state) and one output node per macroblock row (fancy upsampling and colour conversion of rows 16r+1..16r+16, one row behind the wavefront, plus the blend when the frame blends); lossless frames are one node. With one token partition (the libwebp encoder default) the rows decode in order and only the output stage overlaps. *Image cache*: `imgc_media_step` submits the prologue node, then each codec graph on `imgc_graph` (participant blocks: one per exec worker), then the epilogue node; a WebP node reporting `WEBP_E_BUDGET` restarts the frame with more work memory. Measured on the 20-thread i7-1370P host (shared with other jobs, load average 8-12; best of 9; `tests/jpeg_test bench`, `tests/webp_test bench`, 4032x3024 synthetic photo-like image): JPEG 4:2:0 q90 sequential 70 ms serial -> 48 ms on 4 or 8 workers (x1.5; entropy is 60% of the serial time), with restart markers every MCU row 68-72 ms -> 24 ms (4 workers, x2.9) / 12.9 ms (8, x5.6), progressive 177 ms -> 157 ms (x1.13); WebP q85 with 8 token partitions 258 ms -> 85 ms (4, x3.0) / 72 ms (8, x3.65), with 1 partition 258 ms -> 240 ms (x1.1). The serial schedule is no slower than the former single-call decoder (sequential JPEG 72.9 ms before, 70 ms now). Verification: `make jpeg-test webp-test image-cache-test` (every fixture under all three schedules, wavefront fixtures 617-651 px wide with 2/4/8 partitions and alpha).

**Playback off the media task (threading program phase 5, implemented: `apps/video_player.asm`, `lib/media/yuv_planes.asm`).** Each player owns one task graph (`VP_GRAPH`, `EXO_MEDIA`). The media step only demuxes and plans the graph:

- `VN_DECODE` runs `av1_dec_decode`/`av1_dec_frame`.
- When a surface is free, 16 `VN_YUV` row bands follow it, each converting rows [k·⌈h/16⌉, …) with `yuv420u16_to_bgrx(…, y0, y1)`.
- When no surface is free, a later convert-only graph converts the held frame.

The graph runs on the exec workers. Its completion resubmits the job (`EXG_DONE` marks the hand-back), and the next step publishes the surface. While a graph is out, `media_task` runs other jobs, so audio refills no longer queue behind a decode. Every output row of the conversion depends only on the frame (chroma rows are clamped at frame edges, not band edges). `make yuv-bgrx-test` therefore requires 1–16 random-cut bands to equal one whole-frame call byte for byte for heights 1–67 on both kernels. `media_task` is an unpinned fair task (spawned by AP 1), and no CPU is reserved for decoding. Measured: `av1-realtime-probe-test` presented 300/300, dropped 0, A/V p99 17 ms, decode-avg 17.6 ms (decode + parallel conversion per frame), decode-max 208 ms at -smp 4 on an otherwise idle host. Directly after a `make -j16 check-host` (host load average 10) the same probe presented 194/300 with decode-avg 39.6 ms: one unit's decode is still serial, which is the phase 6 target.

**AV1 decode stage profile (threading program phase 0; measured on the i7-1370P host, uncontrolled background load, AVX2 table, `tests/media/bbb_1080p30_av1.ivf`, 300 temporal units).** Method: `make tests/av1_speed tests/av1_speed_split`, then `./tests/av1_speed --stages -f 300 tests/media/bbb_1080p30_av1.ivf`. The `--stages` build links the decoder objects assembled with `-d AV1_STAGE_PROFILE=1` (`tests/av1prof/*.o`; `AV1_PROF_CALL` in `lib/media/av1_dec.inc` brackets each stage with `rdtsc` into the caller's `u64[16]` given by `av1_dec_set_profile`; production objects define neither the field nor the entry). `tests/av1_speed_split` additionally times every `av1_ec_read_symbol` (including `av1_cdf_adapt`) with `-d AV1_SPLIT_PROFILE=1` and removes the measured 21-tick probe cost per call. Sampling profilers cannot attribute this split: FASM ELF objects export only public symbols, so samples in private labels land on the nearest public one. Per-unit figures (avg / max in microseconds, share of the decode plus conversion time):

| stage | avg us | max us | share % |
|---|---|---|---|
| tile decode (entropy + reconstruction) | 8209 | 132485 | 49.6 |
| CDEF (with stripe-row save) | 2390 | 38547 | 14.4 |
| loop filter | 1969 | 29298 | 11.9 |
| motion field estimation | 1827 | 11436 | 11.0 |
| yuv420u16_to_bgrx | 1139 | 4296 | 6.9 |
| loop restoration | 534 | 11351 | 3.2 |
| frame wrapup | 296 | 2718 | 1.8 |
| mi reset | 186 | 1950 | 1.1 |
| header, CDF setup, superres, output/grain | < 4 each | | < 0.1 |

Unit total averaged 16.6 ms; the max column is a mini-GOP unit carrying several frames. Entropy decoding (14.7 M `read_symbol` calls, 1.27 ms per unit) is 11.8 % of tile time, below the 15 % threshold of the plan, so the decoder task graph uses fused tile superblock-row nodes (`EXK_AV1_TILE_SBROW`: entropy and reconstruction in one node) and allocates no inter-pass coefficient buffers. Serial work outside the tile/post rows (header, CDF setup, wrapup) is under 2 %; motion-field projection at 11 % is why it is split into 64-row band nodes.

**AV1 single-thread speedups and the remaining decoder stages (threading program phase 6.1; measured on the i7-1370P host with an uncontrolled background load of 11-23, AVX2 table, `tests/media/bbb_1080p30_av1.ivf`, 300 units; A = the decoder before this step, B after it, each `taskset -c 4 ./tests/av1_speed --stages`, best of 4 runs with the order of A and B alternating).** The stage profile now also brackets the deblocking and CDEF band jobs (`AV1_PROF_LF` / `AV1_PROF_CDEF` around `av1_dec_job`'s stages), which the phase-0 table above did not include. Results:

| stage | A avg us | B avg us | B / A | A max us | B max us |
|---|---|---|---|---|---|
| tile decode | 11114 | 9787 | 0.88 | 178546 | 135392 |
| CDEF | 3496 | 3367 | 0.96 | 55916 | 67139 |
| loop filter | 2868 | 1196 | 0.42 | 45892 | 20430 |
| motion field | 2596 | 700 | 0.27 | 16628 | 5061 |
| yuv420u16_to_bgrx | 1579 | 1560 | 0.99 | 3776 | 2879 |
| loop restoration | 772 | 722 | 0.94 | 16659 | 18960 |
| frame wrapup | 445 | 456 | 1.02 | 3636 | 3387 |
| mi reset | 269 | 0.1 | 0 | 1434 | 10 |
| unit total | 23165 | 17802 | 0.77 | | |

What changed, each verified bit-exactly (`make av1-conformance-test`, the same with `AV1_THREADS=4`, `av1-thread-check`, `av1-dav1d-check`, `av1-encode-test`, `codec-video-self-test`, `video-player-test` and the module tests):

- *Entropy decoder* (`lib/media/av1_entropy.asm`, after dav1d `src/msac.c` / `src/x86/msac.asm`): a 64-bit window (`AED_VALUE` u64, state 56 bytes) refilled by one big-endian 8-byte load of the whole bytes it takes (`od_ec_dec_refill` with s = 40 - cnt; the top 16 bits evolve as in libaom's 32-bit window, so every decision is the same); the symbol bounds v_i of all symbols computed at once in SSE2 lanes (`pmulhuw` of `rng & 0xff00` by `((32768 - cdf) & 0xffc0) << 1` is the spec's product exactly; the symbol is the first lane with v_i <= c by a saturating subtract), the CDF update in the same lanes, a scalar two-symbol path and a branch-free `read_bool`. SSE2 is the x86-64 baseline, so no capability selection is needed (dav1d's 4- and 8-entry kernels are SSE2 as well). Measured directly (a 200,000-symbol stream with 10 % bools, 2-16 symbol CDFs, pinned): 98-100 ns per symbol before, 53-57 after. `tests/av1_speed_split`: `read_symbol` + adaptation 1384 us per unit (11.2 % of tile time) before, 883 us (7.1 %) after, with `read_bool`'s 3.4 M calls no longer passing through the timed entry.
- *Motion field* (`lib/media/av1_mvpred.asm`, after dav1d `src/refmvs.c`): `AV1D.MotionFieldMvs` holds one record per 8x8 (`AV1_MF_PROJ`: the projected source block's mv and its refOffset) instead of seven per-reference planes; a temporal candidate applies `get_mv_projection(mv, refToDst[ref], refOffset)` when it reads the record, which is exactly the value 7.9.2 would have written into the reference's plane (the last source projected to a position writes every plane from the same block). Projection cost and memory drop by about seven.
- *Loop filter* (`lib/media/av1_lf.asm`, `lib/media/av1_post.asm`): the `KT.lf_run4` kernels filter four MI-sized edge segments (16 lines) per call with per-segment filter sizes and strengths; the AVX2 kernel works in 16 i16 lanes with per-lane size masks and limits (dav1d `src/x86/loopfilter16_avx2.asm`'s layout, vertical edges through two in-lane 8x8 word transposes), replacing the four-line `lf_edge4` kernels. The traversal computes the 7.14.4 level inline from the MI record with a per-frame limit/blimit/thresh table, and evaluates a segment only where it can be a transform edge: after each evaluated segment it skips the rest of its transform block (every 4x4 of one transform block holds the same `LoopfilterTxSizes`), which removes most of the MI reads. Building masks during block decode (dav1d `src/lf_mask.c`) was not needed for this gain and would have spread loop filter state into the block decoder and the encoder's snapshot/restore paths.
- *Bandwidth*: `mi_reset_ref0` is gone; MI writes stamp `AV1D.mi_gen` (one byte per record) with the frame's `mi_stamp`, so "written for this frame" (7.10.2.4, 7.10.4.2) is a stamp compare and starting a frame touches no records (the stamp array is cleared once per 255 frames; the encoder's node snapshots save and restore the stamps with the records). Palette colours live in 32-entry above / left edge lines (`AV1D.PalAbove` / `PalLeft`, dav1d's `al_pal`) instead of a 32-byte record per MI, since `get_palette_cache` only reads the neighbour above inside the superblock and the one to the left. CDEF's prepare step decides from the frame's strength presets instead of scanning every 64x64 block for an active one (the band filter and store skip inactive blocks themselves). `clear_block_decoded_flags` clears whole rows with 8-byte stores instead of a branchy per-cell loop.
- *Decoder stages*: motion-field estimation runs as `AV1_STAGE_MF` bands of 64 luma rows before the tiles (`av1_mf_prepare` decides the sources once; `av1_mf_band` projects every source over one band in the spec's order; `MAX_OFFSET_HEIGHT = 0` keeps every projection inside its source band), and loop restoration runs as `AV1_STAGE_LR` stripe jobs (`av1_post_lr_job`: one 64-luma-row stripe of one plane, which reads CdefFrame only inside the stripe and the saved boundary rows outside it, with its own LR output rows after a participant context's `AV1D_SIZE` bytes). Measured with 4 host workers (`./tests/av1_decode_probe -t 4` on the whole fixture, wall time, three alternating runs): 5.6-5.8 s before, 3.8-4.3 s after (about 13 ms per frame).

**AV1 frame threading (threading program phase 6.5, implemented: `lib/media/codec_video.asm` driver, frame contexts and graph; `lib/media/av1_dec.inc` "frame threading"; callers `apps/video_player.asm`, `tests/av1_host_dec.c`).** Decision: up to `n_fc = min(8, ceil(sqrt(participants)))` frames decode at once (dav1d `src/lib.c`), each in its own *frame context*: an `AV1D`-sized region with its own frame arrays (`AV1D.fa_begin..fa_end`: MI and its generation stamps, above/left contexts, CDEF indices, LR units, motion-field projection, CDF contexts, tile records, post-filter line buffers, `CdefFrame`). The submitter (`av1_dec_send`, on the caller) parses every header and tile group serially on the main context and, after a frame's last tile group (`frame_submit`), copies the main context's state into a free frame context, pins the frame and its 7 references, builds the frame's graph there, and then performs `frame_save_state`, the reference update (7.20) and the output queueing (7.18) at once. The next frame header therefore parses against the updated slots while earlier frames still decode. Every value the header parser reads from a reference is a header value saved at submission; the decoded data a frame reads from its references (samples, `SavedCdfs`, `SavedMvs`, `SavedSegmentIds`) is read only by its nodes. The graph is `lib/containers/dag.inc` nodes, pipelined over 64-luma-row bands b (row-pipelining record below): SETUP (CDF init or `load_cdfs`, MI generation) -> MF bands -> JOIN -> TILE(t, r), one node per superblock row r of tile t (a frame with a reference still decoding: ENT(t, r) and REC(t, r), two-pass record below) -> LF_V(b) (band b's motion-field storage 7.19 and saved segment ids, then deblocking pass 0) -> LF_H(b) (pass 1, then the stripe-boundary rows below the band) -> CDEF(b) -> STORE(b) -> UP (superres only) -> LR stripes -> DONE(b) (band b's rows are final, `FR.progress`) -> WRAP (the frame is *done*), with SAVE (`save_cdfs`; the frame's CDFs, motion field and segment ids are final) after every LF_V. Executors run it through `av1_dec_graph`, `av1_dec_node` (participant contexts) and `av1_dec_retire`.
- *Dependency granularity.* A frame's SETUP depends on the SAVE node of every graph still decoding one of its references (`exec_add_external_dep`, the futures pattern of Taskflow and folly; `av1_dec_graph` lists each edge as {frame context, its node, our node}, at most `AV1_GRAPH_DEPS` = 14): SETUP and the MF bands read only the references' CDFs, motion fields and segment ids, which are final at SAVE. The tile rows read samples: such a frame decodes in two passes, and each REC row waits for the reference's DONE(b) of exactly the band its predictions read (dav1d's `lowest_pixel` progress, two-pass record below); its RCHK node waits for the reference's WRAP for the error rule. A frame with screen content tools decodes in one pass, its JOIN (before every tile row) after the reference's WRAP.
- *Errors* (dav1d `FRAME_ERROR` semantics). A failed node stops its graph: WRAP never runs, so the frame is never marked done, and SAVE does not run either when the failure precedes it. Every frame depending on it then fails with `AV1_ESTATE`: in SETUP when a reference's `FR.saved` is 0, in a REC row when a band it reads has no DONE (`FR.progress`), otherwise in RCHK or JOIN on its `FR.done` (all run once the reference's node retired, run or not). That propagates to its own dependents until a key frame refreshes the slots. `av1_dec_frame` reports a failed output's status once and drops it. The player counts it (`decode-errors` in its statistics line), drops it and resumes parsing at the next key frame.
- *Output.* The queue is a ring of `AV1_OUT_RING` = 16 entries in output order. Each entry carries the caller's tag from `av1_dec_send` and the sequence values that applied when it was queued, because later sequence headers may already be parsed when the frame is output. `av1_dec_frame` returns the head once its frame is retired and its unit is parsed (mode 0 may still replace the unit's entry), otherwise `AV1_EAGAIN`; the call holds the returned record until the next call.
- *Back-pressure.* Before each new frame header the driver requires a free frame record, a free frame context and a free ring entry; if one is missing it stops at that OBU with `AV1_WAIT`, and the caller retires a frame or takes outputs. The pool is `AV1_FRAME_POOL + n_fc` records (8 slots, the parsed frame, one unit's 4 outputs, the held output, one per context), so a serial decode whose caller takes every output after each unit never waits.
- *Tile data lifetime.* Tile records point into the caller's unit until the frame's graph completed. The player therefore reloads its demux window only while no frame graph is out (`video_next` returns `VN_HOLD`); close waits until no graph is out, seek and the end also until the decoder is between units (a pending seek starts no new unit but finishes the current one).
- *Work size.* `av1_dec_work_size(w, h, n_fc)`: at 1920x1080, 154 MB with one frame context and about 24 MB more per context (178 MB at 2, 202 MB at 3). The player passes `av1_dec_frame_contexts(cpu_count + 2)` (3 at `-smp 4`).

Verification. All 256 conformance streams are md5-exact (`tools/av1_conformance.sh md5`) serially and at every combination of 1, 2, 3, 4 and 8 host workers with 1, 2 and 3 frame contexts (`make av1-thread-check`: random `sched_yield` injection; the 1080p fixture byte-identical to the serial decode at 2, 4 and 8 workers). In the same target a stream with 256 bytes of `0xff` inside a tile of temporal unit 65 ends with the tile's error (and its dependents' `AV1_ESTATE`) within the 10 s timeout at every count. `make av1-dav1d-check av1-frame-test av1-post-test av1-mvpred-test av1-encode-test codec-video-self-test video-player-test layer-audit` pass. A race found by the thread check: `EXG_DONE` is set before the executor completes the owner `WAIT`, so a harness that sees a graph done must still park on its WAIT before reusing it for the context's next graph (`tests/av1_host_dec.c` `retire`).

Measured (same host, background load average 17-24 throughout, so every figure is inflated roughly 1.5-2x against an idle host: the serial unit average read 37 ms in one of these windows against 17.8 ms earlier). `./tests/av1_speed -t 4 --fc N -n 1 tests/media/bbb_1080p30_av1.ivf`, three rounds interleaved with the previous stage-round driver (`-t 4`, every stage one graph with a barrier):
- *Average*: the stage-round driver gave 10.65-11.14 ms/frame. Frame threading gave 9.44-10.98 ms/frame with one context, 8.05-9.31 with two (the default for 4 workers) and 7.61-8.97 with three.
- *Worst unit*: the largest latency from a unit's `av1_dec_send` to its output was 131-174 ms (stage-round driver 134-146 ms), and the largest gap between consecutive outputs was 115-160 ms.
- *After the per-plane pass 1 and band-level reference storage* (the final code), one clean interleaved round before the host load rose above 40: the stage-round driver gave 10.08 ms/frame (worst unit 149 ms); frame threading gave 9.52 with one context, 9.50 with two and 8.63 with three, with a worst unit latency of 139-161 ms. Later rounds at load 35-42 read 27-46 ms/frame for every driver and are not usable.
- *Targets*: average <= 8 ms/frame was met only by three contexts' best round under this load; worst unit <= 120 ms was not met. Neither has been measured on an idle host.
- *Profile of the miss* (per-node wall time, 4 workers, 2 contexts, first 40 units). The worst unit is the mini-GOP head: six frames that each reference the previous one, so frame threading cannot overlap them. Its frames' critical path is the largest tile, CDEF and deblocking pass 1. The largest of the 4 tiles took 17-21 ms of a 47-61 ms tile sum (imbalance 1.4x); the CDEF stage spanned 7 ms of a 24 ms band sum; luma pass 1 took 2.2 ms. Graph wall time was 30-35 ms for each of these frames against 12-13 ms for ordinary frames.
- *Next steps* (then): row-pipelined post filters (6.3) and superblock-row tile nodes (6.4), done in the row-pipelining record below. The targets stay as stated.

**AV1 row-pipelined frame graph (threading program phases 6.3 and 6.4 completed: `lib/media/codec_video.asm` `frame_graph` / `av1_dec_node`, `lib/media/av1_block.asm` `av1_decode_sb_row`, `lib/media/av1_post.asm` `av1_post_lf_hband`, `lib/media/av1_dec.inc` "frame threading" and `AV1TS`).** Decision: a frame's graph has one node per superblock row of each tile and one node per 64-luma-row band for each post-filter stage, so a band's deblocking, CDEF and restoration run while later rows of the same frame still decode. Entropy decoding and reconstruction stay fused in the tile-row node: the entropy share of tile time is 7.3 % (`tests/av1_speed_split --stages`, 30 units), below the plan's 15 % threshold, so no coefficient buffers exist.
- *Tile rows.* `av1_decode_tile` is replaced by `av1_decode_sb_row(tile record, MI row, AV1TS)`, which decodes one superblock row. The tile's first row runs `init_symbol` and the per-tile steps (5.11.1); its last row runs `exit_symbol`. Between rows the tile's state lives in an `AV1TS` slot of the frame context: the tile CDFs (15 KB), its above contexts (7 arrays of `mi_stride` bytes), and a copy of `AV1D`'s tile state (`MiRowStart` .. `MiRow`: the bounds, `CurrentQIndex`, `DeltaLF`, `RefSgrXqd` / `RefLrWiener`, the 56-byte symbol decoder and `TileIntraFrameYModeCdf`, about 900 bytes). Left contexts and the palette edge lines do not cross a superblock row. Tile t uses slot t mod `AV1_TILE_SLOTS` (16), and its first row also waits for the last row of tile t - 16; up to 16 tiles therefore decode at once, and each context holds 16 slots (about 200 KB more per frame context at 1080p: `av1_dec_work_size` 154 252 864 bytes against 154 053 120 with one context). A participant holds a copy of the frame context's state before the private regions (23 KB; the frame-level tile node copied all 682 KB up to `priv_post` per tile). It keeps that copy while it runs rows of the same frame (`AV1D.part_fc` / `part_serial` against the frame's `fc_serial`; every other node kind clears the stamp). Over the 1080p fixture, 1 077 of 10 200 tile rows made the copy, and 9 000 continued the same tile on the same worker: the row-chain edge is each row's first successor, so the executor bypasses it to the worker that finished the row.
- *Band edges and their reasons.* LF_V(b) runs after every tile's row holding band b. When band b ends its superblock row inside a tile row, it also waits for the next row, whose intra prediction reads band b's last row unfiltered (no prediction crosses a tile boundary). LF_H(b) runs after LF_V(b) and LF_H(b - 1): a horizontal edge reads at most 7 rows above it and changes 6, and its q side stays inside its transform block, which never crosses a 64-row boundary. LF_H(b) then saves stripe boundary b + 1 for loop restoration (rows 64(b + 1) - 10 .. -7, all above the rows LF_H(b + 1) changes; `lpf_save_boundary`). CDEF(b) runs after LF_H(b + 1), because CDEF taps reach 2 rows. STORE(b) runs after CDEF(b - 1 .. b + 1): CDEF writes out of place into `CdefFrame`, and the store overwrites rows its neighbours read. LR stripe k (rows 64k - 8 .. 64k + 55) runs after the last stage of bands k - 1 and k. With superres, one frame-wide UP node runs after every band, and LR after it. Node indices stay topological by stage (`frame_graph` builds an edge list that `g_finish` lays out by node), so `av1_dec_decode` and `exec_run_serial` run the graph in index order.
- *Size.* The 1080p fixture (64x64 superblocks, 4 tiles) averages 124 nodes per frame: 34 tile rows; 17 each of LF_V and LF_H; 15 each of MF, CDEF and STORE; 6.4 LR; plus SETUP, REFS, SAVE and WRAP. Per-context bounds set at init: C*R + 8R + 9 nodes and 5CR + 25R + 25 edges, for C tile columns and R 64-row bands.

Verification. All 256 conformance streams are md5-exact serially and with `AV1_THREADS=4 AV1_FC=2`, and `make av1-thread-check` passes (1, 2, 3, 4 and 8 workers x 1, 2 and 3 contexts; the fixture byte-identical; the corrupt stream ends in an error at every count). A run with `AV1_TILE_SLOTS` temporarily 1, so every tile waits for the previous one, passed conformance at 3 and 8 workers. `make av1-dav1d-check` passes (256/256), and so do `av1-encode-test`, `codec-video-self-test`, `video-player-test`, every `av1-*-test` module test (`av1-block-test` now decodes its tiles row by row through `av1_decode_sb_row`), `layer-audit` and `make -j16 check-host`. In QEMU, `media-hol-probe-test` passed (299/300 presented, load 40). `av1-realtime-probe-test` passed once (300/300, decode-max 284 ms) and failed in other runs at host load 25-58 (213-298 presented). The same probe on the same worktree without this change, alternated with it, failed the same way (225-300 presented).

Measured on the 20-thread host with an uncontrolled background load, `tests/av1_speed -n 1 -t 4 --fc N -f 300` on the fixture. Each pair alternates the previous frame-level graph (HEAD build) with this graph; the 1-minute load average is the value at the start of the pair:
- *Two contexts, load 21-26 (7 pairs)*: average 7.21-8.06 ms/frame (6 of 7 runs at or below 8), against 9.06-10.00 before. Worst unit latency 122-136 ms, against 154-166 before. At load 20 one later pair read 11.1 against 9.8, and one 22.3 against 12.5 (load spike). At load 35-40, both drivers spread over 8-35 ms/frame. An earlier traced run at load 22 gave 7.03 ms/frame with a worst unit of 115 ms.
- *Three contexts*: too noisy in this session to separate from two (load 25-36).
- *Utilization* (temporary per-node trace in a copy of `tests/av1_host_dec.c`, removed): the 4 workers were busy 87-93 % of the wall time. Node work per frame: tile rows 17.7 ms, CDEF 5.0, LF_V 1.7, LR 1.4, MF 1.2, LF_H 0.9, STORE 0.4.
- *Worst unit.* Frame 65 carried 157 ms of node work, and its tile 1 alone took 57 ms as one row chain, which is that frame's span; the four frames after it each reference the previous one. A chained frame's tile rows start only after the previous frame's WRAP, and its SETUP and MF bands overlap that frame's tail. Its span is the largest tile chain plus a 4-6 ms tail: once the 4 tile chains end, the post bands that queued behind them still have to run.
- *Targets*: average <= 8 ms/frame is met at load 21-26 (not at 35+). Worst unit <= 120 ms is met only in the 115 ms run and is otherwise missed by 2-16 ms at that load. Neither has been measured on an idle host. The remaining lever looked like cross-frame overlap of chained frames (their tile rows starting on the reference's rows below `lowest_pixel`); the two-pass record below implements it and measures what it gives. The targets stay as stated.

**AV1 two-pass frames with per-row reference progress (threading program phase 6.4 two-pass form: `lib/media/codec_video.asm` `frame_graph` / `av1_dec_node` / `ent_row_deps`, `lib/media/av1_block.asm` `rec_block` / `replay_row`, `lib/media/av1_residual.asm` `rec_coefs` / `coeffs_replay`, `lib/media/av1_pred.asm` `dry_rows`, `lib/media/av1_dec.inc` AV1REC; executor contract `runtime/exec.inc` `exec_add_external_dep`).** Decision: a frame with a reference still decoding in another frame context (and without screen content tools, so no palette or intrabc block) decodes each tile superblock row twice. ENT(t, r) runs the syntax with `AV1D.pass = AV1_PASS_ENTROPY`: every element, the MI records, motion vector prediction and, in place of every block inter prediction, the reference rows it would read (7.11.3.4: `Clip3(0, lastY, (startY >> 10) + r - 3)` over the intermediate height; a block warp counts the whole plane; OBMC's neighbour predictions included). Per row and reference this gives an exclusive luma-row bound (`AV1D.lp`, dav1d's `lowest_pixel`). It also writes block records (the block state the prediction and reconstruction read, 52 bytes, plus the warp model of a LOCALWARP block) and coefficient records (eob, `PlaneTxType`, then `Quant` in scan order). REC(t, r) replays them with `AV1_PASS_RECON` (prediction, reconstruction, `BlockDecoded`), reading neither the bitstream nor the tile slot. The ENT node returns `AV1_DEPS`. Its runner (`tests/av1_host_dec.c`, `apps/video_player.asm` `video_fnode`) registers the REC row's dependencies before the ENT node retires: DONE(b) of every reference still decoding, b the band of the last row read, only when b exceeds the band an earlier row of the tile already waits for. DONE(b) sets the reference's `FR.progress` once band b's rows are final (after its last stage, `LF_H(b + 1)` and the LR stripes b and b + 1). SETUP waits for the references' SAVE, which a two-pass frame reaches after its ENT rows and MFS bands, so the next frame's entropy pass starts before this frame's reconstruction. Coefficient buffers are bounded by the frame: a record grid of one unit per 4x4 luma position (MiCols and MiRows rounded up to 128 pixels) with 52 bytes of block records and 102 of coefficient records per unit; each (tile, superblock row) owns its units. That is 21.4 MB more per frame context at 1920x1080 (`av1_dec_work_size`: 175 648 704 bytes against 154 252 864 for one context).
- *Executor.* `exec_add_external_dep` may now also be called from a running node of the dependent graph that precedes the dependent node: that predecessor keeps the node's count above zero, so the added count is waited for exactly as a prepare-time one, and a refused registration (source already retired) releases nothing. The code is unchanged; only the contract text in `runtime/exec.inc` changed, plus the comment at the refusal path. `exec-test` gains case 6b: 3,000 rounds of graph B's root registering dependencies of every other B node on running graph A's nodes while both graphs run, with sched_yield injection; every B node must run after its A node (or after a refusal that saw A's node retired), each exactly once. It passes at 2, 4 and 8 workers. The source graph's record stays valid because the decoder pins the reference's frame context (`AV1D.fc_pins`, checked by `free_fc`) until the dependent frame's GATE node (after every ENT row) or its retirement.
- *Why not re-decode.* A first version re-ran the whole row decode after a syntax-only pass, which needs no records. The syntax-only pass cost 40 % of the row decode, so the row work grew by that much on two-pass frames. It read 8.8-9.4 ms/frame against 7.6-8.1 for the one-pass graph at load 32-37, and was replaced.

Verification. All 256 conformance streams are md5-exact serially and with `AV1_THREADS=4 AV1_FC=2`; `make av1-thread-check` passes (its first run timed out once on the corrupt stream at one worker and two contexts at load about 40: that decode takes 5-8 s against the 10 s limit, with no hang in 12 further runs of the corrupt matrix and 4 under gdb). The 1080p fixture is byte-identical to the serial decode at 2, 4 and 8 workers with 2 and 3 contexts. `make av1-dav1d-check` (256/256), `exec-test`, `av1-encode-test`, `codec-video-self-test`, `video-player-test`, the `av1-*-test` module tests and `layer-audit` pass. In QEMU, `av1-realtime-probe-test` passed at load 31 (300/300, decode-max 234 ms) after failing twice at load 38 (259 and 288 presented). `media-hol-probe-test` passed at load 27 (299/300) after failing at load 40 (233/300). Measured over the fixture: 118-119 of the 300 frames decode in two passes at two contexts, and 190 at three. The row work of a two-pass frame (ENT plus REC) is about 7 % above its one-pass TILE work: ENT is about 40 % and REC about 60 % of it.

Measured (`tests/av1_speed -n 1 -t 4 --fc N -f 300`, pairs alternating the committed one-pass graph and this build). Unpinned at load 26-50, the pairs scattered between 8 and 33 ms/frame for both builds (twelve pairs at two contexts: medians 10.60 against 10.55 ms/frame, worst unit 210 against 196 ms). Pinned to the eight E-cores (`taskset -c 12-19`, load 22-35), which made the pairs repeatable:
- *Two contexts* (8 pairs): 8.41-10.23 ms/frame (median 9.10) against 8.27-9.45 (median 8.69). Worst unit 124-181 ms (median 149) against 133-151 (median 139). The two-pass build was faster in 2 of 8 pairs (3 of 8 on the worst unit).
- *Three contexts* (8 pairs): median 9.73 against 9.55 ms/frame, worst unit median 161 against 163 ms: 4 of 8 pairs each way.
- *Why no gain* (per-node trace, pinned, two contexts): the workers were busy 91-94 % of the time, so the decode is throughput-bound and overlap only moves work around. The REC rows of the chained frames 66-69 start 3-13 ms before their reference ends, but at two contexts a third frame can start only once the oldest retires: frame 67 enters when frame 65 completes. The worst unit's critical path is frame 65's heaviest tile, one 57-70 ms row chain that no frame threading shortens. The two-pass frames add about 7 % row work and 21 MB per frame context.
- *Targets*: not met by this step either; average <= 8 ms/frame and worst unit <= 120 ms remain as stated.

**Video playback (step H3, implemented: `apps/video_player.asm` + `.inc`, policy `lib/media/av_sync.asm` + `.inc`, frame clock in `system/work_dispatch.asm`).** Decision: a fixed table of `VIDEO_MAX` players, each one `MEDIA_JOB_VIDEO` job on the single media task and one presentation pass per ui_task wakeup. The step demuxes the next packet of the first AV1 track (WebM/Matroska or IVF through a 1 MiB fs window), parses it into the decoder (AVX2 kernel table when `cpu_caps` has `CAP_AVX2`), which decodes up to `av1_dec_frame_contexts(cpu_count + 2)` frames at once as task graphs on the exec workers (frame threading, phase 6.5 record below), and takes the outputs in order; each is converted with `yuv420u16_to_bgrx` (the sequence's `matrix`/`range`) into one of `VIDEO_SURFACES` = 10 BGRX surfaces sized at the sequence header's maximum frame and published READY with its pts; an output without a free surface stays held in the decoder (valid until the next `av1_dec_frame`) and stops the parsing. The step only parses headers, so audio refills interleave in the media queue's FIFO. The job's first step allocates the decoder work area and the surfaces as one vmap run and initialises the decoder (`PLAYER_E_NOMEM` then surfaces as `PLAYER_FAILED`), so populating that memory never runs on the BSP (timing record below). Surfaces move FREE -> READY on the step and READY -> SHOWN -> FREE (or READY -> FREE when dropped or stale) on ui_task, which resubmits the job whenever it frees one; the shown surface stays pinned for repaints until a newer one replaces it. The file's audio track plays through its own `apps/player.asm` player on a second demuxer cursor over the same file: this costs a second read of the file's bytes but needs no packet queue for the audio's 1 s refill lead and reuses the audio player's refill, seek and stall handling; its open failure is reported (`VS_AUDIO_ERR`) and the clock then is the wall clock. Clock: `player_clock` = the stream frame at the last open/seek plus `audio_source_clock` (device-completed frames of the source minus the device's reported latency, 5.3 ms granularity), read lock-free under a sequence count the audio step makes odd while it replaces its source; without audio, or after the audio track ended or failed, `time_now_ns` anchored at the last clock value. Preroll: after open and after every seek the player holds the audio paused until `VIDEO_PREROLL` = 3 frames are decoded (the first is shown at once), so the first frames are not late. Policy (`av_sync.inc`): on a tick, the newest ready frame with pts <= clock + P/2 is shown and every older ready frame is dropped and counted; a late frame is dropped only in favour of a newer due one (ffplay's rule), so a decoder slower than real time keeps showing frames in order instead of freezing. Frame clock: one `TK_WAIT_EVENT` TIMER completing `ui_task_wait`, re-armed after every `video_tick` at the deadline it returns and cancelled when no video plays. The deadline is phase-locked to the presentation clock, `now + (pts_next - clock)` clamped to [1 ns, 2P] (`now + P/4` while the decoder is behind), not a free-running tick at the content rate: `tests/video_clock_test.c` shows a free-running 30 Hz tick at a random phase, with the audio clock's 5.3 ms jitter, dropping 1772 of 60000 frames (a tick sitting on the c + P/2 edge alternately skips and repeats) while the phase-locked schedule drops none and keeps |pts - clock| within the jitter. Seek: `video_seek` sends `epoch << 48 | target_ns` in one XCHG; the step positions the demuxer at the key frame at or before the target (`mkv_seek` Cues / `ivf_seek` scan), skips packets until a key frame, decodes and discards frames with pts < target - P/2, and labels its frames with the epoch, so frames of an older epoch are freed unshown; the audio player seeks to the same time. Statistics: decoded/presented/dropped counts, a 1 ms histogram of |pts - clock| at each presentation while playing, and the decode-plus-conversion wall time per converted frame on media_task; at the end (or failure, or close) one serial line `video stats: decoded D presented P dropped X av-p99 A ms av-max M ms decode-avg U us decode-max V us audio-starved S decode-errors E`. Peak memory per 1080p player: `av1_dec_work_size(1920, 1080)` plus 10 x 8,294,400-byte surfaces (82.9 MB; 49.8 MB more than the former 4) plus 1.06 MiB window/demuxer state. AV2 has no timed container in this system (the IVF demuxer accepts only `AV01`, Matroska only `V_AV1`, and AV2 Annex B carries no timestamps), so `video_open` rejects AV2 and raw OBU streams with `PLAYER_E_UNSUP`; playing AV2 requires a timed AV2 container mapping first. Verification: `video-clock-test` (policy against a C transcription on 200000 random sets, boundaries, next-due definition, 200 simulated playbacks per schedule, decoder stall); `video-player-test` (the real player object, demuxers, decoder and conversion over the fixtures with C models of the kernel services and the audio player on a simulated two-task timeline: IVF and WebM 300/300 presented in order with 0 dropped, seek to 8.5 s with the first frame within P/2 of the target, a 45 ms/frame decoder keeping order and exact accounting, pause holding the clock, and a decode-lead schedule through an `av1_dec_send` link wrapper: 14 ms units with every 64th costing (`VIDEO_SURFACES` - 0.1) P shows no frame after its time, every 64th costing (`VIDEO_SURFACES` + 0.4) P shows frames late by more than P/4 but within P/2 and drops none, so the lead is exactly `VIDEO_SURFACES` periods); `av1-realtime-probe-test` (QEMU gate: `play /bbb.webm` in notebook 1, >= 297/300 presented, <= 3 dropped, |pts - audio clock| p99 <= 40 ms, console round-trip p99 < 50 ms during playback, the wav recording as audible as the host decode of the track). Measurements, the causes of the decode maxima and drops, and the derivation of the ring depth: the timing record below.

**Video playback timing (step H4 gate; measured 25 November 2026 on the i7-1370P reference host, QEMU profile above).** Method: temporary instrumentation (removed again) logged, per temporal unit on media_task, the wall decode and conversion time, the steal-clock delta, the task's executed time from the scheduler's accounting, the render worker's run time on the media CPU and the unit's size and frame type; per frame-clock tick the presentation clock, the audio engine clock (`audio_now_frames`) and each show/drop; each `ui_present` duration; and the duration and steal of the player's large `vmap_alloc`. A host program timed every unit of `tests/media/bbb_1080p30_av1.ivf` with the same decoder objects (AVX2 table, best of 3, pinned to one host CPU, host load average 14). Findings: (1) The decode maxima are the units that open each 32-frame mini-GOP, not key frames: SVT-AV1's random-access hierarchy puts five hidden frames into the unit of the mini-GOP's first shown frame, so those units decode six frames (host: 224 ms for unit 65, 131-179 ms for the others, against a mean of 16.3 ms per unit and 63-82 ms for the key-frame units 0, 120 and 240; guest: 152-192 ms at host load 5.7, 245-381 ms at load 17-22). (2) The guest scheduler adds nothing: during those units the steal clock advanced under 2 ms, the task's executed time equalled its wall time within the 3 ms slice accounting, the render worker on the media CPU ran under 0.1 ms per unit (it claims at most one 8-tile run per wake), and ui_task and media_task never share a CPU (BSP and the last AP), so EEVDF weights are not involved. (3) Presentation is cheap: `ui_present` with the 1920x1080 surface AREA-scaled into the notebook column took p50 under 0.1 ms and p99 2.4 ms over 1219 passes (the tiles are drawn on all four CPUs). (4) Mid-stream drops: with 4 surfaces a unit decoded while the ring is full had 3 periods (100 ms) of lead, which every six-frame unit overran. A simulation of the presentation policy over the host per-unit costs reproduces the baseline run (288/300 presented, 12 dropped) and gives the lead per factor f on those costs: the worst window max over i <= j of (sum of c_k for k = i..j) - (j - i) P is unit 65 alone for f <= 1.5 (224, 280 and 336 ms at f = 1, 1.25, 1.5), and a 64-unit window of 614 ms at f = 1.75, where the mean unit (28.6 ms) leaves too little slack to rebuild any lead. (5) Startup drops: `video_open` allocated the ~233 MiB decoder-and-surface run on ui_task, and `vmap_alloc` held map_lock (preemption off) for 0.39-0.69 s with under 1 ms of steal, nearly all of it in `map_4k_locked` (attributed to the host populating guest RAM under host memory pressure; not observable from the guest). audio_task on the BSP could not refill, the device ran dry, the device then consumed the backlog at about 1.56 times real time (consistent with QEMU's audio rate control taking the three queued 256-frame periods on each 10 ms audio timer tick; inferred), and the audio clock ran 180-330 ms ahead of wall time over the first 0.3-0.5 s of playback, so the first frames were dropped. (6) Host load: at load average <= 6 the guest's per-unit cost was 1.0-1.15 times the host profile; at 12-22 (other projects' QEMU test VMs and compilers on the 20-thread host) 1.4-2.4 times, decode-avg 25-41 ms, still with steal under 1 ms: the vCPU ran but more slowly (shared cores or the package power limit, inferred; an earlier measurement at host load 27-33 gave decode-avg 49.5 ms, and 31.5 ms with the QEMU process confined to the P-cores). Decisions: `VIDEO_SURFACES` = 10 plus the frame held in the decoder give a lead of 10 periods (333 ms on time, 350 ms inside the policy's P/2 window), covering the worst unit at f = 1.5 (336 ms) for 49.8 MB more surfaces per 1080p player than 4; f = 1.25 would need 9 and the held frame saves one surface at no memory cost. The decoder memory is allocated on media_task's first step, and `vmap_alloc` maps in 64-page map_lock sections (`VMAP_ALLOC_BATCH`, [runtime/mem.asm](../runtime/mem.asm)), so a large allocation no longer stalls a CPU's deadline task. Beyond f of about 1.5 no ring depth helps; only more decode throughput would (threading, AV1 decode performance above). Finding (3) did not survive the 1920x1080 default mode: the presentation record below replaces it and the placement and rescale decisions it supported.

**Video presentation at the 1920x1080 default (measured 25 November 2026, same host and profile; host load average 10-19 throughout).** Symptom: after the default virtio-gpu mode became 1920x1080, `av1-realtime-probe-test` failed (264/300 presented, 36 dropped, A/V p99 128 ms) while 1280x800 passed. The notebook column, and so the video box (a 920-pixel-wide picture area above its 48-row control bar; the frame letterboxed to 919x517, scale 0.479), is the same in both modes (screendumps), so the per-frame picture cost is too; the mode change only removed the margin. Method: `graphics-report` counters (renders, render TSC cycles, uploaded bytes, AP tiles) around a playback, QEMU screendumps during playback, and `make render-bench` (the video case: the frame drawn by `paint_image_ex` through the tile renderer on one host thread). Causes, each measured: (1) Over-damage. `vw_players_tick` damaged the whole video box on every ui_task pass while playing; a display completion wakes ui_task, so playback rendered back to back: 727-1076 renders in one 10 s playback (70-100 per second for 30 frames per second), each re-scaling the full picture and uploading 2.23 MB. (2) The scaler. The picture is AREA-filtered (3x3 midpoint samples) by the general affine image fetch: 358-491 TSC cycles per destination pixel, 170-230 M cycles (78-105 ms of one CPU at 2.19 GHz) per frame. (3) Parallelism. A render worker retired one 8-tile run per work-wake IPI and a frame sends one, so the BSP drew 77 % of the tiles itself (`worker tiles` 118 of about 510 per video frame). Changes: (1) `vw_players_tick` damages only the picture rect when `video_frame` reports a new frame and the control bar (an audio box: the whole box) once per `VW_TICK_NS` (`VP_DUE`), so renders follow the content: 245-396 per playback. (2) AREA with an axis-aligned inverse (b = c = 0) evaluates the same quadrature separably (`IMG_AREA_AXIS` in [lib/graphics/image.asm](../lib/graphics/image.asm)): the ny sample rows are extended once per span and each sample is one texel decode and one add. The sums are the general fetch's, so output is byte-identical (checked on 20,000 random axis-aligned spans over all source formats and extends against the general fetch; `paint-test` adds axis-aligned minification cases against its double reference); 67-162 cycles per pixel in the same bench. Rejected: an exact box (pixel-mixing) separable resampler with per-axis weight tables, the usual choice for scale-only resizing (Schumacher, "General Filtered Image Rescaling", Graphics Gems III, 1992; pixman separable convolution), which costs the same texel decodes per pixel at this scale (taps per axis = ceil(1/s) + 1 against n = ceil(1/s) samples) but changes the AREA contract for axis-aligned draws only; and a dedicated scaled-image paint item, which would duplicate the coverage and composition path for no measured gain over the fetch. (3) Render workers drain the frame's job cursor (`render_worker_poll`), and the media CPU runs no render worker, so a draining worker never takes decoder time; rendering uses the BSP and the other APs. Results (alternating runs of the probe binary at host load 12-14, kernel without and with (3), both with (1) and (2)): console round-trip p99 17-52 ms without (3), 10-13 ms with it; presented 295/299/270 without and 284/298/298 with it. Remaining failures are decoder-bound: every failing run had decode-avg 28-42 ms or decode-max 339-624 ms (the six-frame mini-GOP units exceeding the 10-period lead), the same mechanism as (6) above, and 1280x800 runs with (1) and (2) at the same load failed the same way (decode-avg 29-49 ms). Unmeasured: per-pixel costs on an idle host other than the single quiet-moment bench (358 / 67 / 34 cycles general / axis / nearest).

### Streaming media and recording durability
Connect source requests, packet/decode queues, PCM/frame watermarks, and output ownership directly. Allocate only the next admitted window, propagate pressure upstream, and distinguish end-of-input, temporary starvation, cancellation and corruption. The audio task never waits for a compressed-storage miss or network receive. A stalled network cannot retain all DMA receive slots merely because a decoder has stopped consuming.

Implemented container demuxers (steps H1 and the E2 containers): `lib/media/ivf.asm`, `lib/media/matroska.asm`, `lib/media/ogg.asm` and `lib/media/wav.asm` share one pull contract (`lib/media/demux.inc`). Each is a pure library over a caller-owned state record whose 64-byte header describes the caller's window of file bytes; a demuxer never performs I/O but returns `DMX_NEED` with the exact range `[NEED_OFF, NEED_OFF+NEED_LEN)` (bounded by the file size and the declared window capacity) and resumes from progress committed at element/page/frame boundaries, so the media task owns reads and the fs window. Each exposes `*_open`, `*_headers`, `*_next` (one packet: borrowed payload pointer, track, PTS ns, duration ns, native timestamp, key/discardable flags) and `*_seek`. IVF: 32-byte header, 12-byte frame headers, timebase PTS, AV1 key detection from OBU headers (shown KEY_FRAME, AV1 spec 5.3/5.9.2/7.5); non-AV1 fourccs are `DMX_E_UNSUP`; seek scans frame headers to the last key frame ≤ target. Matroska/WebM (RFC 9559 over RFC 8794 EBML): EBML header validation, Segment/Cluster with known or unknown sizes (an unknown-size Cluster ends at the first non-child), SeekHead, Info TimestampScale/Duration, Tracks (V_AV1/A_OPUS/A_FLAC, CodecPrivate copied to a caller buffer, CodecDelay subtracted from PTS per 5.1.4.1.20, SeekPreRoll, DefaultDuration), SimpleBlock and BlockGroup (BlockDuration, ReferenceBlock, DiscardPadding), Xiph/EBML/fixed lacing; seek walks CuePoints to the last cue ≤ target for the video track and restarts at its Cluster. Ogg (RFC 3533): CRC-32 (0x04C11DB7) checked per page, lacing-based packet assembly (zero-copy inside a page, caller packet buffer across pages), first Opus (RFC 7845 ID/comment headers, pre-skip, end trimming) or FLAC-mapping stream selected among multiplexed serials; timestamps anchor on the first page granule minus the durations of the packets completing on it and are then checked against every granule; a damaged page returns `DMX_E_CRC` once and demuxing resynchronizes on the next capture pattern; seek is byte-offset bisection on granules down to 128 KiB then a linear page scan, including the 80 ms Opus pre-roll. WAV: RIFF chunk walk, PCM s16/s24, IEEE f32 and WAVE_FORMAT_EXTENSIBLE (PCM/float SubFormat GUID), O(1) frame-exact seek. Complexity: O(bytes inspected) per call, O(1) per packet (O(frames) per laced block), seeks O(frames) IVF, O(CuePoints ≤ target) Matroska, O(log(file/128 KiB)) page probes Ogg, O(1) WAV. Work memory: state only (IVF 128 B, WAV 136 B, Ogg 576 B, Matroska 2,576 B for 16 tracks and 256 lace sizes; exported as `*_state_bytes`) plus the caller's window, Ogg packet buffer and Matroska CodecPrivate buffer. Failure contract: `DMX_E_FORMAT` malformed structure, `DMX_E_TRUNC` a structure (including a skipped one) beyond the file, `DMX_E_UNSUP` outside the profile, `DMX_E_CAP` span or buffer too small, `DMX_E_CRC` Ogg checksum; the Ogg and Matroska per-packet errors leave the stream resumable. Verification: `make containers-test` generates WebM AV1+Opus, MKV FLAC, IVF AV1, Ogg Opus, Ogg FLAC, a multiplexed Opus+FLAC Ogg and s16/s24/f32/EXTENSIBLE WAVs with the host ffmpeg, writes laced (Xiph/EBML/fixed), BlockGroup and unknown-size Matroska files itself, and compares every packet (track, bytes, native timestamp, ns PTS, duration, key flag) and header field with libavformat through randomized windows guarded by an unmapped page, plus Cue seeks against `av_seek_frame`, Ogg/IVF/WAV seek contracts, one corrupted Ogg page and truncated inputs.

Recording appends immutable chunks and periodically publishes a catalog/timeline checkpoint. A final stop commits the last complete chunk, final timestamps and declared discontinuities. A crash recovers the last durable prefix; it does not invent an uninterrupted tail. For streamed transfer, authenticated transport completion, complete payload/hash verification, and durable object publication are separate milestones. Exact-length and byte-credit checks happen before allocating packet or decode storage.

### Shared numerical routines

Maintain one verified implementation of genuinely common arithmetic: checked fixed-point conversion, clipping, vector dot/multiply operations where contracts match, entropy bit readers with format-specific bit order, and transform kernels. Do not merge two parsers solely because both read bits; their padding, refill and error semantics may differ.

Select scalar/SSE2 implementations for the declared baseline and measure before widening. A wider AVX path is a separate measured feature decision under KVM; it must remain inside the host feature manifest and be tested on every enabled instruction path. Numerical tests cover rounding, saturation, NaN/Inf, subnormals, extreme coefficients and reproducibility across enabled instruction paths. Optimized code must produce the specified result, not just a visually plausible sample.

## Compression and numerical primitives

### Exact sharing boundaries

LZ4 is out of `lib/media/dsp_audio.asm` and lives only in `lib/compression`; remove the redundant filesystem implementation after conversion of callers/tests. Split DEFLATE and its bit/Huffman work from PNG chunk/filter processing. Keep FLAC prediction/Rice coding, Opus range/transform work, and video-specific reconstruction concrete. Share arithmetic or parsing code only when bit order, bounds, rounding, and error behavior match.

| Kernel | Shared representation and specialization |
|---|---|
| Byte reader/writer | Bounded base/current/end or base/length/offset, with checked reserve and precise failure position |
| LSB and MSB bit readers | Separate concrete contexts and entry points; refill width and safe tail behavior explicit |
| Match copy | Forward overlap expansion with bounded destination, specialized short offsets and safe wide copies |
| CRC32C | Castagnoli polynomial; hardware CRC instruction where the selected target supports it |
| PNG CRC32 | IEEE polynomial; separate implementation/table or CLMUL reduction; never substitute CRC32C |
| Adler checksum | Bounded chunk accumulation with proven overflow reduction interval |
| Canonical Huffman | Concrete symbol/length types, checked table construction and decode LUTs |
| FFT/FIR/MDCT/DCT | Concrete numeric type, transform size/radices, normalization and alias contract |
| PCM/pixel conversion | Fixed source/destination types, stride and rounding; fuse with consumer where measured useful |

Checked parsing is not a function call for every byte. Inline small, audited cursor operations in a decoder or use a concrete bulk routine. Validate a complete fast-loop block before wide loads, then use a bounded tail path. Never overread a caller buffer merely because another implementation expects padding.

### Compression choices

Use a bounded hash match finder for fast LZ4 compression; store incompressible content as raw bytes when compression would increase size. Decoder output length and input bounds are mandatory. Overlapping matches have forward expansion semantics: copying a short repeated pattern is not ordinary `memcpy` or `memmove`. Extension lengths and match offsets require overflow and history checks. [R93]

Keep the selected native block envelope minimal: stored length, decoded length, actual encoding choice, and integrity information required by the enclosing storage object. Do not add LZ4 frame compatibility, skippable extension mechanisms, or version fields. An LZ4-named block routine must implement its documented block semantics; a changed native encoding needs an honest distinct name and tests. Bounds-safe tails mean historical overread conventions are not required for memory safety or accepted as an excuse for padding every allocation.

DEFLATE uses a bounded match search, canonical Huffman construction, and concrete decode tables. Its bit packing has specific mixed bit-order rules, so sharing the FLAC MSB reader without adaptation would be wrong. For optimal length-limited Huffman lengths, implement package-merge with O(alphabet × maximum length) time and the linear-space construction; fixed small alphabets make workspace predictable. Reject oversubscribed, invalid, or format-prohibited incomplete code sets before decoding. [S27][S40]

Zstandard is the selected general storage/archive codec. Its FSE stage is a concrete ANS state machine; it is not interchangeable with the Opus range decoder or a canonical Huffman reader. Keep their numerical domains, bit directions, normalization, and termination rules in separate concrete kernels. Share checked cursors, histogram mechanics, and overlap-copy operations only when the contracts match. [S28][S51]

### Native Zstandard implementation

Implement Zstandard in first-party FASM with caller-owned input/output/work regions. Use separate concrete encoder, decoder, dictionary-builder, and validated immutable dictionary layouts. The implementation is [lib/compression/zstd.asm](../lib/compression/zstd.asm) (decoder, including RFC 8878 dictionaries), [lib/compression/zstd_encode.asm](../lib/compression/zstd_encode.asm) and the FastCover trainer [lib/compression/zstd_dict.asm](../lib/compression/zstd_dict.asm); no libzstd is linked. The upstream format, manual, reference implementation, and known malformed/edge-case corpus are research and independent test oracles. Zstandard's actual coding rules are adopted deliberately; OS interoperability, MIME handling, old codec versions, and a runtime format-negotiation framework are not requirements. [S51][S52][S53]

The decoder validates the frame boundary and declared size before reserving output, then handles raw, RLE, and compressed blocks. The compressed path builds bounded literal Huffman and sequence FSE tables, decodes sequences, and performs checked literal/match expansion. Match history, repeat offsets, previous entropy tables, and frame termination are explicit context fields. Distinguish the forward table descriptions from backward entropy bitstreams. Four literal streams use separate bounded cursors; no stream may consume bytes belonging to its neighbor. Table reuse is valid only when a prior table or the explicitly supplied dictionary established it. [S51][S52]

Current data movement in `lib/compression/zstd.asm`: Raw literals are borrowed in place from the block input (`S_LITPTR`), and only RLE/Huffman literals are regenerated into context storage. A dictionary-backed frame borrows the prepared dictionary's Huffman/FSE tables and copies only the small mutable state (validity flags, table logs, repeat offsets) into the frame context.

Native storage uses a maximum 64 KiB output/window. The archive and FastCDC backup profile uses independent frames of at most 256 KiB, with blocks no larger than the mechanism's 128 KiB limit. Their entry points carry these fixed bounds. Raw/RLE storage decisions and archive encoding effort are different operations over the same decoder semantics, not runtime dispatch on an element type. No decoder allocates according to an untrusted multi-terabyte window request. [S51]

Select two concrete encoder schedules. The storage schedule uses a bounded hash-chain match finder with a 64 KiB history, u16 positions, lazy lookahead, and hard candidate/comparison budgets. Allocate `2^15` hash entries and `2^16` chain entries. Position 65,535 is the empty sentinel: with a minimum three-byte match, that position cannot start a match in this independent unit. Cap tested candidates per position and debit every compared byte/word from a unit budget; when exhausted, finish valid coding using already selected matches or literals. This makes work O(input bytes + comparison budget), independent of pathological collision chains. The archive schedule uses u32 positions for its 256 KiB history, a deeper bounded match search, and a bounded dynamic-programming parse scored with literal/length/offset costs. It searches a finite candidate graph using an additive cost estimate refined in two bounded passes. Neither schedule claims a globally optimal Zstandard bitstream, whose model and parse costs are interdependent. [S53]

The storage encoder gathers literals and three concrete u16 sequence arrays: literal length, match length, and offset. Every matched sequence fits: without an external dictionary at least one output byte precedes the first match, leaving at most 65,535 bytes for that match; the literal count preceding a match and its backward offset are smaller still. Keep the final literal-only count as u32. The archive encoder uses three u32 fields instead. A block of `n` bytes has at most `floor(n/3)` sequences because each match consumes at least three output bytes. Histogram, normalization, FSE-table construction, length-limited Huffman construction, and reverse stream emission use supplied work areas. If a compressed block is no smaller than its raw block representation, emit the raw block. The storage caller can stop earlier when its page-saving limit cannot be met. A checked bound using raw blocks is `n + 64 + 3*ceil(n/block_limit)` bytes for these bounded independent-frame profiles; it deliberately includes more framing room than the selected fixed header needs.

| Workspace component | Storage profile bound | Ownership and reuse |
|---|---|---|
| Input logical unit | 64 KiB | Borrowed pinned input, not automatically copied into encoder state |
| Match tables | 64 KiB hash + 128 KiB chain | Concrete u16 entries per active encoder; clear/reset at frame boundaries |
| Sequence records | At most 131,070 bytes | `floor(65536/3) * 6`; final literal-only count is separate |
| Literal staging | At most 64 KiB | May alias a dead workspace phase, never live input/history |
| Entropy tables, counts, cursors, alignment | Explicitly capped by a 96 KiB region | Derive subregions and assert every table limit |
| Encoded staging | Bound above, rounded to pages, at most 68 KiB | Caller output; abort the compressed candidate at the storage savings limit |
| Decoder work excluding input/output | At most 96 KiB | Up to 64 KiB literals plus 32 KiB tables/cursors; reject a layout exceeding this cap |

These are native layout limits, not measured libzstd object sizes. The storage encoder categories total less than 640 KiB including the input/output allocations; derive exact offsets from their final declarations. A storage decode needs at most 224 KiB including a 64 KiB compressed input slot, 64 KiB output, and 96 KiB work. Pure decoder work does not retain another 64 KiB history when output already supplies it. Build-time workspace assertions must fail rather than silently enlarging those contracts.

For the archive encoder, use `2^16` u32 hash entries (256 KiB) and `2^18` u32 chain entries (1 MiB). A full 128 KiB block parse has one u32 cost and two u32 predecessor fields per position: approximately 512 KiB and 1 MiB respectively. Once costs are dead, overlay their region with at most `floor(131072/3)*12` sequence bytes while retaining predecessors for backtracking. Input/history, literal staging, entropy work and bounded output bring the declared total below 4 MiB; do not keep both parse-cost and sequence regions live separately. The archive decoder uses at most 416 KiB for output plus literal/table work, excluding separately owned compressed input. These layouts are concrete specializations of shared source algorithms, not per-element width dispatch.

A fixed 8 MiB compression admission budget permits two storage encoders, four storage decoders, and one archive encoder with remaining room for alignment/accounting. Borrow unused capacity for other work only when the runtime can return it before admitting the next compression job. Contexts are allocated on admission and can be pooled under an explicit owner/lock; they are not permanently replicated for every object, stream, or CPU. The archive encoder never runs on the audio deadline context.

Dictionary compression is a normal library operation for batches of small related immutable records. Use a FastCover-style trainer: count hashed d-mers, slide a candidate segment through each sample epoch, select segments covering high remaining frequency, then finalize literal/sequence statistics. Start with `d=8`, 1 KiB segments, a `2^17` frequency domain, an 8 MiB sample cap, and at most 32 KiB of dictionary content. Frequency and segment-count arrays use 512 KiB and 256 KiB respectively; copies used by candidate trials must be counted separately. Fix sample boundaries, checked counter widths and a finite training-pass budget. Measure held-out records from different objects, not overlapping slices of the training samples. This is a native bounded construction derived from the upstream algorithm, not a call into its C implementation. [S106]

Validate dictionary entropy tables and share one prepared read-only dictionary across jobs. The concrete archive/catalog object owns the dictionary and references its exact content identity; retain it until all dependent frames retire. Dictionary-backed encoding uses the archive specialization's u32 history positions, with explicit dictionary/window boundaries. Storage dictionaries are sealed, immutable filesystem objects of at most one unit (`fs_dict_seal` validates them with the codec's dictionary loader; `fs_dict_bind` names the dictionary an object's new units use). An extent names its dictionary object; deleting a dictionary that an object binds or an extent references is refused (an O(objects + extents) scan, so the write path keeps no reference count), and one prepared dictionary is cached by object ID under the filesystem lock. A dictionary unit never depends on a dictionary itself, so reading any extent costs at most one extra unit read on a cache miss, keeping isolated reads and recovery bounded. Training uses an admitted work arena and the ordinary encoder admission budget for evaluation; it never runs on a cache miss. A dictionary's byte identity is not an interface version.

Tests include independent encode/decode comparisons, exact consumed/output counts, every literal/sequence mode, raw/RLE blocks, repeat-offset corner cases, empty blocks, zero sequences, dictionary ownership, truncated reverse streams, corrupted probabilities, invalid offsets, exact window limits, and output-capacity failures. Include upstream errata vectors, including valid cases its encoder historically did not generate; round trips through one encoder cannot find every decoder bug. [S54] Storage tests additionally crash at every payload/mapping/anchor write, corrupt each representation field, cross compression-unit boundaries, shrink/extend partial units, reuse physical addresses under retained snapshots, exhaust every work pool, and verify physical page savings on compressible, random, and already compressed inputs.

### Transform design

For currently needed power-of-two FFT sizes, begin with radix-4 stages plus a radix-2 remainder and vector-friendly data access. For codec-required composite lengths, use concrete mixed-radix 2/3/5 kernels. Derive MDCT/DCT normalization and window overlap from their exact reconstruction requirements. A lower operation count is not automatically faster when it increases shuffles, loads, or dependency chains.

Use host/build-time experiments to select a kernel schedule for each supported concrete size and ISA. Emit twiddles/window coefficients once in the numeric module or shared immutable asset. There is no runtime planning pause in playback, no duplicated coefficient bank per app, and no permanent general planner/solver registry. FFTW research motivates measured composition and locality; the native design fixes its plans during construction of the image. [S25]

Test transforms against a high-precision direct reference on small sizes, plus round-trip, impulse, sinusoid, symmetry, normalization, and error-growth properties at larger sizes. Integer codec transforms require exact results where their reconstruction requires them. Float kernels have explicit absolute/relative error limits and handling of NaN/Inf/denormals. Benchmark hot/cold tables and cache interference with rendering/audio together.

## Web content coding and streaming compression

Brotli and gzip are complete native encoder/decoder capabilities for web bodies and explicit encoded assets. The HTTP tokens are `br` and `gzip`; `.gz` is a filename convention for a gzip container, not a third algorithm. The web boundary deliberately implements the selected external byte formats and HTTP semantics. Native storage still uses its own Zstandard extent contract, and native application records remain concrete assembly layouts. There is no codec plugin registry or wrapper that forwards work to a foreign implementation. [S112][S113][S115]

The pre-overhaul baseline had raw DEFLATE inside `lib/media/codec_png.asm`, a zlib envelope in the PNG path, and a fixed HTTP response in `drivers/net.asm`; PNG now calls `deflate_*`/`zlib_*` from `lib/compression` and HTTP responses are built by `http_serve` in `system/web_server.asm`. That PNG-local encoder used shared `enc_head`/`enc_prev` storage and emitted only stored or fixed-Huffman blocks; it is deleted. The `apps/app.asm` browser enumerates filesystem objects; it is not a web browser. Replace these ownership boundaries coherently: PNG, gzip and HTTP consumers call the same pure DEFLATE implementation, while the network runtime owns framing and request lifetime.

Current segmented input: raw DEFLATE, zlib and gzip decoders accept a span iterator (`zlib_decompress_spans`, `gzip_decompress_spans`), and Brotli reads through one bit reader over a span iterator (`brotli_decode_spans`; `brotli_decode` is its single-span case). PNG decodes an IDAT chunk run in place through `DEFLATE_SPANS` instead of concatenating the chunks. These remain one-shot calls over complete input; the resumable contract below is still a target.

### Resumable coding contract

Give raw DEFLATE, zlib, gzip, Brotli and Zstandard their own concrete contexts and direct entry points. They share checked spans, matching-copy kernels, checksum cores and source-specialized Huffman construction where semantics agree. Each coding step receives an input span, output span, context, explicit end-of-input indication and work allowance. It returns consumed bytes, produced bytes and one precise state: needs input, needs output, yielded for work, complete, malformed input, integrity failure or capacity/limit failure. These are proposed native semantics; existing one-shot functions do not already implement them.

The context retains partial headers, the bit accumulator, pending match length/distance, checksum state and wrapper phase. Every step either consumes/produces data, advances a finite internal phase, or returns a precise wait/yield reason. Empty spans cannot create an internal busy loop. Releasing an input span after its consumed count is returned is safe: retained history is owned explicitly, and unconsumed bytes remain with the caller. A decoder never calls a socket, storage routine, application callback or allocator. The runtime directly resumes it after acquiring the requested span or admitted memory.

Keep separate checked u64 totals for coded bytes, decoded bytes and cumulative work. Output credits belong to the receiving document, parser or transaction; a short network packet does not authorize unlimited expansion. Use absolute output and work limits with resumable service slices. Expansion ratio is useful telemetry, but a high ratio alone is not proof of corrupt data. Valid input that exceeds a policy limit returns a limit result, distinct from an invalid stream. A wide load needs sufficient readable bytes; bounded tails never rely on another library's padding convention. [S123]

Once a match starts, a destination-full result can occur in its middle. Resume with the same forward expansion semantics, including short repeating distances and ring wrap. A generic overlapping move is insufficient. The 32 KiB DEFLATE history and the admitted Brotli history remain available even when the application has consumed earlier output. Output can also supply history only when its lifetime and contiguous/ring representation actually satisfy that contract; copying into a retained history ring is counted when necessary.

### Raw DEFLATE zlib and gzip

Separate three real representations: raw RFC 1951 blocks; the zlib header, optional dictionary identity and Adler-32 wrapper; and gzip headers, members and trailers. PNG consumes a zlib stream, and gzip consumes raw DEFLATE internally. HTTP `deflate` denotes the zlib representation, not raw DEFLATE. The normal web offer is `br, gzip`; do not guess a raw stream after an invalid wrapper or silently advertise another coding because its inner algorithm exists. [S27][S114][S115]

The raw decoder supports stored, fixed and dynamic blocks. Retain a 32 KiB history and checked canonical trees. Handle each format's permitted incomplete/single-symbol case explicitly; Brotli and DEFLATE do not have identical tree-validity rules. End-of-block processing returns the exact byte/bit boundary to the wrapper, including bytes already fetched into the accumulator. A prefetch cannot discard the gzip trailer or consume the next HTTP message. [S27]

Current raw decoder (`lib/compression/deflate.asm`): libdeflate-style table decoding [S206]. Canonical codes become u32 lookup tables in a caller-owned `DEFLATE_DECODE_WORKSPACE` (11,840 bytes, `deflate.inc`): 11 main bits for literal/length, 8 for offsets and 7 for the precode. Subtables are bounded by zlib's `enough` values (2342/402/128). One lookup returns the symbol, the codeword length and the extra-bit count. While the current span has 8 bytes and the output has 288, a fast loop does one branchless 8-byte refill per token. That refill tops the 64-bit buffer up to 56–63 bits, which covers a length and an offset with all their extra bits. The loop decodes two literals per refill and copies matches in 16- or 8-byte words, with a broadcast for offset 1. Elsewhere the decoder works byte by byte with exact bounds: it pulls a byte only while the found codeword is longer than the bits buffered (zlib's slow path). On exit the fast loop returns its unconsumed whole bytes to the span, so the wrapper still receives the exact byte boundary. The tree rules are unchanged. `inflate-test` checks the decoder against zlib on streams, span splits, truncations, short outputs and 6000 corrupted streams. Measured on the host (`perf stat` user cycles, one decode of zlib level-6 raw streams): 11 MB of assembly source went from 25.6 to 4.7 cycles/byte, and 11 MB of object files from 37.9 to 6.2 cycles/byte. That is 5.5× and 6.1× over the previous per-bit canonical decoder.

Chunked streams and parallel PNG/gzip (current): `deflate_encode_part` encodes one pigz-style chunk [S211]. Each chunk is 128 KiB primed with the 32 KiB before it, as zlib's `deflateSetDictionary` does, and every non-last chunk ends with a sync flush (an empty stored block). `deflate_chunk_at` fixes the chunk geometry from the input alone, so `gzip_compress` (chunks in order, in place) and the `gzip_compress_plan/part/merge` operation (chunks into private slots, CRC-32s joined by `crc32_combine`, zlib's GF(2) `multmodp`/`x2nmodp`) emit the same bytes. The encoder's choice among dynamic, fixed and stored does not depend on the destination capacity whenever the chosen form fits. PNG cuts the filtered image into segments of whole rows (about `PNG_SEGMENT_BYTES` = 512 KiB). Chunks are not primed across a segment start, and each segment's first row is filtered None or Sub. The ancillary chunk `piDX` lists each segment's zlib-stream offset; it is named private and not-safe-to-copy under the PNG chunk-naming rules, and its layout is in `codec_png.inc`. A segment therefore inflates (`deflate_decode_segment`, which accepts only a byte-aligned non-final block end at the end of its input), unfilters and converts with no other segment, and the per-segment Adler-32s join with `adler32_combine`. The decoder rejects with `CODEC_EFORMAT` an index whose count, rows, offsets or segment ends do not describe the stream. `png_encode_plan/part/merge` (filter bands, then chunks) and `png_decode_plan/part/merge` (segments) follow `lib/base/parts.inc`. `png_encode`/`png_decode` are their serial drivers with identical output. `display_capture_png_cursor` runs the encode through `parts_run`. Image-cache decodes run inside an executor node, which cannot park in `parts_run`, so they use the serial driver. `png-parallel-test` checks that libpng decodes the output, byte equality between serial, permuted and 1–8-thread schedules, and the corrupted-index cases. Host measurement (synthetic 1920×1080 RGBA screen, loaded host): encode 508 ms with 1 part, 114 ms with 8 and 87 ms with 16; decode 21.5, 5.5 and 4.5 ms; 202 KB output against libpng's default 147 KB.

For gzip, validate the method, reserved flags, bounded optional fields and header checksum when present. Extra data and names/comments can be streamed past without allocating their declared length. Do not turn an embedded name into a destination pathname. Check each member's IEEE CRC-32 and its decoded length modulo 2^32; the `ISIZE` trailer is neither a trusted allocation size nor a limit of 4 GiB on a stream. Reset history and checksums between concatenated members, concatenate their decoded output, and require the entire framed body to end at a valid member boundary. A first valid member followed by a truncated second member is failure. [S113]

The wrapper can return a member boundary while awaiting the next bytes. It reports whole-stream completion only when the enclosing input boundary establishes that no additional member remains. Count empty members and optional-header bytes against work/input limits. Reject unexplained trailing bytes in a gzip body; an outer archive parser can separately own bytes outside that body's declared span. A streamed consumer may hold provisional decoded data, but durable publication requires all trailer and enclosing-message checks. CRC failure after megabytes of output must invalidate the provisional result.

Share gzip's CRC-32 with PNG's IEEE checksum implementation through incremental initialization/update/finalization semantics. Keep CRC32C separate: the x86 CRC32 instruction computes the Castagnoli polynomial, not the gzip polynomial. Likewise, zlib's Adler-32 is a separate checksum. A checksum verifies accidental corruption; HTTPS authentication and application completion remain separate gates.

The ordinary gzip encoder uses 32 KiB input blocks, a rolling 32 KiB match window, bounded hash-chain/lazy search, and exact bit-cost comparison of stored, fixed-Huffman and dynamic-Huffman output. Dynamic trees use the selected length-limited package-merge construction and include tree-description overhead in the decision. Emit one deterministic member, omit unnecessary names/comments, use a fixed timestamp policy, and finish its trailer only after the input-end operation. A network write boundary does not force a flush or a new member.

For immutable web assets, implement a separate high-effort parse using bounded shortest-path candidates and iterative histogram cost refinement derived from Zopfli. Limit candidate comparisons and refinement passes, retain the best completely encoded candidate, and distinguish best-under-that-search from a globally minimum bitstream. Precompression runs in a worker and publishes an immutable variant after independent decoding; it never runs in a response deadline or under a global network lock. The native implementation shares matching, Huffman and emission code with the ordinary schedule. [S122]

An initial ordinary encoder layout uses 128 KiB of u32 hash heads, 128 KiB of u32 chain entries, 64 KiB for history plus current input, at most 65,532 bytes for three u16 sequence arrays, 32 KiB for trees/counts and 36 KiB of output staging. These sum to less than 452 KiB before small context/alignment costs; enforce a 512 KiB total ceiling. Sliding positions use checked renormalization before their u32 representation wraps. Long stream length remains u64. The decoder ceiling is 128 KiB including history, bounded tables, wrapper state and modest I/O spans.

The high-effort gzip schedule admits 128 KiB parse blocks while retaining DEFLATE's 32 KiB history limit. One u32 cost and two u32 predecessor fields per position use about 1.5 MiB; after scoring, overlay dead costs with the at-most-512 KiB u32 sequence records. Match tables, history/input, literals, entropy work and bounded output keep this specialization below a 4 MiB ceiling. Enumerate bounded match candidates during each pass rather than retaining an input-position-by-match-length matrix. Share the source mechanics of bounded parse/backtracking with other concrete compressors only after their edge and cost semantics are specialized.

### Native Brotli decode and memory

Implement the RFC 7932 stream, including compressed/uncompressed and metadata meta-blocks, literal context modes, block switching, context-map run coding and inverse move-to-front, insert/copy commands, recent-distance state, and static dictionary transformations. Validate the exact final padding and input boundary. Standard `br` uses a backward window of `2^WBITS-16`, with `WBITS` from 10 through 24. The implementation accepts that whole range; nonstandard large-window encodings and unrelated external-dictionary extensions are not silently enabled. [S112][S118]

The published static dictionary has 122,784 content bytes. Emit it, the defined transformations and literal-context lookup tables once as immutable data. The encoder's prepared dictionary search index also has one immutable owner. Dictionary transformations follow Brotli's specified byte operations; substituting ordinary Unicode case folding changes the codec. Dictionary references beyond the available backward history are decoded through the dictionary rule, not rejected as ordinary out-of-range copies. Check word index, transformation index and resulting length before writing. [S120]

Current error classes ([lib/compression/brotli_decode.asm](../lib/compression/brotli_decode.asm)): the one-shot decoder reports the first failure in stream order. Output that does not fit the destination is overflow for literals, backward copies, dictionary words and uncompressed meta-blocks alike (the transform returns the word's length and writes it only when it fits, so a word that does not fit is told apart from an invalid reference). An insert, copy or dictionary word that would pass MLEN (RFC 7932 section 9.3), and a dictionary reference with an invalid length or transform, is malformed whatever the capacity. Input that ends early is truncation: the bit reader enters a terminal exhausted state when a read runs out, so a failing prefix-code, block-switch or context-map reader is classified by that state rather than reported as a format error. `http_body_decode` maps overflow to `HTTP_EOVERFLOW` and malformed or truncated streams to `HTTP_EMALFORMED`.

Use a 9-bit first-level table with bounded canonical decoding for longer codes, rather than a potentially enormous flat table for every tree. Long-code work is bounded by the format's maximum code length. Degenerate one-symbol trees have their explicitly required representation. Tables are constructed into unpublished work and become live only after their complete validation. The bound below is for this native layout, not an estimate of Google's decoder structures. [S119]

| Native decoder component | Worst admitted storage | Derivation |
|---|---:|---|
| Backward history ring | 16 MiB | Allocate `2^WBITS`; enforce the smaller legal distance separately |
| Primary lookup tables | 1,572,864 bytes | At most 256 trees in each of literal, command and distance groups; `3*256*512*4` |
| Canonical symbol lists | 757,760 bytes | u16 entries for `256*(256+704+520)` symbols in the standard format |
| Per-tree canonical arrays and headers | 122,880 bytes | A 128-byte count/first-code/offset region and 32-byte header for each of 768 trees |
| Literal and distance context maps | 17,408 bytes | `64*256 + 4*256` byte entries |
| Remaining header trees, state, build scratch and alignment | Within a 3 MiB total table/state region | The preceding non-history rows occupy 2,470,912 bytes; assert the remaining subregions |
| Input and output service spans | 256 KiB ceiling | Count retained capacity, even when spans come from another pool |
| Total per maximum-window decoder | 20 MiB ceiling | History plus table/state and I/O allocations, with explicit room for alignment |

Construct only the trees actually declared. Reserve the maximum admitted ring capacity before accepting the stream, then commit its pages as history grows when that saves residency. A valid back-reference is limited by both produced history and the declared window. Meta-block length does not require a meta-block-sized decoded buffer; output flows through the bounded destination. Metadata is skipped incrementally after validation. Malicious repetition of empty blocks or expensive table descriptions consumes the work allowance even when it produces no output.

Dictionary tables, decode trees and output lifetime are distinct. Shared immutable dictionary bytes cannot be overwritten as scratch. A decoded object may continue to use its output after the decoder retires, so its content ownership transfers or copies explicitly. Release window memory promptly when the final coding state, I/O pins and consumers permit it.

### Brotli encoding schedules

The ordinary response encoder uses a 1 MiB history, bounded hash-chain/lazy matching, the static dictionary match index and concrete context histograms. Evaluate raw versus compressed meta-blocks by their complete emitted size. Bound dictionary candidates, match comparisons and histogram clustering work. Streaming state crosses input slices; flushing means making pending bytes observable under a declared latency policy, not forgetting the dictionary or beginning an unrelated stream.

Precompressed immutable assets use a 4 MiB history, bounded binary-tree matching and a shortest-path parse with a fixed number of histogram/cost refinements. Brotli's context distributions and recent-distance state make a single path cost per byte an approximation to the complete coding problem; record the chosen retained states and do not claim global optimality. The upstream high-quality implementation supplies independently testable mechanisms, not code to link or a runtime quality-level API. Select fixed native schedules from measured CPU, size, latency and memory results. [S121]

The ordinary encoder has a 16 MiB ceiling. Its initial layout accounts for 1 MiB history, 512 KiB hash heads, 4 MiB chain entries, up to 1 MiB of bounded command records, 3 MiB entropy work, up to 1 MiB histogram/clustering work and the input/output spans. The remaining capacity covers declared dictionary-search and context state. The high-effort layout has a 48 MiB ceiling: 4 MiB history, 32 MiB for two u32 binary-tree links per history position, 1 MiB hash heads, at most 2 MiB parse/command regions, 3 MiB entropy work, 1 MiB histogram work and bounded I/O. Derive all offsets and phase overlays in the native headers; assert rather than silently exceed these limits. These are design caps to validate, not measured upstream allocations.

A prepared web variant owns the exact source identity, coding and encoder-policy identity. Publish only a complete stream verified against the source. The mutable request owns neither a copied dictionary nor a permanent compressor for every connection. Encoding workers run outside interrupt, audio and display service paths.

### HTTP body ownership negotiation and caching

The web runtime separates HTTP framing from representation decoding. A first-party incremental HTTP/1.1 framer owns start lines, fields, declared lengths, chunk syntax/trailers and end-of-message; it returns body spans to the coding operation. No-body responses are processed before creating a decoder. Reject ambiguous framing and check numeric lengths before reserving buffers. The former fixed `drivers/net.asm` response is replaced by this concrete request/response owner; a packet or TCP EOF is not automatically a complete coded representation. Content coding remains independent of the transport's framing. [S116]

Current implementation: `lib/web/http_body.asm` (`http_body_decode`) is the single owner of response content decoding. An identity body is returned as a borrowed span of the input; chunked gzip/Brotli bodies are decoded straight from the chunk data spans through a chunk iterator. The server side (`system/web_server.asm`) encodes each static body once as gzip and Brotli at `web_server_init` into a life-of-system arena. `http_response_header_build` formats the header straight into a TCP send-ring span, and the stored body bytes follow, so no request runs an encoder. A request is parsed in place in the receive ring and staged only when it straddles the ring wrap. The resumable streaming decoder, output credits and response cache described in this section remain targets.

Parse coding tokens case-insensitively and quality values as checked fixed decimal values. Emit `Accept-Encoding: br, gzip` for normal fetches. For generated responses, choose one available representation according to the request's accepted codings and quality/identity rules; lack of an acceptable representation is an explicit HTTP outcome. `Content-Encoding` lists application order, so decode a stacked coding list in reverse order. The implementation admits a concrete chain only after all its buffers and decoders fit the budget; an excessive depth receives a resource-limit result. No byte sniffing replaces the declared coding. [S115]

Maintain coded and decoded lengths separately. HTTP Content-Length describes coded content bytes, while the destination's output budget applies to decoded bytes. Transfer chunk boundaries have no compression significance. A middle-byte range of a gzip/Brotli representation generally lacks its decoding history; range-oriented tools request an identity representation or an explicitly indexed native object. Never reinterpret coded byte offsets as decoded byte offsets. Serving a `.gz` object as encoded file data does not itself imply an additional `Content-Encoding: gzip` layer.

The response cache stores complete representations with source/validator identity, coding and the request dimensions required by Vary. A decoded cache entry also records the exact coded source it came from. ETags and byte ranges cannot be copied unchanged between representations whose bytes differ. Retain only the useful coded or decoded residency under the common cache ownership rules; precompressed stored assets can be streamed from disk. Their bytes use the same explicit already-encoded storage path as archive blobs, avoiding redundant transparent Zstandard compression. [S117]

For HTTPS, the web runtime owns TLS 1.3 state, trust anchors, clock validation and service identity; coding kernels receive authenticated body spans. The native paired Noise construction is not a substitute for HTTPS. Convert the existing blocking transport callbacks into resumable protocol state that returns required reads/writes to runtime composition. The selected profile uses X25519 exchange, the already selected ChaCha20-Poly1305/AES-GCM record kernels, and shared Ed25519/P-256/RSA verification under explicit bounds. Unsupported algorithms fail closed. Match the requested service against the permitted subject alternative identities; do not preserve common-name fallback simply because it exists in the source. This is the HTTPS transport requirement of native web tools, not a claim that the current TLS self-test proves integrated web operation. [R29][S143]

Certificate validation checks the whole admitted chain: signatures, validity time, authority/basic constraints, path length, key usage, applicable extended usage, name constraints and unrecognized critical extensions. Trust anchors are explicitly provisioned immutable input; an untrusted peer cannot add one. Bound DER lengths, chain depth and path-building work before allocation, and distinguish an unsupported profile from a failed identity. A successful leaf signature alone is not a trusted HTTPS peer. Adversarial chain and service-identity vectors accompany the existing primitive vectors. [S146][S147]

A request owns its decoder chain, output credits, connection/body identity and cancellation state. Stop upstream reads when the output high-water mark is reached, release consumed receive buffers, and resume below the low-water mark. Never retain every network receive descriptor while waiting for an application consumer. A failed final checksum, truncated member or HTTP body invalidates the provisional result; downloads publish through a private storage transaction only after complete validation. State is reset between response bodies and origins. Avoid compressing a mixture of secret and attacker-controlled output when its coded length is observable; the response owner chooses an identity representation for that concrete case.

### Combined web admission and tests

Use a 64 MiB web coding account, separate from the 8 MiB storage/archive compression account and its reserved read-progress path. For example, two maximum Brotli decoders, one ordinary Brotli encoder and four ordinary gzip encoders require at most `2*20 + 16 + 4*0.5 = 58 MiB`, leaving 6 MiB for additional body staging and accounting. A 48 MiB precompression job waits until the actual remaining admitted live set permits it. A job cannot borrow and later revoke another decoder's history. Every retained byte is charged once; an I/O span charged inside the codec ceiling is not charged a second time merely because a network request pins it.

Independent tests must cover every Brotli window, context mode, tree/block switch, static dictionary transformation, malformed tree and final padding case; gzip stored/fixed/dynamic blocks, optional headers, header CRC, concatenated/empty members, all trailer failures, and streamed totals above 4 GiB. Compare exact outputs and consumed boundaries with independent Brotli, zlib and Zopfli test oracles. Split input and output at every boundary in small corpora, including one-byte spans and a pause in a match, tree description, checksum or next-member header. Test cancellation and two independent contexts concurrently.

HTTP tests include coded Content-Length, chunk boundaries inside compressed headers, no-body responses carrying representation metadata, quality exclusions, coding order, Vary variants, partial ranges, late integrity failure and output-budget exhaustion. Benchmarks include small HTML/CSS/JSON/text assets, large structured data, random/already compressed input, construction peak, bytes copied, first-output latency, cycles per coded/decoded byte, compressed size, p99 service latency and mixed audio/render/storage interference. Neither a compression ratio nor a codec round trip alone is an end-to-end acceptance result.

## Input and interaction

### Device discovery and report assembly

Implement input as a complete path from device reports to native operations. A keyboard interrupt by itself is not text input; an absolute coordinate by itself is not a click target.

For each virtio input device, read its identity, supported event-type/code bitmaps, properties and relevant absolute-axis information using the configuration selector. Validate the returned length for every query. Allocate state from the accepted capabilities, not from a string comparison against a marketing name. Keyboard, mouse, tablet and multitouch share the wire decoder while retaining their different semantics. [Virtio input definitions][R68]

The wire event is eight bytes: 16-bit type, 16-bit code and 32-bit value. Interpret signed values where the event requires them. Keep wire bytes distinct from the guest timestamp and device pointer added during ingestion. The wire event has no timestamp field; a guest receive timestamp must not be described as the physical time at which the user moved.

Use queue 0 for device-to-guest events and queue 1 for guest-to-device status. Post event buffers before enabling the device. Submit keyboard LEDs or other output status only when advertised; retain those output buffers until used. Changes to multiple LEDs can be coalesced to the latest desired state instead of issuing a transaction for every redraw. [QEMU input model][R69], [QEMU HID capabilities][R70]

Accumulate axis/button/key changes into a per-device pending report and commit them at the synchronization boundary. This prevents a diagonal pointer movement from appearing as two unrelated UI actions and gives touch contacts a consistent frame. Recognize key release, press and repeat as different event values. Ignore unsupported codes safely while still consuming their report framing. [Input event semantics][R71]

The application-facing representation is small native state plus the transitions that cannot be coalesced. It need not retain a second heap object for every eight-byte device event. Event intake does not invoke arbitrary application code while holding the virtqueue lock.

### Capacity and loss behavior

The inspected QEMU input model creates 64-entry event and status queues. Use all 64 event slots with stable eight-byte buffers: 512 bytes of event payload plus ring and bookkeeping storage per device. Verify the device-reported capacity instead of programming a larger invented queue. Determine the maximum report size of the configured device and reserve enough posted buffers for several complete reports. Repost consumed buffers before running text layout or rendering.

QEMU's inspected input implementation collects a report and discards it if enough event buffers cannot be obtained for the complete report. Do not assume a partial report or an explicit loss notification will always arrive. The virtio configuration interface reports capabilities, not a universal query for every currently held key. Copying Linux's evdev ioctl recovery recipe into this guest would invent an unavailable interface. [QEMU report delivery][R69]

Keep driver intake prompt and independent of UI latency. Record low-water marks for posted buffers and overflows in the native transition ring. Coalesce motion and wheel accumulation only between ordering barriers such as button/key transitions, focus changes and capture changes. Never coalesce across a press/release boundary or silently discard a release to preserve a motion sample.

Current intake (`drivers/input.asm`, `system/work_dispatch.asm`): each event queue is a ring-owner queue whose slot i is descriptor i, naming the fixed 8-byte event i of the device's event page, with no per-event request record. The queue interrupts and the COM1 receive interrupt (`serial_rx_irq` filling `serial_rx_ring` in `platform/console.asm`) only complete the input owner task's `WAIT`. `input_task` runs `input_poll`, which takes used slots with `virtio_ring_take`, handles each event in place, republishes the batch with `virtio_ring_republish`, moves serial bytes into the character ring and wakes `ui_task`. After an ordered pointer-button edge it takes no more input until `ui_task` has consumed the edge (`input_edge_hold`). Network and lifecycle work run on their own BSP tasks, so a long transfer does not block keyboard intake. While a network shell command is pending, `app_poll` buffers and echoes typed keys as type-ahead and replays them into the line editor when the command finishes. A low-water/overflow counter in a native transition ring is still a target.

On a detected loss, device reset or explicit input reset, cancel affected drags, composition and repeat, release guest-held state, discard incomplete reports, and resume from a clean boundary. Provide a reachable native “release input” action for recovery from host-side losses that are not observable in the virtio stream. Do not claim guaranteed lossless input under arbitrary host flooding; the accepted workload has a measured report-rate and service-delay bound.

### Keyboard state and text composition

Maintain a held-key bitmap per keyboard and a small aggregate modifier/lock state for the interactive workspace. Two keyboards pressing the same modifier must not cause one keyboard's release to release the other's key. A bounded per-key count or recomputation across the small keyboard list solves this without device-specific UI services. Character translation returns the layout's printable byte; it does not synthesize legacy control codes for Ctrl+letter. Consumers of shortcuts must test `input_modifiers()` together with the letter, as the shell and editor do. Navigation keys (arrows, Home, End) carry `INPUT_KEY_SHIFT` and `INPUT_KEY_CTRL` when pushed, so Ctrl+Home and a shifted selection survive a press and release drained in one batch. `input_modifiers` returns bit 0 Shift, bit 1 Ctrl, bit 2 Alt, bit 3 Caps Lock and bit 4 Super (left/right Meta, evdev 125/126); Meta keys push no character, and a character pushed while Super is held carries `INPUT_KEY_SUPER` (0x800), as Ctrl carries `INPUT_KEY_CTRL` (0x200). Verified: the editor's advertised ^S/^Q/^Z previously checked raw codes 19/17/26 and ignored real Ctrl+S/Q/Z.
Implemented with a bounded set of keyboard records, one held-key bitmap per record, and aggregate modifier/shift queries. Releasing a key on one keyboard clears only that keyboard's bit, so another keyboard can keep the modifier held. Device records and per-device state are owned by the drain path; readers only see aggregate snapshots.

The keyboard path is:

```text
validated key transition
    -> physical held/modifier state
    -> native shortcut decision
    -> selected layout/dead-key/composition state
    -> committed UTF-8 insertion or an editing operation
```

Layout tables map physical key codes and modifier combinations to text or composition actions. Shift, AltGr-style levels, lock state and compose sequences are data-driven. Persist the selected layout as ordinary settings. There is no requirement to reproduce an existing OS's keyboard-map binary format.

Keep the active preedit string separate from committed document bytes. A composition can replace or cancel its preedit region without producing several undo entries or autosaving incomplete text. Commit inserts the final text as one edit. The candidate selector is an ordinary native view tied directly to that composition record. Support input methods through first-party code operating on this record, not an IPC daemon or a foreign input-method ABI.

Use one repeat policy. The guest owns repeat timing for repeatable actions and suppresses duplicate host-repeat effects when deriving that stream. A new press arms a monotonic timer; release, cancellation or target loss disarms it. Never repeat lock toggles, an arbitrary shortcut, or a composition commit merely because a held key generated value 2. Native focus changes cancel target-specific repeat/composition while preserving accurately observed physical held state.

Shortcut interpretation must specify whether an action is associated with a physical key or the layout's semantic character. Editor commands, international layouts and games can have different needs; those are concrete call-site rules, not reasons for a universal configurable dispatch framework. User-remappable shortcuts update a compact ordered table of actual native operations.

### Pointer coordinates scrolling and capture

For an absolute axis with minimum a and maximum b, map to a display interval using a checked wide intermediate proportional to `(value - a) / (b - a)`. Reject a degenerate range, clamp out-of-range samples and use the active scanout's actual dimensions. Apply the inverse of the display/layout transform before hit testing. Coordinate space must be explicit: device units, physical pixels and native layout units are not interchangeable.

Relative motion updates the current pointer position. Apply acceleration only to relative pointing and only from a specified bounded function; applying it to an absolute tablet destroys correspondence with the host pointer. Preserve fractional motion/scroll residuals in fixed-point accumulators so slow movement is not rounded away.

Wheel input accumulates in the units actually advertised. Distinguish discrete steps from high-resolution data; convert to the native scroll amount once. Scroll chaining has a clear owner: consume what the target can scroll, then optionally pass the remainder to its containing view by a direct call. Never send the same delta twice because both child and parent inspected a global counter.

Hit testing starts with topmost visible windows and tests their clipped controls in reverse drawing order. For W windows and C relevant controls, a bounded O(W + C) scan is an appropriate starting representation. Store bounds with the existing view records. Add a spatial index only when a measured large scene benefits; layout and rendering must not maintain inconsistent duplicate geometry.

A pointer press may establish capture in one specific view/control. Subsequent movement and release go to that owner even when the pointer leaves its bounds. A drag records its original data, threshold and current target. Commit or cancel is explicit. Destroying the captured control, closing its document, changing display geometry or resetting the input device must resolve capture before freeing pointers.
On drag completion, publish the view's new geometry with a full display damage pass. Per-rect damage during movement is an optimization; a release must not leave the old position drawn and the new position blank when frame damage and buffer-age damage interact.

Use guest monotonic time and a distance threshold for double-click classification. A recognized double click is an interpretation of real transitions; it must not erase the individual button state required to finish a drag. Pointer hover, keyboard focus and active capture are separate small fields, not interchangeable global notions of “active.”

### Touch pen and gestures

The installed QEMU exposes a virtio multitouch device, so touch behavior can be developed and tested without USB or physical hardware. Discover the slot range and allocate a bounded contact array. A slot has a tracking identity, active state, position and only the additional advertised attributes. Tracking-ID replacement ends the old contact before starting the new one. Synchronization commits all updates as one contact frame. [Multitouch slot protocol][R72]

Gesture recognition operates on that contact array: movement threshold for drag, centroid translation for pan, distance ratio for scale, and relative angle for rotation. Define ownership and cancellation when contact count changes. Two contacts beginning on different controls do not automatically authorize one control to mutate the other's document. Touch-to-pointer emulation, where useful, is a single deliberate path so one touch does not trigger both an emulated click and an independent native activation.

Pen pressure, tool identity, tilt and hover are supported only when the configured virtual device supplies them. Do not synthesize precision that is absent from the source. Keep contact algorithms O(number of active contacts) per frame and cap both contact count and outstanding history. Velocity estimation can retain a short fixed window, not an unbounded sample list.

### One semantic operation
Separate device reports, physical input state, interaction interpretation, and application actions. The input driver publishes validated transitions; the interaction runtime updates held keys, modifiers, pointer contacts, and focus. It returns a concrete action record to the workspace caller. Workspace/application composition then directly calls the responsible application/document operation. Pointer, keyboard, accessibility, command search, and automation reach that same operation through their caller. The shared interaction module never imports application code, includes an application's private layout, or calls upward through a registered handler. Returning a record does not require allocation, serialization, or an extra queue.

Represent actions as a finite set of concrete records or a small tagged union whose payloads are known in the image: insert text, move caret, set selection, activate control, start playback, commit save, move an object. The tag is actual operation identity, not runtime genericity over element types. Do not add reflection, serialized action schemas, command-string parsing, or plugin registration to ordinary UI actions.

An action checks target lifetime, current applicability, and ownership once at its semantic boundary. It returns a concrete result and invalidated region/state. UI enabled/disabled state derives from the same applicability rule. Undoable actions join the relevant document transaction; an accessibility activation cannot bypass validation or produce a different edit from a pointer click.

### Focus, text composition, and data transfer
Focus traversal uses the actual visible/enabled control order. A modal interaction restricts that traversal to a concrete scope. Layout and semantic control records share identity and geometry; there is no separately serialized accessibility tree. Control labels borrow immutable owned text or retain a document root, so closing a source cannot leave dangling semantic-label pointers.

Composition has a caller-owned preedit string, replacement range, candidate selection, and focus target. Preedit does not enter durable document content or undo until committed. Commit is one ordinary text edit; cancellation discards only the preedit. A first-party input method uses these records directly. Dictionary lookup and completion can reuse concrete ART and compact static lookup tables without becoming an external input-method service.

Clipboard and drag payloads are concrete text-range, image, media-range, or persistent-object references with pins and byte budgets. Copying a large image need not duplicate its pixels immediately. Paste validates semantics and performs a normal destination transaction. A move removes the source only after destination acceptance/publication. Drag previews do not mutate persistent ownership.

For ordinary UI hit testing, traverse the small control array in visual order. For a large canvas, build the packed STR R-tree specified in the geometry catalog, with a small changed-object overlay and background rebuilds. A point query still verifies exact shape and z-order; worst-case overlapping geometry can visit O(n) nodes. Node capacities and rebuild thresholds are measured against actual 2D pointer and rectangle queries. [S72]

### Commands and automation
Command search uses the same action descriptions and prefix index. Macro recording stores concrete semantic actions and immutable payloads. Keyboard navigation, visible focus, contrast, reduced motion, and semantic activation operate on the controls already used by pointer input. Deterministic action replay tests applications without synthesizing low-level device packets for every assertion. Store action targets as owned identities with preconditions, so replay reports a disappeared target instead of following a stale pointer.

### Dictionary composition contacts and semantic controls
First-party composition uses a compiled immutable dictionary FST, a concrete ART for user additions, and a weighted DAG whose states include both input position and the language-model context needed to price the next word. The fixed cost domain is a checked integer language cost; there is no runtime semiring. Dynamic programming keeps the best sixteen candidate paths per state with deterministic ties. Work is O(edges*candidates*log candidates) for the selected bounded candidate merge, and backpointers are shared across candidates instead of copying complete strings. Limit one active preedit to 256 Unicode scalars and a 4 MiB admitted candidate arena; slice graph expansion by a transition budget and retain continuation state. Arena exhaustion returns an explicit incomplete/capacity result while preserving preedit; it cannot silently claim an exact candidate ranking. Committing a longer phrase completes an ordinary edit and starts another composition segment; bytes are not silently dropped. Weighted-transducer research supplies the representation and path-search basis, without importing a speech engine. [S88]

Dictionary bytes and tables are shared read-only. Each focus session owns preedit, candidate heap, backpointers and insertion anchors; a focus change cancels or commits according to the explicit action, then releases those records. Dictionary rebuilds occur under a publish lock with old readers pinned. Test ambiguous segmentation, long prefixes, user dictionary edits, malformed UTF-8, normalization-to-source mapping, memory exhaustion and cancellation during candidate generation.

Touch/pen input keeps a fixed contact array and a short timestamped history per contact. Classify tap, hold, drag and multi-contact translation/rotation from concrete distance/time tests and bounded least-squares velocity fitting. Coordinate transforms happen once at ingress to the view. Pressure/tilt are explicit pen fields, not packed into pointer button bits. Gesture recognition proposes an ordinary action; workspace composition applies its ownership/applicability rule. Device loss, contact-ID reuse, focus loss and queue overflow cancel capture and reset uncertain state. No gesture in this scope adds zoom.

#### Implemented contact and gesture state

`lib/input/mt_contact.asm` owns the pure state machine; `drivers/input.asm` owns the discovered device, virtqueue and monotonic timestamp. The library has no writable storage and allocates nothing. A caller supplies one `mt_state` block (920 bytes) whose layout is fixed in `mt_contact.inc`:

- Configuration: absolute slot minimum/maximum, X/Y ranges and the advertised tracking-id range. Slots map to a 16-entry contact array by `slot - slot_min`; slots outside the accepted range are rejected.
- Contact (32 bytes): committed tracking id and X/Y, pending X/Y and tracking id, pressed flag, pending start/end/replace bits, active/position-valid bits and the axes observed since the start. The array index is the stable slot identity; the tracking id is the contact identity.
- Frame: current slot, committed count/frame number, overflow/dropped counters, button bits and flags. A rejected `ABS_MT_SLOT` sets the current slot to `-1`, so the following tracking-id and position events are rejected instead of being attributed to the previously selected slot. Active contacts are untouched.
- Gesture: state, slot/tracking identities, start/last time, start/current positions, squared starting distance, last emitted Q16.16 ratio, sampling cursor and a 48-byte latest-event record.
- History: an 8-entry ring of `{slot, x, y, t_ns}` samples recorded during a drag. Capacity is fixed; oldest samples are overwritten.

`SYN_REPORT` commits the frame atomically; the driver passes `time_now_ns`. Event meanings:

- `ABS_MT_TRACKING_ID >= 0` starts a contact or continues the same identity. A different id on an active slot ends the old contact and starts the new one in the same slot; an in-flight drag/pinch on that identity emits `CANCEL` with reason identity.
- `ABS_MT_TRACKING_ID < 0` ends the contact. A start that was never committed is discarded.
- `ABS_MT_POSITION_X/Y` clamp to the discovered axis range and stay pending until the next commit. Single-touch `ABS_X/Y` events are ignored: QEMU's virtio-multitouch device advertises and emits only the `ABS_MT_*` axes.
- `BTN_TOUCH` and `BTN_TOOL_PEN` set the session button bits; committed contacts report `pressed` from those bits.
- `SYN_DROPPED` discards pending updates, clears every contact and button, increments the dropped counter, and emits `CANCEL` when a gesture was active. There is no device resynchronisation query; the next complete report rebuilds contacts from tracking ids.

Gesture events (one per commit at most): `TAP` (single contact released within 250 ms without crossing the 192-unit slop; carries origin and release position), `DRAG_BEGIN`, `DRAG_MOVE`, `DRAG_END`, `PINCH_BEGIN`, `PINCH_UPDATE`, `PINCH_END` and `CANCEL`. A drag sample requires both an 8 ms time floor and 64 device units from the last emitted point. Pinch uses exactly two contacts and emits a ratio after the same 8 ms floor and a 512 Q16.16 step; a third contact blocks gestures until all contacts lift, and a contact-count or identity change during a pinch cancels or ends it instead of reinterpreting the remaining contact as a drag. Release after the tap budget emits `CANCEL` with the hold reason. Work per frame is bounded by 16 slots plus the 8-entry ring.

The QEMU profile adds `-device virtio-multitouch-pci,disable-legacy=on,vectors=2` (QEMU 11.1.3 advertises slots 0..10, `ABS_MT_POSITION_X/Y` 0..0x7FFF). Discovery classifies input devices from `VIRTIO_INPUT_CFG_EV_BITS`: `ABS_MT_SLOT` means multitouch, `ABS_X/Y` means tablet, relative X/Y means mouse, and key bits alone mean keyboard. Each detected pointer device's event queue is drained independently by the input owner task. `tests/mouse_probe.c` uses a mouse-only pointer profile to verify movement and button press/release through the shell pointer readout. `tests/mt_contact_test` exercises the pure state machine, overflow containment, slot reuse, tap/drag/pinch events, history bounds, loss reset and axis clamping. `tests/mt_probe.c` injects QMP `mtt` frames for tap/drag/pinch/overflow, checks the serial transition trace and confirms keyboard injection still reaches the shell. The probes run with private disk overlays.

Controls expose their existing label, role, value, enabled state, focus order, bounds and concrete actions. Keyboard and semantic activation use the same validation as pointer actions. Clipboard/drag retains typed text roots, image tiles, media ranges or persistent objects with byte budgets. A source close cannot revoke memory already promised to an accepted paste; a move deletes its source only after destination publication. Automation records semantic operations and input identities, with explicit failure when preconditions differ, rather than serialized UI coordinates or an external automation protocol.

Tests cover multiple keyboards, focus changes during repeat, composition cancellation, selection in bidi text, overflow recovery, disappearing drag/capture targets, clipboard retention after close, action equivalence across input methods, and accessibility labels/bounds after layout changes.

### Input acceptance criteria

Use QMP input injection and native recorded transitions to test combinations, not only single clicks. Required cases include simultaneous modifiers, two keyboards holding one modifier, repeat cancellation, composition commit/cancel, focus loss, capture during window movement, a release after a queue backlog, coordinate endpoints, fractional scrolling, multitouch slot reuse and input reset during a drag.

Measure host-injection-to-guest-receive, receive-to-operation and operation-to-present separately. A low receive latency does not prove a responsive editor if shaping or display transfer delays the frame. Store deterministic input sequences as data; first-party input runners and comparison tools remain assembly. [QMP input injection][R83]

## Text fonts and document algorithms

### Document representation

Select a persistent piece sequence over immutable text chunks, indexed by a high-fanout B+ tree with subtree byte and newline summaries. A piece describes a chunk reference, byte start, byte length, and newline count. It does not own another copy of the text. Original input and inserted chunks use the same representation. This combines piece-table storage economy with persistent tree snapshots; it is not two competing document stores. Piece tables and summarized persistent trees provide relevant precedents, but the concrete assembly layout is owned here. [S07][S08]

A concrete starting layout uses 512-byte nodes aligned to 64 bytes. A 32-byte header contains entry count, level/publication state, reference bookkeeping, total bytes, and total newlines. Leaves hold fifteen 32-byte pieces. Internal nodes hold twenty 24-byte child entries containing a child reference and cumulative byte/newline totals. Derive capacities from fields in `piece_tree.inc`, assert 512-byte extent and every embedded alignment, and benchmark this layout against 256/1,024-byte candidates before fixing the production constants. There is one selected build layout, not a runtime fanout option.

Implemented (`lib/text/piece_tree.asm`, `piece_tree.inc`): the starting layout exactly as above, with summaries limited to bytes and line feeds. UTF-16 and grapheme counts are not stored: nothing addresses text by UTF-16 units, and grapheme boundaries depend on context (UAX #29), so a cached count would need repair at every edit near a boundary; the editor segments bounded span windows instead. Edits consume the caller's root reference and path-copy shared nodes (Driscoll et al. 1989; Rodeh 2008 for refcounted shadowing); private nodes are mutated in place, typed bytes extend the previous piece when they are contiguous in the open chunk, overflow splits evenly, and range delete releases covered subtrees, trims at most two boundary pieces per level, merges or redistributes underfull siblings and collapses single-child roots. Chunks are 64 KiB slots of 74,304 bytes: data, then a sorted u16 line-feed list that becomes a bitmap with a `rank_bits` directory once the list would be larger. The library never allocates: each edit first checks worst-case demand (2(h + pieces + 2) nodes per inserted piece, 6(h + 2) per delete, one chunk per 64 KiB) and returns `PT_NEED_NODES`/`PT_NEED_CHUNK` unchanged so the caller adds memory from its own allocator and retries. Releasing the last reference returns nodes and chunks to the caller's pool, which hands its blocks back once nothing is live. Undo/redo is `pt_history_*`: an array of retained roots with a count cap and a retained-pool-byte budget that releases the oldest roots. Not yet implemented: storage paging of chunks and nodes with resumable cursors, edit mappings for anchors, concurrent readers of the open chunk (the writer must seal it first), and the layout benchmark. `make piece-tree-test` checks a 10 MiB document by SHA-256 over spans through edit, undo and redo, randomized edits against a flat model, retained-root immutability, pool reclamation, chunk-edge UTF-8 and regex across pieces.

Node payloads are immutable once shared; their ownership bookkeeping may still change under the document runtime's reference rules. A single writer privately edits nodes, copies a path when it is shared, splits/merges according to occupancy, and publishes one root. Unshared private nodes can be modified before publication. Persistent snapshots share nodes/chunks rather than duplicating a flat document. Releasing a root can trigger substantial deferred reclamation; budget that work outside the interactive edit path.

Use bounded chunks, with 64 KiB as the initial candidate. Store newline positions once per immutable chunk, not once per piece. A sparse u16 position list fits such chunks; very newline-dense chunks use a concrete bitmap/rank representation when its calculated storage is smaller. Dispatch once at the chunk operation, not per character. Chunk-relative positions remain valid when a piece is split. UTF-8 sequences must not be cut accidentally at a chunk boundary without a cursor that explicitly handles cross-chunk decoding.

Seek by byte or line descends cumulative summaries. Iteration uses a caller-owned path stack/finger and yields contiguous spans, so reading `b` bytes costs tree positioning plus touched pieces/output. Editing copies O(B log_B p) path metadata plus inserted bytes and affected leaf work. Deleting a large range uses split/join and retains or retires subtrees; it cannot claim that eventual destruction of k nodes is free. A cached insertion finger helps repeated local edits, but cannot invalidate snapshot ownership.

Large documents page their immutable chunks and index nodes through the storage runtime. A root pin retains logical reachability, not permanent physical RAM for every descendant. A cursor pins its active path and returned span; on a missing node/chunk it returns the concrete needed identity to its caller, which reads it and resumes. Resident walks and batched spans remain direct. The pure tree never invokes storage or faults into an allocator. Keep dirty inserted chunks owned until they are durably stored or intentionally discarded.

At 64 KiB per original chunk, a 10 GiB source has 163,840 chunks. Thirty-two-byte piece descriptors alone require 5 MiB, before nodes, newline indexes and history; this is why descriptor and metadata residency must also be measured. A very long line does not allocate a display cell for every byte. Layout walks bounded visible spans with restart state and a continuation; cancellation or another edit discards obsolete layout work while preserving document content.

Implemented Markdown parsing (`lib/text/markdown.asm`, `markdown.inc`): `md_parse(src, len, work, bytes)` parses CommonMark 0.31.2 with the GFM table, strikethrough and literal-autolink extensions always on, by the specification appendix's two-phase strategy (block structure with container matching and lazy continuation, then inlines with the delimiter and bracket lists and "process emphasis"), ported from the reference procedures of cmark 0.31.2 and cmark-gfm. The pure library writes one index-linked node array (document, paragraph, heading, thematic break, block quote, list, item, code block, HTML block, table, row, cell, content line; text, soft/hard break, code span, inline HTML, emphasis, strong, strikethrough, link, image, autolink) into caller-owned work memory: every node carries parent/first/last/next/previous links and its source byte range; data fields point into the source unless a side buffer (at most 1.25 n bytes) holds decoded character references, unescaped destinations/titles/info strings or joined multi-line spans. Link definitions are indexed by FNV-1a over Unicode-full-case-folded labels (`unicode_case_map_utf8`); the punctuation/whitespace classes and the named-reference table are generated by `tools/gen_markdown_data` from UCD 18.0.0 and the pinned WHATWG `entities.json`. Time is linear (cmark's openers_bottom, backtick-closer table, HTML skip flags and nested-list guard); exhaustion returns `MD_E_BUDGET`, never a partial tree. Raw HTML is recognized as HTML block / inline HTML records; displaying them as code is the consumer's choice. Where cmark deviates from the specification text (comment/PI/CDATA ends, label length, fence length cap, a rejected definition title) the parser follows the specification; the deviations are listed in the source header. `markdown-test` renders HTML from the records and requires byte equality on all 652 CommonMark examples (the 5 whose input contains a GFM literal autolink are checked against cmark-gfm's extension output) and all 21 GFM table/strikethrough/autolink examples, checks that every smaller work size returns `MD_E_BUDGET` without writing past the buffer, runs a 30,000-document differential against the host libcmark 0.31.2 over an extension-neutral alphabet, and checks linear scaling on 17 pathological inputs. Incremental per-block re-parsing for the notebook (plan step D2) is a caller concern: a top-level block's source range is the re-parse window.

### Views, undo, and positions

The document owns text and edit history. Each view owns selection, caret affinity, scroll, wrapping width, visible layout, and composition. A second view does not allocate a second text buffer or global line-start array. Eliminate whole-document flattening from ordinary editor rendering and navigation. Materialize a contiguous range only when a concrete consumer genuinely needs it, with that copy charged to the operation.
Selection replacement is a Shift-modifier operation: a stale anchor without Shift must be cleared rather than deleting text. Enter inserts a literal line feed; sharing the character-insert path must not overwrite that byte with the raw key code. Both defects silently destroyed earlier lines on save.

An edit transaction records old/new root references and semantic grouping metadata. Undo/redo changes roots and updates view anchors through the edit mapping; it does not copy deleted text into a second journal when retained pieces already preserve it. History retention has byte/node budgets and explicit release. Saving snapshots one root and can proceed while the next edit constructs another root.

Use byte offsets for storage, Unicode scalar values for decoding, grapheme boundaries for user movement, and visual positions for layout. A source span is `{root identity, start byte, end byte}`; asynchronous diagnostics validate the root or transform through a retained edit mapping before publication. An anchor records insertion affinity so text inserted exactly at the anchor has defined behavior. Root identity is ownership/content identity, not a compatibility version.

### Unicode and shaping

Keep one immutable Unicode property database for segmentation, script selection, bidirectional analysis, case mapping, and language tooling. The current primary annexes retrieved for this research describe Unicode 18.0.0; pin the selected data and test corpus in the build inputs. Updating those tables is a whole-image data change, not runtime format negotiation. Adopt these algorithms because correct multilingual editing requires their semantics, not because the OS owes an external conformance contract. [S20][R58]

Generated property blocks and segmentation state machines avoid per-character maps or allocation. Cache safe restart states at chunk/paragraph boundaries and invalidate until state converges. Grapheme boundaries are not determined by only two adjacent code points; regional indicators, combining sequences, and joiners require context. A hostile long combining sequence may require long scanning, so yield at safe work boundaries and report actual work rather than claiming constant-time movement. [S20]

Text layout has explicit stages: decode and segment, resolve paragraph direction, select script/font runs, shape glyphs with cluster correspondence, choose line breaks, position visual runs, and build caret/hit-test maps. Shaping clusters and grapheme clusters are related but different; a ligature can change glyph count without changing the document's logical identity. Use the same layout results for painting, selection, pointer hit testing, and accessibility. [R58][S22]

Font descriptors and immutable tables can be shared; glyph outlines and raster entries belong to a runtime-owned cache. Worker-local font/path scratch makes shaping/rasterization concurrent. Keep text measurement independent of the device driver. A native monospace console can use a concrete fast path when its text/font contract is satisfied, while the document/editing semantics remain the same.

### Search, comparison, and indexing

KMP searches concrete text-span cursors without flattening, including matches crossing piece boundaries. For small contiguous public text, a specialized vectorized literal search may win; it must preserve boundary/error semantics and be selected as an actual optimized kernel. Regex uses bounded Thompson/Pike execution, with start-thread insertion during the same forward scan. Re-running an anchored matcher separately at every byte can accidentally make unanchored search quadratic. Captures require bounded tag state; backreferences are not silently added to a linear-state engine. [S17]

Project search builds trigram-to-document postings, sorted and compressed in immutable chunks. Derive necessary trigrams from a query, intersect candidates, then verify the exact query over pinned source content. Queries without useful trigrams scan bounded candidate content. Index publication includes the source root set; an editor's unsaved buffer is searched directly and merged by the search runtime. No false negatives are acceptable because a stale index was treated as authoritative. [S18]

Diff uses interned line/content identities and Myers' divide-and-conquer method, followed by finer comparison inside changed spans. Hash equality is verified where a collision could affect correctness. Long unrelated inputs can approach quadratic work, so the operation is cancellable and reports its work budget. A human-friendly grouping policy can adjust presentation without claiming a different minimal edit script. Three-way merge applies two edit scripts against the same immutable base and exposes overlapping edits as conflicts. [S19]

### Native language tooling

The toolchain is split into concrete modules: `lib/language` owns the lexer (`asm_lex_u8`), line splitter (`asm_line_u8`), fasm-compatible expression evaluator (`asm_expr_i64`), relocation table (`asm_reloc_u64`) and source map; `system/toolchain/` owns the assembler, linker, disassembler, debug tables (`toolchain.inc` is the single ABI header) and the debugger. The debugger ([system/toolchain/debugger.asm](../system/toolchain/debugger.asm), breakpoint table in [system/toolchain/debugger_bp.asm](../system/toolchain/debugger_bp.asm)) runs a loaded image in its own scheduler task with INT3 breakpoints and TF single-step; it is linked only into the `BOOT_DIAGNOSTICS` image, so the production workspace has no debugger command yet. All take caller workspaces. The accepted source dialect is a documented FASM 1.73 subset, so the same source assembles byte-identically in fasm (`toolchain-fasm-test`); constructs outside the subset are rejected with a diagnostic, never encoded differently. Immutable instruction/operand tables are emitted once. Symbol exact lookup uses a concrete keyed hash; prefix completion uses an ART over interned identifier bytes. Keep byte strings stable until all references to the intern arena end.

Use deterministic lexing and a precedence parser for the native assembly expression grammar. Checkpoints record lexical state at safe boundaries; re-lex after an edit until state and unchanged text converge. Parse changed statements and their dependency closure. Macro definitions, include changes, and symbol-size changes can invalidate large regions, so full parse/rebuild remains a legitimate worst-case operation, not a hidden correctness fallback. Incremental parser systems demonstrate tree/edit synchronization and reuse, but no foreign parser runtime or grammar plugin ABI is required. [S23]

The assembler owns macro expansion limits, conditional evaluation, forward references, and instruction sizing. Record dependency edges from symbol values to affected instructions. A monotonic relaxation strategy can expand initially short encodings until all fit where the grammar permits that strategy; constructs with non-monotonic size dependence need an explicit bounded fixed-point algorithm with diagnostics for non-convergence. Preserve exact source spans through expansion for diagnostics. Never implement “two passes” as a claim that all supported assembly constructs converge in two passes. The implemented assembler starts every displacement, immediate and branch field short and only lengthens a field whose value no longer fits, repeating until a pass changes nothing (Szymanski, CACM 21(4), 1978); the pass bound is the number of possible lengthenings plus constant/condition definitions plus three, and exceeding it, or ending with a field longer than its final value needs, is a non-convergence diagnostic. Macros expand by line substitution with a macro disabled during its own expansion (the ISO C 6.10.3.4 rescanning rule), nesting depth 16, and every expanded token keeps its source location.

The linker assigns final section ranges, resolves concrete symbols, checks relocation width/range, and emits the whole image. Debug metadata maps instruction ranges back to source spans and concrete saved-register locations. Runtime inspection reads these tables directly. Native builds run independent jobs over immutable source roots with separate workspaces, then join before linking. Executable application updates rebuild the image; the native linker does not imply a dynamic application loader.

Tests compare tree bytes/line totals against a simple flat reference after generated edits; retain old roots and verify immutability; exercise undo/redo/anchors, chunk-edge Unicode, bidi caret round trips, large lines, search across pieces, malformed patterns, parser invalidation, relocation overflow, relaxation convergence, and concurrent independent toolchain requests.

### Native projects builds debugger and catalogs

A project root names immutable source roots and a dependency snapshot. Incremental lexing stores restart state at safe boundaries; reparsing continues until both token output and parser/macro environment converge. An edit to a macro or included definition invalidates dependent expansion, not just the visually changed line. Expansion limits, dependency cycles, source-span mappings and forward-reference relaxation all produce concrete diagnostics. Build workers own arenas and emit native object/relocation arrays; composition invokes the linker directly and publishes the completed image only after layout/relocation checks.

Use a shared build content key over source bytes, tool/image policy, included constants and relevant build inputs. Do not reuse an object because its pathname or timestamp stayed unchanged. Keep dependency graphs in CSR/compact adjacency after construction, use the graph algorithms for invalidation/order, and bound parallel arena use under the 32 MiB work account. Large intermediate runs spill through ordinary private storage transactions. A three-worker allocation of 8 MiB arenas leaves 8 MiB for graph/publication work in that initial account; larger jobs negotiate actual remaining capacity rather than each assuming a full global arena.

Debugger source maps are immutable address-range records attached to the exact image identity. A stopped context supplies registers, stack bounds and a pinned image/source map. Live inspection captures typed counter records within a reported time interval; it does not claim that separately read subsystems form one atomic global snapshot. Use per-CPU trace rings and short counter-copy/sequence checks without retaining borrowed driver pointers. A coherent stop-the-world inspection requests a CPU rendezvous through execution ownership and retains device requests until safe; it does not hold every subsystem lock while waiting for the last CPU.

Catalogs publish a persistent object/name root, an ART prefix index for mutable work, and immutable FST/perfect-hash/posting runs for published data where their query contracts fit. Query state pins the selected catalog root, acquires only its active pages, and yields a bounded batch. A background rebuild publishes through a named `catalog_publish_lock`; readers finish on their pinned old roots. Shard dense document IDs and compressed postings so metadata remains bounded on the reference machine. Exact results from an older root are labeled by that root or reconciled with edits; a stale index never silently excludes an unsaved document.

### Shaping and font handling
Use a staged but directly called text pipeline: validate bytes, identify paragraphs and bidi levels, form script/language/font runs, map and shape glyphs, select line breaks, resolve visual runs for each line, and generate glyph positions. Line breaking can require reshaping at the new boundary. Do not reverse UTF-8 bytes to implement right-to-left display or assume reversing glyph order replaces the bidi algorithm.

OpenType is selected as the initial font input format because it supplies actual glyph outlines and script-specific shaping data. It is not an application ABI. Implement the required table reader, substitutions, positioning and rasterization in assembly. Bound table counts, offsets, lookup recursion, component references and total glyph/output work before processing an imported font. [OpenType processing][R37]

Begin with a declared built-in font set and its required shaping/outline repertoire, then extend coverage with script tests. TrueType outlines require validated glyph-location and metric relationships and bounded composite-glyph traversal. Outline bounds and advance metrics serve different purposes. Composite references can cycle in a malformed font; a depth limit alone is not a substitute for validating its component graph. [TrueType glyph data][R88]

Implement glyph substitution and positioning needed by the supported scripts, including contextual forms, mark attachment, cursive attachment and pair adjustments. Font fallback chooses a run or cluster that can be rendered coherently, not an arbitrary font for each missing code point. Retain a deterministic missing-glyph presentation when no suitable face exists. [Glyph positioning][R89]

Use grayscale coverage rasterization as the reference. It behaves consistently under host scaling, display rotation and unknown subpixel arrangements. Flatten curves with an explicit screen-space error bound, rasterize coverage with checked coordinates, and cache by face identity, glyph ID, size, variation state and relevant transform. Pin cache entries while a frame borrows them. Do not cache a whole second rendered document when a glyph atlas and line layout already provide reuse.

Font hinting bytecode, color/variable-font tables and advanced layout are separately testable pieces of the first-party font implementation. Support them according to the selected font repertoire. Reject an unsupported required format explicitly; do not claim full font support from Latin glyph drawing. Arbitrary imported bytecode runs in a bounded interpreter with an instruction budget and no direct machine access.

Implemented: [lib/graphics/font.asm](../lib/graphics/font.asm) reads glyf/loca outlines with full composite transforms (scale, x/y scale, 2x2, scaled and unscaled offsets, point matching, USE_MY_METRICS) and a validated component graph, CFF (Adobe TN 5176/5177: subroutines, flex, hint masks, seac, CID-keyed FDSelect; no fixture exercises seac or CID-keyed fonts, so those two paths lack a reference comparison, and the Expert charsets are unsupported) and CFF2 with blend at the face's variation instance (fvar, avar, HVAR, ItemVariationStore); cmap formats 12 and 4 are chosen in HarfBuzz's order. `font_outline_work` emits unflattened segments and `font_flatten_work` flattens them in pixel space within 1/8 px. glyf variations (gvar) are not implemented and such faces are rejected at non-default instances. [lib/graphics/font_layout.asm](../lib/graphics/font_layout.asm) applies GSUB 1-8 and GPOS 1-9 with GDEF classes, mark filtering sets, FeatureVariations, ligature component tracking and cursive chains under nesting, context-length and operation budgets. GSUB follows HarfBuzz's `hb_buffer_t` out-buffer semantics: the output aliases the input until a substitution would overtake unread input, and then `buf_make_room` moves it to `LB_SPARE` with one block copy, so length-preserving lookups copy nothing. [lib/text/shape.asm](../lib/text/shape.asm) implements the default, Arabic/Syriac and Hebrew shapers with HarfBuzz's feature stages; runs that need Indic, USE, Thai/Lao, Khmer, Myanmar or Hangul shaping, variation selectors, Arabic presentation-form fallback, `stch`, legacy `kern`, or marks without usable GPOS are rejected with `SHAPE_EUNSUPPORTED` rather than shaped approximately. `make font-outline-test` and `make shape-test` compare every fixture under `assets/fonts/` (TrueType, CFF, CFF2 at several instances, synthetic composites and lookups) with HarfBuzz 15.1.0 on the host.

Paragraph layout (implemented, not yet wired into the renderer): [lib/text/paragraph.asm](../lib/text/paragraph.asm) (`para_layout`, `para_hit`, `para_caret`, contract in `paragraph.inc`) turns UTF-8 plus style runs {byte end, FACE_ID = family*4 + style, 16.16 px size, ARGB, underline/strike/link/code flags} into a position-independent LAYOUT of lines, visual-order glyphs (face id, glyph id, 26.6 x/y/advance, cluster byte, run) and one caret box per shaped cluster. Stages follow the Parley architecture: lossy decode (`utf8_decode_replace`, Unicode 3.9 maximal subparts, now shared with `shape_text`), UAX #9 levels per bidi paragraph, UAX #24 scripts with HarfBuzz inheritance, UAX #29 clusters with per-cluster face fallback (own face, then the other two families' same-style faces in SANS, SERIF, MONO order, then the Cozette strike; a face must map every non-ignorable scalar of the cluster), items of equal level/script/run/face shaped once by the new `shape_item` (one run, explicit direction and script, 5 scalars of HarfBuzz-equivalent context), greedy first-fit breaking at UAX #14 opportunities on shaped-cluster boundaries with hanging Bidi_Class WS, overlong words split at the last fitting cluster, then per-line L1 and L2 over same-level segments, line boxes of max(asc + gap/2) + max(desc + gap/2) from hhea, and LEFT/CENTER/RIGHT alignment of the non-hanging content. Knuth-Plass was rejected: ragged-right interactive reflow gains nothing visible and costs O(n x breakpoints). Items the shaper declines (`SHAPE_EUNSUPPORTED`: complex-script shapers, variation selectors) are laid out from the Cozette strike (cell advance, double for East Asian Wide, zero for Extend/ZWJ/default ignorables) instead of failing. Cost O(n) per stage plus shaping; caller-owned work `para_work_bytes(len)` = about 1.25 MiB of shaper scratch + 157 bytes per text byte, output bounded by `para_layout_bytes(len, runs)`; errors `PARA_E_BUDGET` (work, glyph growth past 2 per scalar + 256, or LAYOUT capacity), `PARA_E_SHAPE` (malformed font tables or shaper budget), `PARA_E_ARG`. `make paragraph-test` compares 300 generated paragraphs (Latin with marks and ligatures, Arabic, Hebrew, mixed bidi, CJK, Devanagari, long words, LF/CRLF/LS, single-run texts over 4 KiB) at 3 widths against a C model using HarfBuzz 15.1.0 shaping with context, ICU 78 ubidi levels and the repository UAX #14/#29 tables: identical breaks, glyph ids, faces and clusters, positions within 1/64 px, and exact caret-to-hit-to-caret round trips for every caret stop and both affinities (result: 1,536,237 checks, 0 failures).

## Applications and the native environment

### Identity of the system

Build a document-and-operation environment. A user opens content, views it, transforms it, shares it, or runs an operation on it. The visible organizing concepts are workspaces, documents, views, tools, and ongoing operations. Those UI concepts do not require per-object kernel wrappers.

A command surface invokes known native operation labels with typed arguments. It supports command history, completion, structured results, and cancellation where the operation permits it. It does not need shell quoting, pipes represented as file descriptors, environment variables, child processes, or Unix path conventions.

The current text-entry boundary splits the live line in place and borrows token pointers only for the synchronous invocation. It takes linear time in the line length and uses a fixed 16-pointer record; if the record cannot describe the whole invocation, the workspace rejects it before dispatch rather than running a truncated operation.

Numeric arguments require complete decimal tokens, checked before invoking the operation. The single-pass accumulator checks the unsigned bound before multiplying and rejects overflow in the final digit addition. Its carry flag separates failure from the value, preserving the entire unsigned 64-bit domain for callers such as catalog IDs. Callers then enforce their own field widths. The accumulator takes linear time in the input length and constant space.

The palette and operation listing have result capacity for every descriptor, so prefix search emits in one ordered scan. Smaller result spans count first only when needed to reject insufficient capacity without writing a partial list. Both use the same ASCII comparison, constant extra scratch, and O(N(1 + L)) worst-case time for N names and a prefix of length L.

Document operations describe native workspace objects: `documents`, `read-document`, `inspect-document`, `document-digest`, `delete-document`, `search-document`, and `compare-documents`. `document-digest` streams the stored document through SHA-256; `entropy-sample` reads and displays 16 bytes from the native entropy source. Storage maintenance is grouped under `storage-check`, `storage-reclaim`, and `storage-flush`. Both surfaces read the same descriptors, and there are no alternate spellings.

For document operations that take text arguments, create, append and save join text tokens with one space between tokens and store the returned byte count directly. Append adds exactly those bytes to the existing document, with no implicit separator before or after them. Exact arbitrary bytes use the byte import operation.
Line editing uses one owner for the live buffer, caret, history ring and completion candidates. Helper register contracts must be respected at every call site: `strlen` takes its pointer in `rdi`, and result-record names are read from the qword at `CMDR_NAME`, so a stale register silently corrupts prompt wrapping, recalled history length or the printed candidate list. Every activation path, including direct accessibility activation, must publish the same result metadata and activation label so `shell state` observes identical semantics.
A workspace control binds a static operation descriptor and an optional borrowed argument. Pointer and semantic activation enter the same native handler as typed input, but do not copy a command into the editor, tokenize it, or look up a name. The shared handler entry lends at most two argument pointers for these controls; it does not allocate. Serial logging formats the invocation for observers and does not participate in dispatch.

The UI task (`ui_task` in `system/work_dispatch.asm`, pinned to the BSP) runs `ui_poll`, `app_poll` and presentation whenever `input_task`, `net_task` or a GPU completion wakes it, or at the earliest pending deadline. A pointer press updates the workspace on that wake without waiting for a release or another interrupt. Input reaches the application in intake order even when the UI task lags behind `input_task`: when the pointer sample holds a new button transition, `app_poll` first consumes the characters already in the ring (taken no later than that transition, since intake stops at an edge), then `ui_poll` turns the transition into its action. The UI task clears the edge hold only when the hold was set before its pointer sample, so the edge it releases is one its `ui_poll` observed.
Command argument loops must preserve caller-saved registers across `app_print` and the other output helpers; otherwise the loop counter is lost after the first token.

### Notebook workspace

The workspace is a notebook: one scrolling rich transcript per notebook, ten notebooks (0-9) switched with Super+digit, no panes or floating views. Boot opens notebook 1. The chrome is a 40-px top bar (title, the notebook strip of digits 0-9 with the shown one highlighted, and a "Commands · Ctrl+P" button, or Save/Undo/Close while the editor is open), the canvas (full width, 24-px side margins, a content column of at most 920 px centred) and a 28-px status bar (`apps/ui.asm`, `apps/notebook_view.asm`).

Model ([apps/notebook.asm](../apps/notebook.asm), the single owner of the ten notebooks). Each notebook is CommonMark Markdown persisted as `/notebook-<d>.md` in collection 1, created on first use as `# Notebook <d>\n`. The bytes are the only store: styles are derived by parsing ([lib/text/markdown.asm](../lib/text/markdown.asm), CommonMark 0.31.2 two-phase block/inline algorithm with GFM tables and strikethrough), never stored beside them. A command is a fenced block with info string `run`; its text output follows as a fenced block with info `output` (plain text, shown in Victor Mono, Markdown not parsed); a media output is an embed line `![<kind>](<path>)` whose alt text is `image`, `svg`, `audio` or `video` (an image link whose target sniffs as audio or video is a player). Writes go through `fs_replace` 500 ms after the last change (a debounce on the UI task's deadline) and on a notebook switch. `notebook <d>` switches, `notebook-clear` replaces a notebook with its heading.

Documents ([apps/notebook_doc.asm](../apps/notebook_doc.asm), `MDOC`). A piece tree with its 256-entry history holds the bytes; an index of top-level blocks holds each block's source range, id, revision and parsed unit (its MDB/MDI records renumbered from zero, with out-of-block data copied beside them). After edits, `mdoc_sync` reparses only from the start of the first top-level block the edits touched to the end of the first following block whose start and bytes are unchanged, extended to the end of a line so a fence or table can close, and splices the new blocks in; a block that starts where an old block started keeps its id, and a changed block gets a new revision. Revisions come from one process-wide clock, so (block id, revision) never repeats across documents or editor sessions. A link reference definition (`]:`) anywhere switches the document to full reparses, because a definition changes inlines outside its block. Block heights live in a Fenwick tree (Fenwick 1994; `lib/containers/fenwick_u64`): offset to block and block to offset are O(log n), a height update is O(log n). `make notebook-test` checks that the incremental index equals a full `md_parse` after each of 24,000 random edits (12,000 syncs), the Fenwick mapping against a linear scan, and the persistence round trip (creation with the heading, the debounced save, reload of identical bytes and index).

Layout ([apps/notebook_layout.asm](../apps/notebook_layout.asm)). Each visible block is laid out with `para_layout` at the column width into a self-contained block layout (items: text layouts, rules, panels, embeds, link spans), cached in an S3-FIFO instance (`lib/containers/s3fifo_cache`, Yang et al., SOSP 2023) of 1,024 entries keyed by (mode, block id, revision, width); a layout made while an image's size probe is pending is provisional and is redone when the probe completes, so layout never jumps afterwards. Paragraphs use IBM Plex Serif 17 px; headings Inter Bold 30/24/20/17/15/14 px for H1-H6; code, `run` and `output` blocks Victor Mono 14 px on a panel (a `run` cell has a `$` gutter and a running/done/failed badge with the error code); block quotes a left rule; lists bullets or numbers in a 24-px hanging indent; thematic breaks a rule; links the accent colour and an underline. A table's columns get their max-content widths, shrunk proportionally to fit, cells wrapped by `para_layout`, with 1-px rules. The view's misses are laid out in parallel (`nbl_prefetch`, three phases per round): ui_task plans (walks the visible blocks on cached heights or the document's estimates, keys and peeks the cache, and lays out embed lines itself because they resolve files, sniff, probe image sizes and parse SVG on ui_task-owned state); every other miss becomes nodes of one executor graph (`runtime/exec.asm`): one per block, and for a top-level table one max-content measure node per cell, a column-widths node, one node per cell laying it out at its column width at the origin, and an assembly node that places the translated cell layouts between the rules, so a large table spreads over every worker; ui_task merges the finished layouts into the cache (insert, evict, free). Each executor participant has its own builder record (`NB_BUILDER`: item, link and data buffers, flattening state, paragraph and table scratch), so nodes share no writable state; a node grows its builder with vmap pages and finishes its layout with `tlsf_alloc`, both spin-locked and non-parking as exec.inc allows. Layouts are pure functions of (parse, width): coordinates are integers, so a cell laid out at the origin and translated equals the cell laid out in place, and the builder zeroes data alignment padding, so parallel layouts equal the serial `nbl_block` ones byte for byte (`notebook-layout-par-test`: 200 random documents x 5 widths, every block compared).

View. Scrolling: the wheel moves 3 × 20 px, PgUp/PgDn the canvas height − 40 px, Ctrl+Home/Ctrl+End the top/bottom; while output is appended the view follows the bottom if it was there. A block revision change damages that block's visible rect, a scroll the canvas, a player frame only its picture and progress bar. The live prompt is the last block, laid out by `para_layout` in Victor Mono with its caret from `para_caret`; Enter appends a `run` cell and an empty `output` block and dispatches the command. Clicking a link opens a stored path (`open <path>`) or reports a web address as output, clicking a `run` cell copies its line into the prompt, clicking a player control goes to the player. Navigation keys carry `INPUT_KEY_CTRL`/`INPUT_KEY_SHIFT` from the driver, so a chord arriving in one input batch keeps its modifier.

Command output ([apps/notebook_out.asm](../apps/notebook_out.asm)): `out_write` appends text to the current output block (and mirrors the bytes to serial, so serial observers see every result), `out_embed` closes the text output and appends an embed line (mirrored as `![kind](path)`), `out_md` appends literal Markdown after the output fence (tables, headings), `out_error` sets the cell's badge (`run error=N` on serial). `app_print`/`app_putc`/`app_put_bytes`/`app_put_dec` are thin callers of `out_write`. `documents` is a Markdown table of name, size and type with links, `read-document` of a `.md` document emits its Markdown, `image-view`/`open`/`play`/`audio-play`/`audio-stream-play` emit embeds.

Embeds. Images come from the image cache (`runtime/image_cache.asm`): a size-only request gives the intrinsic size for layout and a placeholder box while the decode runs; animated GIF and WebP play through the cache's frame iterator (`imga_*`) owned by the view, advanced on each frame's delay with the browsers' 20-ms floor, damaging only the picture. SVG is parsed once per (object, revision) by `svg_parse` into one of 8 cached render trees and drawn by `svg_paint` scaled into the box. Audio embeds are player blocks (`apps/player.asm`): waveform from the decoder's peak pyramid drawn as `paint_fill` paths, play/pause, seek, time and volume. Video embeds are player blocks over `apps/video_player.inc`: the picture letterboxed into a 16:9 box above a 48-px control bar with time (clamped to the duration) and a dropped-frame counter.

Controls and accessibility. Every interactive element visible in a frame (notebook digits, Commands or the editor buttons, links, run cells, player controls, palette rows) is registered per frame with `ui_ctl_add`, clipped to the band it is painted in (canvas controls to the canvas, so a block scrolled under the top bar never takes the bar's clicks); after the frame `access_shell_sync` matches them by (operation, payload, label) against the previous frame's records so surviving controls keep their handles, and retires the rest. `access` lists live handles and `access do <handle>` activates through the same path as a click. Typed input that follows a command is taken only after a frame rendered after the command ended has had its controls synced (`ui_frame_seq` in `apps/ui.asm`, `app_input_held` in `apps/app.asm`; at once when no frame is owed or the display cannot present), so the next command - `access`, or a person reading the screen - sees the previous command's output instead of racing a frame queued behind the display's previous one; the keys wait in the input ring, nothing is echoed twice. Activation labels kept for `shell state` are copied, because control labels live in ui_task's alternating per-frame pools.

The palette is a 640-px overlay panel centred at the top (`apps/command_palette.inc`), opened by Commands or Ctrl+P and closed by either or Esc without running anything; it filters the command table by prefix. A click or Enter on an argument-free operation runs it; other operations are prepared in the prompt for their arguments.

The editor (`edit <path>`) is a full-canvas styled-source Markdown editor over its own `MDOC` (editing a notebook file edits the live notebook). The source is laid out in pieces: each top-level block (with the blank lines before it) is split at piece boundaries, where boundary k is the byte after the last line feed in the 4 KiB window ending at k × 4 KiB, or the last scalar start at or below it, so each boundary is found by reading one window and a piece holds less than 8 KiB. Every piece is its own cached layout keyed by (block id, revision, piece, width), styled from its block's parse clipped to the piece: markers at 50 % alpha, bold and italic faces, sized headings. The scroll position is (top piece, pixels above the canvas), and painting, hit testing, scrolling and caret reveal walk pieces from the top (reveal walks back from the caret only until the canvas is full), so only on-screen pieces are ever laid out and no height of an unlaid piece is needed: a 32 MiB single-line document opens, edits and saves while laying out a handful of pieces. A long line wraps at its piece boundaries. Caret, selection and clicks map 1:1 to source bytes through `para_caret`/`para_hit`; Up/Down keep the caret's x across lines and blocks; undo and redo switch piece-tree roots. Ctrl+S or Save writes the whole document with one `fs_replace`, Ctrl+Z/Ctrl+Y or Undo undo and redo, Esc/Ctrl+Q or Close returns to the notebook without saving.



Up and Down move one result at a time; PgUp and PgDn move by the visible result capacity and clamp at the ends. A page move changes only the selection and visible rows, without rescanning operation names or allocating a new result list.

Consecutive filter edits already queued in one input poll share a prefix scan. Navigation and activation resolve any pending filter before reading the selection, preserving input order. Keyboard handling formats only the final visible page if the palette stays open, using one register of transient state and no added memory.

The keyboard captures Shift on each queued movement, so releasing it before the editor polls does not erase selection intent. Releasing Shift leaves the selection active. Backspace removes exactly the selected range; typing or Enter replaces that range. Refusing a selection deletion does not leave a live undo record for it.

Workspace startup does not create or delete a document for diagnostics. The pointer and keyboard probes exercise the actual editor operations against disposable media. The reboot probe verifies that the formerly reserved `/edtest` name is an ordinary document and survives another workspace startup.

Block and SMP setup write diagnostics to the serial log, not into the desktop. The workspace owns its opening text and points to the same operation descriptors exposed by the shell and palette.

The shell owns one immutable table of names, operation identifiers, handler offsets and argument syntax. Exact dispatch, `help [command]`, `find-operations [prefix]`, completion and the palette derive from it. The palette uses the selected operation record directly when its argument syntax is empty; only an operation that needs the editor stages a command name. A bounded linear prefix scan costs $O(NL)$ for $N$ names and prefix length $L$; it borrows $16N$ bytes of result entries already used by command discovery. Internal library APIs and capabilities listed as design targets are not implied to be implemented user operations.

Media commands use `audio-`, `video-`, and `image-` prefixes so typing a domain in the palette reveals its operations. Names describe what the operation produces: `video-frame-export` exports a still frame, `image-view` embeds an image, and `audio-stream-play` distinguishes a streamed source from a stored document. The command table contains no aliases for the superseded spellings.

`audio-input-probe` checks the capture path and reports the number of bytes read without storing them. Use `audio-record` to write a recording. The old unqualified `capture` spelling is not exposed.

Document mutations use `create-document`, `append-document` and `resize-document`, alongside `read-document`, `inspect-document` and `delete-document`. Resizing can grow or shrink a stored document, so both the operation name and its success response say “resize.” The shell and palette use the same command records; neither carries the retired spellings.

`zstd-encode-document` and `zstd-decode-document` name the encoded format and direction explicitly. The `zstd-` query groups both operations; decoding reports that the document was decoded rather than repeating the encoding response.

Use a shared noun prefix for related operations so typing the object name reveals its controls in both surfaces. For storage snapshots, `snapshot-` exposes `snapshot-list`, `snapshot-create`, `snapshot-delete` and `snapshot-restore`.

`save-document <path> <text...>` creates a document or replaces its text. It joins shell tokens with spaces and adds no trailing separator. `read-document <path> [byte-offset [byte-count]]` reads a bounded slice (default offset zero, up to 64 KiB). It seeks directly to the requested bytes and uses the existing workspace buffer; sparse gaps before the slice are neither read nor emitted. `search-document <pattern> <path>` reports match offsets using the shared KMP implementation rather than a second first-match scanner.

`system-` groups overview, memory, processor, and device inspection. `clock-elapsed` exposes the monotonic clock and coarse ticks; `clock-wall` reads the RTC. Both surfaces offer the same names and invoke the same native operations.

`console-print` writes a line into the current output block and to serial.

`connection-` lists the native TCP connection operations: open, inspect, send, receive, close, list and summary. `fetch-` lists HTTP and HTTPS resource retrieval. The protocol remains explicit where it changes the operation's contract rather than leaking into every connection verb.

`catalog lookup <path> <name>` performs exact lookup in a persisted catalog and reports the stored ID only on success. It is available through the shell and the palette's `catalog` entry alongside build and prefix search.
Prefix search displays the names and IDs returned by the bounded result window, rather than only a count.

All workspace catalog commands borrow one immutable filesystem binding and the caller's cache. They do not assemble a five-entry table on every call. The lower catalog code can still use the independent storage fixture in `catalog-test`.

The desktop dispatches one command at a time. Compare, catalog publishing, Zstandard document coding, and native assembly, composition and instruction inspection borrow one scratch span during synchronous calls. Results live elsewhere; none of the borrowers retains live scratch state across calls. The span meets the toolchain's 64-byte alignment requirement, and each operation keeps its own capacity limit. Taking the maximum requirement rather than summing the reservations removed 1,048,576 bytes of production BSS for Brotli reuse and a further 296,928 bytes for toolchain reuse, including alignment effects (`size kernel.elf`).

Zstandard commands reuse the same span for a bounded output buffer and a disjoint decoder context. The synchronous storage write consumes that output before the next command can borrow the span. Removing the dedicated codec reservation reduced production BSS by another 204,608 bytes (`size kernel.elf`).

The `backup-` family exposes native backup operations in the shell and palette. `backup-copy` creates and verifies an ordinary document copy. `backup-archive <path> [base-archive]` reports source bytes, newly stored payload bytes and reused chunks after verification; `backup-verify` checks an archive without restoring it, and `backup-restore` restores its document.

Twelve built-in OpenType CFF faces, three families in four static styles, are embedded once in [runtime/text_faces.asm](../runtime/text_faces.asm), the single owner of face bytes and records. `render_init` parses them through `text_faces_init` (`kmain` panics if any fails). Faces are addressed by `FACE_ID = family * 4 + style` (`lib/text/paragraph.inc`): families SANS 0 (Inter 4.1), SERIF 1 (IBM Plex Serif 1.1.0), MONO 2 (Victor Mono 1.5.6); styles REGULAR 0, BOLD 1, ITALIC 2, BOLD_ITALIC 3. Bold and italic are each family's own static instances, never synthesized. `text_face(FACE_ID)` returns the read-only FONT record (0 for `FACE_COZETTE` = 255), `text_face_table` the 12-slot table in the `PARA_IN_FACES` layout, and `text_fallback(FACE_ID, scalar)` resolves the fallback chain: own face, then the other two families' faces of the same style in SANS, SERIF, MONO order, then the Cozette bitmap strike. The chain walk is `para_fallback` in `lib/text/paragraph.asm`, the routine the paragraph layout engine itemizes with, so the renderer and layout agree on every scalar. Arabic and Hebrew come from the faces' own coverage; the Noto Sans Arabic test fixture is not embedded.

| Family | Files | Bytes (regular / bold / italic / bold italic) |
|---|---|---|
| Sans | `assets/fonts/inter-ui{,-bold,-italic,-bold-italic}.otf` (subsets, UI repertoire) | 122,536 / 123,436 / 123,016 / 123,996 |
| Serif | `assets/fonts/ibm-plex-serif-{regular,bold,italic,bold-italic}.otf` (unmodified) | 142,660 / 146,640 / 149,804 / 154,196 |
| Mono | `assets/fonts/victor-mono-console{,-bold,-italic,-bold-italic}.otf` (subsets, console repertoire) | 86,276 / 87,588 / 106,876 / 108,592 |

The styled subsets use the same scalar ranges and `--default-features` recipe as the regular ones, from the release archives' `extras/otf/Inter-{Bold,Italic,BoldItalic}.otf` and `OTF/VictorMono-{Bold,Italic,BoldItalic}.otf`; `make font-fixtures` reproduces all eight subsets byte-identically from the pinned sources, and `font-assets-verify` checks the four unmodified Plex files (`ibm-plex-serif/fonts/complete/otf/IBMPlexSerif-*.otf` of the pinned archive) by SHA-256. The text roles (`graphics.inc` `TEXT_ROLE_*`) use the regular face of each family:

| Role | Face and file | Size | Used for |
|---|---|---|---|
| Sans | [Inter 4.1](https://github.com/rsms/inter/releases/tag/v4.1) Regular, `assets/fonts/inter-ui.otf` (122,536 bytes, subset) | 13 px/em, baseline 13 px below the label top | Every UI label: title, notebook strip, Commands, editor buttons, palette, player controls, status bar |
| Serif | [IBM Plex Serif 1.1.0](https://github.com/IBM/plex/releases/tag/%40ibm%2Fplex-serif%401.1.0) Regular, `assets/fonts/ibm-plex-serif-regular.otf` (142,660 bytes, unmodified) | 16 px/em, baseline 16 px below the label top | Serif labels (`TEXT_ROLE_SERIF`); notebook prose paragraphs use 17 px through `para_layout` |
| Mono | [Victor Mono 1.5.6](https://github.com/rubjo/victor-mono/tree/v1.5.6) Regular, `assets/fonts/victor-mono-console.otf` (86,276 bytes, subset) | 14 px/em, baseline 14 px below the label top | Monospace labels (`TEXT_ROLE_MONO`); monospace paragraphs choose their own size per style run |

All three are SIL OFL 1.1 (`assets/fonts/Inter-OFL.txt`, `VictorMono-OFL.txt`, `IBMPlexSerif-OFL.txt`). `make font-fixtures` regenerates the Inter and Victor Mono subsets from the release files with pinned SHA-256 (archive URLs and hashes in the Makefile) through `tools/font_subset --default-features`: the subset keeps the glyphs reachable from the requested scalars and HarfBuzz's default subset feature list, so default shaping of the kept repertoire is unchanged while optional alternates (`cvNN`, `ssNN`, `salt`) and their glyphs are dropped (Inter: 609,600 → 122,536 bytes). A host comparison of 3,000 random 12-scalar strings shaped by HarfBuzz found no difference between the default-feature and the all-feature subsets of either face. IBM Plex Serif carries the Reserved Font Name "Plex"; a subset would be a Modified Version that may not use the name, so the upstream file ships unmodified and `font-assets-verify` (part of `tables-verify`) checks its hash. Repertoires: the UI subset keeps Latin-1, Latin Extended-A, combining marks, general punctuation, € and ™; the console subset adds Latin Extended-B, Greek, Cyrillic, the rest of general punctuation, currency, letterlike symbols, arrows, mathematical and technical symbols, box drawing, blocks and geometric shapes (every scalar of those ranges Victor Mono covers).

The parser and shaper were verified on the full upstream files, not only the subsets: `./tests/font_outline_test <font>` matched every outline, advance, extent and cmap entry with HarfBuzz for Inter (2,937 glyphs), Victor Mono (1,436) and IBM Plex Serif (1,019), and `./tests/shape_test <font>` matched `hb_shape` on the whole corpus for all three, including Victor Mono's `calt` code-ligature sequences (`->`, `=>`, `!=`, `===`, `<!--`). That run found one shaper defect, now fixed: the Arabic presentation-form fallback probe counted U+FEFF (ZERO WIDTH NO-BREAK SPACE, which Inter and Plex map) as a presentation form and rejected Arabic runs HarfBuzz shapes normally.

The monospace role's geometry derives from Victor Mono's metrics (unitsPerEm 1100, every spacing advance 600, capHeight 800, ascender 1100, descender -250). At 14 px/em the advance is 7.64 px. Measured over the subset, every glyph outside U+2500-U+25FF and U+01D5-U+01DC has ink in -249..1044 units, -3.2..13.3 px, so a 14-pixel ascent plus a 4-pixel descent hold it (`RENDER_MONO_BASELINE`, checked by `make shape-render-test`). The six stacked-diacritic capitals U+01D5-U+01DC (1110 units, 14.1 px) and box drawing, blocks and geometric shapes (-529..1306 units, designed to bleed into the line gap) reach past that band; a caller that needs a hard line band clips to it.

Labels (`paint_utf8_label`, with the role in R9D) are one-line paragraphs: `para_layout` ([lib/text/paragraph.asm](../lib/text/paragraph.asm): UAX #9 levels, UAX #24 script and style itemization with the `para_fallback` face chain, shaping per item through [lib/text/shape.asm](../lib/text/shape.asm) and [lib/graphics/font_layout.asm](../lib/graphics/font_layout.asm)) lays the bytes out in the role's regular face and size, without wrapping (the LAYOUT in the frame arena, the 1.25 MiB-plus layout scratch in one coordinator buffer reused by every label, sized for `RENDER_LABEL_MAX` = 4,096 bytes), and `paint_glyph_run` appends its `PT_GLYPH_RUN` items (frame-arena runs of glyph cache entries resolved and pinned on the coordinator, Cozette fallbacks flagged as bitmap entries) with the line's baseline `ROLE_BASELINE` below the label top. Glyph origins are 26.6 pen positions rounded to quarter pixels: the whole pixel places the mask and the quarter selects the glyph cache's subpixel bin. A scalar no face of the chain maps is a Cozette glyph of the layout. No shaped-run cache sits above the glyph cache: a repeated label re-runs the layout and hits the glyph cache, which `shape-render-test` checks by requiring zero allocations and identical pixels for a repeated label (and pixels within 0.375 of hb-raster at the layout's origins, whose pen positions equal HarfBuzz's to 1/64 px). The render coordinator owns the face records, the role records (`render_roles`: face, `FACE_ID`, baseline, size) and the glyph cache.

The glyph cache keys entries exactly by {face record address, glyph id, size in 16.16 px/em, horizontal subpixel bin 0..3}. The outline is scaled by round(size / unitsPerEm) in 16.16 pixels per font unit, the rounding paragraph advances use, and shifted xbin/4 px right before rasterization; vertical positions stay whole pixels. Four horizontal bins follow Skia's subpixel glyph positioning (`SkStrikeSpec`/`SkGlyph` subpixel bins) and WebRender's glyph rasterizer: four masks per glyph bound the positioning error at 1/8 px. The cache indexes and evicts them through its own instance of `lib/containers/s3fifo_cache` (S3-FIFO, Yang et al., SOSP 2023; one linear-probing index with backward-shift deletion over resident and ghost keys): a hit increments a 2-bit frequency, new glyphs enter the small queue, and one-off glyphs leave it into the ghost queue. Entries used by the current frame carry an epoch pin; `render_begin` retires the previous frame by advancing the epoch after its `render_execute` has joined every worker, so no lock is needed and pins cost one store. Limits: 16,384 entries (the twelve faces hold 11,818 glyphs), 8 MiB of TLSF mask storage, 256x256 pixels per mask; exhaustion fails the frame through `render_overflow` instead of dropping text. Every glyph on screen is pinned for the frame, so the capacity covers the glyph counts of all three faces together (1,215 + 1,019 + 710 = 2,944) and their masks at the role sizes total about 0.3 MiB (from the glyph extents): no screen content can exhaust the cache. `make glyph-cache-test` compares every mask mapped from U+0021-U+024F and U+2500-U+257F of the TrueType and CFF fixtures at 12 and 24 px and of the three production faces at their role sizes with HarfBuzz hb-raster coverage: identical mask placement, maximum per-pixel difference 0.267 (Open Sans 12 px; production faces 0.137-0.216) against the derived 0.375 bound (four sampled rows per pixel plus the 1/8 px flattening bound) and mean 0.012-0.018 against 0.03. `make shape-render-test` checks, per role, that `shape_text` equals `hb_shape` (Inter kerning and contextual alternates, Plex Serif fi/ffl ligatures), that the role records and cell metrics match the derivation above, and that the pixels of an Inter label, a Plex Serif label and a Victor Mono cell row (ASCII, Latin-1, Greek, Cyrillic, a combining mark and box drawing) match a HarfBuzz-positioned hb-raster reference built with the guest's placement and clipping rules: maximum coverage difference 0.109-0.125 and mean 0.011-0.017; box drawing leaves no ink outside its row. `hb-view` is not installed on the reference host, so the reference is built from the same HarfBuzz library calls it would use.

Measured on the integrated production image (`size`) before the font change: the label path adds `lib/text/shape.o` 59,061, `lib/graphics/font_layout.o` 15,858, `lib/graphics/font.o` 13,520, `lib/graphics/path.o` 2,633, `lib/text/unicode_bidi.o` 24,785, `lib/text/unicode_script.o` 18,886 and `lib/text/unicode_normalization.o` 149,055 text bytes; the current face, cell and glyph cache sizes are given with the font roles above.

Path fills take a caller-owned `STRIP_WORK` record and buffer plus an explicit clip rectangle; `lib/graphics/path.asm` keeps no module scratch or global clip, so independent builds run concurrently, and a built record is read-only for `strip_fill_a8` / `strip_composite`, so tile workers may composite it into disjoint tiles at the same time. The renderer's scene commands (below) own every production path build. Glyph coverage converts the glyph cache's 24.8 outline arrays into one f32 line array and rasterises it with `strip_build` + `strip_fill_a8`. `lib/graphics/raster.asm` triangle coverage also has no production consumer and is linked only by its tests.

Scene commands (implemented, plan step B4; `runtime/render.asm`, kinds in `graphics.inc`). The ordered display list gains `PT_FILL` (DATA: a frame-arena scene path holding the flattened lines, the copied `BS` paint and, once built, its `STRIP_WORK`), `PT_PUSH_CLIP`/`PT_POP_CLIP`, `PT_PUSH_LAYER`/`PT_POP_LAYER` (opacity in the colour's alpha) and `PT_GLYPH_RUN` (DATA: {colour, count, face record, size, then {glyph cache entry or Cozette record, x, y 26.6 snapped to whole pixels, bitmap flag}}); `PT_PATH`, `PT_GLYPH_MASK` and `PT_BITMAP_GLYPH` are gone. API: `paint_fill(PATHREC, transform | 0, rule, BS)`, `paint_stroke(PATHREC, transform, STROKE_STYLE, BS)` (expanded in path space by `stroke_expand` with tolerance 0.09375 px / the transform's largest singular value, then transformed and filled nonzero), `paint_push_clip(PATHREC, transform, rule)`/`paint_pop_clip()`, `paint_push_layer(opacity)`/`paint_pop_layer()`, `paint_glyph_run(LAYOUT, line, x, y, face table)` (one run per maximal sequence of the line's glyphs sharing face, size and colour; the quarter-pixel rule of labels; unusable outlines become Cozette U+FFFD) and `paint_image_ex(IMAGE_DRAW)` (the source rect becomes a frame-arena sub-image and `IMAGE_PATTERN` with the inverse transform, and its quad is filled through it at the opacity). Memory: `render_init` allocates once, through `vmap_alloc`, a 16 MiB frame arena (`arena_init`; `render_begin` resets it), 1 MiB of coordinator line scratch (`RENDER_LINE_CAP` = 65,536 lines per path) and four render slots (tile state of about 81 KiB at 32-pixel tiles plus 4 MiB of `strip_build` scratch each); `RENDER_MAX_ITEMS` is 16,384. Arena, item, line or strip exhaustion, an invalid rule/paint/opacity, a pop without its push, more than 8 nested groups and a group left open at `render_prepare` set `render_overflow`, so the frame fails explicitly.

Builds: paths are flattened when painted, but strips are built only where needed. `render_prepare`'s counting pass records the dirty tiles each scene path meets; afterwards every such path gets the clip (those tiles ∩ its box ∩ its item clip ∩ the image) and paths of at most 256 lines are built on the coordinator, while longer ones become build nodes of the frame's task graph. `render_graph` emits a graph ([lib/containers/dag.inc](../lib/containers/dag.inc), run by `ui_task` through `exec_run` on the executor) for 32 or more dirty tiles or two or more long paths: one `RN_BUILD` node per long path, an `RN_JOIN` node after every build, and one `RN_TILES` node per run of up to 8 dirty tiles after the join, all `DAG_F_FRAME_PRIO`; smaller frames run `render_execute` serially. Glyph cache misses are rasterized in parallel too: a miss outlines the glyph, sizes and allocates its mask and queues the raster (`runtime/glyph_cache.asm`, mask-relative lines in a 2 MiB line pool); the graph runs one `RN_GLYPH` node per queued raster (`glyph_cache_raster` in the participant's strip scratch) before the join, and serial frames run `glyph_cache_flush` first. A raster whose strips do not fit fails its frame once (`render_overflow`); retirement then keeps the glyph as a negative entry, so later frames draw the Cozette fallback for it. This replaced the cache's static strip, strip buffer and line scratch. A build runs in its participant's render slot (`render_ts_base + cpu * render_ts_stride`, one slot per exec worker, sized by `render_init(participants)`) and copies the arrays tiles read (strips, row index, accumulator, alpha) into the arena under `render_arena_lock`, so scratch never outlives a build and peak arena use is the boundary-proportional strip data. Rejected: building at paint time (wastes work on undamaged regions and needs the damage-independent full clip), and per-path bound reservations (no tight a-priori bound on tiles).

Groups: the coordinator keeps the open-group stack; every content item's box ∩ item clip joins the innermost group's bounds, and at the pop both markers receive those bounds, so exactly the tiles some content touches process the group. Inside a clip group each item's clip rect is also intersected with the clip path's bounds. Each tile (worker-private slot state) keeps up to 8 A8 clip masks and 8 PREMUL16 layers (`IMG_FMT_PREMUL16`, the linear premultiplied UNORM16 working format, now a `BLEND_SPAN` destination). `paint_push_clip(rdi=CLIP_ENTRY array, esi=count)` (graphics.inc `CE_*`: PATHREC, transform, rule per entry) builds one clip level from a union: the head entry's scene path carries the union of the entries' boxes and an `SP_NEXT` chain, every member is planned and built like the head (same tile range and strip clip), and the tile mask is the first entry's coverage c with each further entry's coverage a joined as 255 − round((255 − c)(255 − a)/255), the source-over union SVG / CSS Masking clip paths require (each child with its own clip-rule). A clip mask is that union coverage times the enclosing clip of the same layer level, intersected in u8 as round(a·b/255); a layer's clip level starts empty and the clips open at its push scale it once when it composites (`image_premul16_mul` by opacity × coverage, then `BLEND_SRC_PREMUL`), so anti-aliased clip edges are never applied twice. While no group is open in a tile, items take the direct kernels (`image_fill_image`, `image_blend_image`, `strip_composite`, `image_blit`, `image_blend_mask`); inside groups every item becomes a u8 coverage tile (rect, `strip_coverage`, glyph mask, Cozette bits via `cozette_coverage`) multiplied by the level's clip and blended through `image_blend_span` into the top layer or the image, and images blit into a PREMUL16 tile first. Source-over onto a transparent layer is exact, so a group of opacity 255 or a clip covering everything reproduces direct drawing byte for byte. Cozette fallbacks are coverage 255 blended with the item colour on every target format.

Verification: `make scene-test` renders 60 random scenes per tile size (16, 32, 64) with self-intersecting fills under both rules, 300-vertex stars that become parallel build jobs, rects and blends, and clip/layer nesting to depth 6, sequentially and as the `render_graph` task graph on three host exec workers (`tests/host_exec.c`); results must be byte-identical and within 1 LSB of a double-precision reference compositor that uses the rasterizer's u8 coverage (checked separately by `strip-test`) and the clip-intersection rule above. It also checks byte-exact equivalence of gradient fills, transformed images and paragraph glyph runs inside a layer of opacity 255 and a full clip, `paint_image_ex` against texel source-over, `paint_glyph_run` against glyph cache masks at the quarter-pixel rule, `paint_stroke` (all joins and caps, dashes, a transform) against `stroke_expand` outlines, and the misuse errors. Measured: max |Δ| 1 LSB in every case on all three tile sizes; the test fails with differences above 100 LSB when the reference ignores clip nesting. `make render-bench` reports a 1000-path SVG-like scene (cubic blobs and polygons, solid and gradient fills, 200 strokes, a clip group every 20 paths, a layer every 100) at 1920×1080; measured on the host (rdtsc, best of 8, sequential tiles, other builds running concurrently), 32-pixel tiles: painting (flattening and stroke expansion) 12.4 M cycles, `render_frame` (strip builds and tiles) 199 M cycles; 16- and 64-pixel tiles 212 M and 241 M. Nearly all of that scene's content sits inside clip groups, so it measures the coverage-tile path; no gate is set.

The renderer uses the same assembly routines in both images, but the reference pixels and self-test entry are emitted only for host graphics tests and boot diagnostics. `size` reports 33,232 fewer BSS bytes and 2,862 fewer text bytes in the ordinary renderer object than in its diagnostic counterpart (B4 tree: 151,226 text and 3,546,196 BSS bytes; the item array grew to 16,384 records and the frame arena, line scratch and render slots are vmap pages, not BSS).

`tools/cozette_strike.c` generates the fallback strike (`assets/cozette-full.inc`, an untracked build product) from the pinned `assets/cozette-1.30.0.bdf`, and `make cozette-strike-test` checks the assembled records and bitmaps against an independent parse of the BDF and runs the guest lookup. The host generator checks the pinned SHA-256 and uses [Adobe's BDF 2.2 bitmap and bearing conventions](https://adobe-type-tools.github.io/font-tech-notes/pdfs/5005.BDF_Spec.pdf). Extraction takes linear time and space in the pinned source size and does not run in the guest.

Fallback glyphs preserve the strike's signed bearings and advances. The pinned BDF has 6,046 glyphs: 4,891 advance by six pixels and 1,152 by twelve; the remaining advances are 0, 7 and 13. Of those glyphs, 16 have a negative left bearing and 1,120 extend beyond eight pixels to the right of their origin. These are measurements of the upstream BDF (SHA-256 `8d740166af3a14053773ac7a8846bf288c8818a44f73ab28d4725d91b03a5639`), not renderer benchmarks.

The host build generates the 138,351-byte immutable fallback strike from the pinned BDF. A label or paragraph-line fallback decodes and looks up each scalar once, then records its borrowed strike record and ink bounds in the glyph run. For G glyphs in the strike and k scalars, preparation costs O(k log G) and tile execution does not repeat UTF-8 decoding or lookup.

The strike is a sorted scalar index into packed bitmap rows for the whole repertoire, including private-use glyphs: lookup is O(log G) for G indexed glyphs, and the immutable asset costs O(G + B) bytes for records and B bitmap bytes, without a Unicode-sized direct table. The renderer's self-test (`gfx-test` and the boot diagnostics) draws U+4E00 from the strike in a sans label and in a monospace label whose glyph crosses a tile edge, and `make shape-render-test` draws it in a monospace paragraph line.

Inkless glyphs (spaces) advance the pen without adding a run entry. An unclipped glyph tail-calls the mask with its immutable bitmap; only a partially clipped glyph takes stack scratch for the filtered rows. Both glyph paths use constant work per glyph.

Ctrl state for queued printable input is captured when the device event is decoded, rather than later when the shell dequeues it. This preserves a chord when key press and release arrive in the same drain.

The shell and palette group device snapshots under `input-`: `input-pointer` reports mapped coordinates, held buttons and wheel state, and `input-touch` reports the current contact frame. These commands inspect input without mutating documents or consuming the pointer deltas.

Pointer motion can still coalesce, but the ordinary Virtio input drain yields immediately after a changed button bit. Later events stay queued (the event queue is a ring-owner queue: input takes used (slot, length) pairs in device order into the event page and handles each 8-byte event in its fixed slot; pairs after the edge stay taken but unhandled and their slots unpublished); the BSP lets the UI and application consume the edge, then resumes those pairs without sleeping and republishes each handled batch with one notification. This preserves position, press and release order without another queue or event copy ([Virtio input][R68], [QEMU's report delivery][R69]). Quiesce drains without yielding because it will reset input before resuming the workspace. The QEMU click probe injects motion, press and release together and requires the click to activate the visible control.

Structured results can be passed directly to another operation as a shared record or borrowed span. A pipeline that genuinely streams large data can use a bounded buffer between concurrently scheduled work; a simple composition of two functions remains two calls.

### Feature inventory

| Capability | Native implementation path | Completion criterion |
|---|---|---|
| Desktop/workspace | Direct view composition and shared application state | Interactive editing, move/resize/focus, responsive under I/O |
| Content browser | Persistent object/name indexes and preview routines | Search, open, move, rename, snapshot, restore, export |
| Text/code editor | Persistent piece tree (implemented), shaping/layout, incremental syntax state | Unicode-aware edits, undo, durable save, large-document navigation |
| Image/media tools | First-party decoding, software graphics, mixer/capture | View/edit images, record/play audio, synchronized media timing |
| Network and web tools | Direct connections, DNS, authenticated native/HTTPS transport, HTTP bodies and Brotli/gzip | Complete bounded transfers, coding negotiation, independent decode checks and inspectable failures |
| Settings | Typed persistent records committed atomically | Validation, explicit application, recovery after interruption |
| System inspector | Direct snapshots of counters and state | CPU/memory/queue/connection/storage visibility without stopping the OS |
| Development workbench | Assembly editor, assembler, linker/image creation, debugger | Build and test first-party components from inside the OS |
| Recovery/backup | Snapshot catalog, checker, native import/export | Restore verified content after intentional faults |

A general browser, JavaScript engine, full document-suite compatibility, virtual machines, and arbitrary third-party application execution are separate products. They are not silently counted as existing features or prerequisites for a useful complete OS. If required, implement their engines in assembly with dedicated designs and workload budgets; never hide them behind “use a library later.”

### Persistence and updates

Keep configuration as native typed data with validation and atomic replacement. No daemon is needed to read and forward settings that ordinary code can inspect directly. Cache parsed state only when it saves measurable work; invalidate it with the committed revision.

Since all code is globally rebuilt, use whole-image updates with an exact build identity. For host-PVH boot, the host selects the image. Native tools may produce and verify the replacement image, but cannot promise a guest-only boot update when QEMU's next `-kernel` argument remains under host control.

An update workflow must preserve a known-good boot image and separate it from user data. A signed image manifest checks origin/integrity when that threat is in scope; it cannot protect against a malicious host or an already privileged malicious guest component.

There is no binary or persistent-format compatibility commitment. Change producers, consumers, fixtures and layouts together; no old-format reader, conversion shim, or format-migration framework is required. Commit sequencing and integrity checks remain because they establish present durability and correctness.

### Power and lifecycle

For this fixed virtual machine, keep the narrow ACPI/table implementation, any bounded AML subset required by the selected generation/power devices, and the explicit q35 shutdown/reset contract described in platform initialization.

Host pause/resume, saved-state restore, and clone deserve tests even without physical sleep states. On resume, revalidate device/time assumptions and refresh entropy when state may have repeated. Do not build S3 laptop suspend, battery drivers, thermal governors, or CPU frequency policy for hardware that is not part of this target.

### Native assembler linker and inspection tools

The development workbench is part of the complete native environment. Its assembler reads source documents directly, tokenizes with bounded expansion state, resolves symbols and emits the one selected object/image representation. A flat symbol hash table is appropriate for exact-name lookup; deterministic output ordering comes from source order or an explicit sorted pass, not hash iteration order.

Current assembler and disassembler (`system/toolchain/`): `assembler.asm` lexes the caller's source in place through a text view (`A_VIEW`). Names that macro expansion generates (`local` labels) live in a separate arena after the source, so the source is not copied into private storage. The lexer runs in `AL_M_SKIP_TRIVIA` mode: it skips spaces and comments while scanning the source and writes each kept token once, straight into its final slot, so there is no second pass to compact the token array. Keywords are classified once at lex time against a static perfect-hash table, `tc_keywords.inc`. `tools/gen_tc_keywords.c` generates that table with the CHD algorithm (Belazzougui, Botelho and Dietzfelbinger, "Hash, displace, and compress", ESA 2009), and `make tables-verify` checks it. A lookup costs one hash of the lowercased token, one displacement load, one slot load and a byte comparison. The token's flag bits carry the slot index, so later classifications do not repeat the lookup. `disasm.asm` dispatches each primary opcode through `d_primary`, a static 256-entry handler table (2 KiB of `.rodata`), replacing a linear opcode-list scan. Two-byte `0F` opcodes use a short compare chain.

Keep forward-reference fixups as compact records containing location, width, expression/symbol reference and signedness/range rule. Report unresolved and out-of-range values with source revision and byte range. Instruction encoding follows the selected Intel ISA, including prefix/addressing constraints; no external assembler library is linked into the native tool.

Define macro/include evaluation with explicit input dependencies, depth/work limits and reproducible expansion. A self-hosted build must not depend on whichever source view happened to be edited halfway through assembly. Capture one immutable revision of all inputs, record its identity, and commit outputs and diagnostics as one build result.

For instruction relaxation, use a finite monotone widening policy or another proven terminating scheme. Alignment and forward branches can invalidate a naive “two passes are always enough” assumption. Expose precise diagnostics when an encoding cannot fit. Optimization of branch forms must not introduce nondeterministic build output.

The linker lays out named image regions, applies checked relocations, generates the PVH note and exports the source/symbol/layout metadata used by debugging. It checks W^X segment intent, entry reachability, alignment and address widths. A build may change every native call site together; no dynamic symbol ABI or application loader compatibility machinery is required.

The current in-guest linker emits a flat image, not the PVH boot artifact. Its image pass walks placed sections in address order, copying initialized bytes and clearing only alignment gaps and zero-fill suffixes. This takes linear time in the image size, uses no additional scratch and avoids a preliminary write over every initialized byte. Relocations are applied only after materialization.

The boot toolchain probe borrows one 327-page extent (1,038,208-byte workspace plus 299,264-byte self-test scratch) for its workspace and scratch and returns it before starting the workspace shell; it retains no separate static copy. `size system/kernel.o kernel.elf` measured a 724,992-byte reduction in linked BSS.

The scheduler, audio codec, TLS, and toolchain boot probes also borrow and release a 16-page stack per invocation. The boot stack retains only the toolchain request record while its probe runs; no alternate test stack remains reserved. This removed another 65,536 bytes of linked BSS.

Boot probes remain explicitly ordered at their initialization dependencies. Direct-call sites share one serial status reporter rather than embedding a copy of its pass/fail branching in each probe; probes requiring wide stacks use the same stack borrowing routine.

The boot gate requires a terminal `PASS` from each of the 25 ring-0 probes, in initialization order, as well as workspace readiness. A missing probe or a missing result is an error even if nothing prints `FAIL`.

Ordinary startup uses `kernel.elf` and does not run this diagnostic campaign. `check-guest`, `net-tcp-test`, and the fault-injecting blob presentation probe use `tests/kernel_boot_checks.elf`, which adds the probes at the same native initialization points without a runtime switch. The cooperative scheduler experiment links only into that diagnostic artifact until it has a production consumer. TCP table and congestion-control diagnostics run before DHCP only in that artifact, removing the production driver's upward references to application commands and another 12,288 bytes of driver BSS. The remaining QEMU probes exercise the ordinary image. In the initial kernel-only split, three interleaved runs per image with identical QEMU/KVM options measured a median of 2.229 s for ordinary launch through shell readiness (including scratch disk copy) versus 5.370 s with diagnostics; the ordinary image used 3,728 fewer text bytes and 11,008 fewer BSS bytes.

One-CPU machines (`make check-guest-smp1`). The boot checks run on the BSP before its run queue starts in `workspace_start`. With no AP, no task runs until they return. The checks that wait on a task therefore report `SKIP one CPU` (`BOOT_ONE_CPU`, defs.inc): sched share, sched ymm, sched deadline, time smp, console lines, image cache (decodes run on tasks) and debugger. `tests/boot_probe.c` accepts that status only when the MADT reported one CPU; with more CPUs it is a failure. A single CPU has no cross-CPU behaviour to test, and the same checks run in full at `-smp 2` and above.

This run exposed a real scheduler bug. `sched_wake` of a task pinned to the BSP during the boot checks set `CPU_RESCHED` on a queue that had not started. The next ticket-lock release then ran `schedule` from the boot stack with no current task: `RQ_CURR` was 0, and `serial_line_flush` read `T_LINEP` from address 0, faulting with a general-protection fault. `sched_wake` now only queues on a queue that has not started; the task runs once `sched_cpu_init` starts it, and no reschedule is left pending.

The storage crash campaign and incremental backup fixture also exist only in the diagnostic image. Both images assemble the same filesystem logic; only the diagnostic image can substitute a RAM backend for fault injection. In `kernel.elf`, filesystem I/O branches directly to the Virtio block adapters, with no mutable backend slots. `size` measured 266,240 fewer BSS bytes and 6,672 fewer text bytes for the production image after this split; `nm` found the fixture entry points only in the diagnostic image, and `objdump` confirmed the direct production `fs_sync` branch.

The guest probes wait for workspace readiness, not an unrelated allocator message. The idle loop does not sample or print free pages; the workspace memory operation reads those counters on demand.

Placement rejects address overflow both when aligning a section start and when computing its exclusive end. Symbol and entry validation also precede materialization, so those failures leave image bytes untouched. Relocation and debug failures can occur after materialization; the linker reports zero image size and no entry instead of publishing the invalid image.

Relocations evaluate unsigned symbol and place addresses with a signed addend at double width before narrowing. Absolute results must fit their unsigned destination; PC-relative results must fit signed 32 bits. Unknown relocation types are format errors, not aliases for the PC-relative encoding. Each relocation uses constant work after symbol resolution, with no additional allocation.

Global export construction and external relocation lookup use one insert-only linear-probing index. Xor-folded [FNV-1a](https://www.rfc-editor.org/rfc/rfc9923.html) selects the bucket; a full byte comparison establishes equality. Packing a linker symbol index plus one into each 16-bit bucket doubles the slot count without growing the previous 4 KiB workspace. Maximum load is one half, and there are no deletions or tombstones. For length $L$ and well-distributed names, resolution is expected $O(L)$ per symbol rather than a complete export scan; colliding input can still take $O(GL)$ for $G$ exports. The small fixed cap bounds that worst case. See [Bender et al. on linear probing and clustering](https://arxiv.org/abs/2107.01250). The workspace probe covers two distinct exports that collide in the final bucket and verifies both emitted call displacements.

Each 32-byte resolved symbol records a borrowed name span validated once against the object string table and the native identifier limit. Hashing, equality checks, and debug emission use that span directly; they no longer reconstruct and rescan it through object and symbol indices. Validation is linear in total symbol-name bytes and does not copy names into a second table.

The shell exposes this operation as `compose-image <output> <object> [object...]`. It borrows up to eight object spans from one 64 KiB input buffer and invokes the native linker once. The object list adds 128 bytes of pointer and length storage; it does not allocate one full buffer per object.

`assemble-object` and `compose-image` share one 64 KiB output span. Each synchronous command stores its artifact before returning. Neither command requests an optional sidecar it does not store or read; the assembler still preserves the object's native metadata. Removing the redundant output buffer and unused sidecar scratch reduced `apps/app.o` BSS from 6,654,848 to 6,556,544 bytes (`size`, FASM 1.73.35).

`compare-documents` and catalog publication borrow the same 1 MiB workspace scratch during their direct calls. They cannot run concurrently in the workspace owner; neither retains the scratch on return. Their result records remain separate. `size apps/app.o` reports 5,507,968 bytes of BSS after consolidation, exactly 1 MiB less than before.

The fixed-input `argon2id-sample` operation reserves exactly 64 KiB for its 64-block, single-lane request. The immutable parameter record and workspace size derive from the same constant, and the native hash routine validates the supplied capacity. Replacing the former 1 MiB reservation and mutable parameters removed another 983,056 bytes of `apps/app.o` BSS.

The inspector reads existing live records through bounded snapshots and known locks. It displays allocation ownership, CPU work, queue depth, transfer state, storage generations and media budgets directly. Snapshotting counters is useful synchronization; serializing all state through a monitoring service is not.

Provide a native hex/data inspector, disassembler, memory/view debugger, filesystem checker interface and deterministic test runner. Because all code is ring 0, breakpoints and arbitrary writes are powerful whole-system operations. A stopped-machine debugging mode must say whether other CPUs/devices are still running before it labels memory “consistent.”

## System lifecycle

### Explicit transitions

Lifecycle policy lives in the whole-image coordinator in `system/`, not in the idle loop. A separate lifecycle runtime singleton owns a named ticket lock for transitions, a lock-free effect gate, the request slot, a 64-bit identity generation, the host-checkpoint result and a fixed participant table. The concrete states are running, quiescing, checkpointable, suspended, resumed, stopped, failed, cancelled and uncertain. Only the coordinator advances state through the runtime's checked transition operations; IRQs and applications publish a request. Requesting a transition cannot power off the platform while unrelated state is still live.

The runtime (`runtime/lifecycle.asm`) is the single owner of lifecycle state: one static record, no context argument. It exposes `life_init`, `life_request`, `life_cancel`, `life_advance`, `life_gate`, `life_generation`, the participant progress operations (`life_enter_next`/`life_enter_done`, `life_leave_begin`/`life_leave_next`/`life_leave_done`) over a fixed table indexed by `LC_IDX_*`, and `life_snapshot`; the coordinator keeps no progress of its own. `life_gate` is a single atomic state load used by poll, transmit and present leaf paths; it takes no lock and allocates nothing. State mutation uses the ticket lock and never holds it across a subsystem call. Every subsystem that must quiesce has a fixed participant record with entered/left/failed state, completion code and generation.

The coordinator uses direct ordered calls to known subsystem operations. Quiescence order is one flush through the mounted storage backend (`fs_sync`), input drain, network egress gate, clock/timer domain, entropy gate, then display gate. Successful filesystem mutations already flush data before publishing the anchor and flush the anchor before returning; application save paths do not flush a third time. Re-open is the reverse: display repaint, VM-generation refresh plus DRBG reseed, RTC association invalidation plus timer re-arm, network reopen, input reset, with storage remaining consistent. A plugin shutdown registry or opaque callback graph would conceal these dependencies. Subsystems expose their own state and completion operations downward to the caller; they never import the global coordinator to request the next phase.

Host checkpointing is an explicit call/ack. `lifecycle_host_set(fn, arg)` registers the host-controlled gate; the coordinator calls `fn(arg, generation, budget_ns)` and accepts only `0 ack`. Refusal, timeout, an absent handler, or an ack that exceeds the pause budget yields `uncertain`/`unsupported`, never `suspended`. The refused/timed-out result is retained in the checkpoint record; participants are reopened and the guest returns to running. A leave failure remains failed until `lifecycle_recover` retries the re-open. `lifecycle_set_pause_limit` bounds quiescence and checkpoint time; the coordinator marks a bounded-pause failure instead of catching up without limit. No host pause or migration is simulated when no host handler exists.

| Transition | Required behavior | Failure behavior |
|---|---|---|
| Close a view/app | Reject new actions, cancel view jobs, release pins after completion, retain shared documents used elsewhere | Report pending/failed save; do not reclaim active device/job memory |
| Normal shutdown | Stop producers, finish chosen saves/recordings, flush storage, quiesce devices, stop timed work, call platform shutdown | Remain in a diagnosable stopped/failed state when durability cannot be established |
| Queue/device recovery | Gate submissions, retain request buffers, acknowledge reset, rebuild queue, complete affected operations explicitly | Quarantine ownership if reset fails; do not claim canceled DMA is finished |
| Long host pause | Reconcile clocks/deadlines, media discontinuity, external connection state, and queued work | Resume bounded useful work; avoid an unbounded catch-up burst |
| Host checkpoint | Reach checkpointable only after every participant records completion, call the registered host gate, then suspend | Refused/timed-out/unsupported gate ends in uncertain; participants are reopened with the failure retained in the checkpoint record, never reported as suspended |
| Resume | Enter resumed, discard stale LAPIC wakes, invalidate the RTC association, reseed the DRBG, refresh VM generation ID, reopen network/input/display | Leave failures remain failed and keep the effect gate closed |
| Clone | Run the checkpoint gate, then renew operational identity and ephemeral state under the same re-open path | Do not reuse another live instance's nonce/connection state |
| Coordinated snapshot restore | Enter resume gate, detect generation change, discard uncertain external state, obtain fresh entropy, rekey, rebuild timing estimates | Keep external secure output gated until complete |
| Whole-image update | Build/test complete image, verify required hardware contract, host selects next boot image | Keep the last known-good image; no binary compatibility loader |

Applications do not call platform power actions directly. The shell and palette expose one `lifecycle` operation for status, request (`suspend`, `clone`, `shutdown`, `reboot`), cancel, resume, and recover. A shutdown or reboot request goes through the same ordered coordinator on `lifecycle_task` before `acpi_shutdown` or `acpi_reset` is called once. There are no standalone power aliases and no command implying that the guest can perform a host migration by itself.

The selected QEMU q35 ACPI device implements soft-off with `SLP_TYP=0`. The final PM1a control write changes only the sleep type and enable fields. The guest power probe verifies a reboot returns to the workspace and remounts the saved document, then observes QEMU's `shutdown` state; neither test accepts only the shell's request acknowledgement. [QEMU PM1 control implementation](https://github.com/qemu/qemu/blob/master/hw/acpi/core.c)

### Shutdown ordering

1. Close the effect gate by beginning the request; new external effects are blocked while ordinary request submission remains observable in the request slot.
2. Flush the filesystem transaction root and block queue.
3. Drain input, close the network egress gate, stop the timer domain so no LAPIC wake re-arms, close the entropy gate, and close display presentation.
4. Record every participant's completion or failure; enter stopped only when all required participants completed.
5. Perform the platform shutdown/reset operation once, from the coordinator.
6. Keep a failed participant and its diagnostic code visible instead of claiming success.

The coordinator holds its state lock only for short transitions, never throughout all these waits. Subsystems expose completion records that use the same park/wake mechanism as ordinary work. Deadline expiry changes the reported result; it does not make incomplete writes durable or authorize freeing DMA backing. The coordinator runs on its own BSP owner task, `lifecycle_task` in `system/work_dispatch.asm`, which parks on `lc_task_wait` (completed by the SCI, lifecycle requests and owners reaching the gate). The gate is a safepoint: while `life_gate` is closed, every member owner parks in `gate_hold`, and `lifecycle_task` runs no transition step until every bit in `gate_members` is parked there, so participant callbacks touch their state with ownership handed over for exactly that interval. `net_task`, `input_task` and `ui_task` are permanent members (`GATE_NET`, `GATE_INPUT`, `GATE_UI`); the audio and media owners join with `gate_register(WAIT, GATE_AUDIO | GATE_MEDIA bit)` while they run and leave with `gate_unregister`, which wakes the coordinator so a pending transition re-evaluates the parked set. `gate_lock` orders membership changes against `gate_wake`, so a departed owner's WAIT is never completed. While `lifecycle_tick` reports progress the task yields instead of parking with a timeout, because the timer domain may already be stopped.

### Restore and secure state

Suspending this QEMU-targeted system means a coordinated guest quiescence plus a host pause/checkpoint. The coordinator gates submissions, settles durable work, quiesces device ownership, and reaches checkpointable only after all six participant records complete. The host resumes through the explicit gate before external effects are re-enabled. This is a normal lifecycle operation; it does not infer physical ACPI S3 hardware support from a virtual-machine pause. A pause without generation change still requires clock/deadline/media reconciliation; restore and clone additionally require the security renewal below.

VM generation ID is a host-provided change signal. It is not secret entropy and does not itself reseed a generator safely. The supported snapshot procedure quiesces external operations before capture and resumes through a gate that renews entropy, sessions, nonce allocation, and clock relationships before external effects continue. The entropy participant refreshes the VM generation ID and reseeds the DRBG; a failed reseed keeps the gate closed and the transition failed. QEMU documents the signal and host requirements; the policy is native. [R55]

The pinned direct-boot QEMU guest seeds a dedicated, aligned generation slot from `etc/vmgenid_guid` and registers its physical address with the synchronous fw_cfg DMA write to `etc/vmgenid_addr` (`platform/vmgenid.asm`). QEMU writes that slot on restore and raises GPE0 bit 5 through the SCI (`\_GPE._E05`, `hw/acpi/vmgenid.c`). `vmgenid_init` arms the GPE with `acpi_gpe_enable`; the SCI handler masks it (`acpi_sci_gpe`), and `vmgenid_event` on `lifecycle_task` takes and re-arms it (`acpi_gpe_take`). The task then compares the slot with its last observation in constant time and space; there is no polling. A change seen while the gate is closed is applied once it reopens. This is a direct QEMU handoff, not a general ACPI VM generation driver. The shell reports the last observation and does not consume changes.

There is a hard boundary here: a guest-only “check ID, then emit” sequence cannot make an arbitrary host rollback atomic with an external side effect. A host can restore between those instructions. Supported secure restore therefore requires host-controlled quiescence and egress gating until the guest resumes through its renewal boundary. This uses the selected host control procedure; it is not a new general guest protocol/schema layer. Uncoordinated raw memory snapshots cannot be advertised as safe secure checkpoints. This image therefore leaves the host gate unregistered by default; requests end in explicit `uncertain` rather than a fabricated suspend.

Preserve user content and intentionally retained pairing records on clone. Renew operational instance identity, ephemeral session keys, and nonce counters under the host-controlled gate. Decide explicitly whether the clone receives a distinct long-term peer identity before permitting connections. Storage content has checksums and reachability state, not encryption keys or storage nonce allocation.

Clock recovery compares the available guest/device/host observations, marks discontinuities, expires genuinely stale work, and re-arms useful deadlines. The clock participant stops the timer domain, discards stale LAPIC wake programming, invalidates the RTC wall/monotonic association, increments the clock generation and arms the next expiry (or the coarse tick) after resume. Do not deliver thousands of repeated keyboard/audio actions to “catch up.” Input resume clears held keys, modifiers and pointer buttons while retaining already accepted character input. Pending requests whose external result is uncertain are reported as uncertain or reissued only under a concrete idempotence rule. Retrying a durable commit, a network transfer, and a UI refresh have different consequences.

### Update and representation policy

Native applications, library layouts, build tools, and stored representations may change together. There is no supported old executable/data contract or format-migration obligation. Rebuild producers, consumers, fixtures, and generated tables atomically. Do not add version tags, old readers, conversion shims, or protocol schemas to make such changes coexist. Keep commit sequencing and integrity checks because they solve present crash/lifetime problems.

The host chooses the PVH image passed to QEMU. A native builder can produce and verify an image, but writing it into a guest filesystem does not change the host's next boot command. Keep host handoff explicit and reproducible. The same principle applies to host-controlled checkpoint/restore: a guest function cannot guarantee an action only the host controls. [R22]

## Host integration and QEMU tooling

### Declared launch profile

The following is the target configuration for the planned desktop implementation. It uses the device names and key properties checked against the installed QEMU 11.1.3. The command requires an existing `kernel.elf` and native disk image; it is not a claim that the current image implements every listed device.

```sh
qemu-system-x86_64 \
  -machine pc-q35-11.1,i8042=off,hpet=on \
  -accel kvm,kernel-irqchip=on -cpu host -m 2G -smp 4 -nodefaults \
  -kernel kernel.elf -no-reboot -no-shutdown \
  -serial file:serial.log \
  -qmp unix:qmp.sock,server=on,wait=off \
  -drive if=none,id=blk,file=disk.img,format=raw,cache=writeback \
  -device virtio-blk-pci-non-transitional,id=blk0,drive=blk,num-queues=1,queue-size=256,vectors=2 \
  -device virtio-gpu-pci,id=gpu0,disable-legacy=on,max_outputs=1,vectors=3 \
  -netdev user,id=net0 \
  -device virtio-net-pci-non-transitional,id=nic0,netdev=net0,vectors=3 \
  -device virtio-keyboard-pci,id=kbd0,disable-legacy=on,vectors=2 \
  -device virtio-tablet-pci,id=ptr0,disable-legacy=on,vectors=2 \
  -audiodev pipewire,id=audio0 \
  -device virtio-sound-pci,id=snd0,disable-legacy=on,audiodev=audio0,streams=2,vectors=5 \
  -object rng-builtin,id=rng0 \
  -device virtio-rng-pci-non-transitional,id=entropy0,rng=rng0,vectors=2 \
  -device virtio-rtc-pci,id=wall0 \
  -device pvpanic-pci,id=panic0 \
  -device vmgenid,guid=auto \
  -display gtk,gl=off
```

KVM is the only reference accelerator. `/dev/kvm` must be present and readable; the host CPU and kernel must support x2APIC and the KVM in-kernel irqchip; and the release manifest must record the host CPU model and CPUID features used by the image. A TCG launch is diagnostic only and is not behavior evidence for the reference contract.

The construction check omitted `-kernel` and used `-S`, `-display none`, a `none` audio backend, a disposable disk and QMP on standard input. QEMU returned exit 0, reported the machine stopped in `prelaunch`, and enumerated the nine named PCI devices from block through panic. PipeWire/GTK availability was checked through help output, but audible output, display interaction and guest protocol behavior were not exercised by that check. The release workflow must validate the actual interactive backend separately.

Keep the normal profile, deterministic device-peer profile and SMP load profile as explicit development configurations with stated purposes. They do not require separate guest APIs. Record the QEMU executable hash, host CPU/CPUID report, KVM module parameters, firmware identity, machine version, backend selections and negotiated device features with each performance result. `-cpu host` is acceptable only together with that manifest.

For disk durability tests, use a persistent disposable test image and a backend that honors flushes. For destructive exploration or unrelated protocol fixtures, a disposable overlay is convenient. A snapshot overlay is not a measurement of native-volume durability to its base image.

`make disk.img` provisions the development disk with `tools/disk_image`, host development equipment that does not reimplement the volume format: it links the BOOT_DIAGNOSTICS host build of `runtime/fs.asm` with the `tests/fs_host.c` block-device double over a zeroed host buffer, so `fs_init` takes the guest's own blank-media path (`fs_format` of min(image blocks, 32768) blocks, volume header published last). It then creates each `DISK_IMAGE_DOCS` entry (the bundled notebook fixtures, `/bbb.webm` and `/bbb-credit.txt`) in collection 1 with type 1 through `fs_create` and `fs_replace`, the calls the shell's document commands make. Before the whole 64 MiB image is written to a temporary file, synced and renamed into place, `fs_check` must pass and `fs_sync` must complete. The first guest boot therefore reports `fs mounted generation`, not `fs formatted`. `disk-image-test` mounts a freshly built image through `fs_init`'s volume-header path. It compares every document byte for byte, runs `fs_check`, and requires that mounting wrote nothing. It also requires that a header with a bad CRC is refused and left unaltered rather than reformatted. The blank-media provisioning path keeps its own guest check (`storage-mount-probe-test`, which boots a blank image). The build provisions a missing image only. Changes to the tool or fixtures do not overwrite an existing guest disk.

### Host control is outside the guest architecture

QMP is the host test/control interface. Use it to negotiate capabilities, inspect device/run state, inject input, request display captures, control pause/resume and observe panic/shutdown events. The assembly guest does not need a QMP parser merely because the host harness uses QMP. An externally running first-party harness is itself assembly when it becomes a maintained project component. [QMP reference][R83]

Test orchestration correlates command IDs and asynchronous events and checks individual results. A returned command acknowledgement is not the same as completion of a requested guest operation. Preserve stderr, serial records and machine identity with a failing fixture. Do not infer success from an orchestration program reaching its final instruction.

Keep the existing serial output independent of the graphical workspace. Add a compact framed diagnostic mode with length, record type, build identity and checksum when machine-readable output is needed. Its parser has a bounded maximum frame length and can regain framing after corruption. There is no terminal device abstraction in the guest application model.

Add pvpanic-pci to the fatal path. Read its supported event bits, write only the event this guest can report, and let the host capture a dump or stop the VM. Its PCI BAR provides a tiny register interface; it does not carry the dump itself. A panic record remains in a preallocated RAM/serial buffer for inspection. [QEMU pvpanic][R82]

### Debugging deterministic experiments and crash models

Use the QEMU gdbstub for early entry, instruction-level execution, register inspection and watchpoints. Keep a symbol map, source positions and record-layout metadata from the exact image. A native debugger can later reuse that metadata directly. Ordinary guest assertions include the owning context and relevant resource identities, not just an unexplained address.

QTest is useful for studying a device model and driving register/memory interactions without relying on a complete guest. Its protocol can also control virtual time in its supported mode. It does not establish that the assembly driver's interrupt entry, locking and stack state are correct. Run guest integration tests in addition to device-model fixtures. No libqtest/libqos code is imported into the guest or first-party assembly tools. [QTest][R84]

Use QEMU `blkdebug` to inject selected read/write/flush errors and controlled operation order. It is a useful error-path tool, not a complete simulation of every storage power-loss/torn-write pattern. The filesystem crash model also needs a first-party test device/image model that records submitted writes and explicitly decides which bytes become durable before a simulated crash. [Block error injection][R85]

Keep external-event replay separate from multithreaded KVM stress. QEMU record/replay and icount are TCG-only diagnostic tools; they may reproduce an accepted external-event sequence but are not the KVM reference. Concurrent host scheduling and data races require repeated SMP workloads and injected interleavings under KVM. Compare state invariants and outputs, not only serial timing. [Instruction counting][R56], [Replay][R57]

### Pause resume clone and updates

Differentiate host pause from guest shutdown and a restored memory image from a fresh boot using old disk data. After a long pause, network leases, peers, audio buffers and host wall time may have changed while guest monotonic progress did not. Revalidate those external relationships before continuing an operation whose deadline or identity depended on them.

For supported memory snapshots, use a coordinated quiescent checkpoint: stop new external operations, settle or explicitly mark uncertain I/O, hold secure sessions at the defined boundary, and record the guest state required by the host resume procedure. On restore/clone, generation change and fresh entropy gate external secure activity. The detailed cryptographic lifecycle rules still apply. A raw host memory snapshot taken at an arbitrary instruction is not automatically a safe cryptographic checkpoint.

For whole-image updates, preserve a known-good image and verify the new image and its hardware/data assumptions before switching the host's next PVH boot input. There is no old-image or data-format compatibility layer. The guest cannot change which file the host passes to `-kernel` by pretending a write to its filesystem is an installed boot image. Make the host handoff an explicit operation with a recoverable result.

### Devices considered beyond the selected set

| QEMU/virtio family | Useful capability | Decision |
|---|---|---|
| virtio-console / virtio-serial | Multiple host/guest byte channels | Existing serial diagnostics and the native network-transfer path cover the reference needs; add a specific channel only for an actual integration such as host clipboard |
| vsock | Host/guest connection transport | Would duplicate a working external transfer path here; no internal service architecture is built around it |
| virtio-fs / 9p | Expose host directory semantics | Native storage remains authoritative; explicit import/export avoids adopting foreign filesystem behavior and daemon dependencies |
| virtio-balloon / virtio-mem | Host-driven memory reclamation or resizing | Fixed RAM is selected; dynamic-memory policy would need real reclaim/mapping guarantees before enabling it |
| virtio-pmem | Host-backed persistent-memory mapping | Not equivalent to the selected block flush model; no demonstrated native workload needs another durability path |
| virtio-scsi / emulated NVMe | Broader storage commands/device topologies | Virtio-blk provides the required direct disk behavior with fewer protocol mechanisms |
| virtio-iommu / ATS / PASID | Translated or isolated device addresses | No passthrough or mutually untrusted guest domains in this profile; direct guest-physical DMA is explicit |
| virtio-crypto / security modules | Host-assisted cryptography or attestation | Would delegate first-party crypto or add a different trust model; not selected |
| vhost-user / vhost-vdpa | Host device-backend placement/acceleration | Host implementation choices, not guest service layers; any selected backend must preserve the guest-visible contract |
| Video/media accelerators | Codec offload | Require an actual instantiated device and negotiated codec implementation; device IDs alone establish nothing |
| GPIO, I2C, SPI, CAN, Bluetooth or WLAN devices | Embedded/physical-style peripherals | No consumer in the chosen QEMU desktop; their absence does not block native input, networking or audio |

This is a reasoned inventory, not a promise to instantiate every emulator feature. Supporting every available device would consume code, memory and verification effort without making the selected native environment more capable.

Host clipboard and drag/import are external integration features. If implemented, choose one concrete transport and document type, size, lifetime and consent semantics; keep the native clipboard representation independent. QEMU display settings alone do not supply guest clipboard handling. Do not import a foreign desktop agent and then mistake its protocol for the OS's native application architecture.

## Resource budgets and performance

### Combined admission on the reference machine
Treat the following as an explicit initial simultaneous-use envelope for a 2 GiB guest, not an instruction to reserve all of it at startup. The allocator first subtracts unavailable physical ranges. Categories charge each allocation once; a cached document chunk does not consume both the content and storage budgets merely because two owners pin it.

| Account | Initial ceiling | Included live storage |
|---|---:|---|
| Core image, page tables, CPU records, stacks, shared immutable tables | 32 MiB | Measured mandatory footprint after dormant test/BSS extraction |
| Progress and recovery reserve | 16 MiB | Device recovery, metadata commit, one guaranteed read/decode path; reserved subregions are not counted again below |
| Device/network ownership | 32 MiB | Queue records, DMA transport buffers, network packets and connection state |
| Display and rendering | 48 MiB | Scanout backing, render scratch, converted presentation surfaces, glyph/image caches; borrowed media frames stay charged to media |
| Documents/canvas/edit history | 64 MiB | Resident chunks, edit nodes, retained private changes and view work |
| Reclaimable storage/catalog cache | 48 MiB | Metadata and unpinned decoded content, immutable index pages |
| Media frames, PCM, decoder/effect state | 80 MiB | Live codec references, output queues, capture and spectral tiles |
| Build/search/analysis work | 32 MiB | Admitted arenas, graph/index construction, numerical factors, bases and solver work |
| Password verification | 64 MiB | One Argon2id work region, acquired only for an admitted operation |
| Storage/archive compression work | 8 MiB | Active storage/archive encoders and decoders outside the reserved progress slot |
| Web content-coding work | 64 MiB | Brotli/gzip encoders and decoders, staged body buffers, bounded coding chains |
| Unassigned headroom | 24 MiB nominal | Boot-map loss, alignment, measured overhead and pressure margin |

The named ceilings sum to 488 MiB before headroom. Borrowing idle capacity is a runtime admission decision with a concrete return boundary; it cannot revoke a live DMA pin, codec reference, or Argon2 region. Retained roots can retain disk content without making all those bytes resident. Clean page eviction releases residency while preserving storage reachability. If a mandatory footprint exceeds its assigned ceiling, change the accounting and workload admission explicitly rather than hiding bytes in a global array.

Before a job starts, compute its live-set bound from dimensions and concurrency. For a video stream this includes every required reference plane, queued output, conversion target, lookahead and workspace; for a build it includes sources, graph, arena and emitted object bytes. A valid but very large job can wait for other admitted work to release capacity or use its designed external-memory/tiled path. Never promise that unlimited development effort eliminates the memory needed to preserve required video references or dirty data.

Pressure tests run all accounts together: editing while search/build reads old roots, playback/capture while storage compresses, backup while a catalog rebuild publishes, and password unlock during the same workload. Include numerical factor/sketch construction and solve cancellation in the same pressure runs; the numerical account is shared with build/search work. Measure peak live bytes and reclaim latency. Exhaustion must produce bounded backpressure or a precise failed admission while progress resources remain usable.

Useful scale calculations:

- A frame bitmap for 512 MiB at 4 KiB resolution needs 16 KiB; allocator state can require additional bits.
- 64 execution stacks of 16 KiB consume 1 MiB, excluding IST, vector state and guard mappings. No stack is allocated for a synchronous operation.
- Two 1280×800 BGRA buffers consume 7.8125 MiB. Two 1920×1080 buffers consume about 15.82 MiB. Two 3840×2160 buffers consume about 63.28 MiB before any extra surface; the graphics budget must change or other caching shrink at 4K.
- These are guest allocations. QEMU's host-side GPU resources and the host display backend can retain additional copies; record their memory separately when assessing the complete virtual-machine cost.
- At 60 frames/s, writing one full 1920×1080 BGRA buffer already moves about 497.7 MB/s. Compositing reads, host transfer and host display copies add traffic. Damage tracking can save more than a tiny improvement in a rectangle-loop instruction.
- 64 connections with fully allocated 64 KiB send and receive buffers consume 8 MiB of payload alone. Allocate to actual usage with caps, not to every theoretical maximum.

Give each memory optimization a ledger: bytes saved, extra instructions, extra branches, and impact on failure recovery. Prefer inline record fields and direct pointers where lifetimes are local. Compress indices only where the narrower range is guaranteed and verified.

### What to measure

Measure native mixed workloads on an exact QEMU build, host, CPU allocation, backend, and display/audio configuration. Record median, p95, p99 and worst observed delay, throughput, guest instruction work, queue occupancy, missed periods, and allocated/retained bytes.

| Workload | Primary measures |
|---|---|
| Interactive editing while copying data | Input-to-frame latency, save latency, cache misses, stalled frames |
| Audio playback/capture under network flood | Underruns, capture loss, period completion delay, bounded RX work |
| Large image movement and scrolling | Damaged pixels/tiles, bytes transferred, CPU time, queued frame count |
| TCP flows with loss/reordering | Goodput, retransmitted bytes, fairness, connection memory, timer work |
| Small durable edits mixed with bulk writes | Commit p99, flush count, write amplification, reserved capacity |
| Snapshot creation/deletion and low disk space | Pause time, reclamation progress, metadata reserve, recoverability |
| Memory churn across CPUs | Fragmentation, allocation delay, contention, retained slab capacity |

A baseline interaction target can be “one new frame within a 16.7 ms cadence at 60 Hz under the declared workload,” and an audio target can be “no underruns during the declared mixed-load run.” Both require actual host/backend measurements. They are not hard realtime guarantees under arbitrary host load.

TCG instruction counting is not the KVM reference and its icount mode is incompatible with multithreaded TCG. It remains usable only for isolated host-side diagnostics; it is not cycle-accurate hardware performance simulation. Measure KVM workloads with host counters and run repeated SMP stress profiles for concurrency evidence. [QEMU icount][R56], [QEMU replay][R57]

Do not carry both alternative implementations into production merely to avoid deciding. Compare a candidate in a controlled benchmark, record the tradeoff, choose one, migrate all callers, and remove the loser.

### Memory accounting
Track at least: executable instructions; immutable tables/assets; writable initialized data; zero-fill reservations; committed slabs/heaps; live app content; caches; retained roots/chunks; per-worker scratch; queued requests/DMA pins; page tables/stacks; and emergency reserves. Measure the maximum simultaneously live set, not only allocated capacity at boot.

Useful formulas include:

```text
typed slab occupancy = live_count * object_stride + page headers + unused slots
worker scratch peak = sum(live workspaces across concurrent workers)
shared table saving = old emitting copies * table_bytes - one table_bytes
document retention = unique reachable chunks/nodes across all pinned roots
ring storage = capacity * concrete_slot_stride + index/cache-line metadata
```

Do not count a shared chunk once per view, or omit it entirely because it belongs to a cache. Do not count NOLOAD BSS as zero runtime cost. After extracting tests, verify which boot diagnostics still deliberately reserve memory and when that reservation can be released.

## Verification

### A layered evidence system

| Level | Required evidence |
|---|---|
| Assembly/build | Complete input dependencies; symbol resolution; segment permissions; expected ISA; no imported guest libraries |
| Register/frame contracts | Canary tests for preserved registers, stack balance/alignment, interrupt frames, DF, nested faults, SIMD/MXCSR state |
| Data structures | Generated operation sequences compared with an independent simple model; conservation/order/ownership invariants |
| Device transport | Feature negotiation, queue exhaustion/wrap, malformed completion, reset, late DMA ownership, interrupt rearming |
| Protocols and codecs | Published vectors, grammar boundary tests, work/length limits, deterministic fault peers, independent interoperability |
| Durability | Exhaustive bounded operation sequences with crashes, torn/reordered/dropped writes, failed flushes, recovery checks |
| Whole system | Long mixed workloads with bounded memory, latency, progress, and clear failure reporting |

Write guest tests and maintained first-party peers/runners in assembly. Exercise real routines and report machine-readable results over the serial path. External host tools can provide orchestration, independent reference outputs and device observations; they do not supply implementations linked into the OS.

### Highest-value invariants

- Every live allocation owns disjoint physical memory, except explicitly shared content; every free operation has one owner and a valid size/order.
- Mapping permissions are consistent across aliases, and no frame is reused before required TLB/device acknowledgements.
- A runnable context is on exactly one CPU's runqueue or executing, never both on two CPUs. A waiting context is attached to exactly the condition that can wake it.
- Every descriptor belongs to the free set or one live request; completion records the result, and request release returns the descriptors exactly once.
- Every parser read lies inside its validated input slice; declared output/work budgets are checked before allocation or iteration.
- Every committed filesystem root reaches only durable, validated blocks; none are allocated to an unrelated writer while reachable.
- Reference/free-space accounting handles its own metadata allocations explicitly. Reserving “some spare pages” is not a proof that self-accounting terminates.
- A crypto key/nonce pair is never reused for a distinct encryption, including restore/rollback scenarios.
- Audio/render buffers cannot be recycled while a device or worker still owns them.

### Crash consistency

Use small exhaustive change sets before large random stress: create/edit, edit/rename, move/delete, snapshot/edit, snapshot/delete, truncate/append, and disk-full/commit. Crash at every persistence boundary and at selected individual writes. Recovery must preserve every acknowledged commit and return either old or new complete state for an unacknowledged one, according to the stated operation contract.

Test allocation/reference-tree splits, anchor overwrite, torn anchors, checksum corruption, failed second flush, reserve exhaustion, and interrupted snapshot reclamation. A process kill of QEMU is not a complete model of host power loss because the host may retain dirty storage buffers. Use an I/O fault model that explicitly controls which writes survive. Bounded crash testing has found bugs even in mature filesystems; use its methodology with this native operation set. [B3 crash testing][R21]

### Debugging and observability

Use compact per-CPU trace rings with event type, timestamp, and relevant IDs/values. Record allocation high-water marks, wait reasons, timer lateness, queue depth, packet drops, retransmission reasons, commit phases, and audio/display misses. Trace rings are bounded diagnostic storage, not a system message bus.

Keep a symbol map and build identity with each image and crash dump. Capture all general registers, control registers, fault address, current context, stack bounds, interrupt nesting, and relevant queue/transaction state. Stop or quiesce other CPUs before declaring a consistent fatal dump where feasible.

Panic output has a bounded nonblocking path independent of locks that may already be held. Do not render a fatal exception through the GPU driver whose failure caused it. Use QEMU gdbstub, monitor and replay as external debugging equipment.

### Release gates

Require a clean build, named guest checks, deterministic protocol/storage scenarios, mixed-load tests, and a source-linked evidence record before marking a milestone complete. A test harness must propagate each failed check; collecting logs successfully does not mean the tested system passed.

`make check-guest` boots with a temporary disk overlay and requires the native workspace banner, final boot prompt and post-stress page report. It stops QEMU when those checks pass; a missing marker at the deadline, premature emulator exit or guest `FAIL` invalidates the check. The serial log is printed on failure. QEMU guest probes attach the serial reader before the emulator can start the guest, so early output is not lost.

`make check` runs the layer audit, host tests and the serialized QEMU suite, which includes `check-guest` and `check-app`.

`make check-app` requires the guest to reach the workspace before it sends commands, treats a closed serial stream as a failure, and verifies that quitting the browser returns to the shell prompt before continuing.

The dependency-direction gate fails if `nm` cannot read an object; an unavailable symbol list is not evidence that the object has no forbidden imports.

There is no lint/typecheck substitute for assembly correctness. Mechanical checks should verify layouts, stack effects where derivable, include dependencies, unsupported instructions, and absence of undefined symbols. Tests must exercise failure behavior rather than mirror the implementation's constants.

Directness gates added by the copy/indirection overhaul, each a `make` target inside `check-host` or the QEMU probe set (listed with what each checks):

| Target | Evidence |
|---|---|
| `irq-sse-audit` (inside `layer-audit`) | `tools/layer_audit --irq-sse` disassembles every function reachable from the IRQ roots in `kernel.elf` and `tests/kernel_boot_checks.elf` and fails on any SSE/x87 instruction; `ctx_switch` is the only allowed FPU-state switch, so `irq_common` saves no FPU state |
| `blend-test` | Every `BLEND_SPAN` (destination format × source kind) instance and the 1:1 blit paths against a double-precision source-over reference, all 256 alphas × 4096 random pixels |
| `paint-test` | Gradient and image-pattern paint kinds and `gradient_build` against Cairo/pixman (sRGB linear and radial gradients, every extend) and double-precision references (linear-space stops, sweep, coverage/opacity on every destination format, nearest/bilinear/area patterns), 1 LSB gate |
| `fs-copy-count-test` | `BOOT_DIAGNOSTICS` byte counter: a 1 MiB raw read moves exactly 1 MiB, a whole-unit compressed read moves 0 bytes, partial reads move exactly the bytes returned |
| `render-bin-test` | Counting-sort binning against brute-force O(tiles × items) lists on 100 random scenes, per tile size 16/32/64 (`render-bench` reports timing) |
| `aes-gcm-bench` | Seal/open MB/s on 16 KiB TLS records for the native AES-NI/CLMUL kernels and the forced table/bit-serial kernels, after an open(seal(x)) check |
| `web-server-test` | Static bodies are encoded once at init; repeat coded GETs run no encoder; a request straddling the receive-ring wrap is staged and answered |
| `reassembly-test` | `lib/net/reassembly.asm` against a byte-map model: order, duplicates, conflicting overlaps (RFC 5722), size limit, the later-slot match |
| `av2-frame-pool-test` | AV2 frame records sharing a plane buffer by reference count (`bru_alias`): aliases injected into an inter stream, and the `bru_inactive` frames of `bru_inactive_8b`/`bru_inactive_alt_10b`; pool invariants after every OBU |
| `responsiveness-probe-test` | Guest key-echo latency during a 16 MiB `transfer-receive` across the `net_task`/`ui_task` split |

The `BOOT_DIAGNOSTICS` image also runs `boot_time_smp`, which checks that `time_now_ns` read on each AP is not behind a value the BSP published (TSC ordering across vCPUs).

`boot_sched_share` runs three CPU-bound tasks with weights 1024, 2048 and 4096 pinned to CPU 1 for one second. Each task's share of their total execution time must be within 20 ‰ of w / Σw. Each task measures its own execution time apart from the scheduler's accounting: it reads the TSC in a tight loop and adds every step of at most 10 µs. A longer step is time the task did not run (another task, or the vCPU held off a host CPU). This is the gap rule of Linux's hardware latency detector, whose default threshold is also 10 µs. Wrongly billed time, such as steal charged as service, therefore shows up as a skewed share. The test measures time, not loop iterations, because the scheduler divides CPU time while the vCPU's instruction rate follows the host core it runs on: P- or E-core, SMT sibling load and clock frequency. In a measured case, vCPU 1 migrated between a P-core and an E-core every 5–60 ms. Iteration shares then deviated up to 11 ‰, while execution-time shares stayed within 3 ‰. [Linux hwlat detector][R118]

### Independent tests

Tests link the actual concrete assembly objects into small host executables. A host harness may supply input, guard pages, threads, a reference implementation, and assertions. Native guest code still has no libc or host syscall dependency. Host development/test equipment is separate from the linked OS implementation.

Pure libraries must link without fake scheduler, allocator, logger, or device stubs. A test that defines `serial_print` solely to satisfy a pure codec import reveals a dependency violation, even if it runs successfully. Move diagnostics to the caller. Check every shared runtime/driver module against its declared lower dependencies as well, including included layouts and indirect calls. Tests must catch an interaction module calling an app handler or a lifecycle state module calling the system coordinator. Existing boot self-tests remain useful bring-up checks but cannot be the only tests or correctness oracle.

| Family | Independent evidence |
|---|---|
| Layout/build | Include twice/in varied order; derived extents; array stride; bad size/alignment fails; stale dependency rebuild |
| Containers | Compare generated operations with a simple reference; tree balance/summary invariants; hash collisions/tombstones; full/empty rings |
| Concurrency | Forced interleavings, real concurrent producers/consumers, last-item steal, wraparound, cancellation, ownership transfer |
| Memory | Conservation after random allocation/free; alignment and guards; exhaustion; remote free; rollback after failed refill |
| Crypto | Independent vectors and negative cases; field range proofs; secret-dependent control/address audit; all composition callers |
| Storage | Bounded crash model, torn writes, flush failures, retained roots, reference/free-space reconciliation, scrub corruption |
| Text/language | Flat reference text, old-root immutability, Unicode corpus, edit/anchor mappings, regex/reference checks, relocation bounds |
| Media/numeric | Direct high-precision reference, exact integer vectors, reconstruction error, clocks/drift, block-boundary equivalence |
| Interaction | Semantic action replay and actual device transitions; overflow, focus, capture, composition, accessibility consistency |
| Web coding | All Brotli trees/windows/dictionary transforms; gzip members/checksums; all span splits; HTTP framing/negotiation/cache/range boundaries and late failures |
| Expanded catalog | Parser grammar/UTF-8 oracles, SAT witnesses/proofs, valid rewrites, geometry topology, derivatives/sketch error, vector recall, all 8-of-10 shard recoveries |
| Lifecycle | Every phase with active work, failures, delayed completions, lost device, pause, restore, clone and host-gate enforcement |

Use deterministic seeds and record failing operation traces. A property test that only computes the same formula twice is not an independent reference. Differential agreement is also insufficient when both implementations share a common copied defect; add mathematical invariants, known-answer data, and malformed cases. For memory models and lifecycle state machines, exhaustive bounded exploration of small cases complements SMP stress.

### Benchmark method

Record the exact source tree, assembler/linker, QEMU executable and machine, host CPU/CPUID, KVM configuration, vCPU affinity, guest memory, device backends, workload inputs, and CPU-frequency conditions. Build variants with the same enabled functionality and error checks. A faster build that omits validation, work, or output quality is not an improvement.

Measure both microkernels and end-to-end workloads. Warm and cold code/data reveal different effects of consolidation. Repeat runs, report distributions and confidence intervals, and investigate systematic changes rather than treating noise as success. Use hardware counters where available for instructions, cycles, branch misses, and cache misses; collect guest counters for bytes copied, queue notifications, allocations, retained pins, and work units.

| Workload | Required measurements | Sharing hypothesis to test |
|---|---|---|
| Hash/sign/AEAD batches | Cycles/byte or operation, code/constant bytes, concurrent workspace peak | Removing copies preserves or improves selected primitive kernels |
| Zstandard/storage save | Encode/decode cycles, actual allocated pages, partial-write amplification, copied bytes, durable latency, dictionary build peak | Shared bounded coding and variable extents produce measured end-to-end space and I/O savings |
| Web fetch/serve/precompression | First-output and p99 latency, encoded bytes, cycles, all history/table/staging memory and stored variant bytes | Shared streaming coding reduces duplicate work while response pressure preserves device progress |
| Edit/render/search | Keystroke-to-present p50/p95/p99, lookup/edit time, retained bytes | Shared snapshots/indexes avoid flattening and repeated line scans |
| Audio + background I/O | Underruns, service tails, CPU utilization, ring watermarks | Unified completion/admission removes blocking waits and protects deadline work |
| Video seek/cancel | First useful frame latency, decoded/reference bytes, stale jobs | Shared ownership avoids excess copies and promptly retires useless work |
| Allocator contention | Fast-path cycles, remote traffic, fragmentation, peak committed bytes | Locality improves without unbounded per-CPU caches |
| Device queues | Throughput, notifications/request, IRQ/drain cost, cancellation lifetime | Batched direct submission reduces overhead without lost completions |
| Project build/search | Wall time, work stealing, cache footprint, source-copy bytes | Independent workspaces and immutable inputs enable parallelism |
| Reusable catalog | Build/query throughput, construction peak versus resident bytes, exactness or measured error/recall, code/table bytes | Each selected concrete structure wins its declared workload; succinct storage does not hide construction cost |
| Combined 512 MiB workload | Simultaneous account peaks, admission waits, pinned/dirty pressure, deadline misses and progress reserve | The 488 MiB target envelope retains real headroom while active capabilities coexist |
| Shutdown/restore | Time per phase, pending owners, durable result, nonce/session checks | One lifecycle protocol closes every outstanding ownership edge |

For an existing feature, acceptance requires no statistically supported slowdown or memory increase attributable to the sharing architecture on its declared workloads, and no new allocation/dispatch/copy in a critical path without a demonstrated compensating result acceptable to that feature's gate. Tail latency and deadline misses can veto a throughput gain. Code size, BSS, peak committed memory, and retained-memory pressure are separate metrics.

Set noise/equivalence margins from repeated baseline measurements before comparing candidates; do not invent a blanket allowed regression percentage afterward. If a shared function call hurts a tiny hot operation, inline or fuse a concrete specialization and remeasure the complete workload. If node packing hurts locality, replace the layout. Architectural cleanliness is not permission to miss the performance requirement.

New capabilities add actual work and data. Report their own budgets and compare equivalent implementations of that capability; do not hide their costs by comparing against an old system that never performed it. The 2 GiB reference machine must still run combined workloads, with explicit headroom for device progress and recovery.

The [memory accounting contract](#memory-accounting) applies to every benchmark and failure test.

### Release acceptance

The architecture implementation is complete only when all specified capabilities meet their behavior tests, dependencies are acyclic, every mutable state owner/lock is documented, all shared layouts are asserted, independent tests pass, and equivalent native workloads meet the performance/memory gates. The document and FASM proof establish a design and a working sharing mechanism; they do not establish that the full OS migration or its performance has already been implemented.

## Capability coverage

Every row is part of the normal design and release acceptance. The table is a coverage index to the subsystem contracts above, not an optional backlog. The reusable algorithm catalog is also required, including independently tested modules without an application caller.

| Capability | Concrete shared algorithms/data | Owner and execution | Required acceptance case |
|---|---|---|---|
| Multiple editors/views | Persistent piece tree, immutable chunks, grapheme/layout maps | Document root pins; view-local selection/layout | Edit one view while another scrolls and a worker reads an old root |
| Large-document editing | Chunk newline indexes, tree summaries, span cursors | Bounded visible layout and reclaim jobs | Multi-gigabyte logical input without whole-document flattening |
| Project search | Trigram postings, exact NFA/KMP verification, ART names | Immutable source roots; cancellable background jobs | Concurrent edits, stale index, short queries, Unicode byte mapping |
| Diff/merge/history | Myers scripts, piece roots, retained edit maps | Comparison workspace and explicit base roots | Large shared prefix, unrelated content, conflicting edits |
| Native IDE/builds | Concrete lexer/parser, symbol hash/ART, relocation tables, job DAG | Per-build arenas; immutable sources | Parallel independent builds and exact diagnostics after edits |
| Debugger/inspector | Immutable source maps, interval lookup, typed counter snapshots | Inspector-owned capture buffers | Inspect without taking every subsystem lock at once |
| Image editor/canvas | Shared image/path kernels, tile work, packed STR hit index | Document/history owns images; workers own scratch | Undo, large canvas, overlapping hit regions, concurrent presentation |
| Audio player/recorder | PCM rings, resampling, mixing, timestamp mapping | Media stream contexts and admitted device work | Long-running drift and simultaneous recording/playback |
| Audio editor/analyzer | Range edit sequence, min/max pyramid, FFT/window kernels | Immutable source chunks and bounded preview cache | Navigate an hour-long recording without rescanning all samples |
| Video player/editor | Decode dependency graph, image planes, presentation timestamps | Reference frames pinned; decode jobs bounded | Seek/cancel while old frames remain device or codec references |
| Streaming media | Shared I/O request lifetime, packet pool, decoder/ring pipeline | Per-stream watermarks and backpressure | Slow network/storage cannot consume all device buffers |
| Rich input/composition | Property tables, prefix dictionary, concrete composition record | Focus owner; bounded candidate work | Cancel/commit after focus change and across Unicode boundaries |
| Touch/pen/gestures | Contact arrays, bounded motion history, geometric kernels | Device/contact owner; direct action publication | Device loss and overflow during capture |
| Accessibility/command search | Native control semantics, action records, prefix search | Workspace-owned controls and payload pins | Same action result from pointer, keyboard, and semantic activation |
| Clipboard/drag/automation | Immutable typed payloads and action replay | Explicit payload pins and byte budgets | Close source during paste/drag without dangling data |
| Many connections | Concrete hash, gap tree, packet pools, coarse wheel | CPU-local connection ownership | Expiry burst, adversarial keys, reassembly pressure, cancellation |
| Web compression and decompression | Native Brotli and gzip, shared DEFLATE/zlib, resumable HTTP content coding | Request-owned state, 64 MiB coding admission and cache variants | Maximum windows, split spans, concatenated members, late failures, coded lengths, negotiation and backpressure |
| Zstandard library | Bounded match search, Huffman/FSE, exact frame decoding, FastCover dictionaries | Per-operation work, shared immutable prepared dictionaries | Independent vectors, every block mode, malformed streams, dictionary lifetime |
| Transparent storage compression | Independent 64 KiB Zstandard units, variable physical runs, decoded cache | Transaction preparation and compression admission | Actual allocated-page savings, partial rewrite, crash at every publication boundary |
| Password unlock | Argon2id, exclusive work region | Admitted background operation with memory reserve | Concurrent attempts cannot starve audio or recovery |
| Post-quantum key encapsulation | ML-KEM-768, SHAKE, NTT | Caller-owned work, secret output, authenticated recipient key | Independent vectors, implicit rejection, concurrent contexts, purpose-bound use |
| Incremental backups | Immutable roots, FastCDC chunks, hash index, native catalog | Background chunking and bounded upload/write work | Insert near file start without resending the whole object |
| Scrub/restore/snapshot browser | Concrete tree walk, checksums, resumable reclamation | Pinned roots and bounded storage jobs | Corruption and interrupted deletion/restore |
| Large asset/name catalogs | ART prefix index, persistent B+ catalog, clean page cache | Immutable catalog root and query workspace | Prefix enumeration under concurrent publication with bounded resident pages |
| High CPU concurrency | Per-CPU queues/slabs, MCS locks, bounded stealing | Explicit owners and lock order | Cross-CPU free/wake, stolen last job, paused lock holder |
| Suspend/restore/clone | Lifecycle state machine, gate, clock/entropy renewal | Locked coordinator and concrete completion records | Fault at every transition, including host egress gate |
| Shared numeric tools | Concrete transforms, sort/search, plotting spans | App-owned data and worker scratch | Different apps reuse immutable tables without shared scratch races |
| Complete reusable catalog | Succinct/learned indexes, SIMD parsing, graph/string/geometry, SAT/e-graphs, dense/sparse/structured/exact algebra, solvers, derivatives/tensors/quantized kernels, statistical/vector search, tree hashing and erasure coding | Concrete pure modules and independent build/query arenas | Every catalog family compiled, independently checked and memory-accounted without a runtime registry |

## Implementation sequence

Implement by dependency and complete behavior, not by preserving today's temporary interfaces. Each milestone includes all affected callers, assembly layouts, data, tools and verification. It does not authorize linking an external implementation or adding an optional compatibility path.

| Stage | Concrete implementation | Completion gate |
|---|---|---|
| 0 — Freeze machine and image contracts | Exact QEMU/build/backend manifest; PVH entry and image layout; calling convention; shared record definitions and complete build dependencies | Reproducible static assembly image, feature report, known register/stack state and complete input manifest |
| 1 — Establish reusable memory | Normalized boot ownership, buddy/free accounting, slab/TLSF/arenas, guarded stacks, large-buffer mapping and TLB retirement | Exhaustion, fragmentation, cross-CPU reuse, permissions and conservation hold under generated sequences |
| 2 — Establish CPU execution and time | Dense CPU records, AP startup, full interrupt/context state, invariant TSC clock calibrated once against HPET, LAPIC TSC-deadline timers, indexed timers, EEVDF/CBS and wait/lock rules | CPU-count-independent time, SSE-free IRQ paths with task SIMD state saved at context switch, no lost wakeups, admitted periodic work has measured blocking bounds |
| 3 — Complete PCI and virtio mechanics | ECAM/capability/BAR validation, vector routing, feature banks, split/indirect/event-index rings, descriptor ownership, bounded drains and reset | Queue wrap, concurrent outstanding work, reset, config change and invalid completion tests preserve ownership |
| 4 — Add essential control devices | Keyboard/tablet/multitouch intake, RNG seeding with SHA-256/HMAC-DRBG, virtio RTC, serial/pvpanic and generation discovery | Complete input reports/state, no invented resync API, validated generator/seed gate, typed wall-clock semantics and observable panic |
| 5 — Complete graphics and interaction | GPU resources/fences/scanouts/cursor, tile renderer, text shaping/rasterization, focus/capture/clipboard/accessibility | Reference pixels and caret mappings; resize/drag/input under concurrent I/O; bounded frame/resource retention |
| 6 — Complete durable storage | Block capacity/scatter-gather/flush, one cache, native formatter, CoW indexes, transaction reservation/reclamation, checker and recovery view | Every acknowledged commit survives the stated crash model; old/new atomicity, low-space progress and snapshot ownership verified |
| 7 — Complete audio and media primitives | Sound stream state, mixer/capture, FIR resampling, numerical kernels, PNG/DEFLATE and FLAC | Measured playback/capture, numerical comparisons, drift and overload tests, bounded malformed-media behavior |
| 8 — Complete networking and web bodies | NIC profile, IPv4/IPv6, address/neighbor state, DNS, TCP recovery, native transfers, HTTP framing and Brotli/gzip request ownership | Peer loss/reorder/MTU/expiry, coded lengths, content negotiation, bounded windows/output, cancellation and complete-body publication |
| 9 — Complete secure external operation | Shared primitives/generator, paired native channel, web TLS identity validation, Argon2 workspace verification and coordinated restore gate | Published vectors, negative authentication tests, secret-dependent access review, restart/rollback lifecycle and nonce invariants |
| 10 — Complete native applications | Content browser/editor/settings/inspector, structured native operations, clipboard/document lifetime behavior, import/export, synchronized video and communication codecs | Real content can be created, edited, rendered, recorded, saved, recovered and transferred within resource budgets |
| 11 — Complete native development | Assembly assembler/linker, diagnostics, debugger, symbol/layout metadata, assembly test peers and runners | The system builds a reproducible image and runs native behavioral checks using its own tools |
| 12 — Complete lifecycle and maintenance | Snapshots/backups, scrub, recoverable format/image updates, coordinated host pause/restore/clone and shutdown | Verified backup restoration, known-good image recovery, bounded quiescence and explicit uncertain-operation outcomes |
| 13 — Optimize demonstrated limits | Profile whole workloads; replace justified bottlenecks in SIMD, queue layout/depth, cache/index choices, graphics acceleration and media | Measured improvement with unchanged correctness contracts and no unused runtime machinery |

Stages express prerequisites, not a requirement that one entire subsystem wait for unrelated work. After memory, execution and queues are established, graphics, storage, networking and audio can progress independently and integrate through direct calls. Continuously run mixed workloads so integration behavior shapes the implementation before its structures become entrenched.

### Concrete completion workloads

1. **Interactive workspace:** edit a large mixed-script document while moving/resizing a view, searching text and saving revisions. Measure input-to-frame delay and retained layout/glyph/history memory.
2. **Media workstation:** play and capture audio while decoding images/video and copying persistent data. Check sample continuity, timeline estimates, missed periods and the absence of allocation/logging in deadline paths.
3. **Durable editing:** create, rename, move, truncate and snapshot several documents in one transaction. Crash at persistence boundaries and prove the acknowledged state is recoverable without leaks or shared-block reuse.
4. **Network transfer:** transfer large and small native objects with loss, reorder, peer closure and address/MTU changes. Verify remote commit acknowledgements separately from local send completion.
5. **Input recovery:** overload UI work, change focus/capture, reuse touch slots and reset devices. Verify the declared loss behavior and that internal pointers and held-state records retire safely.
6. **Lifecycle:** checkpoint at the supported quiescent boundary, restore/clone, refresh identity-sensitive state and resume useful work. A successful host resume alone is insufficient evidence.
7. **Self-hosted development:** edit assembly, build from immutable source revisions, inspect diagnostics, run native tests and produce a new image without imported implementation libraries.

The module contracts below refine the milestones above. Every contract is required; implement shared prerequisites before their consumers and complete the catalog audit before release.

### Per-module deliverable

Every callable extraction or replacement includes its implementation `.asm`, shared `.inc`, exact build dependencies, independent tests, benchmark workload, ownership/lock declaration, and all caller updates. Declaration-only headers do not need empty objects. A module is not complete when its source was merely moved. Removing old exports/imports, duplicate constants, test buffers, and documentation claims is part of the same change.

| Deliverable | Required content |
|---|---|
| Header | Single field declaration; derived size/alignment/capacity assertions; argument units and alias rules |
| Implementation | Concrete symbols; no upward imports; one immutable table owner; error propagation |
| State | Caller-owned context/work sizes or explicit singleton/lock; initialization and teardown |
| Independent tests | External assertions/reference results; malformed input and capacity boundaries; two-context execution |
| Performance workload | Actual consumer sizes/lifetimes; median/tail cost, bytes copied, allocations, working set |
| Build | One emitting object per specialization; all include/asset dependencies; no hidden runtime registration |
| Integration | Every caller switched atomically; duplicate implementation and obsolete API removed |

### Dependency audit and baseline

Inventory exports/imports/includes and writable globals for every translation unit. Classify each global as immutable data, caller state, singleton state, or test-only storage. Create a concrete dependency allowlist covering every shared library, runtime, driver, and platform module, with orchestration above them in `system/` and applications. Enforce includes and actual symbol edges, and audit indirect calls against the same direction. A declaration-only unused `extrn` must not be confused with a real relocation; inspect actual undefined references and relocations.

Capture current functional outputs, source tree, image/map sizes, allocations, and workload timings. Build independent harnesses around reusable routines before moving them. External assertions must discover wrong output even if the library's own self-test also has the same mistake. Use the FASM proof here to establish the header/instantiation/link pattern.

**Exit:** dependency and global-state inventories cover all current objects; representative baselines are reproducible; header dependency changes trigger rebuilds; no performance claim rests only on boot success.

### Primitive and codec consolidation

Move hash implementations/constants into their owning crypto modules; reconcile context/result/error contracts; update asymmetric and transport callers together. Consolidate field/curve operations only after proving compatible representation/range assumptions. Remove obsolete algorithms and consumers selected out of the native product.

Move LZ4 into the pure compression catalog and remove its audio-specific ownership. Build the independent Zstandard encoder/decoder and dictionary modules used by storage, backup and native tools; the filesystem changes atomically with the durable-storage milestone. Build complete Brotli/gzip streaming implementations, dynamic DEFLATE encoding, zlib/gzip envelopes and independent static-precompression schedules. Transfer PNG callers to the shared DEFLATE/zlib core and remove its encoder globals. Extract exactly matching checksum/bit/numeric helpers. Keep different CRC polynomials, bit orders, and transform rounding separate. Separate substantial self-test scratch from production objects.

**Exit:** symbol maps show one emitting owner per selected primitive/table; all independent and consumer tests pass; before/after bytes and cycles satisfy the regression gates.

### Caller state and layout contracts

Move path coverage/clip work, render job data, glyph/font scratch, Argon memory, toolchain arrays, and tree sentinel state into passed contexts or documented locked runtime owners. Convert shared layouts to authoritative headers with derived assertions. Update callers in the same change; do not retain old global entry points as wrappers.

For each routine, run two instances interleaved and concurrently, including an error in one while the other succeeds. Prove that scratch high-water usage matches the declared bound and that results do not retain scratch pointers. Link pure objects independently with no boot/logging/allocator stubs masking forbidden dependencies.

**Exit:** pure library objects have no writable module state and no upward references; remaining singletons have named locks and tested initialization/teardown.

### Completion execution and web integration

Implement the request/park/wake state machine and exact timer heap independently. Convert block, sound, network TX, graphics, and RNG completion ownership to concrete records using those semantics. Replace private busy-wait convenience paths with submit-and-wait on the same record. Retain direct synchronous computation where no asynchronous boundary exists.

Implement EEVDF's eligible-selection tree and CBS accounting against mathematical traces. Establish worker job composition in `system/`, above the shared execution code, and remove the scheduler-to-renderer dependency. Complete interrupt/preemption/vector-state rules before running arbitrary SIMD workers preemptively. Add bounded work stealing and concrete job payloads for render/decode/build.

Integrate the HTTP framer, TLS web transport and content-coding chain into request ownership. Implemented: the fixed HTTP response demo and the TLS function-pointer transport callbacks are gone; `http_serve` in `system/web_server.asm` builds each response header straight into a borrowed TCP send span, serves static bodies from gzip/Brotli variants encoded once at `web_server_init`, and parses requests from borrowed receive spans. `system/web_client.asm` is the single HTTP client (request builder, connect with deadline, optional TLS whose `tls_read`/`tls_write` I/O requests it services). Remaining requirements: representation negotiation beyond the static variants, streaming bodies with bounded output credits and complete-body publication.

**Exit:** forced completion/wait/cancel/reset interleavings pass; no premature DMA reuse; queue and worker backpressure are bounded; audio/input responsiveness survives concurrent workloads.

### Allocation and reclamation integration

Route typed runtime records through selected slabs and variable buffers through TLSF; use caller arenas for scratch. Add bounded per-CPU magazines/remote returns where concurrency measurements justify them. Remove maximum-size dormant BSS reservations after their ownership has moved. Validate mapping invalidation and cross-CPU release before recycling pages.

Implement subsystem budgets and pressure recovery using fixed progress reserves. Record retained roots, outstanding request pins, cache residency, and quarantined buffers separately. Do not let a cache trim recurse into an allocation it is meant to satisfy.

**Exit:** memory conservation, alignment, fragmentation, contention, exhaustion, and delayed-completion tests pass; same-workload peak memory does not increase due to sharing machinery.

### Storage and backup integration

Separate pure concrete tree transformations from block I/O. Complete CoW split/merge, reservation, reference accounting, snapshot reclamation, and immutable cache identity. Expose multi-object transactions to apps and remove application-specific durability sequences. Implement background index/backup publication and bounded scrub/restore.

Replace one-page LZ4 payload storage with the 64 KiB logical-unit/variable-run Zstandard design, its 40-byte extent values, precise cache ownership and admitted work pools. Update formatter, tree capacities, allocation/reference accounting, reads, writes, truncation, checksums, scrub, backup, restore, diagnostics and crash fixtures together. Delete old LZ4 extent decoding and both obsolete filesystem-local codec implementations; retain one pure LZ4 catalog implementation for its own tested use.

**Exit:** crash injection covers every write/flush boundary; compressed data actually uses fewer physical pages; retained roots preserve exact decoded bytes; random/partial I/O and memory-pressure gates pass; allocation recovery and snapshot deletion remain bounded; no older format reader remains.

### Document and native tool integration

Implement the persistent piece tree and chunk indexes, then migrate editor navigation/rendering/undo to span cursors and root snapshots. Remove flat whole-document render snapshots and global line arrays from ordinary editing. Unify Unicode/shaping/caret mapping across rendering and interaction. Give assembler/linker/debugger requests independent workspaces and source spans.

Implement native project search, diff/merge, incremental syntax, symbol prefix completion, parallel builds and coherent debugger capture using the selected structures. Implement paging of large document/index content and all boundary/retained-root tests before replacing the corresponding production paths.

**Exit:** multiple views, concurrent search/build/save, large documents, Unicode edits, exact diagnostics, and history retention work with bounded memory and measured interaction latency.

### Media and semantic interaction integration

Move tone/playback/capture to one sound-period engine; unify stream clocks/conversion/resampling/mixing and add media-edit preview work. Move input interpretation, focus, composition, action applicability, clipboard/drag, and accessibility onto shared semantic state. Return actions to workspace/application composition for direct execution; keep application operation imports out of shared interaction code. Implement contact gestures and dictionary candidates with concrete modules and budgeted jobs.

Complete the persistent audio/video timelines, waveform/spectral indexes, coding profiles, streaming pressure, tiled image canvas and shared hit index. Validate complete recording/export publication, reference-frame retention, dictionary candidate quality, and semantic action replay across independently owned views.

**Exit:** playback/capture/editing and action equivalence tests pass under storage/network/render load; no per-sample/character generic dispatch; no lost key state or stale target pointers.

### Lifecycle and scale integration

Implement ordered shutdown/reset/restore/clone coordination in `system/`, the locked lifecycle state/gate in runtime, and host checkpoint gating. Implemented: `runtime/lifecycle.asm` is the single static owner of state, gate and participant progress (the coordinator keeps none), and the coordinator runs on `lifecycle_task` with the owner-task safepoint described under [System lifecycle](#system-lifecycle). Verify that requesting or observing a lifecycle transition introduces no upward call. Complete the coarse expiry wheel, large catalog ART, contended lock specializations, incremental backup chunking, and specified media/numeric capabilities. The former `ds_alt` production alternatives are retired; the only kept comparison is the S3-FIFO bench in `tests/cache_policy_bench.asm`.

**Exit:** lifecycle and scale tests cover all owners and failure transitions, including host egress gating and bounded pause recovery; no compatibility framework has appeared during integration. The complete capability/catalog audit below is the release gate.

### Catalog completion and combined acceptance

Implement every family in Other reusable operations and [Linear algebra and related numerical algorithms](#linear-algebra-and-related-numerical-algorithms), including the concrete capabilities with no present application call site. Follow the [native numerical dependency and acceptance sequence](#native-numerical-implementation-and-acceptance) for the expanded numerical families. Their prerequisites enter earlier stages when needed. Build independent semantic oracles and benchmarks for construction, query, update, memory pressure, numerical error, probabilistic guarantees and concurrency. Publish exact work/resident-memory requirements beside each header. Remove unused global scratch and duplicate immutable assets discovered by the whole-image symbol/section audit.

Run the combined reference-machine workload envelope, all storage/restore fault tests, full catalog tests, and same-feature performance comparisons. A catalog entry is not complete because its name or wrapper exists; its actual native algorithm, error path, bounds and independent evidence must exist. Finish every retained capability before marking the architecture implementation complete.

### Atomic changes and deletion rules

Maintain one active production design for each semantic operation. A test executable may link an old/reference implementation for comparison, but the shipping image does not carry a runtime old/new switch. Update headers, all assembly callers, tests, fixtures, generated assets, build dependencies, documentation, and diagnostic strings together. Search for old symbols and layouts after every replacement.

Use source history for discarded code. The stride scheduler and learned-score cache are deleted with the `ds_alt` collection; retaining an experimental target is justified only by a concrete comparison, as the published-SIEVE bench is. Do not promote discarded implementations into a generic algorithms library merely because they once existed.

## Verified FASM examples

Run:

```sh
sh research/fasm-sharing/run.sh
```

The proof assembles two concrete sum specializations, one caller-owned cursor implementation, two application objects, and an independent probe. Both apps reference the same u32 routine. The u64 routine is a separate specialization using a different load width/stride. The probe tests outputs, a wide value, empty input, independent interleaved cursor state, and exhaustion. Negative sources deliberately violate computed size and actual alignment.

The runner checks exactly one linked definition of each sum specialization, no upward/undefined references in the pure library objects, and no interpreter/dynamic program header. It uses temporary output directories and leaves production objects untouched. These are mechanism tests; the small summation kernel is not presented as an optimized vector reduction or a concurrency proof.

Historical executable checks from the 16 November 2026 research baseline:

| Command | Result and scope |
|---|---|
| `sh research/fasm-sharing/run.sh` | Exit 0 with FASM 1.73.35; positive execution, include guard, negative size/alignment, shared-symbol and static-link checks passed |
| `make -B -j4 kernel.elf gfx-test ring-test gpu-test` | Exit 0; the baseline image assembled/linked and all three existing host probes passed |
| `size kernel.elf` | Text 406,612; data 7,460; BSS 32,706,880 bytes |
| `readelf -SW crypto_asym.o` | Confirmed the 1 MiB NOBITS scratch section and its object flags; no claim that it is 1 MiB of instructions |

The build emitted `section '.data' type changed to PROGBITS`. Record and resolve section intent during extraction; this build was not warning-free. These checks do not include a new QEMU boot, a full device endurance run, the new library tests, or before/after performance measurements of the proposed migration. Those remain implementation gates, not implied results.

## Research method and decision record

The numerical expansion adds focused reading of 2024–2026 primary research on stable randomized least squares, mixed precision, sparse multiplication, kernel approximation and matrix-free orthogonalization, alongside foundational numerical analyses. The [frontier decision table](#numerical-selection-and-the-research-frontier) identifies recent preprints and hardware-specific evidence. Complexity and memory calculations in the numerical chapter are design derivations; none is presented as a measured guest result.

This document combines three kinds of evidence: published algorithm/specification work, inspection of upstream device implementations, and read-only queries/construction checks against the installed emulator. A published interface describes permitted behavior; upstream master code illustrates an implementation; the locally pinned binary determines what this release can actually instantiate. These are not interchangeable claims.

The initial platform research was performed on 16 November 2026; the complete capability and algorithm review is dated 17 November 2026. Primary sources include the current virtio 1.4 Committee Specification, ACPI 6.6, QEMU documentation/source, processor manuals, original algorithm papers, RFCs, Unicode/OpenType specifications and current codec publications. Upstream master links are research references; freeze the exact versions used by an implementation milestone in its build record.

Recent developments with direct design impact include virtio-rtc availability in the inspected QEMU, virtio input's concrete report-delivery behavior, the distinction between 2D scanout and accelerated graphics capsets, and AV2's released specification. None requires importing an external guest library or adopting another OS's application model.

The 16 November 2026 platform pass ran these local discovery commands, all with exit 0:

```sh
qemu-system-x86_64 --version
qemu-system-x86_64 -machine help
qemu-system-x86_64 -device help
qemu-system-x86_64 -display help
qemu-system-x86_64 -audio help
qemu-system-x86_64 -device virtio-keyboard-pci,help
qemu-system-x86_64 -device virtio-tablet-pci,help
qemu-system-x86_64 -device virtio-gpu-pci,help
qemu-system-x86_64 -device virtio-sound-pci,help
qemu-system-x86_64 -device virtio-rng-pci,help
qemu-system-x86_64 -device virtio-blk-pci-non-transitional,help
qemu-system-x86_64 -device virtio-net-pci-non-transitional,help
qemu-system-x86_64 -device virtio-rtc-pci,help
qemu-system-x86_64 -device vmgenid,help
qemu-system-x86_64 -object rng-builtin,help
```

The paused configuration check and its limits are described with the launch profile. The specified implementation gates are required behavior, not assertions of completed implementation.

For each adopted algorithm, record its real input bound, worst-case work, working memory, ownership assumptions and acceptance workload. Performance numbers from another OS or a paper are hypotheses to test here. The strongest design choice is the one supported by correctness and workload evidence under this OS's constraints, not the one with the newest name or most elaborate abstraction.

## Research references

Primary specifications, author papers, and official project documentation were consulted on 16 November 2026. Publication dates below are the document's dates, not search-engine crawl dates. References to other OS implementations supply algorithms and evidence, not code to import or interfaces to reproduce.

### Machine devices and execution

- **R01.** [Intel 64 and IA-32 Software Developer Manuals][R01]. Instruction, paging, interrupt, APIC, ordering and extended-state authority; download the exact revision used by the machine contract.
- **R02.** [Xen PVH boot specification][R02]. PHYS32 entry and boot-information contract used by QEMU's direct-kernel path.
- **R03.** [OASIS Virtio 1.4 Committee Specification 01][R03], 8 April 2026. Modern transport, queues and device wire protocols. Select only locally negotiated features.
- **R04.** [seL4 frequently asked questions][R04]. Kernel/user distinction and verification assumptions; relevant limitations for this ring-0 design.
- **R05.** [Baumann et al., The Multikernel][R05], SOSP 2009. Explicit communication and replicated state; considered and rejected as this system's topology.
- **R06.** [Fried et al., Caladan][R06], OSDI 2020. Tail-latency interference and fast scheduling; its published speedups are not predictions for this OS.
- **R07.** [Linux EEVDF scheduler documentation][R07]. Eligibility, virtual deadlines, and sleeping-task lag considerations.
- **R08.** [Linux deadline scheduling documentation][R08]. EDF, CBS and bandwidth-admission model.
- **R48.** [Intel HPET Specification 1.0a][R48]. Main-counter capabilities and tick-period conversion.
- **R49.** [QEMU HPET implementation][R49]. Virtual counter behavior; inspect the pinned release before implementation.
- **R55.** [QEMU VM Generation ID specification][R55]. Restore/clone notification and RNG-state implications.
- **R56.** [QEMU TCG instruction counting][R56]. TCG-only diagnostic; determinism limitations and distinction from cycle accuracy.
- **R57.** [QEMU record/replay][R57]. Recording external events, block replay and replay configuration.

### Memory concurrency and data structures

- **R09.** [Linux physical memory documentation][R09]. Buddy allocation and local frame caches as comparative implementation evidence.
- **R10.** [Bonwick, The Slab Allocator][R10], USENIX 1994. Fixed-object caching and allocator lifetime/debugging considerations.
- **R11.** [Ripoll's allocator research and TLSF publications][R11]. Constant-time class selection and the distinction from fragmentation/pool-growth cost.
- **R12.** [Linux intrusive red-black tree documentation][R12]. Embedded nodes and augmentation; implement the algorithms in assembly.
- **R13.** [Mellor-Crummey and Scott synchronization algorithms][R13], TOCS 1991 and later additions. Ticket/queue locks and contention tradeoffs.
- **R14.** [Leis et al., The Adaptive Radix Tree][R14], ICDE 2013. Adaptive nodes and ordered-key indexing; not selected without a matching workload.
- **R15.** [Linux Maple Tree documentation][R15]. Specialized range indexing; not a default replacement for small arrays.
- **R16.** [Varghese and Lauck, Hashed and Hierarchical Timing Wheels][R16], SOSP 1987. Efficient large timer populations and granularity tradeoffs.
- **R17.** [Zhang et al., SIEVE][R17], NSDI 2024. Cheap-hit eviction and its evaluated workload scope.
- **R18.** [Yang et al., FIFO Queues Are All You Need for Cache Eviction][R18], SOSP 2023. S3-FIFO and probation/ghost-state tradeoffs.
- **R40.** [Crowley, Data Structures for Text Sequences][R40]. Piece-table and other editor representations.
- **R47.** [Waldspurger and Weihl, Stride Scheduling][R47], MIT technical memorandum, 22 June 1995. Proportional service alternative.

### Storage and networking

- **R19.** [Rodeh, B-trees, Shadowing, and Clones][R19], ACM TOS, 2008. CoW tree and snapshot structure.
- **R20.** [Pillai et al., All File Systems Are Not Created Equal][R20], OSDI 2014. Application persistence-property failures.
- **R21.** [Mohan et al., Finding Crash-Consistency Bugs with Bounded Black-Box Crash Testing][R21], OSDI 2018. Exhaustive small workloads and recovery validation.
- **R22.** [QEMU invocation and block-cache options][R22]. Flush, snapshot, backend and error-reporting semantics.
- **R23.** [Linux NAPI documentation][R23]. Bounded receive polling and interrupt rearming; no dependency on its API.
- **R24.** [RFC 9293, TCP][R24], 2022. State and sequence-number baseline.
- **R25.** [RFC 6298, TCP Retransmission Timer][R25], 2011. RTT/RTO estimation and backoff.
- **R26.** [RFC 9438, CUBIC][R26], 2023. Selected congestion-control algorithm.
- **R27.** [RFC 8985, RACK-TLP][R27], 2021. Time-based loss detection and probing.
- **R28.** [BBR congestion-control draft 07][R28], 2 November 2026. Active experimental-status Internet-Draft at research time.
- **R30.** [RFC 8200, IPv6][R30], 2017. Packet structure and fragmentation behavior.
- **R31.** [RFC 8201, IPv6 Path MTU Discovery][R31], 2017. MTU error/measurement behavior.
- **R45.** [RFC 9000, QUIC][R45], 2021. Separate secure multiplexed transport considered for application demand.
- **R46.** [RFC 9002, QUIC Loss Detection and Congestion Control][R46], 2021. Recovery cost and state.
- **R61.** [RFC 4861, Neighbor Discovery][R61], 2007, and [RFC 4862, address autoconfiguration][R62], 2007. IPv6 configuration state machines; consult current errata and updates.
- **R63.** [RFC 7766, DNS Transport over TCP][R63], 2016. TCP DNS support, beyond a single UDP boot query.

### Graphics audio and text

- **R32.** [QEMU virtio-gpu documentation][R32]. 2D versus accelerated backends and capsets.
- **R33.** [QEMU virtio-sound documentation][R33]. Device setup and current implementation limits.
- **R34.** [Julius O. Smith, Windowed Sinc Interpolation][R34], Physical Audio Signal Processing. Bandlimited resampling and cutoff/history requirements.
- **R35.** [Pineda, A Parallel Algorithm for Polygon Rasterization][R35], SIGGRAPH 1988. Incremental edge functions.
- **R36.** [Unicode text segmentation][R36]. Grapheme/word/sentence boundaries and test profiles.
- **R37.** [Microsoft OpenType glyph processing][R37]. Script shaping and the role of substitution/positioning.
- **R38.** [PNG third edition][R38], W3C Recommendation, 24 June 2025. First-party image codec reference.
- **R39.** [RFC 9639, FLAC][R39], 2024. Lossless audio format and predictor/residual coding.
- **R58.** [Unicode bidirectional algorithm][R58]. The inspected release is Unicode 18.0.0, September 2026.
- **R59.** [Unicode line breaking][R59]. The inspected release is Unicode 18.0.0, September 2026.
- **R60.** [Unicode normalization][R60]. Canonical identity and conformance test requirements.

### Cryptography and verification

- **R29.** [RFC 9846, TLS 1.3][R29], July 2026. Current replacement for RFC 8446.
- **R41.** [RFC 8439, ChaCha20 and Poly1305][R41], 2018. AEAD construction and test vectors.
- **R42.** [Aumasson and Bernstein, SipHash][R42], 2012. Short-input keyed hashing and hash-flooding defense.
- **R43.** [FIPS 203, ML-KEM][R43], 13 August 2024. Post-quantum key establishment research horizon.
- **R44.** [Bond et al., Vale][R44], USENIX Security 2017. Verification of high-performance cryptographic assembly.
- **R50.** [RFC 5869, HKDF][R50], 2010. Extract/expand key derivation.
- **R51.** [RFC 7748, Elliptic Curves for Security][R51], 2016. X25519 and test vectors.
- **R52.** [RFC 8032, EdDSA][R52], 2017. Ed25519 and test vectors.
- **R53.** [RFC 9106, Argon2][R53], 2021. Memory-hard password derivation.
- **R54.** [NIST SP 800-90A Revision 1][R54], June 2015. Deterministic generator state machines; distinguish this final revision from later drafts.

### Additional platform input and implementation research

- **R64.** [ACPI Specification 6.6][R64], UEFI Forum, 2025. Platform tables, discovery and register/namespace semantics; only the selected QEMU subset is required.
- **R65.** [QEMU fw_cfg specification][R65]. Directory discovery, x86 ports, DMA and byte-order requirements.
- **R66.** [QEMU's modern virtio PCI wire definitions][R66]. Capability ranges, selectors, queue addresses and register widths; inspected as interface evidence, not copied code.
- **R67.** [Split and packed ring definitions][R67]. Alignment, index/event fields and descriptor layout.
- **R68.** [Virtio input wire definitions][R68]. Configuration queries and the compact event representation.
- **R69.** [QEMU virtio input implementation][R69]. Whole-report delivery, queue capacity behavior and status handling.
- **R70.** [QEMU virtio HID implementation][R70]. Keyboard, mouse, tablet and multitouch capability/event behavior.
- **R71.** [Input event semantics][R71], kernel documentation. Wire event meaning; no evdev API is adopted by this OS.
- **R72.** [Multitouch slot protocol][R72], kernel documentation. Contact identity, slot updates and frame boundaries.
- **R73.** [Virtio block definitions][R73]. Capacity units, command layouts and discard/zero feature distinctions.
- **R74.** [Virtio network definitions][R74]. Device headers, high feature numbers, control and offload semantics.
- **R75.** [Virtio GPU definitions][R75]. Resources, scanouts, transfers, fences and cursor commands.
- **R76.** [Virtio sound definitions][R76]. Queue roles, PCM control state and transfer/status fields.
- **R77.** [QEMU sound implementation][R77]. Actual supported PCM behavior, queue sizes and optional-feature limits.
- **R78.** [QEMU RNG implementation][R78]. Request completion, backend availability and entropy rate limiting.
- **R79.** [Virtio RTC definitions][R79]. Clock types, reads, capability discovery and optional correlation/alarm operations.
- **R80.** [QEMU RTC implementation][R80], 2026. Host-backed clock behavior; distinguish upstream master from the pinned binary.
- **R81.** [QEMU RTC PCI binding][R81]. Concrete PCI device configuration and the lack of the usual configurable-vector property.
- **R82.** [QEMU pvpanic device][R82]. Minimal guest-to-host fatal/shutdown event notification.
- **R83.** [QEMU QMP reference][R83]. Host control, input injection, device enumeration and asynchronous event semantics.
- **R84.** [QTest framework and protocol][R84]. Device-model investigation and controlled virtual time; distinct from guest integration.
- **R85.** [QEMU blkdebug][R85]. Directed block-error injection and ordering controls.

### Additional graphics media text and algorithm research

- **R86.** [Compositing and Blending Level 1][R86], W3C Candidate Recommendation Draft, 2024. Alpha/compositing equations, not a requirement to implement CSS.
- **R87.** [Venus protocol overview][R87], Mesa project. Virtio-gpu Vulkan serialization and host-memory/backend requirements; no Mesa guest library is adopted.
- **R88.** [OpenType glyph data][R88], Microsoft. Outline/location relationships and composite glyphs.
- **R89.** [OpenType glyph positioning][R89], Microsoft. Attachment, contextual placement and run-level typography.
- **R90.** [IANA Time Zone Database][R90]. Civil-time transition data; first-party conversion and formatting remain assembly.
- **R91.** [Knuth, Morris and Pratt, Fast Pattern Matching in Strings][R91], SIAM Journal on Computing, 1977. Streaming linear-time literal search.
- **R92.** [Thompson, Regular Expression Search Algorithm][R92], Communications of the ACM, 1968. Active-state search rather than unbounded backtracking.
- **R93.** [LZ4 block format][R93], Yann Collet. Bounded block compression representation; implement codecs independently.
- **R94.** [RFC 1951, DEFLATE][R94], 1996. Huffman and back-reference representation needed by PNG.
- **R95.** [RFC 6716, Opus][R95], 2012. Speech/music coding and bitstream behavior.
- **R96.** [RFC 8251, Opus corrections][R96], 2017. Apply corrections when implementing the selected Opus profile.
- **R97.** [AV1 bitstream and decoding specification][R97], AOMedia. Independent video-decoder implementation reference.
- **R98.** [AV2 specification and release][R98], AOMedia, v1.0.0, 28 May 2026. Current research frontier for measured compression/runtime evaluation.
- **R99.** [Cooley and Tukey, An Algorithm for the Machine Calculation of Complex Fourier Series][R99], Mathematics of Computation, 1965. In-house FFT foundation.
- **R100.** [RFC 3720, Appendix B: CRC32C][R100], 2004. Checksum algorithm definition only; no iSCSI storage interface is adopted.
- **R101.** [QEMU virtio GPU 2D implementation][R101]. Cursor dimensions, resource transfer and fence behavior as implementation evidence.
- **R102.** [Virtio status and transport feature definitions][R102]. Status progression and modern transport feature identifiers.
- **R103.** [OASIS virtio GPU device specification][R103], 2D cursor resource, cursor queue and 64×64 image constraint.
- **R104.** [Linux input event codes][R104]. Absolute/relative axes, button events, wheel detents and synchronization semantics.
- **R105.** [QEMU virtio-input HID implementation][R105]. QEMU mouse/tablet capability bitmaps and event mapping.
- **R106.** [Casiez and Roussel, No more Bricolage!, UIST 2011][R106]. Measured control-display gain functions and their device-resolution dependence.

### Directness overhaul sources

- **R107.** [Linux `clocks_calc_mult_shift`][R107]. Choice of the cycles→ns multiplier/shift pair under an overflow span; used for the TSC clock constants.
- **R108.** [Linux x86 TSC calibration (`tsc_read_refs`)][R108]. Bracketing a reference-clock read between TSC reads and retrying on a slow read; used for HPET calibration.
- **R109.** [Gueron and Kounavis, Intel Carry-Less Multiplication Instruction and its Usage for Computing the GCM Mode][R109], Intel, rev. 2.02, 2014. Karatsuba PCLMULQDQ multiply, two-step reduction and aggregated H-power GHASH.
- **R110.** [OpenSSL `aesni-x86_64.pl` (`aesni_ctr32_encrypt_blocks`)][R110]. 8-block interleaved AES-NI CTR pipelining.
- **R111.** [RFC 815, IP Datagram Reassembly Algorithms][R111], 1982. Hole-descriptor list reassembly.
- **R112.** [RFC 5722, Handling of Overlapping IPv6 Fragments][R112], 2009. Drop datagrams with overlapping fragments.
- **R113.** [Belazzougui, Botelho and Dietzfelbinger, Hash, Displace, and Compress][R113], ESA 2009. CHD static perfect hashing for the generated assembler keyword table.
- **R114.** [dav1d CDEF application][R114]. Saved line/column edge buffers that let CDEF and loop restoration filter in place.
- **R115.** [HarfBuzz `hb_buffer_t`][R115]. Output buffer that aliases the input until a length-changing substitution.
- **R116.** [Linux KVM documentation: paravirtual MSRs][R116] and [KVM CPUID bits][R116b]. `MSR_KVM_STEAL_TIME`, `struct kvm_steal_time` and its version protocol; `KVM_FEATURE_STEAL_TIME` in leaf `0x40000001`.
- **R117.** [Linux `update_rq_clock_task`][R117]. Steal-clock advance subtracted from the task clock, clamped to the interval (`CONFIG_PARAVIRT_TIME_ACCOUNTING`).
- **R118.** [Linux hardware latency detector][R118]. Tight TSC-reading loop in which a gap above a threshold is time the CPU was taken away; used by the weighted-share diagnostic to measure each task's execution time.

[R01]: https://www.intel.com/content/www/us/en/developer/articles/technical/intel-sdm.html
[R02]: https://github.com/xen-project/xen/blob/master/docs/misc/pvh.pandoc
[R03]: https://docs.oasis-open.org/virtio/virtio/v1.4/cs01/virtio-v1.4-cs01.html
[R04]: https://docs.sel4.systems/projects/sel4/frequently-asked-questions
[R05]: https://www.sigops.org/s/conferences/sosp/2009/papers/baumann-sosp09.pdf
[R06]: https://www.usenix.org/conference/osdi20/presentation/fried
[R07]: https://www.kernel.org/doc/html/latest/scheduler/sched-eevdf.html
[R08]: https://www.kernel.org/doc/html/latest/scheduler/sched-deadline.html
[R09]: https://docs.kernel.org/mm/physical_memory.html
[R10]: https://www.usenix.org/conference/usenix-summer-1994-technical-conference/slab-allocator-object-caching-kernel
[R11]: https://personales.upv.es/~iripoll/malloc_main.html
[R12]: https://docs.kernel.org/core-api/rbtree.html
[R13]: https://www.cs.rochester.edu/research/synchronization/
[R14]: https://db.in.tum.de/~leis/papers/ART.pdf
[R15]: https://docs.kernel.org/core-api/maple_tree.html
[R16]: https://www.cs.columbia.edu/~nahum/w6998/papers/sosp87-timing-wheels.pdf
[R17]: https://www.usenix.org/conference/nsdi24/presentation/zhang-yazhuo
[R18]: https://jasony.me/publication/sosp23-s3fifo.pdf
[R19]: https://research.ibm.com/publications/b-trees-shadowing-and-clones
[R20]: https://www.usenix.org/conference/osdi14/technical-sessions/presentation/pillai
[R21]: https://www.usenix.org/conference/osdi18/presentation/mohan
[R22]: https://www.qemu.org/docs/master/system/invocation.html
[R23]: https://docs.kernel.org/networking/napi.html
[R24]: https://www.rfc-editor.org/rfc/rfc9293.html
[R25]: https://www.rfc-editor.org/rfc/rfc6298.html
[R26]: https://www.rfc-editor.org/rfc/rfc9438.html
[R27]: https://www.rfc-editor.org/rfc/rfc8985.html
[R28]: https://datatracker.ietf.org/doc/html/draft-ietf-ccwg-bbr-07
[R29]: https://www.rfc-editor.org/info/rfc9846/
[R30]: https://www.rfc-editor.org/info/rfc8200/
[R31]: https://www.rfc-editor.org/info/rfc8201/
[R32]: https://www.qemu.org/docs/master/system/devices/virtio/virtio-gpu.html
[R33]: https://www.qemu.org/docs/master/system/devices/virtio/virtio-snd.html
[R34]: https://www.dsprelated.com/freebooks/pasp/Windowed_Sinc_Interpolation.html
[R35]: https://www.cs.drexel.edu/~deb39/Classes/Papers/comp175-06-pineda.pdf
[R36]: https://www.unicode.org/reports/tr29/
[R37]: https://learn.microsoft.com/en-us/typography/develop/processing-part1
[R38]: https://www.w3.org/TR/2025/REC-png-3-20250624/
[R39]: https://www.rfc-editor.org/rfc/rfc9639.html
[R40]: https://www.cse.iitb.ac.in/~sri/cs213/ds-for-sequences-crowley.pdf
[R41]: https://www.rfc-editor.org/info/rfc8439/
[R42]: https://www.aumasson.jp/siphash/siphash.pdf
[R43]: https://csrc.nist.gov/pubs/fips/203/final
[R44]: https://www.microsoft.com/en-us/research/publication/vale-verifying-high-performance-cryptographic-assembly-code/
[R45]: https://www.rfc-editor.org/info/rfc9000/
[R46]: https://www.rfc-editor.org/info/rfc9002/
[R47]: https://www.waldspurger.org/carl/papers/stride-mit-tm528.pdf
[R48]: https://www.intel.com/content/dam/www/public/us/en/documents/technical-specifications/software-developers-hpet-spec-1-0a.pdf
[R49]: https://github.com/qemu/qemu/blob/master/hw/timer/hpet.c
[R50]: https://www.rfc-editor.org/info/rfc5869/
[R51]: https://www.rfc-editor.org/info/rfc7748/
[R52]: https://www.rfc-editor.org/rfc/rfc8032.html
[R53]: https://www.rfc-editor.org/rfc/rfc9106.html
[R54]: https://csrc.nist.gov/pubs/sp/800/90/a/r1/final
[R55]: https://www.qemu.org/docs/master/specs/vmgenid.html
[R56]: https://www.qemu.org/docs/master/devel/tcg-icount.html
[R57]: https://www.qemu.org/docs/master/system/replay.html
[R58]: https://www.unicode.org/reports/tr9/tr9-52.html
[R59]: https://www.unicode.org/reports/tr14/tr14-57.html
[R60]: https://www.unicode.org/reports/tr15/tr15-58.html
[R61]: https://www.rfc-editor.org/info/rfc4861/
[R62]: https://www.rfc-editor.org/info/rfc4862/
[R63]: https://www.rfc-editor.org/info/rfc7766/
[R64]: https://uefi.org/specs/ACPI/6.6/
[R65]: https://www.qemu.org/docs/master/specs/fw_cfg.html
[R66]: https://github.com/qemu/qemu/blob/master/include/standard-headers/linux/virtio_pci.h
[R67]: https://github.com/qemu/qemu/blob/master/include/standard-headers/linux/virtio_ring.h
[R68]: https://github.com/qemu/qemu/blob/master/include/standard-headers/linux/virtio_input.h
[R69]: https://github.com/qemu/qemu/blob/master/hw/input/virtio-input.c
[R70]: https://github.com/qemu/qemu/blob/master/hw/input/virtio-input-hid.c
[R71]: https://docs.kernel.org/input/event-codes.html
[R72]: https://docs.kernel.org/input/multi-touch-protocol.html
[R73]: https://github.com/qemu/qemu/blob/master/include/standard-headers/linux/virtio_blk.h
[R74]: https://github.com/qemu/qemu/blob/master/include/standard-headers/linux/virtio_net.h
[R75]: https://github.com/qemu/qemu/blob/master/include/standard-headers/linux/virtio_gpu.h
[R76]: https://github.com/qemu/qemu/blob/master/include/standard-headers/linux/virtio_snd.h
[R77]: https://github.com/qemu/qemu/blob/master/hw/audio/virtio-snd.c
[R78]: https://github.com/qemu/qemu/blob/master/hw/virtio/virtio-rng.c
[R79]: https://github.com/qemu/qemu/blob/master/include/standard-headers/linux/virtio_rtc.h
[R80]: https://github.com/qemu/qemu/blob/master/hw/virtio/virtio-rtc.c
[R81]: https://github.com/qemu/qemu/blob/master/hw/virtio/virtio-rtc-pci.c
[R82]: https://www.qemu.org/docs/master/specs/pvpanic.html
[R83]: https://www.qemu.org/docs/master/interop/qemu-qmp-ref.html
[R84]: https://www.qemu.org/docs/master/devel/testing/qtest.html
[R85]: https://www.qemu.org/docs/master/devel/testing/blkdebug.html
[R86]: https://www.w3.org/TR/compositing-1/
[R87]: https://docs.mesa3d.org/drivers/venus.html
[R88]: https://learn.microsoft.com/en-us/typography/opentype/spec/glyf
[R89]: https://learn.microsoft.com/en-us/typography/opentype/spec/gpos
[R90]: https://www.iana.org/time-zones
[R91]: https://www.cs.jhu.edu/~misha/Spring23/Knuth77.pdf
[R92]: https://www.jmeiners.com/efficient-programming-with-components/papers/regular-expressions.pdf
[R93]: https://github.com/lz4/lz4/blob/dev/doc/lz4_Block_format.md
[R94]: https://www.rfc-editor.org/info/rfc1951/
[R95]: https://www.rfc-editor.org/info/rfc6716/
[R96]: https://www.rfc-editor.org/info/rfc8251/
[R97]: https://aomediacodec.github.io/av1-spec/av1-spec.pdf
[R98]: https://av2.aomedia.org/
[R99]: https://web.stanford.edu/class/cme324/classics/cooley-tukey.pdf
[R100]: https://www.rfc-editor.org/rfc/rfc3720.html#appendix-B
[R101]: https://github.com/qemu/qemu/blob/master/hw/display/virtio-gpu.c
[R102]: https://github.com/qemu/qemu/blob/master/include/standard-headers/linux/virtio_config.h
[R103]: https://github.com/oasis-tcs/virtio-spec/blob/master/device-types/gpu/description.tex
[R104]: https://www.kernel.org/doc/html/latest/input/event-codes.html
[R105]: https://github.com/qemu/qemu/blob/master/hw/input/virtio-input-hid.c
[R106]: https://gery.casiez.net/publications/UIST2011-NoMoreBricolage.pdf
[R107]: https://github.com/torvalds/linux/blob/master/kernel/time/clocksource.c
[R108]: https://github.com/torvalds/linux/blob/master/arch/x86/kernel/tsc.c
[R109]: https://www.intel.com/content/dam/develop/external/us/en/documents/clmul-wp-rev-2-02-2014-04-20.pdf
[R110]: https://github.com/openssl/openssl/blob/master/crypto/aes/asm/aesni-x86_64.pl
[R111]: https://www.rfc-editor.org/rfc/rfc815.html
[R112]: https://www.rfc-editor.org/rfc/rfc5722.html
[R113]: https://cmph.sourceforge.net/papers/esa09.pdf
[R114]: https://code.videolan.org/videolan/dav1d/-/blob/master/src/cdef_apply_tmpl.c
[R115]: https://github.com/harfbuzz/harfbuzz/blob/main/src/hb-buffer.hh
[R116]: https://docs.kernel.org/virt/kvm/x86/msr.html
[R116b]: https://docs.kernel.org/virt/kvm/x86/cpuid.html
[R117]: https://github.com/torvalds/linux/blob/master/kernel/sched/core.c
[R118]: https://docs.kernel.org/trace/hwlat_detector.html

## Shared architecture research sources

The linked primary papers, author documentation, assembler manual, CPU/device specifications, and algorithm descriptions support the mechanisms and comparisons above. Concrete native layouts, ownership composition, migration stages, and acceptance gates are the design proposed for this repository. Published benchmark rankings are not transferred to this machine.

| Reference | Source and use |
|---|---|
| S01 | [Tomasz Grysztar, FASM manual][S01]. Include preprocessing, macros, structures, virtual layouts, assertions, and ELF objects; checked against installed FASM 1.73.35. |
| S02 | [Abseil, Swiss Tables Design Notes][S02]. Control-byte groups, fingerprints, and SIMD candidate filtering. |
| S03 | [Leis, Kemper, Neumann, The Adaptive Radix Tree][S03]. Compressed byte-prefix indexing and adaptive node forms. |
| S04 | [Khuong and Morin, Array Layouts for Comparison-Based Searching][S04]. Sorted/Eytzinger/cache-oriented static layouts and workload sensitivity. |
| S05 | [Varghese and Lauck, Hashed and Hierarchical Timing Wheels][S05]. Coarse timer buckets and hierarchy costs. |
| S07 | [Lyu, Text Buffer Reimplementation][S07]. Piece storage, immutable-buffer line indexes, and actual editor access costs. |
| S08 | [Zed authors, Rope and SumTree][S08]. Persistent B+ sequence trees with subtree summaries. |
| S09 | [Zhang et al., SIEVE][S09]. Visited-bit eviction design and evaluated web-cache workloads. |
| S10 | [Lê et al., Correct and Efficient Work-Stealing for Weak Memory Models][S10]. Owner/thief deque synchronization, including x86. |
| S11 | [Stoica and Abdel-Wahab, EEVDF][S11]. Eligible virtual deadlines and proportional-service model. |
| S12 | [Abeni and Buttazzo, Integrating Multimedia Applications in Hard Real-Time Systems][S12]. Constant Bandwidth Server model. |
| S13 | [Bonwick and Adams, Magazines and Vmem][S13]. Per-CPU object caching and slab scalability. |
| S14 | [Masmano et al., A Constant-Time Dynamic Storage Allocator][S14]. TLSF structure, timing, and fragmentation analysis. |
| S15 | [Leijen et al., Mimalloc Free List Sharding in Action][S15]. Locality and deferred remote-free maintenance. |
| S16 | [Mellor-Crummey and Scott, Scalable Synchronization][S16]. Ticket/MCS algorithms and synchronization costs. |
| S17 | [Cox, Regular Expression Matching Can Be Simple and Fast][S17]. Thompson execution and complexity. |
| S18 | [Cox, Regular Expression Matching with a Trigram Index][S18]. Candidate indexes plus exact matching. |
| S19 | [Myers, An O(ND) Difference Algorithm and Its Variations][S19]. Edit scripts and linear-space refinement. |
| S20 | [Unicode Text Segmentation][S20]. Grapheme/word rules, restart context, generated property/state-machine approach. |
| S22 | [HarfBuzz, Clusters][S22]. Character/glyph correspondence and distinction from grapheme boundaries. |
| S23 | [Tree-sitter, Advanced Parsing][S23]. Synchronizing edits with retained syntax trees; used as design research, not a runtime dependency. |
| S24 | [Julius O. Smith, Windowed Sinc Interpolation][S24]. Bounded interpolation, filter tradeoffs, phase tables. |
| S25 | [Frigo and Johnson, The Design and Implementation of FFTW3][S25]. Measured transform composition and locality. |
| S27 | [Deutsch, DEFLATE description][S27]. Bit packing, canonical codes, LZ/Huffman semantics. |
| S28 | [Duda, Asymmetric Numeral Systems][S28]. Alternative entropy state and speed/ratio tradeoff. |
| S30 | [OASIS Virtio 1.4 Committee Specification][S30]. Real queue ownership, reset, and device obligations; no guest software compatibility inference. |
| S31 | [McKenney et al., A Tour Through RCU Requirements][S31]. Quiescence and reclamation constraints. |
| S32 | [Liétar et al., snmalloc][S32]. Batched remote-free ownership. |
| S33 | [Nir and Langley, ChaCha20 and Poly1305][S33]. AEAD primitive definition and vectors. |
| S34 | [Langley, Hamburg, Turner, Elliptic Curves for Security][S34]. X25519 ladder and implementation requirements. |
| S37 | [HACL*, Vale, and EverCrypt][S37]. Verified algorithm/assembly separation; no proof claimed for this repository. |
| S39 | [Pharr, Jakob, Humphreys, Bounding Volume Hierarchies][S39]. Spatial hierarchy ideas; 2D interaction requires its own cost evaluation. |
| S40 | [Larmore and Hirschberg, Optimal Length-Limited Huffman Codes][S40]. Package-merge time/space bounds. |
| S43 | [Xia et al., FastCDC][S43]. Content-defined backup chunk boundaries. |
| S48 | [Yang et al., FIFO Queues Are All You Need for Cache Eviction][S48]. S3-FIFO admission/eviction comparison. |
| S49 | [Kraska et al., The Case for Learned Index Structures][S49]. Learned-position alternative and its different workload assumptions. |
| S50 | [Perrin, Noise specification][S50]. Fixed IK pattern, payload security, primitive composition, and message limits; no framework implementation is proposed. |
| S51 | [Meta, Zstandard compression format][S51]. Frame, block, entropy and history semantics. |
| S52 | [Collet and Kucherawy, RFC 8878][S52]. Independent description of Zstandard framing and coding. |
| S53 | [Meta, Zstandard manual][S53]. Match-search parameters, workspace estimation and caller-supplied contexts. |
| S54 | [Meta, Zstandard decompressor errata][S54]. Valid edge cases missed by historical decoders and round-trip tests. |
| S55 | [Btrfs documentation, Compression][S55]. Independent compression-unit, incompressible-data and random-write tradeoffs. |
| S56 | [Lemire et al., Roaring Bitmaps][S56]. Concrete array/bitmap/run containers and SIMD set algebra. |
| S57 | [Lemire, Kurz and Rupp, Stream VByte][S57]. Separated control/payload integer decoding. |
| S58 | [Vigna, Quasi-Succinct Indices][S58]. Elias–Fano representation and navigable monotone sequences. |
| S59 | [Claude, Navarro and Ordóñez, Efficient Compressed Wavelet Trees over Large Alphabets][S59]. Wavelet matrix layout and query tradeoffs. |
| S60 | [Graf and Lemire, Binary Fuse Filters][S60]. Compact static approximate membership and construction costs. |
| S61 | [Groot Koerkamp, PtrHash][S61]. Modern throughput-oriented minimal perfect hashing. |
| S62 | [Lehmann, Sanders and Walzer, ShockHash][S62]. Space-focused minimal perfect hash construction. |
| S63 | [Ferragina and Vinciguerra, The PGM-index][S63]. Certified bounded-error indexing of ordered numeric keys. |
| S64 | [Axtmann et al., In-place Parallel Super Scalar Samplesort][S64]. Block distribution, cache locality and probabilistic work bounds. |
| S65 | [Crochemore and Perrin, Two-Way String-Matching][S65]. Linear-time contiguous search with small workspace. |
| S66 | [Aho and Corasick, Efficient String Matching][S66]. Multi-pattern failure automata and output-sensitive matching. |
| S67 | [Nong, Zhang and Chan, Linear Suffix Array Construction by Almost Pure Induced-Sorting][S67]. SA-IS construction and workspace. |
| S68 | [Ferragina and Manzini, Opportunistic Data Structures with Applications][S68]. BWT/FM-index search and compressed indexing. |
| S69 | [Tarjan, Depth-First Search and Linear Graph Algorithms][S69]. Strong components and DFS invariants. |
| S70 | [Ahuja, Magnanti and Orlin, Some Recent Advances in Network Flows][S70]. Radix priority structures and residual/preflow algorithms. |
| S71 | [Shewchuk, Adaptive Precision Arithmetic and Robust Predicates][S71]. Filtered exact orientation/incircle decisions. |
| S72 | [Leutenegger, Lopez and Edgington, STR][S72]. Packed R-tree construction and spatial-query tradeoffs; author-hosted paper. |
| S73 | [Felzenszwalb and Huttenlocher, Distance Transforms of Sampled Functions][S73]. Linear-work separable distance transforms. |
| S74 | [Goto and van de Geijn, Anatomy of High-Performance Matrix Multiplication][S74]. Cache/packing design, in the FLAME ACM TOMS collection. |
| S75 | [Van Zee and van de Geijn, BLIS][S75]. Concrete microkernels and blocked dense arithmetic. |
| S76 | [Anderson et al., LAPACK Users' Guide][S76]. Factorization, conditioning, error and workspace contracts. |
| S77 | [Davis, Rajamanickam and Sid-Lakhdar, Direct Methods for Sparse Linear Systems][S77]. Symbolic ordering, fill-in and sparse numerical phases. |
| S78 | [Paige and Saunders, LSQR][S78]. Sparse least-squares iteration and residual interpretation. |
| S79 | [Ahrens, Nguyen and Demmel, Efficient Reproducible Floating Point Summation and BLAS][S79]. Binned accumulation and reproducibility costs. |
| S80 | [Karnin, Lang and Liberty, Optimal Quantile Approximation in Streams][S80]. KLL space/error bounds and the distinction between mergeable and optimal-space variants. |
| S81 | [Masson, Rim and Lee, DDSketch][S81]. Relative-value error and mergeable logarithmic bins. |
| S82 | [Heule, Nunkesser and Hall, HyperLogLog in Practice][S82]. Sparse/dense cardinality estimation and bias engineering. |
| S83 | [Salmon et al., Random123][S83]. Counter-based parallel noncryptographic random generation. |
| S84 | [Vitter, Random Sampling with a Reservoir][S84]. Bounded retained samples and skip-based selection. |
| S85 | [Malkov and Yashunin, Hierarchical Navigable Small World Graphs][S85]. Approximate neighbor graph search and recall/work tradeoffs. |
| S86 | [Jégou, Douze and Schmid, Product Quantization for Nearest Neighbor Search][S86]. Compact vector codes and approximate distance tables. |
| S87 | [Roelands and Verhelst, WSOLA][S87]. Waveform-similarity time scaling and evaluation. |
| S88 | [Mohri, Pereira and Riley, Weighted Finite-State Transducers][S88]. Weighted path representations used here for dictionary composition. |
| S89 | [Marco-Sola et al., Optimal Gap-affine Alignment in O(s) Space][S89]. BiWFA scoring assumptions, time and workspace. |
| S92 | [Adams, Ryū][S92]. Shortest round-trip formatting, concrete numeric types and published proofs. |
| S93 | [Wimmer and Franz, Linear Scan Register Allocation on SSA Form][S93]. Live intervals, splitting and register/move ownership. |
| S94 | [Liu and Nocedal, On the Limited Memory BFGS Method][S94]. Limited-history optimization and line-search requirements. |
| S95 | [Anjaneya and Nagarakatte, Fast Polynomial Evaluation Using RLIBM][S95]. Correctly rounded elementary-function synthesis and evaluation. |
| S97 | [AOMedia, AV2 Specification][S97]. Current published coding specification and reference tables. |
| S98 | [Dillinger et al., Fast Succinct Retrieval and Approximate Membership Using Ribbon][S98]. Static filter/retrieval space-construction comparison. |
| S99 | [Woop, Benthin and Wald, Watertight Ray/Triangle Intersection][S99]. Consistent shared-edge geometric intersection. |
| S100 | [GNU MP, Algorithms][S100]. Size-specific multiprecision arithmetic and scratch tradeoffs. |
| S101 | [Lemire, Number Parsing at a Gigabyte per Second][S101]. Fast decimal parsing with correct difficult-case handling. |
| S102 | [Granlund and Montgomery, Division by Invariant Integers Using Multiplication][S102]. Reciprocal multiplication and correction conditions. |
| S103 | [Fenwick, A New Data Structure for Cumulative Frequency Tables][S103]. Mutable prefix sums and cumulative selection. |
| S104 | [Brent, An Algorithm with Guaranteed Convergence for Finding a Zero][S104]. Interpolation with bisection safeguards. |
| S105 | [Boncz, Zukowski and Nes, MonetDB/X100][S105]. Batch execution and cache-resident typed intermediates. |
| S106 | [Meta, FastCover dictionary builder][S106]. Bounded hashed d-mer frequencies and segment selection. |
| S107 | [Cormode and Muthukrishnan, The Count-Min Sketch][S107]. Update model, one-sided error and probability bounds. |
| S108 | [Metwally, Agrawal and El Abbadi, Frequent and Top-k Elements][S108]. Space-Saving candidate/error accounting. |
| S109 | [Vigna, Broadword Implementation of Rank/Select Queries][S109]. Concrete word-level rank/select and long-block indexing. |
| S110 | [Daciuk et al., Incremental Construction of Minimal Acyclic Finite State Automata][S110]. Sorted-input dictionary minimization. |
| S111 | [Lengauer and Tarjan, A Fast Algorithm for Finding Dominators in a Flowgraph][S111]. Balanced link/eval and dominator bounds. |
| S112 | [Alakuijala and Szabadka, Brotli Compressed Data Format][S112]. Standard stream, context coding, window and dictionary semantics. |
| S113 | [Deutsch, GZIP File Format][S113]. Members, optional headers, CRC-32 and modulo length. |
| S114 | [Deutsch and Gailly, ZLIB Compressed Data Format][S114]. Wrapper, dictionary identity and Adler-32 semantics. |
| S115 | [Fielding et al., HTTP Semantics][S115]. Content coding, negotiation, representation lengths and ranges. |
| S116 | [Fielding et al., HTTP/1.1][S116]. Incremental message framing and completion rules. |
| S117 | [Fielding et al., HTTP Caching][S117]. Variant identity and Vary handling. |
| S118 | [Google, Brotli format constants][S118]. Alphabet sizes and distinction between standard and extended windows. |
| S119 | [Google, Brotli decoder state][S119]. Separate header, history, context-map and Huffman ownership. |
| S120 | [Google, Brotli static dictionary][S120]. Exact immutable dictionary content size and indexing. |
| S121 | [Google, Brotli high-quality backward references][S121]. Bounded parse candidates and histogram cost refinement. |
| S122 | [Google, Zopfli optimal parsing][S122]. Iterative DEFLATE cost models and shortest-path reconstruction. |
| S123 | [Gailly and Adler, zlib Manual][S123]. Streaming progress, completion and buffer ownership as an independent oracle. |
| S124 | [Langdale and Lemire, Parsing Gigabytes of JSON per Second][S124]. SIMD structural scanning and separate grammar validation. |
| S125 | [Keiser and Lemire, Validating UTF-8 In Less Than One Instruction Per Byte][S125]. Vector classification and cross-block validation. |
| S126 | [Josefsson, Base16 Base32 and Base64 Data Encodings][S126]. Alphabet, padding and canonical tail rules. |
| S127 | [Subramanya et al., DiskANN][S127]. Bounded graph search and storage-backed vector indexing. |
| S128 | [Gao and Long, RaBitQ][S128]. Randomized one-bit quantization and conditional error bounds. |
| S129 | [Gao et al., Practical and Asymptotically Optimal Quantization][S129]. Multi-bit RaBitQ space/error tradeoffs. |
| S130 | [Ghashami et al., Frequent Directions][S130]. Deterministic matrix sketches, mergeability and covariance bounds. |
| S131 | [Halko Martinsson and Tropp, Finding Structure with Randomness][S131]. Randomized low-rank approximation and pass/accuracy tradeoffs. |
| S132 | [Griewank and Walther, Algorithm 799 Revolve][S132]. Checkpoint scheduling under a specified recomputation model. |
| S133 | [Een and Sorensson, An Extensible SAT Solver][S133]. CDCL implementation, watched literals and incremental assumptions. |
| S134 | [Biere et al., CaDiCaL 2.0][S134]. Modern practical SAT mechanisms and incremental correctness. |
| S135 | [Willsey et al., egg][S135]. E-graph congruence rebuilding, analyses and extraction. |
| S136 | [Hopcroft and Karp, Maximum Matchings in Bipartite Graphs][S136]. Layered augmenting paths and time bound. |
| S137 | [Fogel et al., CGAL Regularized Boolean Set Operations][S137]. Polygon arrangement, boundary and exact-geometry semantics. |
| S138 | [Rizzo, Effective Erasure Codes for Reliable Computer Communication][S138]. Finite-field reconstruction and coding tradeoffs. |
| S139 | [Intel, ISA-L erasure coding declarations][S139]. Systematic Cauchy construction, vector coefficient tables and inversion. |
| S140 | [BLAKE3 authors, BLAKE3 specification][S140]. Tree structure, domains and incremental chaining-value stack. |
| S141 | [Jacob et al., Integer Arithmetic Only Inference][S141]. Concrete affine quantization and widened arithmetic. |
| S143 | [Saint-Andre and Salz, Service Identity in TLS][S143]. Subject alternative identities and service matching. |
| S144 | [Blelloch, Prefix Sums and Their Applications][S144]. Work-efficient scans, compaction and parallel composition. |
| S145 | [Cruz-Filipe et al., Efficient Certified RAT Verification][S145]. Hint-based independently checked propositional proofs. |
| S146 | [Cooper et al., Internet X.509 Certificate and CRL Profile][S146]. Certificate paths, constraints and critical-extension validation. |
| S147 | [Moriarty et al., PKCS 1 RSA Cryptography][S147]. Exact PSS and PKCS1-v1.5 verification semantics. |
| S148 | [Epperly, Kressner and Nakatsukasa, Randomized Algorithms in Numerical Linear Algebra for Scientific Computing][S148]. October 2026 preprint; research map and embedding/access-model distinctions. |
| S149 | [Demmel et al., Communication-Optimal Parallel and Sequential QR and LU Factorizations][S149]. TSQR/CAQR communication, reflector representation and stability. |
| S150 | [Fukaya et al., Shifted CholeskyQR for Ill-Conditioned Matrices][S150]. Shifted QR3 conditioning, rounding and orthogonality assumptions. |
| S151 | [Balabanov, Melnichenko and Mahoney, Stable Matrix-Free Q-less QR][S151]. October 2026 preprint; CQRRTO and operator-error-dependent stability. |
| S152 | [Garrison, Chen and Ipsen, Mixed-Precision Randomized Cholesky-QR][S152]. June 2026 preprint; sketch precision and GPU-specific performance evidence. |
| S153 | [Epperly, Meier and Nakatsukasa, Fast Randomized Least-Squares Solvers Can Be Just as Accurate and Stable as Classical Direct Solvers][S153]. SPIR/FOSSILS, revised analysis, posterior checks and theorem assumptions. |
| S154 | [Meier et al., Are Sketch-and-Precondition Least Squares Solvers Numerically Stable?][S154]. 2024 finite-precision limitations of ordinary sketch-and-precondition. |
| S155 | [Amestoy et al., Five-Precision GMRES-Based Iterative Refinement][S155]. Author manuscript; distinct arithmetic roles and refinement error analysis. |
| S156 | [Carson and Daužickaitė, Mixed Precision Sketching for Least-Squares Problems][S156]. Revised June 2025; rounding in sketch-derived preconditioners. |
| S157 | [Alternative Basis Matrix Multiplication Is Fast and Stable][S157]. 2026 journal article; basis transformations, arithmetic costs and normwise stability. |
| S158 | [Kreutzer et al., A Unified Sparse Matrix Data Format for Wide SIMD Units][S158]. SELL-C-σ, padding and row-order/locality tradeoffs. |
| S159 | [Wolfson-Pou, Laukemann and Petrini, Generating Data Locality to Accelerate Sparse Matrix-Matrix Multiplication on CPUs][S159]. 2025 MAGNUS chunking, intermediate reordering and accumulation. |
| S160 | [Davis, SuiteSparse GraphBLAS: Graph Algorithms in the Language of Sparse Linear Algebra][S160]. Concrete sparse products, masks and semiring semantics; no imported ABI. |
| S161 | [hypre, BoomerAMG Documentation][S161]. Coarsening, interpolation, smoothers and coarse-operator complexity controls. |
| S162 | [Choi, Paige and Saunders, MINRES-QLP][S162]. Symmetric indefinite/singular systems and minimum-length solution semantics. |
| S163 | [Fong and Saunders, LSMR][S163]. Least-squares and damping, stopping measures and operator access. |
| S164 | [Barrett et al., Templates for the Solution of Linear Systems][S164]. Krylov recurrences, preconditioners, breakdown and work/storage comparison. |
| S165 | [Frangella, Tropp and Udell, Randomized Nyström Preconditioning][S165]. Regularized PSD systems, effective dimension and PCG. |
| S166 | [Gu and Eisenstat, Efficient Algorithms for Computing a Strong Rank-Revealing QR Factorization][S166]. Rank revelation and selected-column conditioning. |
| S167 | [Musco and Musco, Randomized Block Krylov Methods for Stronger and Faster Approximate SVD][S167]. Gap-independent approximation and iteration/error tradeoffs. |
| S168 | [Epperly, Tropp and Webber, XTrace][S168]. XTrace, XNysTrace and XDiag; exchangeability and spectral error behavior. |
| S169 | [Meyer et al., Hutch++: Optimal Stochastic Trace Estimation][S169]. PSD trace query complexity and confidence qualifications. |
| S170 | [Ubaru, Chen and Saad, Fast Estimation of tr(f(A)) via Stochastic Lanczos Quadrature][S170]. Sampling and function/quadrature error for spectral estimation. |
| S171 | [Persson, Chen and Musco, Randomized Block-Krylov Methods for Low-Rank Approximation of Matrix Functions][S171]. 2025 preprint, 2026 journal publication; reuse of function-projection work. |
| S172 | [Al-Mohy and Higham, A New Scaling and Squaring Algorithm for the Matrix Exponential][S172]. Padé degree/scaling selection and overscaling avoidance. |
| S173 | [Al-Mohy and Higham, Computing the Action of the Matrix Exponential][S173]. Scaled truncated-Taylor action on few vectors/columns. |
| S174 | [Al-Mohy and Higham, Improved Inverse Scaling and Squaring Algorithms for the Matrix Logarithm][S174]. Matrix logarithm accuracy, Schur form and scaling. |
| S175 | [Massei, Robol and Kressner, hm-toolbox: Software for HODLR and HSS Matrices][S175]. Hierarchical layouts, arithmetic, construction and compression assumptions. |
| S176 | [Börm, Grasedyck and Hackbusch, Introduction to Hierarchical Matrices with Applications][S176]. H/H² structure, admissibility and conditional complexity. |
| S177 | [Li et al., Butterfly Factorization][S177]. Complementary low-rank factors and distinct construction/apply costs. |
| S178 | [Oseledets, Tensor-Train Decomposition][S178]. Core/rank storage, TT-SVD and truncation error. |
| S179 | [Barnett, Magland and af Klinteberg, A Parallel Nonuniform Fast Fourier Transform Library][S179]. Spreading, kernel support and type 1/2/3 transforms. |
| S180 | [Albrecht, Bard and Hart, Efficient Multiplication of Dense Matrices over GF(2)][S180]. Packed-word arithmetic, Four Russians and fast multiplication. |
| S181 | [LinBox Team, FFLAS-FFPACK][S181]. Exact finite-field products, factors and rank-profile operations. |
| S182 | [Penninga, Finding Column Dependencies in Sparse Matrices over F2 by Block Wiedemann][S182]. Block projections, polynomial generators and reconstruction. |
| S183 | [Dao et al., FlashAttention][S183]. IO-aware exact-attention tiling; hardware-specific performance is separate. |
| S184 | [Gebremedhin, Manne and Pothen, What Color Is Your Jacobian?][S184]. Sparse derivative coloring, compression and recovery. |
| S185 | [Goulart and Chen, Clarabel][S185]. Homogeneous-embedding conic quadratic optimization and certificates. |
| S186 | [Stellato et al., OSQP][S186]. Repeated QP splitting and quasi-definite factor reuse. |
| S187 | [Knyazev, Toward the Optimal Preconditioned Eigensolver: LOBPCG][S187]. Block extremal eigenspaces, preconditioning and local projected problems. |
| S188 | [Petschow, Quintana-Orti and Bientinesi, Improved Accuracy and Parallelism for MRRR-Based Eigensolvers][S188]. Mixed-precision treatment of orthogonality/accuracy limitations. |
| S189 | [Yamazaki and Dongarra, Aasen’s Symmetric Indefinite Linear Solvers in LAPACK][S189]. One-/two-stage symmetric indefinite factors and storage/performance tradeoffs. |
| S190 | [Drmač and Veselić, New Fast and Accurate Jacobi SVD Algorithm I][S190]. Preconditioned Jacobi SVD and relative-accuracy-sensitive inputs. |
| S191 | [Beck and Teboulle, A Fast Iterative Shrinkage-Thresholding Algorithm][S191]. Convex composite optimization and accelerated objective-gap rate. |
| S192 | [Chambolle and Pock, A First-Order Primal-Dual Algorithm for Convex Problems][S192]. Saddle-point iteration, step-size conditions and gap convergence. |
| S193 | [Chen et al., Randomly Pivoted Cholesky][S193]. PSD kernel approximation with few entry evaluations. |
| S194 | [Epperly, Tropp and Webber, Embrace Rejection][S194]. Accelerated RPCholesky and the low-memory kernel-block representation. |
| S195 | [Epperly, A New Analysis of the Randomly Pivoted Cholesky Algorithm][S195]. August 2026 preprint; distinct expected trace and high-probability bounds. |
| S196 | [Künnemann, On Nondeterministic Derandomization of Freivalds’ Algorithm][S196]. Matrix-product verification and the randomized quadratic-work baseline. |
| S197 | [Balabanov and Grigori, Randomized Block Gram–Schmidt][S197]. 2025 publication; sketched block orthogonalization and low synchronization. |
| S198 | [Jang and Grigori, Randomized Orthogonalization Process with Reorthogonalization][S198]. 2025 reorthogonalization analysis and randomized Krylov use. |
| S199 | [Simoncini, Computational Methods for Linear Matrix Equations][S199]. Sylvester/Lyapunov equations, low-rank ADI and rational Krylov. |
| S200 | [Steihaug, The Conjugate Gradient Method and Trust Regions in Large Scale Optimization][S200]. Truncated CG, negative curvature and trust-region boundaries. |
| S201 | [Gustavson, Two Fast Algorithms for Sparse Matrices: Multiplication and Permuted Transposition][S201]. Row accumulation, nontrivial-product count and output ordering. |
| S202 | [Saad, A Flexible Inner-Outer Preconditioned GMRES Algorithm][S202]. Variable preconditioners and retained preconditioned directions. |
| S203 | [Bai et al., Templates for the Solution of Algebraic Eigenvalue Problems][S203]. Structured eigenproblem selection, reductions and iterative methods. |
| S204 | [PETSc, Linear System Solvers and Algebraic Multigrid][S204]. GAMG/smoothed aggregation and preconditioner structure; no adopted API. |
| S205 | [Parks et al., Recycling Krylov Subspaces for Sequences of Linear Systems][S205]. Recycled subspaces and repeated-system solve costs. |
| S206 | [Biggers, libdeflate `decompress_template.h`][S206]. Table-driven DEFLATE decoding with packed decode entries, subtables, branchless word refill and a fast loop with input/output margins. |
| S207 | [Manohar et al., ParlayANN: Scalable and Deterministic Parallel Graph-Based Approximate Nearest Neighbor Search Algorithms (PPoPP 2024)][S207]. Prefix-doubling batch insertion against a frozen graph and deterministic reverse-edge application for HNSW and Vamana builds. |
| S208 | [hnswlib `hnswalg.h`][S208]. Visited-list generations and the neighbour-selection heuristic's drop rule used by the HNSW implementation. |
| S209 | [Merrill and Garland, Merge-Based Parallel Sparse Matrix-Vector Multiplication (SC16)][S209]. Merge-path decomposition of CSR row ends and nonzeros, 2-D diagonal binary search, carry-out fix-up of rows split across threads. |
| S210 | [Demmel and Nguyen, Parallel Reproducible Summation (IEEE TC 64(7), 2015)][S210]. Data-independent exponent binning so a sum is bit-identical for any order and processor count. |
| S211 | [Adler, pigz `pigz.c`][S211]. Parallel gzip: fixed-size chunks primed with the previous 32 KiB, sync-flushed and concatenated, check values joined with crc32_combine/adler32_combine. |
| S212 | [Dowling and Gallier, Linear-Time Algorithms for Testing the Satisfiability of Propositional Horn Formulae (J. Logic Programming 1(3), 1984)][S212]. Unit propagation as Horn-formula satisfiability. Horn satisfiability, which unit propagation decides, is P-complete under log-space reductions. |
| S213 | [Hart, Nilsson and Raphael, A Formal Basis for the Heuristic Determination of Minimum Cost Paths (IEEE TSSC 4(2), 1968)][S213]. A* expansion order and optimality with a consistent heuristic. |
| S214 | [Reif, Depth-First Search is Inherently Sequential (Information Processing Letters 20(5), 1985)][S214]. P-completeness of lexicographic DFS order. |
| S215 | [Blelloch, Gu, Shun and Sun, Parallelism in Randomized Incremental Algorithms (JACM 67(5), 2020)][S215]. Rounds of incremental Delaunay insertions whose encroached regions are independent; a point proceeds when it is the earliest encroaching point. |
| S216 | [Blelloch, Fineman, Gibbons and Shun, Internally Deterministic Parallel Algorithms Can Be Fast (PPoPP 2012)][S216]. Deterministic reservations: a prefix of the priority order reserves with write-min, winners commit, losers retry; incremental Delaunay with the prefix kept below the mesh size. |

[S01]: https://github.com/tgrysztar/fasm/blob/master/FASM.TXT
[S02]: https://abseil.io/about/design/swisstables
[S03]: https://www.inf.ufpr.br/eduardo/ensino/ci809/papers/leis-icde2013.pdf
[S04]: https://arxiv.org/abs/1509.05053
[S05]: https://www.cs.columbia.edu/~nahum/w6998/papers/ton97-timing-wheels.pdf
[S07]: https://code.visualstudio.com/blogs/2018/03/23/text-buffer-reimplementation
[S08]: https://zed.dev/blog/zed-decoded-rope-sumtree
[S09]: https://www.usenix.org/system/files/nsdi24-zhang-yazhuo.pdf
[S10]: https://fzn.fr/readings/ppopp13.pdf
[S11]: https://people.eecs.berkeley.edu/~istoica/papers/eevdf-tr-95.pdf
[S12]: https://www.cis.upenn.edu/~lee/01cis642/papers/AB98.pdf
[S13]: https://www.usenix.org/legacy/event/usenix01/full_papers/bonwick/bonwick_html/index.html
[S14]: https://www.wide-dot.com/tlsf/paper/jrts2008.pdf
[S15]: https://www.microsoft.com/en-us/research/publication/mimalloc-free-list-sharding-in-action/
[S16]: https://www.cs.rochester.edu/research/synchronization/pseudocode/ss.html
[S17]: https://swtch.com/~rsc/regexp/regexp1.html
[S18]: https://swtch.com/~rsc/regexp/regexp4.html
[S19]: https://neil.fraser.name/writing/diff/myers.pdf
[S20]: https://www.unicode.org/reports/tr29/tr29-49.html
[S22]: https://harfbuzz.github.io/clusters.html
[S23]: https://tree-sitter.github.io/tree-sitter/using-parsers/3-advanced-parsing.html
[S24]: https://dsprelated.com/freebooks/pasp/Windowed_Sinc_Interpolation.html
[S25]: https://math.mit.edu/~stevenj/papers/FrigoJo05.pdf
[S27]: https://www.rfc-editor.org/rfc/rfc1951.html
[S28]: https://arxiv.org/abs/1311.2540
[S30]: https://docs.oasis-open.org/virtio/virtio/v1.4/virtio-v1.4.html
[S31]: https://www.kernel.org/doc/html/v6.7/RCU/Design/Requirements/Requirements.html
[S32]: https://www.microsoft.com/en-us/research/wp-content/uploads/2020/04/snmalloc.pdf
[S33]: https://www.rfc-editor.org/rfc/rfc8439.html
[S34]: https://www.rfc-editor.org/rfc/rfc7748.html
[S37]: https://hacl-star.github.io/HaclValeEverCrypt.html
[S39]: https://www.pbr-book.org/4ed/Primitives_and_Intersection_Acceleration/Bounding_Volume_Hierarchies
[S40]: https://ics.uci.edu/~dhirschb/pubs/LenLimHuff.pdf
[S43]: https://www.usenix.org/conference/atc16/technical-sessions/presentation/xia
[S48]: https://juncheng.seas.harvard.edu/publication/sosp23-s3fifo.pdf
[S49]: https://arxiv.org/abs/1712.01208
[S50]: https://noiseprotocol.org/noise.html
[S51]: https://github.com/meta/zstd/blob/dev/doc/zstd_compression_format.md
[S52]: https://www.rfc-editor.org/rfc/rfc8878.html
[S53]: https://github.com/meta/zstd/blob/dev/doc/zstd_manual.html
[S54]: https://github.com/meta/zstd/blob/dev/doc/decompressor_errata.md
[S55]: https://btrfs.readthedocs.io/en/latest/Compression.html
[S56]: https://arxiv.org/abs/1709.07821
[S57]: https://arxiv.org/abs/1709.08990
[S58]: https://arxiv.org/abs/1206.4300
[S59]: https://arxiv.org/abs/1405.1220
[S60]: https://arxiv.org/abs/2201.01174
[S61]: https://arxiv.org/abs/2502.15539
[S62]: https://arxiv.org/abs/2310.14959
[S63]: https://arxiv.org/abs/1910.06169
[S64]: https://arxiv.org/abs/1705.02257
[S65]: https://www.cin.ufpe.br/~paguso/courses/if767/bib/Crochemore_1991.pdf
[S66]: https://cr.yp.to/bib/1975/aho.pdf
[S67]: https://cin.ufpe.br/~paguso/courses/if767/bib/Nong_2009.pdf
[S68]: https://people.unipmn.it/manzini/papers/focs00draft.pdf
[S69]: https://www.cs.cmu.edu/~cdm/resources/Tarjan1972-sccs.pdf
[S70]: https://dspace.mit.edu/entities/publication/c9e10c5c-9326-45a9-a330-231e6d4a8df3
[S71]: https://www.cs.cmu.edu/~quake/robust.html
[S72]: https://www.cs.du.edu/~leut/icdepaper.ps
[S73]: https://cs.brown.edu/people/pfelzens/papers/dt-final.pdf
[S74]: https://www.cs.utexas.edu/~flame/books/ACMTOMS.pdf
[S75]: https://www.cs.utexas.edu/~flame/pubs/blis_toms_rev1.pdf
[S76]: https://netlib.org/lapack/lug/
[S77]: https://people.engr.tamu.edu/davis/publications_files/survey_tech_report.pdf
[S78]: https://web.stanford.edu/group/SOL/software/lsqr/
[S79]: https://www2.eecs.berkeley.edu/Pubs/TechRpts/2016/EECS-2016-121.html
[S80]: https://arxiv.org/abs/1603.05346
[S81]: https://arxiv.org/abs/1908.10693
[S82]: https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/40671.pdf
[S83]: https://random123.com/
[S84]: https://www.cs.umd.edu/~samir/498/vitter.pdf
[S85]: https://arxiv.org/abs/1603.09320
[S86]: https://rutgers-db.github.io/cs541-fall19/paper/pqscan.pdf
[S87]: https://www.isca-archive.org/eurospeech_1993/roelands93_eurospeech.html
[S88]: https://cs.nyu.edu/~mohri/postscript/hbka.pdf
[S89]: https://doi.org/10.1093/bioinformatics/btad074
[S92]: https://github.com/ulfjack/ryu/blob/master/README.md
[S93]: https://c9x.me/compile/bib/Wimmer10a.pdf
[S94]: https://users.iems.northwestern.edu/~nocedal/PDFfiles/limited-memory.pdf
[S95]: https://people.cs.rutgers.edu/~santosh.nagarakatte/papers/cgo-2023-rlibm.pdf
[S97]: https://av2.aomedia.org/v1.0.0/index.html
[S98]: https://arxiv.org/abs/2109.01892
[S99]: https://jcgt.org/published/0002/01/05/
[S100]: https://gmplib.org/manual/Algorithms
[S101]: https://arxiv.org/abs/2101.11408
[S102]: https://blol.org/wp-content/uploads/2008/01/divcnst-pldi94.pdf
[S103]: https://doi.org/10.1002/SPE.4380240306
[S104]: https://maths-people.anu.edu.au/brent/pd/rpb005.pdf
[S105]: https://www.cidrdb.org/cidr2005/papers/P19.pdf
[S106]: https://github.com/meta/zstd/blob/dev/lib/dictBuilder/fastcover.c
[S107]: https://www.cs.ox.ac.uk/people/graham.cormode/pubs/html/CormodeMuthukrishnan04CMJalg.html
[S108]: https://www.cs.emory.edu/~cheung/Courses/584/Syllabus/papers/Frequency-count/2005-Metwally-Top-k-elements.pdf
[S109]: https://vigna.di.unimi.it/ftp/papers/Broadword.pdf
[S110]: https://aclanthology.org/J00-1002/
[S111]: https://www.cs.princeton.edu/courses/archive/fall05/cos528/handouts/A%20Fast%20Algorithm.pdf
[S112]: https://www.rfc-editor.org/rfc/rfc7932.html
[S113]: https://www.rfc-editor.org/rfc/rfc1952.html
[S114]: https://www.rfc-editor.org/rfc/rfc1950.html
[S115]: https://www.rfc-editor.org/rfc/rfc9110.html
[S116]: https://www.rfc-editor.org/rfc/rfc9112.html
[S117]: https://www.rfc-editor.org/rfc/rfc9111.html
[S118]: https://github.com/google/brotli/blob/master/c/common/constants.h
[S119]: https://github.com/google/brotli/blob/master/c/dec/state.h
[S120]: https://github.com/google/brotli/blob/master/c/common/dictionary.c
[S121]: https://github.com/google/brotli/blob/master/c/enc/backward_references_hq.c
[S122]: https://github.com/google/zopfli/blob/master/src/zopfli/squeeze.c
[S123]: https://zlib.net/manual.html
[S124]: https://arxiv.org/abs/1902.08318
[S125]: https://arxiv.org/abs/2010.03090
[S126]: https://www.rfc-editor.org/rfc/rfc4648.html
[S127]: https://papers.nips.cc/paper_files/paper/2019/file/09853c7fb1d3f8ee67a61b6bf4a7f8e6-Paper.pdf
[S128]: https://arxiv.org/abs/2405.12497
[S129]: https://arxiv.org/abs/2409.09913
[S130]: https://arxiv.org/abs/1501.01711
[S131]: https://tropp.caltech.edu/papers/HMT11-Finding-Structure.pdf
[S132]: https://doi.org/10.1145/347837.347846
[S133]: https://ai.dmi.unibas.ch/research/reading_group/een-sorensson-sat2003.pdf
[S134]: https://cca.informatik.uni-freiburg.de/papers/BiereFallerFazekasFleuryFroleyksPollitt-CAV24.pdf
[S135]: https://arxiv.org/abs/2004.03082
[S136]: https://web.eecs.umich.edu/~pettie/matching/Hopcroft-Karp-bipartite-matching.pdf
[S137]: https://doc.cgal.org/latest/Boolean_set_operations_2/index.html
[S138]: https://www.cs.utexas.edu/~lam/395t/papers/FEC-rizzo.pdf
[S139]: https://github.com/intel/isa-l/blob/master/include/erasure_code.h
[S140]: https://github.com/BLAKE3-team/BLAKE3-specs/blob/master/blake3.tex
[S141]: https://arxiv.org/abs/1712.05877
[S143]: https://www.rfc-editor.org/rfc/rfc9525.html
[S144]: https://www.cs.cmu.edu/~guyb/papers/Ble93.pdf
[S145]: https://www.cs.utexas.edu/~marijn/publications/lrat.pdf
[S146]: https://www.rfc-editor.org/rfc/rfc5280.html
[S147]: https://www.rfc-editor.org/rfc/rfc8017.html
[S148]: https://arxiv.org/abs/2610.38157
[S149]: https://arxiv.org/abs/0806.2159
[S150]: https://arxiv.org/abs/1809.11085
[S151]: https://arxiv.org/abs/2610.16101
[S152]: https://arxiv.org/abs/2606.18411
[S153]: https://arxiv.org/abs/2406.03468
[S154]: https://ora.ox.ac.uk/objects/uuid%3Adbe35981-0b53-4bdd-b5a3-b09b69547f6b/files/rh989r4297
[S155]: https://eprints.maths.manchester.ac.uk/2852/1/paper.pdf
[S156]: https://arxiv.org/abs/2410.06319
[S157]: https://link.springer.com/article/10.1007/s00211-026-01531-9
[S158]: https://arxiv.org/abs/1307.6209
[S159]: https://arxiv.org/abs/2501.07056
[S160]: https://people.engr.tamu.edu/davis/publications_files/toms_graphblas.pdf
[S161]: https://hypre.readthedocs.io/en/stable/solvers-boomeramg.html
[S162]: https://arxiv.org/abs/1003.4042
[S163]: https://web.stanford.edu/group/SOL/software/lsmr/
[S164]: https://www.netlib.org/templates/templates.pdf
[S165]: https://arxiv.org/abs/2110.02820
[S166]: https://epubs.siam.org/doi/10.1137/0917055
[S167]: https://arxiv.org/abs/1504.05477
[S168]: https://arxiv.org/abs/2301.07825
[S169]: https://arxiv.org/abs/2010.09649
[S170]: https://www.cs.cornell.edu/courses/cs6241/2020sp/readings/Ubaru-2017-fast.pdf
[S171]: https://arxiv.org/abs/2502.01888
[S172]: https://eprints.maths.manchester.ac.uk/1300/1/alhi09a.pdf
[S173]: https://eprints.maths.manchester.ac.uk/1591/1/alhi11.pdf
[S174]: https://eprints.maths.manchester.ac.uk/1851/1/110852553-1.pdf
[S175]: https://web.dm.unipi.it/robol/assets/pdf/hm-toolbox.pdf
[S176]: https://people.math.ethz.ch/~hiptmair/Seminars/HMAT/Papers/BGH03.pdf
[S177]: https://arxiv.org/abs/1502.01379
[S178]: https://users.math.msu.edu/users/iwenmark/Teaching/CMSE890/TENSOR_oseledets2011.pdf
[S179]: https://arxiv.org/abs/1808.06736
[S180]: https://arxiv.org/abs/0811.1714
[S181]: https://linbox-team.github.io/fflas-ffpack/
[S182]: https://ir.cwi.nl/pub/4642/
[S183]: https://arxiv.org/abs/2205.14135
[S184]: https://www.cs.purdue.edu/homes/apothen/Papers/sirev2005.pdf
[S185]: https://arxiv.org/abs/2405.12762
[S186]: https://web.stanford.edu/~boyd/papers/pdf/osqp.pdf
[S187]: https://epubs.siam.org/doi/abs/10.1137/S1064827500366124?journalCode=sjoce3
[S188]: https://arxiv.org/abs/1304.1864
[S189]: https://www.netlib.org/lapack/lawnspdf/lawn294.pdf
[S190]: https://epubs.siam.org/doi/10.1137/050639193
[S191]: https://www.tau.ac.il/~becka/FISTA.pdf
[S192]: https://www.uni-muenster.de/AMM/num/Vorlesungen/MathemBV_SS16/literature/ChambollePock2011.pdf
[S193]: https://arxiv.org/abs/2207.06503
[S194]: https://arxiv.org/abs/2410.03969
[S195]: https://arxiv.org/abs/2608.20633
[S196]: https://drops.dagstuhl.de/entities/document/10.4230/LIPIcs.ESA.2018.56
[S197]: https://epubs.siam.org/doi/10.1137/22M1518396
[S198]: https://onlinelibrary.wiley.com/doi/10.1002/nla.70029
[S199]: https://www.dm.unibo.it/~simoncin/matrixeq.pdf
[S200]: https://epubs.siam.org/doi/10.1137/0720042
[S201]: https://research.ibm.com/publications/two-fast-algorithms-for-sparse-matrices-multiplication-and-permuted-transposition
[S202]: https://www-users.cse.umn.edu/~saad/PDF/umsi-91-279.pdf
[S203]: https://netlib.org/utk/people/JackDongarra/etemplates/book.html
[S204]: https://petsc.org/release/manual/ksp/
[S205]: https://vtechworks.lib.vt.edu/bitstream/handle/10919/48161/040607277.pdf
[S206]: https://github.com/ebiggers/libdeflate/blob/master/lib/decompress_template.h
[S207]: https://arxiv.org/abs/2305.04359
[S208]: https://github.com/nmslib/hnswlib/blob/master/hnswlib/hnswalg.h
[S209]: https://dl.acm.org/doi/10.5555/3014904.3014982
[S210]: https://doi.org/10.1109/TC.2014.2345391
[S211]: https://github.com/madler/pigz/blob/master/pigz.c
[S212]: https://doi.org/10.1016/0743-1066(84)90014-1
[S213]: https://doi.org/10.1109/TSSC.1968.300136
[S214]: https://doi.org/10.1016/0020-0190(85)90024-9
[S215]: https://arxiv.org/abs/1810.05303
[S216]: https://people.csail.mit.edu/jshun/determ.pdf
