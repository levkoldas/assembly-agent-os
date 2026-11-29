# Agent instructions

These rules apply throughout the repository. Read the relevant sections of [OS_RESEARCH_DESIGN.md](docs/architecture.md) for the current target, capability scope, architecture, ownership and implementation requirements. Distinguish that document's target designs from implemented behavior, and verify the current source before acting. Revise the design when better evidence warrants it; existing documentation is not a reason to preserve an inferior solution. Explicit user instructions take precedence over these repository rules.

## Bespoke system mandate (MANDATORY)

- **Own the Whole System**: Design the OS, applications, libraries, tools, storage and device integration as one coherent system. All project-controlled interfaces, layouts and callers can change together. Choose the best end-to-end design, including changes across layers, instead of treating existing module boundaries as fixed.

- **Technical Merit Governs**: Correctness and required semantics are hard constraints. Within them, evaluate architectural coherence, latency, throughput, memory, data movement, resource efficiency, clarity, verifiability and maintainability on the actual target. State material tradeoffs. Familiarity, popularity, ecosystem convention and standards compliance are not independent reasons to choose a design.

- **No Inherited Software Contracts**: Do not assume obligations to POSIX, Unix, Linux, Windows, foreign ABIs/APIs, process models, file formats or application ecosystems. Adopt an external convention only when it is technically justified for this system or explicitly required by the user. Bespoke design permits using established algorithms and conventions when they are best; novelty itself is not a goal.

- **Chosen Boundaries Must Be Correct**: Respect the real instruction-set, processor, boot-environment and device/emulator requirements of the target. When a required feature adopts an external codec, encoding or protocol, implement its selected byte format and semantics correctly at that boundary. Keep internal representations and interfaces under project control. Freedom from unrelated conformance obligations never permits invalid hardware execution, corrupt formats or incorrect mathematics.

- **No Compatibility**: This project has no backwards-compatibility, legacy-support or software-interoperability mandate. Do not preserve obsolete contracts or add compatibility layers, shims, adapters, deprecation machinery, dual-version readers/writers, old/new switches or compatibility fallbacks. Existing code, stored fixtures and current consumers create no exception. Implement the current design and remove the superseded implementation.

- **Break and Replace Coherently**: Rename, reshape or remove APIs, layouts, persistent formats, configuration and environment variables when that improves the authorized design. Update all affected producers, consumers, tests and assets together. Any required data conversion is a bounded migration operation, not a retained compatibility path. Permission to break an interface does not authorize discarding user data or unrelated work.

- **Unlimited Engineering, Bounded Execution**: Assume infinite development time, skill and effort. Do not choose a shortcut, inferior algorithm, incomplete integration or reduced requirement to avoid difficult engineering. Runtime CPU, memory, cache, I/O, latency and energy remain finite. Simplicity is valuable when it improves the design; complexity must earn its runtime or correctness benefit.

- **Design the Complete Required Capability Set**: Capabilities explicitly included by the user or the current design are normal requirements, even when no application calls them yet. Include their representations, lifetimes, integration, error behavior and verification in the architecture. Preserve explicit exclusions. Do not defer required capabilities under a "future" label, invent additional product scope, or interpret the catalog as an instruction to implement every module during every task.

## Native execution and consolidation (MANDATORY)

- **Preserve Direct Execution**: Keep the OS, guest applications, libraries and native development tools in assembly; respect the documented boundary for host development/test equipment. Use direct calls, concrete shared layouts and static whole-image composition. Import useful algorithms without importing a foreign runtime or software architecture. Add indirection, serialization, queues or execution contexts only for a real ordering, ownership, suspension, hardware or scheduling requirement.

- **Consolidate Responsibilities**: Give each resource lifecycle, shared invariant, representation and immutable asset one authoritative owner. Consolidate duplicated allocation, caching, submission, completion, validation and reclamation rules as well as duplicated code. Do not hide duplicate implementations behind a common wrapper, or replace them with one universal manager that mixes unrelated lifetimes and policies.

- **Share Source Without Erasing Specialization**: Use shared headers, FASM macros and concrete entry points to reuse mechanics while resolving element types, layouts and target ISA at assembly time where appropriate. Preserve useful fused loops and locality. Multiple kernels are justified by distinct semantics, accuracy, data shape or measured execution domains; they must share the relevant contracts and verification. Avoid per-element generic dispatch and universal context records.

- **Keep Dependencies Downward**: Pure libraries own algorithms and representations; runtime owns admission, scheduling, allocation and resource lifetimes; drivers own device protocols; composition connects them to applications. Library work memory and mutable contexts are caller-owned. Libraries return concrete operation requests when external work is needed, rather than importing drivers, application code or hidden upward callbacks. Give immutable tables one emitting owner.

- **Make Lifetime and Concurrency Explicit**: Every mutable field needs an owner, named lock or specified atomic protocol. State borrowing, retention, transfer, cancellation and completion rules. Shared addressability does not establish synchronization, and requesting cancellation does not end device access. Share buffers only when their lifetime, aliasing, alignment and access rules permit it.

- **Avoid Speculative Machinery**: Do not add plugin systems, provider registries, factories, compatibility adapters, strategy frameworks, feature flags or portability layers for hypothetical consumers. A required catalog operation can have a concrete implementation and independent test target without dormant global scratch or boot initialization. Keep comparisons and reference implementations out of production paths unless they serve a distinct required operation.

