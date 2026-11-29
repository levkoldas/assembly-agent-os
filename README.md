# assembly-agent OS

**An x86-64 research operating system written in assembly for QEMU.** It boots into a graphical notebook workspace where you can run native commands, edit persistent documents, and view images and video inline.

The kernel, applications, drivers, and guest libraries are statically linked into one image. They share an address space and call each other directly. The project explores what that design makes possible when it doesn't need to preserve a Unix process model or an existing application ABI. FASM and GNU binutils build the image; C tools and test harnesses run on the host, not in the guest.

## What's in the guest

- **Notebook workspace:** Ten persistent Markdown notebooks, a searchable command palette, a text editor, and inline media.
- **Storage:** A copy-on-write filesystem with snapshots, Zstandard compression, and commands for checking, backing up, and restoring documents.
- **Graphics and media:** Software rendering, OpenType text shaping, SVG and image display, and AV1/Opus playback. The bundled video demo runs in the notebook.
- **Platform and networking:** Multicore scheduling, asynchronous Virtio I/O, and an in-guest TCP/IP stack with HTTP and HTTPS client operations.
- **Native development tools:** Guest commands to assemble objects, link images, and inspect machine code.

This is a research system, not a production OS. All guest code runs in ring 0: there is no process isolation, and a fault in one component can affect the entire guest. Physical hardware and running existing Unix or Windows applications are outside the project's scope. The [architecture](docs/architecture.md) distinguishes the current implementation from the full target design.

## Build and run

Use an x86-64 Linux host with **GNU Make 4.4 or newer**, **FASM 1**, **GNU binutils**, and a **C11 compiler**. For the graphical workspace, the reference setup is **QEMU 11.1.3** with GTK display support and working KVM access. The default profile uses `pc-q35-11.1`, the host CPU, four vCPUs, and 2 GiB of guest RAM.

From the repository root:

```sh
make all   # Build kernel.elf
make run   # Prepare the demo disk if needed and open the graphical workspace
```

For a serial console without a display window, use `make headless`. Guest echo and HTTP are forwarded to `127.0.0.1:10007` and `127.0.0.1:10080`, not to other host interfaces. `disk.img` persists across builds. Stop the VM and back it up before `make clean`, which removes it.

`make vnc` and `make debug` print paths to private Unix sockets that are removed when QEMU exits. Point a Unix-socket-capable VNC viewer at the printed socket. For debugging, run `gdb kernel.elf` and enter `target remote /path/to/gdb.sock` using the printed path; the guest starts paused.

### Try the workspace

Press **Ctrl+P** to search commands or **Super+0–9** to switch notebooks. At the guest prompt, try:

| Command | What it shows |
| --- | --- |
| `open /fixture.md` | A Markdown document with a table, styled text, and a code block |
| `open /drawing.svg` | An SVG embedded in the current notebook |
| `play /bbb.webm` | The bundled *Big Buck Bunny* excerpt; the default launch uses a silent audio backend. See `/bbb-credit.txt` on a newly provisioned disk or the [fixture attribution](assets/spec/video/SOURCE). |
| `help open` | Command syntax; use `help` for the operation list |

## Feature roadmap

These are planned features, not capabilities of the current build.

### Native, offline AI agent

The goal is an agent inside the notebook that can answer questions about
selected material and propose edits. Tokenization, inference, and tool dispatch
will run in native x86-64 assembly on the guest CPUs. The host may prepare model
weights, but running the agent won't require a host daemon, Python runtime, GPU,
or network service.

1. **Run one small model in the guest.** Import and validate separately supplied
   weights and tokenizer data. Use a compact instruction model such as
   [SmolLM2-360M-Instruct](https://huggingface.co/HuggingFaceTB/SmolLM2-360M-Instruct)
   as a bring-up reference, not as a commitment to bundle it. Check tokenization
   and logits against a host reference before evaluating quantized inference.
   Compare the quantized and floating-point paths for quality, time to first
   token, generation speed, and total memory, including the attention cache
   and scratch space.
2. **Make it useful in the notebook.** Start with summarizing a selection,
   answering questions with links to source passages, and drafting a patch.
   Include only user-selected context, stream results outside the UI task,
   and let users cancel. Cap context, output, and work, and admit sessions
   against the guest's memory budget so inference doesn't starve editing or
   playback.
3. **Add bounded native actions.** Begin with read-only search and document
   inspection through typed workspace actions. Treat model output and document
   text as untrusted. Show proposed edits as a diff and require approval before
   applying them; reject stale edits and support normal undo. Don't expose raw
   shell or network access. These checks constrain what the agent can request;
   they aren't a process sandbox.

The first end-to-end milestone is an offline QEMU session that reads a selected
notebook passage, proposes a reviewable edit, and stays responsive during
generation and cancellation on the reference guest.

### Other planned work

- Open and edit large notebooks without holding the whole document in memory;
  support multiple views with independent caret and scroll state.
- Extend font variation and complex-script shaping coverage.
- Reduce 8-bit AV1/AV2 reference-frame memory without changing decoded output.

See the [engineering roadmap](docs/roadmap.md) for the remaining implementation
work and acceptance criteria.

## Explore the source

| Path | Responsibility |
| --- | --- |
| [`boot/`](boot/) and [`platform/`](platform/) | PVH boot, CPU setup, interrupts, and machine discovery |
| [`drivers/`](drivers/) | Virtio transport and device drivers |
| [`runtime/`](runtime/) | Scheduling, memory, storage, networking, and rendering |
| [`system/`](system/) | System startup, composition, web services, and native toolchain |
| [`apps/`](apps/) | Notebook workspace, editor, and guest commands |
| [`lib/`](lib/) | Shared assembly libraries for codecs, text, graphics, cryptography, and numerical algorithms |
| [`tests/`](tests/) and [`tools/`](tools/) | Host-side tests, QEMU probes, generators, and build tools |

## Verification

- `make check-host` runs host-side tests, table verification, and architectural audits. Some tests require host reference libraries and the [upstream Opus conformance corpus](docs/verification.md#host-test-inputs).
- `make check-qemu` boots the guest and runs integration probes. For a focused desktop check, use `make notebook-probe-test`, which checks rendered output, notebook switching, and persistence across a reboot.
- `make check` runs both groups.

## Documentation

- [Architecture](docs/architecture.md): machine contract, subsystem ownership, design decisions, and research references.
- [Roadmap](docs/roadmap.md): remaining implementation work.
- [Verification](docs/verification.md): how to validate a build and how to interpret earlier results.
- [Third-party notices](docs/third-party.md): licenses and provenance for incorporated code and bundled assets.
- [FASM sharing example](research/fasm-sharing/README.md): a runnable introduction to the project's assembly conventions.

## License

The project-owned code is licensed under the [GNU General Public License,
version 3 only](LICENSE) (`GPL-3.0-only`). Third-party code and assets retain
their own terms; see [Third-party notices](docs/third-party.md). This grant
does not resolve redistribution rights for the AOMedia specification tables
used by the AV1/AV2 codecs.