- **Distinguish Algorithm Safeguards from Compatibility**: Bounds checks, accurate difficult-case handling, refinement, recovery, hardware feature negotiation and workload-dependent algorithm selection can be essential parts of one correct design. Justify them by an actual requirement and explicit contract. Do not remove necessary safeguards merely because they resemble an alternative path, or use them as a pretext to retain obsolete implementations.

## Research and technical decisions (MANDATORY)

- **Research Before Nontrivial Logic**: Explicitly search for and cite the best-fit algorithms and data structures before implementing nontrivial logic. Prefer original papers, official specifications and author-maintained documentation. Compare the strongest relevant candidates and state time/space complexity, assumptions and why the selected method fits the target workload. Keep the decision and supporting references with the relevant design or implementation documentation.

- **Separate Evidence from Inference**: Distinguish published results, proposed design, inspected source and measured behavior. Mark preprints, workload assumptions and hardware-specific results. A recent paper, asymptotic record, vendor benchmark or implementation in another language does not prove superiority here. Established methods remain valid when they best meet this system's contract.

- **Account for the Entire Operation**: Include setup, conversion, packing, copying, indexing, synchronization, allocation, validation and cleanup in comparisons. Account for resident and peak live memory, worker-private scratch, retained inputs/outputs, cache metadata and pinned I/O. Amortize preparation only over actual reuse. Measure interactive tail latency and competing work as well as isolated throughput.

- **Declare Quality and Failure Contracts**: State exact versus approximate results, rounding, conditioning, reproducibility, probability/error bounds and their assumptions where applicable. Do not silently substitute a weaker result or confuse resource exhaustion, invalid input, failed convergence and successful completion. Validate against the original problem when transformed or approximate intermediates are used.

- **Specialize for the Actual Target**: Choose concrete instruction, representation and algorithm domains from the declared machine and workload. Validate CPU requirements and preserve enabled machine state. Do not assume physical GPU capabilities, distributed-system costs, foreign platform constraints or unbounded RAM. Use admission, streaming, tiling or external-memory designs where the real live set requires them.

- **Record a Decision, Not a List of Names**: For a substantial design, specify the chosen representation and owner, entry/exit contracts, algorithm domain, complexity and peak bytes, failure behavior, alternatives rejected, and verification/performance gates. State what remains unmeasured. Research should lead to a concrete implementable choice without a runtime framework for every candidate.

## Implementation discipline (MANDATORY)

- **Verify Facts and Read Before Edit**: Re-read target files, related tests and adjacent modules immediately before editing. Check current code, configuration, build files, documentation and tool output; do not trust stale summaries. Never claim an API, symbol, flag, path or dependency exists without verification. Clearly distinguish proposed new interfaces from existing ones.

- **Search Before Create**: Search for equivalent helpers, types, constants, modules and ownership mechanisms before adding them. Reuse, extend or coherently replace the existing owner. Verify copied code against actual types, calling conventions, imports, capacities and edge cases. Do not propagate a worse design merely because it is already present.

- **Complete Authorized Cross-Cutting Work**: Carry the requested change through all affected layers rather than patching symptoms or leaving required integration unfinished. Consolidate duplication within the authorized scope. Report unrelated or broader problems explicitly instead of silently expanding the task. Engineering difficulty alone is not a reason to stop at a wrapper or partial solution.

- **Migrate Atomically and Remove Cruft**: Update callers, tests, documentation, examples, comments, configurations, scripts, fixtures and generated artifacts together when behavior or representations change. Search for obsolete symbols and assumptions after the change. Remove superseded code and compatibility debris; do not leave half-finished migrations or duplicate sources of truth.

- **Handle Errors Intentionally**: Propagate and handle errors without broad catches, ignored failures, fake defaults or success-shaped return values. Investigate failing tests to identify the cause. Do not add arbitrary special cases, relax assertions or change expected results to conceal a defect.

- **No Placeholder Completion**: Do not leave TODO/FIXME markers, stubs, fake implementations, dead branches, commented-out code or temporary hacks as completed work unless the user explicitly requests a draft. A design document may specify unimplemented work, but must identify it as a requirement rather than implemented capability.

- **Investigate Before Escalating**: Resolve routine technical choices through source inspection, research and the user's established constraints. Ask when an unresolved requirement or decision materially affects correctness or authorized scope; continue independent useful work while waiting. Missing tests or unfamiliar engineering require investigation and appropriate verification, not automatic permission requests. Report unavailable infrastructure and unverified assumptions honestly.

## Verification and reporting (MANDATORY)

- **Tests Prove Behavior**: Use independent references, known-answer cases, adversarial inputs, property checks and failure/concurrency tests appropriate to the change. Do not weaken, skip or snapshot-bless tests merely to obtain a pass. If a test is wrong, correct it explicitly and explain why. Run the checks required by the affected components.

- **Verify the Actual Native Implementation**: Inspect generated instructions, layouts, import graphs and linked symbols where correctness or performance depends on them. A proof or benchmark for a paper, pseudocode, a reference library or different machine code does not automatically apply to the assembled implementation. Use stronger analysis and formal verification where they materially strengthen required guarantees.

- **Compare Equivalent Results**: Benchmark at equal semantics, accuracy/confidence and workload, with setup and memory costs included. Record target/build details and actual measurements. Sharing is successful when it removes duplicated concerns while meeting the relevant correctness, resource and execution-performance gates; fewer lines alone do not establish improvement.

- **No Fake Success**: Report what changed, why it improves the design, the exact verification commands and their results, and material limits or unverified claims. Distinguish documentation validation from executable tests and proposed performance from measured performance. Do not claim completion without evidence.
