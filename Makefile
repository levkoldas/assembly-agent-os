FASM    := fasm
LD      := ld
QEMU    := qemu-system-x86_64
CC      ?= cc
HOST_CFLAGS ?= -O2 -std=c11 -Wall -Wextra

# Every FASM object also writes its symbols file and, from it, a Make
# dependency file listing each included source and `file` blob.
# assemble(defines, source, output)
assemble = $(FASM) -m 262144 $(1) $(2) $(3) -s $(basename $(3)).fas && \
	tools/fas_deps $(basename $(3)).fas $(3) > $(basename $(3)).d.tmp && \
	mv $(basename $(3)).d.tmp $(basename $(3)).d

%.o: %.asm | tools/fas_deps
	$(call assemble,,$<,$@)

tools/fas_deps: tools/fas_deps.c
	$(CC) $(HOST_CFLAGS) -o $@ $<

-include $(shell find . -name '*.d' -not -path './.git/*')

PEERS   := tests/net_peer tests/tcp_loss_peer tests/tcp_sack_peer


# The production image: exactly the objects reachable from _start (checked
# by layer-audit).  Catalog modules without a production caller are linked
# only by their host tests.
OBJS    := boot/boot.o system/kernel.o platform/console.o runtime/mem.o platform/time.o drivers/input.o lib/input/mt_contact.o lib/input/pointer_map.o platform/cpu.o platform/acpi.o platform/pci.o drivers/virtio.o drivers/gpu.o lib/graphics/image.o lib/graphics/color_srgb.o runtime/render.o runtime/display.o apps/ui.o drivers/blk.o runtime/fs.o lib/crypto/asym.o runtime/tls.o lib/media/dsp_audio.o lib/compression/deflate.o lib/media/codec_png.o lib/media/codec_audio.o lib/media/sniff.o lib/text/piece_tree.o lib/bits/rank_bits.o lib/bits/select_bits.o runtime/sched.o drivers/rng.o drivers/rtc.o drivers/snd.o runtime/audio.o drivers/net.o runtime/net/net.o runtime/net/arp_nd.o runtime/net/ip4.o runtime/net/ip6.o runtime/net/udp.o runtime/net/tcp.o runtime/net/dhcp.o runtime/net/dns.o lib/net/inet_csum.o system/web_server.o platform/smp.o system/toolchain/toolchain.o platform/fwcfg.o platform/pvpanic.o platform/vmgenid.o apps/access.o apps/app.o apps/net_cmds.o apps/catalog_cmds.o lib/catalog/catalog.o apps/backup_cmds.o apps/media_cmds.o apps/player.o apps/ime_cmds.o lib/text/composition_u32.o lib/numeric/spectral_summary_f32.o lib/compression/zstd.o lib/compression/zstd_encode.o lib/compression/gzip.o lib/compression/huffman_codes.o lib/compression/cdc_u8.o lib/compression/brotli_prefix.o lib/compression/brotli_command.o lib/compression/brotli_encode.o lib/crypto/sha256.o lib/crypto/sha512.o lib/crypto/hmac.o lib/crypto/hmac_drbg.o lib/crypto/constant_time.o lib/crypto/chacha20poly1305.o lib/crypto/aes_gcm.o lib/crypto/siphash.o lib/crypto/sha3.o lib/crypto/blake3.o lib/crypto/merkle32.o lib/backup/incremental.o lib/base/crc32c.o lib/base/checksum.o lib/base/random_u64.o lib/base/bitstream_u8.o lib/numeric/f64.o lib/numeric/fft_f32.o lib/numeric/stft_f32.o lib/text/utf8.o lib/text/unicode_grapheme.o lib/text/unicode_linebreak.o lib/text/kmp_u8.o lib/text/myers_diff_u8.o lib/coding/base64_hex.o lib/sequence/sort_u64.o lib/text/dict_fst.o lib/containers/art_u64.o lib/web/http.o lib/web/http_accept.o lib/web/http_response_build.o lib/web/http_request_parse.o lib/web/http_range.o lib/web/http_etag.o lib/web/http_date.o system/work_dispatch.o system/web_client.o lib/web/http_request.o system/lifecycle_coord.o runtime/lifecycle.o
OBJS    += platform/memory_ranges.o
OBJS    += lib/net/net_id.o runtime/wait.o runtime/irq.o lib/containers/heap_timer.o
OBJS    += runtime/exec.o runtime/parts.o lib/containers/dag.o apps/build_cmds.o
OBJS    += lib/containers/map_connection.o lib/net/seq_gaps.o lib/net/reassembly.o
OBJS    += lib/containers/s3fifo_cache.o
OBJS    += lib/base/str_u8.o
OBJS    += lib/media/yuv_planes.o
# Still-image surfaces (runtime/image_cache.o) decoded on the media task
# (runtime/media_task.o job queue) by the image codecs.
OBJS    += runtime/media_task.o runtime/image_cache.o lib/media/codec_jpeg.o lib/media/codec_gif.o \
           lib/media/codec_webp.o lib/media/webp_vp8.o lib/media/webp_vp8l.o
# Streaming audio playback (apps/player.o): container demuxers, the
# audio_stream decode pipeline and the waveform peak pyramid.
OBJS    += lib/media/audio_stream.o lib/media/peaks.o lib/media/ogg.o lib/media/wav.o \
           lib/media/matroska.o
# Video playback (apps/video_player.o): IVF demuxer and the presentation
# policy; Matroska, the AV1 decoder and the BGRX conversion are shared.
OBJS    += apps/video_player.o lib/media/ivf.o lib/media/av_sync.o
OBJS    += apps/command_table.o
OBJS    += apps/notebook_doc.o apps/notebook.o apps/notebook_out.o apps/notebook_layout.o \
           apps/notebook_view.o lib/text/markdown.o lib/text/unicode_case.o lib/containers/fenwick_u64.o \
           lib/graphics/svg.o runtime/svg_paint.o lib/numeric/decimal_f64.o
OBJS    += lib/crypto/md5.o
# Proportional UI text: shaper -> runtime glyph cache -> coverage masks.
OBJS    += lib/text/shape.o lib/graphics/font_layout.o lib/graphics/font.o lib/graphics/path.o \
           lib/graphics/stroke.o lib/graphics/transform2d_f32.o \
           lib/text/unicode_bidi.o lib/text/unicode_script.o lib/text/unicode_normalization.o \
           runtime/glyph_cache.o runtime/text_faces.o lib/text/paragraph.o
# AV1 decoder kernel table (lib/media/av1_kernels.asm) and the kernel
# modules it selects from (scalar and AVX2 entries of each ABI).
AV1_KERNEL_OBJS := lib/media/av1_kernels.o lib/media/av1_mc.o lib/media/av1_cdef.o lib/media/av1_lr.o \
                   lib/media/av1_lf.o lib/media/av1_itx2d.o lib/media/av1_intra.o lib/media/film_grain.o
# Standard AV1 video codec (lib/media/av1_dec.inc module set): the decoder,
# whose frame layer and API is codec_video.o, and the encoder over it.
AV1_DEC_OBJS := lib/media/codec_video.o lib/media/av1_block.o lib/media/av1_residual.o \
                lib/media/av1_coeffs.o lib/media/av1_itx.o lib/media/av1_mvpred.o \
                lib/media/av1_pred.o lib/media/av1_post.o lib/media/av1_tables.o \
                lib/media/av1_entropy.o lib/media/superres.o \
                lib/media/av_common.o $(AV1_KERNEL_OBJS)
# Host-only stage-profile variants (tests/av1_speed --stages), assembled
# from lib/media sources with -d AV1_STAGE_PROFILE=1 (layer-audit variants).
AV1_DEC_PROF_OBJS := $(patsubst lib/media/%.o,tests/av1prof/%.o,$(AV1_DEC_OBJS))
AV1_ENC_OBJS := lib/media/av1_enc.o lib/media/av1_enc_rd.o lib/media/av1_enc_me.o \
                lib/media/av1_enc_filt.o
OBJS    += $(AV1_DEC_OBJS) $(AV1_ENC_OBJS)
# Standard AV2 Main_420_10_IP0 codec (lib/media/av2_dec.inc module set): the
# decoder, whose frame layer and API is av2_headers.o (av1_cdef.o supplies
# the CDEF kernels and av_common.o the helpers/tables it shares with AV1), and
# the intra encoder over it; the
# media commands reach them through apps/media_av2.o.
AV2_DEC_OBJS := lib/media/av2_headers.o lib/media/av2_entropy.o lib/media/av2_block.o \
                lib/media/av2_block_inter.o lib/media/av2_block_cdf.o lib/media/av2_residual.o \
                lib/media/av2_itx.o lib/media/av2_mvpred.o lib/media/av2_pred.o \
                lib/media/av2_post.o lib/media/av2_tables.o lib/media/av2_quant.o \
                lib/media/av1_cdef.o lib/media/av_common.o
AV2_ENC_OBJS := lib/media/av2_enc.o lib/media/av2_enc_blk.o lib/media/av2_enc_rd.o \
                lib/media/av2_enc_filt.o
OBJS    += apps/media_av2.o $(filter-out $(OBJS),$(AV2_DEC_OBJS)) $(AV2_ENC_OBJS)
# Opus layers referenced by lib/media/codec_audio.o (f64.o is in OBJS).
OPUS_OBJS := lib/media/opus_range.o lib/media/opus_silk.o lib/media/opus_silk_enc.o \
             lib/media/opus_celt.o lib/media/opus_celt_enc.o lib/numeric/fft_mixed_f32.o
OBJS    += $(filter-out $(OBJS),$(OPUS_OBJS))
# The toolchain: toolchain.o (shared core and BOOT_DIAGNOSTICS self-test),
# its assembler, linker and disassembler, and the pure libraries they use.
TOOLCHAIN_OBJS := system/toolchain/assembler.o system/toolchain/linker.o \
                  system/toolchain/disasm.o lib/language/asm_lex_u8.o \
                  lib/language/asm_line_u8.o lib/language/asm_expr_i64.o \
                  lib/language/asm_reloc_u64.o lib/language/source_map.o \
                  lib/containers/strmap_u64.o
OBJS    += $(TOOLCHAIN_OBJS)
# Sources whose self-tests and diagnostics assemble only under
# BOOT_DIAGNOSTICS.  The diagnostic image links tests/<name>_boot_checks.o,
# assembled from <source>.asm with the flag, in place of <source>.o.
BOOT_CHECK_SOURCES := system/kernel drivers/blk runtime/net/net runtime/net/tcp drivers/gpu runtime/fs apps/backup_cmds \
                      runtime/render runtime/display runtime/mem platform/time drivers/rng \
                      drivers/rtc drivers/snd runtime/tls lib/crypto/asym \
                      lib/text/text system/toolchain/toolchain \
                      lib/media/codec_png lib/media/codec_audio lib/media/codec_video \
                      lib/graphics/image lib/graphics/path lib/graphics/raster \
                      lib/graphics/font apps/media_cmds runtime/image_cache
boot_check_obj = tests/$(notdir $(1))_boot_checks.o
BOOT_CHECK_OBJS := $(foreach s,$(BOOT_CHECK_SOURCES),$(call boot_check_obj,$(s)))
DIAGNOSTIC_OBJS := $(filter-out $(addsuffix .o,$(BOOT_CHECK_SOURCES)),$(OBJS)) \
                   $(BOOT_CHECK_OBJS) tests/crypto_boot_checks.o tests/av2_boot_checks.o \
                   tests/debugger_boot_checks.o system/toolchain/debugger.o \
                   system/toolchain/debugger_bp.o
define boot_check_rule
$(call boot_check_obj,$(1)): $(1).asm | tools/fas_deps
	$$(call assemble,-dBOOT_DIAGNOSTICS=1,$$<,$$@)
endef
$(foreach s,$(BOOT_CHECK_SOURCES),$(eval $(call boot_check_rule,$(s))))
LDFLAGS := -m elf_x86_64 -T boot/linker.ld -nostdlib -z noexecstack \
           --no-warn-rwx-segments

# Pinned target: QEMU 11.1.3, q35 machine release, KVM, host CPU, 4 CPUs.
QEMU_MACHINE ?= pc-q35-11.1
ACCEL   ?= kvm
CPU     ?= host
ifeq ($(ACCEL),kvm)
QEMU_ACCEL := -accel kvm,kernel-irqchip=on -cpu $(CPU)
QEMU_CHECK := check-kvm
else
QEMU_ACCEL := -accel $(ACCEL) -cpu $(CPU)
QEMU_CHECK :=
endif
QEMU_SMP  ?= 4
QEMU_BASE := -machine $(QEMU_MACHINE),i8042=off,hpet=on $(QEMU_ACCEL) -m 2G -nodefaults \
              -smp $(QEMU_SMP) -kernel kernel.elf -serial mon:stdio -no-reboot -no-shutdown
QEMU_GPU  ?= -device virtio-gpu-pci,disable-legacy=on,xres=1920,yres=1080
QEMU_DEV_BASE := -drive if=none,id=blk,file=disk.img,format=raw \
              -device virtio-blk-pci-non-transitional,drive=blk \
              -netdev user,id=net0,hostfwd=tcp:127.0.0.1:10007-:7,hostfwd=tcp:127.0.0.1:10080-:80 \
              -device virtio-net-pci-non-transitional,netdev=net0,mac=52:54:00:12:34:56 \
              -device virtio-keyboard-pci,disable-legacy=on,vectors=2 \
              -device virtio-tablet-pci,disable-legacy=on,vectors=2 \
              -device virtio-multitouch-pci,disable-legacy=on,vectors=2 \
              -audiodev none,id=audio0 \
              -device virtio-sound-pci,audiodev=audio0,vectors=5 \
              -object rng-builtin,id=rng0 \
              -device virtio-rng-pci-non-transitional,rng=rng0,vectors=2 \
              -device virtio-rtc-pci \
              -device pvpanic-pci \
              -device vmgenid,guid=auto
QEMU_DEV  := $(QEMU_DEV_BASE) $(QEMU_GPU)
QEMU_MOUSE_DEV := -drive if=none,id=blk,file=disk.img,format=raw \
              -device virtio-blk-pci-non-transitional,drive=blk \
              -netdev user,id=net0,hostfwd=tcp:127.0.0.1:10007-:7,hostfwd=tcp:127.0.0.1:10080-:80 \
              -device virtio-net-pci-non-transitional,netdev=net0,mac=52:54:00:12:34:56 \
              -device virtio-keyboard-pci,disable-legacy=on,vectors=2 \
              -device virtio-mouse-pci,disable-legacy=on,vectors=2 \
              -audiodev none,id=audio0 \
              -device virtio-sound-pci,audiodev=audio0,vectors=5 \
              -object rng-builtin,id=rng0 \
              -device virtio-rng-pci-non-transitional,rng=rng0,vectors=2 \
              -device virtio-rtc-pci \
              -device vmgenid,guid=auto \
              -device virtio-gpu-pci,id=gpu0,disable-legacy=on,xres=1920,yres=1080

# Deterministic input probe profile: no host TCP forwards (parallel checks may
# already own them); only the devices boot and input need.
QEMU_INPUT_DEV := -drive if=none,id=blk,file=disk.img,format=raw \
              -device virtio-blk-pci-non-transitional,drive=blk \
              -device virtio-keyboard-pci,disable-legacy=on,vectors=2 \
              -device virtio-tablet-pci,disable-legacy=on,vectors=2 \
              -device virtio-multitouch-pci,disable-legacy=on,vectors=2

# TCP table self-test profile: virtio-net, block and virtio-rng (TCP keys its
# table, ISNs and ports from rng_bytes at net_init), no host forwards: the
# probe adds its own through QMP.  The target supplies a private disk copy so
# parallel QEMU checks never contend on disk.img's write lock.
QEMU_NETTEST_DEV := -device virtio-blk-pci-non-transitional,drive=blk \
              -device virtio-gpu-pci,disable-legacy=on \
              -netdev user,id=net0 \
              -device virtio-net-pci-non-transitional,netdev=net0,mac=52:54:00:12:34:56 \
              -object rng-builtin,id=rng0 \
              -device virtio-rng-pci-non-transitional,rng=rng0,vectors=2

check-kvm:
	@test -r /dev/kvm || { \
		echo "KVM is required: /dev/kvm is missing or unreadable." >&2; \
		echo "Enable virtualization or run with ACCEL=tcg CPU=max for diagnostics." >&2; \
		exit 1; \
	}

all: kernel.elf
LIB_ASM := $(wildcard lib/*/*.asm)
LIB_OBJ := $(patsubst %.asm,%.o,$(LIB_ASM))

# Objects assembled from another module's source with different defines.
VARIANT_OBJS := tests/render16.o tests/render32.o tests/render64.o $(AV1_DEC_PROF_OBJS) tests/av1prof/av1_entropy_split.o
AUDIT_OBJS := $(sort $(OBJS) $(DIAGNOSTIC_OBJS) $(LIB_OBJ) $(VARIANT_OBJS))

tools/layer_audit: tools/layer_audit.c
	$(CC) $(HOST_CFLAGS) -o $@ $<

tools/flags_audit: tools/flags_audit.c
	$(CC) $(HOST_CFLAGS) -o $@ $<

# IRQ handlers run on the interrupted task's vector state (irq_common saves
# none; platform/cpu.asm header).  irq_dispatch's `call *` reaches the
# registered MSI-X handlers, which are roots themselves; ctx_switch is the
# task FPU switch point.
IRQ_SSE_ROOTS := irq_common irq_dispatch time_tick sched_irq_exit virtio_queue_irq \
                 gpu_config_irq wait_complete wait_timeout sched_wake sched_slice_expired
irq-sse-audit: tools/layer_audit kernel.elf tests/kernel_boot_checks.elf
	for elf in kernel.elf tests/kernel_boot_checks.elf; do \
		./tools/layer_audit --irq-sse $$elf $(addprefix --root ,$(IRQ_SSE_ROOTS)) \
			--fpu-switch ctx_switch || exit 1; \
	done

layer-audit: tools/layer_audit $(AUDIT_OBJS) boot/linker.ld irq-sse-audit
	./tools/layer_audit --entry _start --ldscript boot/linker.ld $(addprefix --image ,$(OBJS)) \
		$(foreach s,$(BOOT_CHECK_SOURCES),--variant $(call boot_check_obj,$(s))=$(s).o) \
		$(AUDIT_OBJS)

tests/cozette_strike_test: tests/cozette_strike_test.c
	$(CC) $(HOST_CFLAGS) -o $@ $<

# Checks the assembled fallback strike against the BDF and runs the guest
# lookup routine.
cozette-strike-test: assets/cozette-full.inc tests/cozette_strike_test
	@tmp=$$(mktemp -d) && trap 'rm -rf "$$tmp"' EXIT && \
	{ printf "format binary\n"; cat assets/cozette-full.inc; } > "$$tmp/strike.asm" && \
	$(FASM) "$$tmp/strike.asm" "$$tmp/strike.bin" && \
	./tests/cozette_strike_test assets/cozette-1.30.0.bdf "$$tmp/strike.bin" && \
	{ cat tests/cozette_lookup_test.asm; printf "\n"; cat assets/cozette-full.inc; } > "$$tmp/lookup.asm" && \
	INCLUDE="$(CURDIR)/" $(FASM) "$$tmp/lookup.asm" "$$tmp/lookup.o" && \
	$(LD) -m elf_x86_64 -z noexecstack -o "$$tmp/lookup" "$$tmp/lookup.o" && \
	"$$tmp/lookup"

TEST_TARGETS := $(sort $(shell awk '/^[a-z0-9-]+-test:/{sub(":.*",""); print}' "$(firstword $(MAKEFILE_LIST))"))
QEMU_PROBE_TARGETS := audio-engine-probe-test av1-realtime-probe-test blk-timeout-probe-test blob-presentation-probe-test click-probe-test cursor-probe-test mt-probe-test mouse-probe-test net-conns-probe-test net-tcp-test net-transfer-loss-probe-test net-transfer-sack-probe-test notebook-probe-test panic-probe-test media-hol-probe-test power-probe-test display-autoresize-probe-test presentation-probe-test responsiveness-probe-test storage-mount-probe-test tls-handshake-probe-test ui-controls-probe-test ui-fit-probe-test ui-regression-probe-test vm-generation-probe-test

# QEMU probes are C programs linked with tests/qemu_probe.c, which launches
# GUEST_QEMU with GUEST_ARGS and drives its serial console and QMP socket.
QEMU_PROBES := tests/blk_timeout_probe tests/boot_probe tests/guest_commands tests/panic_probe tests/mt_probe \
               tests/mouse_probe tests/cursor_probe tests/click_probe tests/ui_controls_probe \
               tests/presentation_probe tests/display_autoresize_probe tests/blob_presentation_probe tests/vm_generation_probe \
               tests/ui_regression_probe tests/ui_fit_probe tests/net_tcp_probe tests/power_probe tests/storage_mount_probe \
               tests/tls_handshake_probe tests/notebook_probe
$(QEMU_PROBES): tests/%: tests/%.c tests/qemu_probe.c tests/qemu_probe.h
	$(CC) $(HOST_CFLAGS) -pthread -o $@ $< tests/qemu_probe.c

.PHONY: layer-audit irq-sse-audit tables-verify check check-host check-qemu check-guest check-app $(TEST_TARGETS)
check: check-host .WAIT check-qemu

check-host: layer-audit tables-verify .WAIT $(filter-out $(QEMU_PROBE_TARGETS),$(TEST_TARGETS))

# Run the timed QEMU probes one at a time even when check uses parallel jobs.
.NOTPARALLEL: check-qemu
check-qemu: check-guest check-app $(QEMU_PROBE_TARGETS)

check-guest: $(QEMU_CHECK) tests/kernel_boot_checks.elf disk.img tests/boot_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst kernel.elf,tests/kernel_boot_checks.elf,$(subst -serial mon:stdio,,$(QEMU_BASE))) $(QEMU_DEV)" \
		./tests/boot_probe

check-app: $(QEMU_CHECK) kernel.elf disk.img tests/guest_commands
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst 10007,12007,$(subst 10080,12080,$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_DEV)))" \
		./tests/guest_commands

# The boot-check kernel panics while holding the serial lock; the panic must
# still print and the pvpanic PANICKED event must make QEMU exit with status 1.
panic-probe-test: $(QEMU_CHECK) tests/kernel_boot_checks.elf disk.img tests/panic_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -no-shutdown,,$(subst kernel.elf,tests/kernel_boot_checks.elf,$(subst -serial mon:stdio,,$(QEMU_BASE)))) $(QEMU_DEV) -append panic-under-lock -action panic=exit-failure" \
		./tests/panic_probe

release-campaign:
	bash tools/release_campaign.sh

tests/mt_contact_test: tests/mt_contact_test.c lib/input/mt_contact.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

mt-contact-test: tests/mt_contact_test
	./tests/mt_contact_test > /dev/null

tests/pointer_map_test: tests/pointer_map_test.c lib/input/pointer_map.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

pointer-map-test: tests/pointer_map_test
	./tests/pointer_map_test > /dev/null


mt-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/mt_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU)" \
		./tests/mt_probe

mouse-run: $(QEMU_CHECK) kernel.elf disk.img
	$(QEMU) $(QEMU_BASE) $(QEMU_MOUSE_DEV) -display gtk,gl=off

mouse-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/mouse_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst 10007,12007,$(subst 10080,12080,$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_MOUSE_DEV))) -snapshot" \
		./tests/mouse_probe

cursor-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/cursor_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU)" \
		./tests/cursor_probe

click-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/click_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU)" \
		./tests/click_probe
ui-controls-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/ui_controls_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU)" \
		./tests/ui_controls_probe

presentation-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/presentation_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU)" \
		./tests/presentation_probe

display-autoresize-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/display_autoresize_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU)" \
		./tests/display_autoresize_probe

blob-presentation-probe-test: $(QEMU_CHECK) tests/kernel_boot_checks.elf disk.img tests/blob_presentation_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="-machine $(QEMU_MACHINE),i8042=off,hpet=on,memory-backend=mem1 $(QEMU_ACCEL) -m 2G -nodefaults -smp $(QEMU_SMP) -kernel tests/kernel_boot_checks.elf -no-reboot -no-shutdown -object memory-backend-memfd,id=mem1,size=2G $(QEMU_INPUT_DEV) -device virtio-gpu-pci,blob=on,disable-legacy=on" \
		./tests/blob_presentation_probe

vm-generation-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/vm_generation_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU) -object rng-builtin,id=rng0 -device virtio-rng-pci-non-transitional,rng=rng0" \
		./tests/vm_generation_probe

ui-regression-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/ui_regression_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU)" \
		./tests/ui_regression_probe

# Layout of the notebook, palette and editor against the workspace chrome at
# several display sizes (set UI_SHOTS_DIR to keep the screendumps).
ui-fit-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/ui_fit_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU)" \
		./tests/ui_fit_probe

# Notebook rendering, switching and persistence across a reboot on a
# persistent private disk, then a media notebook (images, SVG, audio and
# video players; set UI_SHOTS_DIR to keep the screendumps).
notebook-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/notebook_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU) -audiodev none,id=audio0 -device virtio-sound-pci,audiodev=audio0,vectors=5" \
		./tests/notebook_probe

# Virtio-blk timeout rule: a null-co backend slower than the request deadline
# forces a timeout, a device reset that retires the other requests, and the
# release of the abandoned request only after the reset.
blk-timeout-probe-test: $(QEMU_CHECK) tests/kernel_boot_checks.elf tests/blk_timeout_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst kernel.elf,tests/kernel_boot_checks.elf,$(subst -serial mon:stdio,,$(QEMU_BASE))) -blockdev driver=null-co,node-name=slowblk,size=67108864,read-zeroes=on,latency-ns=2000000000 -device virtio-blk-pci-non-transitional,drive=slowblk $(QEMU_GPU) -append blk-timeout" \
		./tests/blk_timeout_probe

net-tcp-test: $(QEMU_CHECK) tests/kernel_boot_checks.elf disk.img tests/net_tcp_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst kernel.elf,tests/kernel_boot_checks.elf,$(subst -serial mon:stdio,,$(QEMU_BASE))) -drive if=none,id=blk,file=disk.img,format=raw $(QEMU_NETTEST_DEV)" \
		./tests/net_tcp_probe

power-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/power_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -no-reboot,,$(subst -serial mon:stdio,,$(QEMU_BASE))) $(QEMU_INPUT_DEV) $(QEMU_GPU)" \
		./tests/power_probe

# Audio engine: QEMU records the guest's sound output to a WAV the probe
# analyses (Goertzel tones for beep, mix and a served FLAC); the probe adds
# the wav audiodev and the virtio-sound device itself.
QEMU_AUDIO_PROBE_DEV := $(QEMU_INPUT_DEV) $(QEMU_GPU) \
              -netdev user,id=net0 \
              -device virtio-net-pci-non-transitional,netdev=net0,mac=52:54:00:12:34:56 \
              -object rng-builtin,id=rng0 \
              -device virtio-rng-pci-non-transitional,rng=rng0,vectors=2 \
              -device virtio-rtc-pci
tests/audio_engine_probe: tests/audio_engine_probe.c tests/qemu_probe.c tests/qemu_probe.h
	$(CC) $(HOST_CFLAGS) -pthread -o $@ $< tests/qemu_probe.c $(shell pkg-config --cflags --libs ogg opus) -lm

audio-engine-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/audio_engine_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_AUDIO_PROBE_DEV)" \
		./tests/audio_engine_probe

# 1080p30 AV1 playback gate: `play /bbb.webm` in the notebook (the WebM
# fixture is on disk.img) with the wav audiodev recording; >= 297/300 frames
# presented, <= 1% dropped, |pts - audio clock| p99 <= 40 ms, console round
# trip p99 < 50 ms during playback.
tests/av1_realtime_probe: tests/av1_realtime_probe.c tests/qemu_probe.c tests/qemu_probe.h
	$(CC) $(HOST_CFLAGS) -pthread -o $@ $< tests/qemu_probe.c -lm

av1-realtime-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/av1_realtime_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_AUDIO_PROBE_DEV)" \
		timeout 300 ./tests/av1_realtime_probe

# Head-of-line gate: the 1080p30 clip plays while the notebook opens
# /photo.jpg, /photo.webp and /anim.gif every 500 ms; >= 297/300 frames
# presented and no audio underrun period (video stats audio-starved 0).
tests/media_hol_probe: tests/media_hol_probe.c tests/qemu_probe.c tests/qemu_probe.h
	$(CC) $(HOST_CFLAGS) -pthread -o $@ $< tests/qemu_probe.c

media-hol-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/media_hol_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_AUDIO_PROBE_DEV)" \
		timeout 300 ./tests/media_hol_probe

# CPU-count scaling variants (QEMU_SMP overrides the default 4 vCPUs):
# -smp 1 must boot and play; no performance gate is attached to the count.
SMP_VARIANTS := 1 2 8
.PHONY: $(addprefix check-guest-smp,$(SMP_VARIANTS)) $(addprefix av1-realtime-probe-smp,$(SMP_VARIANTS))
$(addprefix check-guest-smp,$(SMP_VARIANTS)): check-guest-smp%:
	$(MAKE) check-guest QEMU_SMP=$*
$(addprefix av1-realtime-probe-smp,$(SMP_VARIANTS)): av1-realtime-probe-smp%:
	$(MAKE) av1-realtime-probe-test QEMU_SMP=$*

storage-mount-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/storage_mount_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU)" \
		./tests/storage_mount_probe

tls-handshake-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/tls_handshake_probe
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU) -netdev user,id=net0 -device virtio-net-pci-non-transitional,netdev=net0,mac=52:54:00:12:34:56 -object rng-builtin,id=rng0 -device virtio-rng-pci-non-transitional,rng=rng0 -device virtio-rtc-pci" \
		./tests/tls_handshake_probe

# Network probes: each runs a tests/peer.h peer (the far end is the kernel
# TCP in the peer's private namespace, joined through -netdev stream) and
# links tests/peer_probe.c to drive it.  The transfer probes use the
# impairing peers; the conns probe uses the unimpaired net_peer.  Each probe
# bounds its own waits and fails with evidence; timeout 300 is the outer
# bound so no run can hold the QEMU lock longer.
NET_PROBE_ARGS = $(subst -serial mon:stdio,,$(QEMU_BASE)) $(QEMU_INPUT_DEV) $(QEMU_GPU) -device virtio-net-pci-non-transitional,netdev=net0,mac=52:54:00:12:34:56 -object rng-builtin,id=rng0 -device virtio-rng-pci-non-transitional,rng=rng0 -device virtio-rtc-pci
NET_PEER_PROBES := tests/net_transfer_probe tests/net_conns_probe tests/responsiveness_probe

$(NET_PEER_PROBES): tests/%: tests/%.c tests/peer_probe.c tests/peer_probe.h tests/peer.h tests/qemu_probe.c tests/qemu_probe.h
	$(CC) $(HOST_CFLAGS) -pthread -o $@ $< tests/peer_probe.c tests/qemu_probe.c

net-transfer-loss-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/net_transfer_probe tests/tcp_loss_peer
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(NET_PROBE_ARGS)" timeout 300 ./tests/net_transfer_probe tests/tcp_loss_peer

net-transfer-sack-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/net_transfer_probe tests/tcp_sack_peer
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(NET_PROBE_ARGS)" timeout 300 ./tests/net_transfer_probe tests/tcp_sack_peer

net-conns-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/net_conns_probe tests/net_peer
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(NET_PROBE_ARGS)" timeout 300 ./tests/net_conns_probe tests/net_peer

# Key-echo latency (serial and virtio keyboard) while a 16 MiB transfer runs
# on the unimpaired peer: p99 below 50 ms (system/work_dispatch.asm task split).
responsiveness-probe-test: $(QEMU_CHECK) kernel.elf disk.img tests/responsiveness_probe tests/net_peer
	GUEST_QEMU="$(QEMU)" GUEST_ARGS="$(NET_PROBE_ARGS)" timeout 300 ./tests/responsiveness_probe tests/net_peer

tests/piece_tree_test: tests/piece_tree_test.c tests/text_boot_checks.o lib/text/piece_tree.o lib/bits/rank_bits.o lib/bits/select_bits.o lib/text/utf8.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

piece-tree-test: tests/piece_tree_test
	./tests/piece_tree_test

tests/alternative_bench: tests/alternative_bench.c lib/base/fixed_div_u64.o lib/numeric/strassen_f64.o lib/sequence/sort_ips4o_u64.o lib/sequence/sort_u64.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^) -lm

alternative-bench: tests/alternative_bench
	./tests/alternative_bench

tests/superres_test: tests/superres_test.c lib/media/superres.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

superres-test: tests/superres_test
	./tests/superres_test > /dev/null

tests/yuv_planes_test: tests/yuv_planes_test.c lib/media/yuv_planes.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

yuv-planes-test: tests/yuv_planes_test
	./tests/yuv_planes_test > /dev/null

tests/yuv_bgrx_test: tests/yuv_bgrx_test.c lib/media/yuv_planes.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

yuv-bgrx-test: tests/yuv_bgrx_test
	./tests/yuv_bgrx_test

# Video presentation policy (lib/media/av_sync.asm): pick/drop rule against
# a C transcription, tick phase, and playback simulations.
tests/video_clock_test: tests/video_clock_test.c lib/media/av_sync.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

video-clock-test: tests/video_clock_test
	./tests/video_clock_test

# apps/video_player.asm on the host over the 1080p fixtures: the real
# demuxers, AV1 decoder, conversion and policy with C models of the kernel
# services and the audio player, on a simulated two-task timeline
# (av1_dec_decode wrapped to charge per-unit costs for the decode-lead case).
VIDEO_PLAYER_TEST_OBJS := apps/video_player.o lib/media/av_sync.o lib/media/matroska.o \
                          lib/media/ivf.o lib/media/sniff.o lib/media/yuv_planes.o \
                          lib/graphics/image.o lib/graphics/color_srgb.o $(AV1_DEC_OBJS)
tests/video_player_test: tests/video_player_test.c tests/host_exec_model.c tests/host_exec.h tests/host_cpu.h $(VIDEO_PLAYER_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -Wl,--wrap=av1_dec_send -o $@ $(filter-out %.h,$^)

video-player-test: tests/video_player_test tests/media/bbb_1080p30_av1.ivf tests/media/bbb_1080p30_av1.webm
	./tests/video_player_test tests/media/bbb_1080p30_av1.ivf tests/media/bbb_1080p30_av1.webm

tests/opus_range_test: tests/opus_range_test.c lib/media/opus_range.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

opus-range-test: tests/opus_range_test
	./tests/opus_range_test > /dev/null

tests/opus_celt_test: tests/opus_celt_test.c lib/media/opus_celt_enc.o lib/media/opus_celt.o lib/media/opus_range.o lib/numeric/f64.o lib/numeric/fft_mixed_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lopus -lm

opus-celt-test: tests/opus_celt_test
	./tests/opus_celt_test > /dev/null

tests/opus_silk_test: tests/opus_silk_test.c lib/media/opus_silk.o lib/media/opus_range.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

opus-silk-test: tests/opus_silk_test
	./tests/opus_silk_test > /dev/null

tests/opus_silk_enc_test: tests/opus_silk_enc_test.c lib/media/opus_silk_enc.o lib/media/opus_silk.o lib/media/opus_range.o lib/numeric/f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lopus -lm

opus-silk-enc-test: tests/opus_silk_enc_test
	./tests/opus_silk_enc_test > /dev/null

# RFC 6716 section 6 conformance on locally supplied RFC 8251 vectors.
OPUS_VECTORS ?=
OPUS_API_OBJS := lib/media/codec_audio.o lib/crypto/md5.o $(OPUS_OBJS) lib/numeric/f64.o
tests/opus_vectors_test: tests/opus_vectors_test.c tests/opus_compare.c $(OPUS_API_OBJS)
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $^ -lm

opus-vectors-test: tests/opus_vectors_test
	@test -n "$(OPUS_VECTORS)" || { echo "$@: set OPUS_VECTORS to the extracted opus_newvectors directory (see assets/spec/opus/SOURCE)" >&2; exit 1; }
	./tests/opus_vectors_test "$(OPUS_VECTORS)"

tests/opus_api_test: tests/opus_api_test.c $(OPUS_API_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lopus -lm

opus-api-test: tests/opus_api_test
	./tests/opus_api_test > /dev/null

tests/av1_entropy_test: tests/av1_entropy_test.c lib/media/av1_entropy.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

av1-entropy-test: tests/av1_entropy_test
	./tests/av1_entropy_test > /dev/null

tests/av1_coeffs_test: tests/av1_coeffs_test.c lib/media/av1_coeffs.o lib/media/av1_entropy.o lib/media/av1_tables.o lib/media/av_common.o
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ $^

av1-coeffs-test: tests/av1_coeffs_test
	./tests/av1_coeffs_test > /dev/null

tests/av1_lf_test: tests/av1_lf_test.c lib/media/av1_lf.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

av1-lf-test: tests/av1_lf_test
	./tests/av1_lf_test > /dev/null

tests/av1_intra_test: tests/av1_intra_test.c lib/media/av1_intra.o lib/media/av_common.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

av1-intra-test: tests/av1_intra_test
	./tests/av1_intra_test > /dev/null

tests/av1_cdef_test: tests/av1_cdef_test.c lib/media/av1_cdef.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

av1-cdef-test: tests/av1_cdef_test
	./tests/av1_cdef_test > /dev/null

tests/av1_lr_test: tests/av1_lr_test.c lib/media/av1_lr.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

av1-lr-test: tests/av1_lr_test
	./tests/av1_lr_test > /dev/null

tests/av1_block_test: tests/av1_block_test.c tests/av1_block_test_layout.o lib/media/av1_block.o lib/media/av1_entropy.o lib/media/av1_tables.o lib/media/av_common.o lib/media/av1_coeffs.o lib/media/av1_lr.o lib/media/av1_cdf_tables.inc
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ $(filter %.c %.o,$^)

av1-block-test: tests/av1_block_test
	./tests/av1_block_test > /dev/null

# Frame layer: header-level decoding of the conformance vectors.  Links
# codec_video.o, av_common.o and the kernel table (av1_dec_init selects it);
# --gc-sections drops its '.text.dec' section (the full-decode driver that
# calls the other decoder modules).
tests/av1_frame_test: tests/av1_frame_test.c tests/av1_frame_layout.o lib/media/codec_video.o lib/media/av_common.o \
		$(AV1_KERNEL_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -Wl,--gc-sections -o $@ $^

av1-frame-test: tests/av1_frame_test
	./tests/av1_frame_test > /dev/null

# AV1D / FR offsets for the av1_itx host test, generated from av1_dec.inc.
tests/av1_itx_offsets.gen.h: tests/av1_itx_offsets.asm lib/media/av1_dec.inc lib/media/av1_cdf_ctx.inc
	$(FASM) $< $@

AV1_ITX_TEST_OBJS := $(sort lib/media/av1_itx.o lib/media/av1_tables.o lib/media/av_common.o $(AV1_KERNEL_OBJS))
tests/av1_itx_test: tests/av1_itx_test.c tests/av1_itx_offsets.gen.h $(AV1_ITX_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ tests/av1_itx_test.c $(AV1_ITX_TEST_OBJS)

av1-itx-test: tests/av1_itx_test lib/media/av1_quant_tables.inc lib/media/av1_qm.inc
	./tests/av1_itx_test > /dev/null

# AV1D / MI / FR offsets for the host test, generated from av1_dec.inc.
tests/av1_pred_offsets.gen.h: tests/av1_pred_offsets.asm lib/media/av1_dec.inc lib/media/av1_cdf_ctx.inc
	$(FASM) $< $@

# Every AVX2 kernel of the AV1 kernel table against the scalar kernel of its
# slot, bit-exact on random blocks (tests/av1_kernels_test.c).
AV1_KERNELS_TEST_OBJS := $(sort lib/media/av1_itx.o lib/media/av1_tables.o lib/media/av_common.o \
                         $(AV1_KERNEL_OBJS))
tests/av1_kernels_test: tests/av1_kernels_test.c tests/av1_itx_offsets.gen.h $(AV1_KERNELS_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ tests/av1_kernels_test.c $(AV1_KERNELS_TEST_OBJS)

av1-kernels-test: tests/av1_kernels_test
	./tests/av1_kernels_test

AV1_PRED_TEST_OBJS := $(sort lib/media/av1_pred.o lib/media/av1_intra.o lib/media/av1_tables.o \
                      lib/media/av_common.o $(AV1_KERNEL_OBJS))
tests/av1_pred_test: tests/av1_pred_test.c tests/av1_pred_offsets.gen.h $(AV1_PRED_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ tests/av1_pred_test.c $(AV1_PRED_TEST_OBJS)

av1-pred-test: tests/av1_pred_test
	./tests/av1_pred_test > /dev/null

# AV1D / MI / FR / FGP / LRU / AV1_FRAME offsets for the av1_post host test.
tests/av1_post_offsets.gen.h: tests/av1_post_offsets.asm lib/media/av1_dec.inc lib/media/av1_cdf_ctx.inc \
                              lib/media/film_grain.inc
	$(FASM) $< $@

AV1_POST_TEST_OBJS := $(sort lib/media/av1_post.o lib/media/av1_lf.o lib/media/av1_lr.o \
                      lib/media/superres.o lib/media/film_grain.o lib/media/av1_tables.o lib/media/av_common.o \
                      $(AV1_KERNEL_OBJS))
tests/av1_post_test: tests/av1_post_test.c tests/av1_post_offsets.gen.h $(AV1_POST_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ tests/av1_post_test.c $(AV1_POST_TEST_OBJS)

av1-post-test: tests/av1_post_test
	./tests/av1_post_test > /dev/null

tests/av1_mvpred_test: tests/av1_mvpred_test.c tests/av1_mvpred_layout.o lib/media/av1_mvpred.o lib/media/av1_tables.o lib/media/av_common.o
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ $^

av1-mvpred-test: tests/av1_mvpred_test
	./tests/av1_mvpred_test > /dev/null

# AV1 decoder host driver and the conformance check over the 256 committed
# streams (tools/av1_conformance.sh md5: libaom per-frame MD5 lists, no
# external tools).  av1-dav1d-check additionally compares every output with
# the host dav1d and is not part of check-host.
tests/av1_decode_probe: tests/av1_decode_probe.c tests/av1_host_dec.c tests/av1_host_dec.h \
		tests/host_exec.c tests/host_exec.h tests/host_cpu.h \
		$(AV1_DEC_OBJS) runtime/exec.o lib/containers/dag.o tests/host_cpu.o
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -z noexecstack -o $@ $(filter-out %.h,$^)

av1-conformance-test: tests/av1_decode_probe
	tools/av1_conformance.sh md5

av1-dav1d-check: tests/av1_decode_probe
	tools/av1_conformance.sh dav1d

# Frame-threaded decoding (tests/av1_host_dec.c: every frame's graph on
# host exec workers with sched_yield injection, frame contexts after their
# references' graphs) must reproduce every conformance MD5 at 1, 2, 3, 4
# and 8 workers with 1, 2 and 3 frame contexts; the 1080p fixture must
# decode byte-identically to the serial decoder; a corrupt tile (256 bytes
# of 0xff inside temporal unit 65's tile data) must end the decode with an
# error, its dependents failing in turn, within 10 s at every count.
av1-thread-check: tests/av1_decode_probe
	for t in 1 2 3 4 8; do for f in 1 2 3; do \
		AV1_THREADS=$$t AV1_FC=$$f tools/av1_conformance.sh md5 | tail -1 | grep -q ' 0 failed' || \
		{ echo "av1 thread check: conformance failed at -t $$t -f $$f"; exit 1; }; done; done
	dir=$$(mktemp -d) && trap 'rm -rf "$$dir"' EXIT && \
	./tests/av1_decode_probe -o "$$dir/s.yuv" tests/media/bbb_1080p30_av1.ivf > /dev/null && \
	for t in 2 4 8; do ./tests/av1_decode_probe -t $$t -o "$$dir/p.yuv" tests/media/bbb_1080p30_av1.ivf > /dev/null && \
		cmp "$$dir/s.yuv" "$$dir/p.yuv" || exit 1; done && \
	cp tests/media/bbb_1080p30_av1.ivf "$$dir/c.ivf" && \
	head -c 256 /dev/zero | tr '\0' '\377' | dd of="$$dir/c.ivf" bs=1 seek=400000 conv=notrunc status=none && \
	for t in 1 2 4 8; do for f in 1 2 3; do \
		timeout 10 ./tests/av1_decode_probe -t $$t -f $$f "$$dir/c.ivf" > /dev/null 2> "$$dir/err"; rc=$$?; \
		[ $$rc = 1 ] && grep -q 'frame-threaded decode failed' "$$dir/err" || \
		{ echo "av1 thread check: corrupt stream at -t $$t -f $$f: status $$rc"; cat "$$dir/err"; exit 1; }; \
	done; done
	@echo "av1 thread check: PASS"

.PHONY: av1-thread-check

# Host decode speed of the AV1 decoder on the 1080p fixture, scalar and
# AVX2 kernel tables (no gate: the figures depend on the host).
tests/av1prof/%.o: lib/media/%.asm | tools/fas_deps
	@mkdir -p $(@D)
	$(call assemble,-d AV1_STAGE_PROFILE=1,$<,$@)

tests/av1_speed: tests/av1_speed.c tests/av1_host_dec.c tests/av1_host_dec.h \
		tests/host_exec.c tests/host_exec.h tests/host_cpu.h \
		$(AV1_DEC_PROF_OBJS) lib/media/yuv_planes.o runtime/exec.o lib/containers/dag.o tests/host_cpu.o
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -z noexecstack -o $@ $(filter-out %.h,$^)

# Entropy share: av1_ec_read_symbol (with av1_cdf_adapt) timed per call.
tests/av1prof/av1_entropy_split.o: lib/media/av1_entropy.asm | tools/fas_deps
	@mkdir -p $(@D)
	$(call assemble,-d AV1_STAGE_PROFILE=1 -d AV1_SPLIT_PROFILE=1,$<,$@)

tests/av1_speed_split: tests/av1_speed.c tests/av1_host_dec.c tests/av1_host_dec.h \
		tests/host_exec.c tests/host_exec.h tests/host_cpu.h \
		$(filter-out tests/av1prof/av1_entropy.o,$(AV1_DEC_PROF_OBJS)) \
		tests/av1prof/av1_entropy_split.o lib/media/yuv_planes.o runtime/exec.o lib/containers/dag.o \
		tests/host_cpu.o
	$(CC) $(HOST_CFLAGS) -DAV1_SPLIT_PROFILE -pthread -no-pie -z noexecstack -o $@ $(filter-out %.h,$^)

av1-speed: tests/av1_speed
	./tests/av1_speed -n 2 tests/media/bbb_1080p30_av1.ivf

# The BOOT_DIAGNOSTICS video_self_test of codec_video.asm, run on the host.
tests/codec_video_self_test: tests/codec_video_self_test.c tests/codec_video_boot_checks.o \
		$(filter-out lib/media/codec_video.o,$(AV1_DEC_OBJS)) $(AV1_ENC_OBJS) lib/crypto/md5.o
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ $^

codec-video-self-test: tests/codec_video_self_test
	./tests/codec_video_self_test > /dev/null

# Standard AV1 encoder (lib/media/av1_enc*.asm) over the decoder modules, its
# host driver / self-check (serial driver, permuted job graph and the graph on
# host executor threads must give identical bytes) and the external (dav1d)
# cross-check.
tests/av1_encode_probe: tests/av1_encode_probe.c tests/graph_drive.h tests/host_exec.c tests/host_exec.h \
		tests/host_cpu.h $(AV1_ENC_OBJS) $(AV1_DEC_OBJS) runtime/exec.o lib/containers/dag.o tests/host_cpu.o
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -z noexecstack -o $@ $(filter-out %.h,$^) -lm

av1-encode-test: tests/av1_encode_probe
	./tests/av1_encode_probe -t

# Needs the host dav1d: not part of check-host.
av1-external-check: tests/av1_encode_probe
	bash tools/av1_external_test.sh

.PHONY: av1-encode-test av1-external-check av1-conformance-test av1-dav1d-check codec-video-self-test \
        av1-kernels-test av1-speed

# AOM Argon conformance suite, profile 0 (not committed; ARGON_DIR = suite
# root).  tools/av1_argon.sh documents the check.
.PHONY: av1-argon-check
av1-argon-check: tests/av1_decode_probe
	@if [ -z "$(ARGON_DIR)" ]; then \
		echo "av1-argon-check: set ARGON_DIR to the Argon suite root (make av1-argon-check ARGON_DIR=/path/to/argon)" >&2; \
		exit 2; \
	fi
	ARGON_DIR="$(ARGON_DIR)" tools/av1_argon.sh

tests/av2_quant_test: tests/av2_quant_test.c lib/media/av2_quant.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

av2-quant-test: tests/av2_quant_test
	./tests/av2_quant_test > /dev/null

# AV2 7.13 prediction (lib/media/av2_pred.asm) against the independent C
# transcription tests/av2_pred_ref.c; AV2D offsets generated from
# av2_dec.inc.  av2_headers.o supplies resolve_divisor / get_relative_dist
# (--gc-sections drops its decode path); the test supplies the av2_block /
# av2_mvpred helpers 7.13 calls.
tests/av2_pred_offsets.gen.h: tests/av2_pred_offsets.asm lib/media/av2_dec.inc lib/media/av2_consts.inc lib/media/av2_cdf_ctx.inc
	$(FASM) $< $@

AV2_PRED_TEST_OBJS := lib/media/av2_pred.o lib/media/av2_headers.o lib/media/av2_post.o lib/media/av2_tables.o lib/media/av_common.o
tests/av2_pred_test: tests/av2_pred_test.c tests/av2_pred_ref.c tests/av2_pred_ref.h tests/av2_pred_offsets.gen.h \
                     $(AV2_PRED_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -Itests -no-pie -z noexecstack -Wl,--gc-sections -o $@ tests/av2_pred_test.c \
		tests/av2_pred_ref.c $(AV2_PRED_TEST_OBJS)

av2-pred-test: tests/av2_pred_test lib/media/av2_pred_tables.inc
	./tests/av2_pred_test > /dev/null

# AV2 post filters and output (7.16-7.20, 7.21.1/7.21.2, 7.21.7) against
# test-local C transcriptions of the spec.  av2_headers.o supplies
# get_qindex (--gc-sections drops its decode path); av1_cdef.o supplies the
# CDEF kernels av2_post reuses.
tests/av2_post_offsets.gen.h: tests/av2_post_offsets.asm lib/media/av2_dec.inc lib/media/av2_consts.inc lib/media/av2_cdf_ctx.inc
	$(FASM) $< $@

AV2_POST_TEST_OBJS := lib/media/av2_post.o lib/media/av1_cdef.o lib/media/av2_headers.o lib/media/av2_quant.o \
                      lib/media/av2_tables.o lib/media/av_common.o
tests/av2_post_test: tests/av2_post_test.c tests/av2_post_offsets.gen.h $(AV2_POST_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -Wl,--gc-sections -o $@ tests/av2_post_test.c $(AV2_POST_TEST_OBJS)

av2-post-test: tests/av2_post_test lib/media/av2_post_tables.inc
	./tests/av2_post_test > /dev/null

# AV2 frame pool plane buffers (av2_dec.inc FR / FB): a bru_inactive alias
# injected into a decode of a conformance stream, frame_setup's reassignment
# of the shared buffer, outputs equal to the plain decode; then the real
# bru_inactive frames of bru_inactive_8b / bru_inactive_alt_10b share a
# buffer with the pool invariant intact after every OBU.
tests/av2_frame_pool_test: tests/av2_frame_pool_test.c tests/av2_post_offsets.gen.h $(AV2_DEC_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ tests/av2_frame_pool_test.c $(AV2_DEC_OBJS)

av2-frame-pool-test: tests/av2_frame_pool_test
	./tests/av2_frame_pool_test > /dev/null

# AV2 residual / coefficient syntax (5.20.7.22-32, 5.20.8.2-3) against a
# test-local C transcription of the spec; av2_entropy supplies the symbol
# coder.  The test supplies the prediction / dequant / block entry points.
tests/av2_residual_offsets.gen.h: tests/av2_residual_offsets.asm lib/media/av2_dec.inc lib/media/av2_consts.inc lib/media/av2_cdf_ctx.inc
	$(FASM) $< $@

AV2_RESIDUAL_TEST_OBJS := lib/media/av2_residual.o lib/media/av2_entropy.o lib/media/av2_tables.o lib/media/av_common.o
tests/av2_residual_test: tests/av2_residual_test.c tests/av2_residual_offsets.gen.h $(AV2_RESIDUAL_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ tests/av2_residual_test.c $(AV2_RESIDUAL_TEST_OBJS)

av2-residual-test: tests/av2_residual_test
	./tests/av2_residual_test

# AV2 tile / partition / block / mode-info syntax (5.20 without the residual)
# and its 8.3.2 CDF selection, against a test-local C model of the spec that
# records every symbol (CDF row, N, value); the asm's reads are checked
# against the record (ld --wrap) and, for half of the frames, decoded from
# the av2_entropy encoder's coding of it.
tests/av2_block_offsets.gen.h: tests/av2_block_offsets.asm lib/media/av2_dec.inc lib/media/av2_consts.inc \
                               lib/media/av2_cdf_ctx.inc lib/media/av2_block_priv.inc
	$(FASM) $< $@

AV2_BLOCK_TEST_OBJS := lib/media/av2_block.o lib/media/av2_block_inter.o lib/media/av2_block_cdf.o \
                       lib/media/av2_entropy.o lib/media/av2_tables.o lib/media/av_common.o
tests/av2_block_test: tests/av2_block_test.c tests/av2_block_offsets.gen.h $(AV2_BLOCK_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -Wl,--wrap=av2_read_symbol -Wl,--wrap=av2_read_literal \
	    -o $@ tests/av2_block_test.c $(AV2_BLOCK_TEST_OBJS)

av2-block-test: tests/av2_block_test
	./tests/av2_block_test > /dev/null

# AV2 7.14/7.15: AV2D offsets generated from av2_dec.inc.  av2_headers.o
# supplies get_qindex (--gc-sections drops its decode path).
tests/av2_itx_offsets.gen.h: tests/av2_itx_offsets.asm lib/media/av2_dec.inc lib/media/av2_consts.inc lib/media/av2_cdf_ctx.inc
	$(FASM) $< $@

tests/av2_itx_test: tests/av2_itx_test.c tests/av2_itx_offsets.gen.h lib/media/av2_itx.o lib/media/av2_headers.o lib/media/av2_post.o lib/media/av2_quant.o lib/media/av2_tables.o lib/media/av_common.o
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -Wl,--gc-sections -o $@ tests/av2_itx_test.c lib/media/av2_itx.o lib/media/av2_headers.o lib/media/av2_post.o lib/media/av2_quant.o lib/media/av2_tables.o lib/media/av_common.o

av2-itx-test: tests/av2_itx_test lib/media/av2_kernel_tables.inc
	./tests/av2_itx_test > /dev/null

# AV2 7.9-7.12 / 7.22: AV2D / MI / FR / REFS offsets from av2_dec.inc and the
# MFW / MVP layout of av2_mvpred_priv.inc.  av2_headers.o supplies
# get_relative_dist (--gc-sections drops its decode path).
tests/av2_mvpred_offsets.gen.h: tests/av2_mvpred_offsets.asm lib/media/av2_dec.inc lib/media/av2_consts.inc \
                                lib/media/av2_cdf_ctx.inc lib/media/av2_mvpred_priv.inc
	$(FASM) $< $@

AV2_MVPRED_TEST_OBJS := lib/media/av2_mvpred.o lib/media/av2_headers.o lib/media/av2_post.o lib/media/av2_tables.o lib/media/av_common.o
tests/av2_mvpred_test: tests/av2_mvpred_test.c tests/av2_mvpred_offsets.gen.h $(AV2_MVPRED_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -Wl,--gc-sections -o $@ tests/av2_mvpred_test.c $(AV2_MVPRED_TEST_OBJS)

av2-mvpred-test: tests/av2_mvpred_test
	./tests/av2_mvpred_test > /dev/null

# The AV2 frame layer's header path only: --gc-sections drops the decode
# driver section (.text.av2_decode), which calls the sample-decoding modules,
# and keeps only av2_post.o's .text.av2_post_work (av2_post_work_bytes).
tests/av2_headers_test: tests/av2_headers_test.c lib/media/av2_headers.o lib/media/av2_post.o lib/media/av2_tables.o lib/media/av_common.o
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -Wl,--gc-sections -o $@ $^

av2-headers-test: tests/av2_headers_test
	./tests/av2_headers_test > /dev/null

# AV2 decoder host driver (decoder objects: AV2_DEC_OBJS above); -t runs the
# staged decoder on runtime/exec.asm host workers.
tests/av2_decode_probe: tests/av2_decode_probe.c tests/host_exec.c tests/host_exec.h tests/host_cpu.h \
		$(AV2_DEC_OBJS) runtime/exec.o lib/containers/dag.o tests/host_cpu.o
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -z noexecstack -o $@ $(filter-out %.h,$^)

# AV2 decoder conformance over assets/spec/av2-conformance
# (tools/av2_conformance.sh): av2-conformance-test checks every output frame
# against the committed AVM v1.0.0 per-frame MD5 lists (no external tools);
# av2-avm-check additionally decodes each stream with avmdec (AVMDEC) and
# requires byte-identical output.  av2-conformance-test is part of
# check-host; av2-avm-check (external tool) is not.
av2-conformance-test: tests/av2_decode_probe
	tools/av2_conformance.sh md5

av2-avm-check: tests/av2_decode_probe
	AVMDEC="$(AVMDEC)" tools/av2_conformance.sh avm

# Staged decoding (av2_dec_run / av2_dec_job / av2_dec_run_continue: tile
# and post filter band jobs on host exec workers with sched_yield
# injection) must reproduce every conformance MD5 at 1, 2, 4 and 8 workers,
# and a 1920x1080 multi-tile stream of the repository encoder (4 x 2 tiles,
# deblocking and CDEF) must decode byte-identically to the serial decoder.
av2-thread-check: tests/av2_decode_probe tests/av2_encode_probe
	for t in 1 2 4 8; do AV2_THREADS=$$t tools/av2_conformance.sh md5 | tail -1 | grep -q ' 0 failed' || exit 1; done
	dir=$$(mktemp -d) && trap 'rm -rf "$$dir"' EXIT && \
	./tests/av2_encode_probe -W 1920 -H 1080 -n 2 -w 8 -o "$$dir/s.obu" > /dev/null && \
	./tests/av2_decode_probe -o "$$dir/s.yuv" "$$dir/s.obu" > /dev/null && \
	for t in 2 4 8; do ./tests/av2_decode_probe -t $$t -o "$$dir/p.yuv" "$$dir/s.obu" > /dev/null && \
		cmp "$$dir/s.yuv" "$$dir/p.yuv" || exit 1; done
	@echo "av2 thread check: PASS"

.PHONY: av2-conformance-test av2-avm-check av2-thread-check

# The BOOT_DIAGNOSTICS av2_self_test (tests/av2_boot_checks.asm), run on the
# host.
tests/av2_self_test: tests/av2_self_test.c tests/av2_boot_checks.o $(AV2_DEC_OBJS) lib/crypto/md5.o
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ $^

av2-self-test: tests/av2_self_test
	./tests/av2_self_test > /dev/null

# AV2 intra key-frame encoder (lib/media/av2_enc*.asm) and its host driver.
# av2-encode-test decodes every stream of the probe's matrix with the
# repository decoder; streams it cannot decode are verified with avmdec
# (AVMDEC, the AVM v1.0.0 reference decoder) and fail when neither can.  It
# also encodes every stream through the job graph (random topological order,
# runtime/exec.asm on 1, 2, 4 and 8 host workers with yield injection) and
# frame-parallel (three contexts), byte-identical to the serial driver.
# av2-external-check compares avmdec's output with the reconstruction for
# every stream (byte exact; needs AVMDEC).
AVMDEC ?= avmdec
tests/av2_encode_probe: tests/av2_encode_probe.c tests/graph_drive.h tests/host_exec.c tests/host_exec.h \
		tests/host_cpu.h $(AV2_ENC_OBJS) $(AV2_DEC_OBJS) runtime/exec.o lib/containers/dag.o tests/host_cpu.o
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -z noexecstack -o $@ $(filter-out %.h,$^) -lm

av2-encode-test: tests/av2_encode_probe
	AVMDEC="$$(command -v $(AVMDEC) || true)" ./tests/av2_encode_probe -t

av2-external-check: tests/av2_encode_probe
	AVMDEC="$(AVMDEC)" bash tools/av2_external_test.sh

.PHONY: av2-encode-test av2-external-check

# Branching on an RFLAGS bit the SDM leaves undefined (ZF after IMUL, ...)
# runs differently on P- and E-cores of a hybrid CPU: tools/flags_audit.c
# fails on any such read in the AV1 and AV2 encoder and decoder objects.
video-flags-test: tools/flags_audit $(AV1_DEC_OBJS) $(AV1_ENC_OBJS) $(AV2_ENC_OBJS) $(AV2_DEC_OBJS)
	./tools/flags_audit $(sort $(AV1_DEC_OBJS) $(AV1_ENC_OBJS) $(AV2_ENC_OBJS) $(AV2_DEC_OBJS))

# AV2D / SEQ / CDF / AV2SE offsets for the av2_entropy host test.
tests/av2_entropy_offsets.gen.h: tests/av2_entropy_offsets.asm lib/media/av2_dec.inc lib/media/av2_cdf_ctx.inc
	$(FASM) $< $@

# The known-answer check locates the tile with av2_dec_parse_headers (header
# path only, as for av2_headers_test).
AV2_ENTROPY_TEST_OBJS := lib/media/av2_entropy.o lib/media/av2_headers.o lib/media/av2_post.o lib/media/av2_tables.o lib/media/av_common.o
tests/av2_entropy_test: tests/av2_entropy_test.c tests/av2_entropy_offsets.gen.h \
                        tests/av2_entropy_cdf_list.h tests/av2_entropy_kat.h $(AV2_ENTROPY_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -Wl,--gc-sections -o $@ tests/av2_entropy_test.c $(AV2_ENTROPY_TEST_OBJS)

av2-entropy-test: tests/av2_entropy_test lib/media/av2_cdf_tables.inc
	./tests/av2_entropy_test > /dev/null

tests/av1_quant_tables_test: tests/av1_quant_tables_test.c
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

av1-quant-tables-test: tests/av1_quant_tables_test lib/media/av1_quant_tables.inc
	./tests/av1_quant_tables_test > /dev/null

tests/av1_cdf_tables_test: tests/av1_cdf_tables_test.c
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

av1-cdf-tables-test: tests/av1_cdf_tables_test lib/media/av1_cdf_tables.inc
	./tests/av1_cdf_tables_test > /dev/null

tests/av2_cdf_tables_test: tests/av2_cdf_tables_test.c
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

av2-cdf-tables-test: tests/av2_cdf_tables_test lib/media/av2_cdf_tables.inc
	./tests/av2_cdf_tables_test > /dev/null

# Generated tables.  Each tracked table has one generator command, used both
# by its file rule and by the verify target, which regenerates into a scratch
# directory and requires byte-identical output.
#
# $(call compare_tables,DIR,FILES): fail unless each FILE equals DIR/basename.
compare_tables = status=0; for f in $(2); do \
	if ! cmp -s "$$f" "$(1)/$${f\#\#*/}"; then \
		echo "$@: $$f is stale" >&2; \
		diff -u "$$f" "$(1)/$${f\#\#*/}" | head -40 >&2; status=1; \
	fi; done; test $$status = 0

# Unicode tables come from the pinned UCD 18.0.0 files (Unicode License v3,
# see $(UCD)/LICENSE).
UCD := assets/ucd-18.0.0
UNICODE_TABLE_TOOLS := tools/gen_unicode_bidi tools/gen_unicode_case tools/gen_unicode_ident \
                       tools/gen_unicode_linebreak tools/gen_unicode_script tools/gen_unicode_sentence \
                       tools/gen_unicode_shaping tools/gen_markdown_data
$(UNICODE_TABLE_TOOLS): tools/%: tools/%.c tools/ucd.c tools/ucd.h
	$(CC) $(HOST_CFLAGS) -o $@ $< tools/ucd.c

unicode_bidi_cmd = ./tools/gen_unicode_bidi $(UCD) $(1)
unicode_case_cmd = ./tools/gen_unicode_case $(UCD) $(1)
unicode_ident_cmd = ./tools/gen_unicode_ident $(UCD)/DerivedCoreProperties.txt $(1)
unicode_linebreak_cmd = ./tools/gen_unicode_linebreak $(UCD) $(UCD)/LineBreak.txt $(UCD)/EastAsianWidth.txt $(1)
unicode_script_cmd = ./tools/gen_unicode_script $(UCD)/Scripts.txt $(UCD)/ScriptExtensions.txt \
	$(UCD)/PropertyValueAliases.txt $(1) $(2)
unicode_sentence_cmd = ./tools/gen_unicode_sentence $(UCD)/SentenceBreakProperty.txt $(1)
unicode_shaping_cmd = ./tools/gen_unicode_shaping $(UCD)/UnicodeData.txt $(UCD)/ArabicShaping.txt \
	$(UCD)/PropertyValueAliases.txt $(1)
# CommonMark punctuation/whitespace classes and the HTML named character
# references (WHATWG entities.json, pinned; see assets/spec/html/SOURCE).
HTML_ENTITIES_SHA256 := d741d877ac77c4194c4ad526b5b4a19aef8dfe411ab840a466891cdbb9f362e6
markdown_data_cmd = echo "$(HTML_ENTITIES_SHA256)  assets/spec/html/entities.json" | sha256sum -c --quiet - && \
	./tools/gen_markdown_data $(UCD)/UnicodeData.txt assets/spec/html/entities.json $(1)

lib/text/unicode_bidi_data.inc: tools/gen_unicode_bidi $(UCD)/DerivedBidiClass.txt \
		$(UCD)/BidiBrackets.txt $(UCD)/BidiMirroring.txt
	$(call unicode_bidi_cmd,$@.tmp) && mv $@.tmp $@
lib/text/unicode_case_data.inc: tools/gen_unicode_case $(UCD)/UnicodeData.txt \
		$(UCD)/SpecialCasing.txt $(UCD)/CaseFolding.txt $(UCD)/DerivedCoreProperties.txt
	$(call unicode_case_cmd,$@.tmp) && mv $@.tmp $@
lib/text/unicode_ident_data.inc: tools/gen_unicode_ident $(UCD)/DerivedCoreProperties.txt
	$(call unicode_ident_cmd,$@.tmp) && mv $@.tmp $@
lib/text/unicode_linebreak_data.inc: tools/gen_unicode_linebreak $(UCD)/UnicodeData.txt \
		$(UCD)/emoji-data.txt $(UCD)/LineBreak.txt $(UCD)/EastAsianWidth.txt
	$(call unicode_linebreak_cmd,$@.tmp) && mv $@.tmp $@
lib/text/unicode_script_data.inc lib/text/unicode_script_ids.inc &: tools/gen_unicode_script \
		$(UCD)/Scripts.txt $(UCD)/ScriptExtensions.txt $(UCD)/PropertyValueAliases.txt
	$(call unicode_script_cmd,lib/text/unicode_script_data.inc.tmp,lib/text/unicode_script_ids.inc.tmp) && \
		mv lib/text/unicode_script_data.inc.tmp lib/text/unicode_script_data.inc && \
		mv lib/text/unicode_script_ids.inc.tmp lib/text/unicode_script_ids.inc
lib/text/unicode_shaping_data.inc: tools/gen_unicode_shaping $(UCD)/UnicodeData.txt \
		$(UCD)/ArabicShaping.txt $(UCD)/PropertyValueAliases.txt
	$(call unicode_shaping_cmd,$@.tmp) && mv $@.tmp $@
lib/text/unicode_sentence_data.inc: tools/gen_unicode_sentence $(UCD)/SentenceBreakProperty.txt
	$(call unicode_sentence_cmd,$@.tmp) && mv $@.tmp $@
lib/text/markdown_data.inc: tools/gen_markdown_data $(UCD)/UnicodeData.txt assets/spec/html/entities.json
	$(call markdown_data_cmd,$@.tmp) && mv $@.tmp $@

tools/cozette_strike: tools/cozette_strike.c
	$(CC) $(HOST_CFLAGS) -o $@ $<

tools/gen_tc_keywords: tools/gen_tc_keywords.c
	$(CC) $(HOST_CFLAGS) -o $@ $<

tc_keywords_cmd = ./tools/gen_tc_keywords $(1)
system/toolchain/tc_keywords.inc: tools/gen_tc_keywords
	$(call tc_keywords_cmd,$@.tmp) && mv $@.tmp $@

assets/cozette-full.inc: tools/cozette_strike assets/cozette-1.30.0.bdf
	./tools/cozette_strike assets/cozette-1.30.0.bdf > $@.tmp && mv $@.tmp $@

# OpenType files in assets/fonts/ are pinned upstream files or subsets of
# them.  `make font-fixtures` checks each source's SHA-256 and regenerates the
# tracked subsets. Supply the pinned upstream files in the checkout or pass
# their locations as FONT_* variables. It needs host libharfbuzz-subset,
# so it is not part of `check`. Licenses: assets/fonts/OFL.txt (parser
# fixtures), Inter-OFL.txt, VictorMono-OFL.txt, IBMPlexSerif-OFL.txt.
# font_fixture(output, source, sha256, unicode ranges joined by $(,)[, subset flags])
, := ,
FONT_HB_LIBS = $(shell pkg-config --cflags --libs harfbuzz-subset harfbuzz)
tools/font_subset: tools/font_subset.c
	$(CC) $(HOST_CFLAGS) -o $@ $< $(FONT_HB_LIBS)
FONT_NOTO_ARABIC  ?= NotoSansArabic-Regular.ttf
FONT_GEIST        ?= Geist-Regular.otf
FONT_CANTARELL_VF ?= Cantarell-VF.otf
FONT_OPEN_SANS    ?= OpenSans-Regular.ttf
FONT_FANTASQUE    ?= FantasqueSansMNerdFont-Regular.ttf
# Production faces (runtime/text_faces.asm: family x style, FACE_ID =
# family * 4 + style).  Each source is one file of a pinned release archive;
# extract it and point the variable at it.
#   Inter 4.1 (OFL 1.1, no Reserved Font Name): extras/otf/Inter-Regular.otf,
#     Inter-Bold.otf, Inter-Italic.otf and Inter-BoldItalic.otf of
#     https://github.com/rsms/inter/releases/download/v4.1/Inter-4.1.zip
#     (zip SHA-256 9883fdd4a49d4fb66bd8177ba6625ef9a64aa45899767dde3d36aa425756b11e)
#   Victor Mono 1.5.6 (OFL 1.1, no Reserved Font Name): OTF/VictorMono-Regular.otf,
#     VictorMono-Bold.otf, VictorMono-Italic.otf and VictorMono-BoldItalic.otf of
#     https://github.com/rubjo/victor-mono/raw/v1.5.6/public/VictorMonoAll.zip
#     (zip SHA-256 eab377ad3bcc7a202697c024ebb8c8728f99789c4f093d358f3d202052cc9496)
#   IBM Plex Serif 1.1.0 (OFL 1.1 with Reserved Font Name "Plex"): a subset
#     would be a Modified Version that may not carry the name, so the files
#     are shipped unmodified as assets/fonts/ibm-plex-serif-{regular,bold,
#     italic,bold-italic}.otf and only their hashes are checked
#     (font-assets-verify, part of tables-verify):
#     ibm-plex-serif/fonts/complete/otf/IBMPlexSerif-Regular.otf,
#     IBMPlexSerif-Bold.otf, IBMPlexSerif-Italic.otf and
#     IBMPlexSerif-BoldItalic.otf of
#     https://github.com/IBM/plex/releases/download/%40ibm%2Fplex-serif%401.1.0/ibm-plex-serif.zip
#     (zip SHA-256 76f1a272b084d2beedcd22aaaa653bc6f92b71b5689081aef9c5b05d0a470e1b)
FONT_INTER                    ?= Inter-Regular.otf
FONT_INTER_BOLD               ?= Inter-Bold.otf
FONT_INTER_ITALIC             ?= Inter-Italic.otf
FONT_INTER_BOLD_ITALIC        ?= Inter-BoldItalic.otf
FONT_VICTOR_MONO              ?= VictorMono-Regular.otf
FONT_VICTOR_MONO_BOLD         ?= VictorMono-Bold.otf
FONT_VICTOR_MONO_ITALIC       ?= VictorMono-Italic.otf
FONT_VICTOR_MONO_BOLD_ITALIC  ?= VictorMono-BoldItalic.otf
# "<sha256>  <file>" lines for sha256sum -c, one per unmodified Plex face.
FONT_PLEX_SERIF_PINS := \
	"8f1586c3241e86b52f1107acad2a20a2f54a3e688b4a213307b764947f1ffb69  assets/fonts/ibm-plex-serif-regular.otf" \
	"d0dd97b9b902deeecdf73ad0f4211ce7e2b3160e5652aa92f900c79a38a2d426  assets/fonts/ibm-plex-serif-bold.otf" \
	"20be65dbaf151616fa78f10fc85c00d1fcbb57da9fa2b41b5f36bd7281b29376  assets/fonts/ibm-plex-serif-italic.otf" \
	"14d4a7a277ea05ff5fc1546997b4bf300c6f98ff39983856f26c35dce489f487  assets/fonts/ibm-plex-serif-bold-italic.otf"
# UI label repertoire: Latin-1, Latin Extended-A, combining marks, general
# punctuation, euro and trade mark.  The console face adds Latin Extended-B,
# Greek, Cyrillic, the rest of general punctuation, currency, letterlike
# symbols, arrows, mathematical and technical symbols, box drawing, blocks
# and geometric shapes, all of which Victor Mono 1.5.6 covers.
FONT_UI_RANGES      := 20-7E$(,)A0-17F$(,)300-36F$(,)2010-2027$(,)2030-203A$(,)20AC$(,)2122
FONT_CONSOLE_RANGES := 20-7E$(,)A0-24F$(,)300-36F$(,)370-3FF$(,)400-4FF$(,)2000-206F$(,)20A0-20CF$(,)2100-214F$(,)2190-21FF$(,)2200-22FF$(,)2300-23FF$(,)2500-257F$(,)2580-259F$(,)25A0-25FF
font_fixture = printf '%s  %s\n' "$(3)" "$(2)" | sha256sum -c --quiet - && \
	./tools/font_subset $(5) "$(2)" "$(1)" $(4)
.PHONY: font-fixtures font-assets-verify
font-fixtures: tools/font_subset
	$(call font_fixture,assets/fonts/noto-sans-arabic.ttf,$(FONT_NOTO_ARABIC),bdff3e5659d67e67def05b33f749683b9376ae819d65d3dd62ac4640b3aaef48,20$(,)600-6FF$(,)200C-200D)
	$(call font_fixture,assets/fonts/geist-cff.otf,$(FONT_GEIST),674ccb412bf5f6bc75bb1658189f83daf6a4046d742da64bdd46e671fbd779e0,20-7E$(,)A0-FF$(,)300-36F)
	$(call font_fixture,assets/fonts/cantarell-cff2.otf,$(FONT_CANTARELL_VF),712db58a8b471fdcf205aeae1fb1fd0555f242bf8929cc7791082cdf00d5eec2,20-7E$(,)A0-FF$(,)300-36F)
	$(call font_fixture,assets/fonts/open-sans-latin.ttf,$(FONT_OPEN_SANS),c53aceea2dcf5b4098099c0c4d0a061d17e178a049317b42a422b1a9f7f8eb59,20-7E$(,)A0-17F$(,)300-36F)
	$(call font_fixture,assets/fonts/fantasque-sans-mono.ttf,$(FONT_FANTASQUE),6ae8d617e0de06c22ae760c7a3f896acdc6e4953a762431ddda8434fde82cb22,20-7E$(,)A0-24F$(,)370-3FF$(,)400-4FF$(,)1E00-1EFF)
	$(call font_fixture,assets/fonts/inter-ui.otf,$(FONT_INTER),d4f2b9e148059a15f014cb0f0b8fea8cd11bfa447dd483bedf1b0adc0e2ba799,$(FONT_UI_RANGES),--default-features)
	$(call font_fixture,assets/fonts/inter-ui-bold.otf,$(FONT_INTER_BOLD),9fc6261e817d0b1b2bf1953d8799bb1c837d11aeebbf83ae352e7b4d6de6425d,$(FONT_UI_RANGES),--default-features)
	$(call font_fixture,assets/fonts/inter-ui-italic.otf,$(FONT_INTER_ITALIC),3bdf49f72ad2f2959a2619ceef700784504f6d17f502e2e2bc6edce5d43ca631,$(FONT_UI_RANGES),--default-features)
	$(call font_fixture,assets/fonts/inter-ui-bold-italic.otf,$(FONT_INTER_BOLD_ITALIC),84e07cd77951a855c668f71e63af261f42d019dc80e963326b4c560b1fca8dcd,$(FONT_UI_RANGES),--default-features)
	$(call font_fixture,assets/fonts/victor-mono-console.otf,$(FONT_VICTOR_MONO),0c6b5c10fc03dee582d3983f6cad6dbed9d2f89a55b9e2dfc5fc70ce9db9538d,$(FONT_CONSOLE_RANGES),--default-features)
	$(call font_fixture,assets/fonts/victor-mono-console-bold.otf,$(FONT_VICTOR_MONO_BOLD),daaa516e8583c9982725aeffcf89f1eaeebc6338ec6075f756992406f3f72010,$(FONT_CONSOLE_RANGES),--default-features)
	$(call font_fixture,assets/fonts/victor-mono-console-italic.otf,$(FONT_VICTOR_MONO_ITALIC),3ce88d0ca9826f925d55ee57436474d3834387c2da59966f23e9f6f871a7c84d,$(FONT_CONSOLE_RANGES),--default-features)
	$(call font_fixture,assets/fonts/victor-mono-console-bold-italic.otf,$(FONT_VICTOR_MONO_BOLD_ITALIC),9fcf29d61690a7f1b278e1efe251111c0262d4f36ab1c33b014d710c33dfa706,$(FONT_CONSOLE_RANGES),--default-features)

font-assets-verify:
	@printf '%s\n' $(FONT_PLEX_SERIF_PINS) | sha256sum -c --quiet - && \
	echo "font-assets-verify: the four IBM Plex Serif faces are the pinned upstream files"

TRACKED_TABLES := lib/text/unicode_bidi_data.inc lib/text/unicode_case_data.inc \
                  lib/text/unicode_ident_data.inc lib/text/unicode_linebreak_data.inc \
                  lib/text/unicode_script_data.inc lib/text/unicode_script_ids.inc \
                  lib/text/unicode_sentence_data.inc lib/text/unicode_shaping_data.inc \
                  lib/text/markdown_data.inc system/toolchain/tc_keywords.inc

tables-verify: $(UNICODE_TABLE_TOOLS) tools/gen_tc_keywords font-assets-verify
	@tmp=$$(mktemp -d) && trap 'rm -rf "$$tmp"' EXIT && \
	$(call unicode_bidi_cmd,$$tmp/unicode_bidi_data.inc) && \
	$(call unicode_case_cmd,$$tmp/unicode_case_data.inc) && \
	$(call unicode_ident_cmd,$$tmp/unicode_ident_data.inc) && \
	$(call unicode_linebreak_cmd,$$tmp/unicode_linebreak_data.inc) && \
	$(call unicode_script_cmd,$$tmp/unicode_script_data.inc,$$tmp/unicode_script_ids.inc) && \
	$(call unicode_sentence_cmd,$$tmp/unicode_sentence_data.inc) && \
	$(call unicode_shaping_cmd,$$tmp/unicode_shaping_data.inc) && \
	$(call markdown_data_cmd,$$tmp/markdown_data.inc) && \
	$(call tc_keywords_cmd,$$tmp/tc_keywords.inc) && \
	{ $(call compare_tables,$$tmp,$(TRACKED_TABLES)); } && \
	echo "tables-verify: $(words $(TRACKED_TABLES)) tables reproduced"

# AV1/AV2 tables come from the published AOMedia specifications.  Their
# licence grants no redistribution right, so they are not vendored; supply
# local copies to regenerate or verify these tables:
#   AV1_SPEC              the AV1 specification HTML, https://aomediacodec.github.io/av1-spec/
#   AV2_SPEC              the AV2 v1.0.0 specification HTML, https://av2.aomedia.org/v1.0.0/index.html
#   AV2_SPEC_ATTACHMENTS  directory holding that page's attachments/*.h files
SPEC_TABLE_TOOLS := tools/gen_av1_cdf_tables tools/gen_av1_coeff_tables tools/gen_av1_quant_tables tools/gen_av1_grain \
                    tools/gen_av1_qm tools/gen_av1_superres tools/gen_av2_cdf_tables tools/gen_av2_kernel_tables \
                    tools/gen_av2_pred_tables tools/gen_av2_post_tables
SPEC_TABLES := lib/media/av1_cdf_tables.inc lib/media/av1_coeff_tables.inc lib/media/av1_quant_tables.inc lib/media/av1_grain.inc \
               lib/media/av1_qm.inc lib/media/av1_superres.inc lib/media/av2_cdf_tables.inc \
               lib/media/av2_kernel_tables.inc lib/media/av2_pred_tables.inc lib/media/av2_post_tables.inc
$(SPEC_TABLE_TOOLS): tools/%: tools/%.c tools/spec_html.c tools/spec_html.h
	$(CC) $(HOST_CFLAGS) -o $@ $< tools/spec_html.c

spec_inputs = test -n "$(AV1_SPEC)" && test -n "$(AV2_SPEC)" && test -n "$(AV2_SPEC_ATTACHMENTS)" || { \
	echo "$@: set AV1_SPEC, AV2_SPEC and AV2_SPEC_ATTACHMENTS to local copies of the AOMedia" \
	     "specifications (sources listed in the Makefile); they are not redistributable" >&2; exit 1; }
# $(call spec_tables_cmd,DIR): write every specification table into DIR.
spec_tables_cmd = for t in av1_cdf_tables av1_coeff_tables av1_quant_tables av1_grain av1_qm av1_superres; do \
		./tools/gen_$$t "$(AV1_SPEC)" $(1)/$$t.inc > /dev/null || exit 1; done && \
	./tools/gen_av2_cdf_tables "$(AV2_SPEC)" $(1)/av2_cdf_tables.inc "$(AV2_SPEC_ATTACHMENTS)" > /dev/null && \
	./tools/gen_av2_kernel_tables "$(AV2_SPEC)" $(1)/av2_kernel_tables.inc "$(AV2_SPEC_ATTACHMENTS)" > /dev/null && \
	./tools/gen_av2_pred_tables "$(AV2_SPEC)" $(1)/av2_pred_tables.inc "$(AV2_SPEC_ATTACHMENTS)" > /dev/null && \
	./tools/gen_av2_post_tables "$(AV2_SPEC)" $(1)/av2_post_tables.inc "$(AV2_SPEC_ATTACHMENTS)" > /dev/null

spec-tables: $(SPEC_TABLE_TOOLS)
	@$(spec_inputs)
	$(call spec_tables_cmd,lib/media)

spec-tables-verify: $(SPEC_TABLE_TOOLS)
	@$(spec_inputs)
	@tmp=$$(mktemp -d) && trap 'rm -rf "$$tmp"' EXIT && \
	$(call spec_tables_cmd,$$tmp) && \
	{ $(call compare_tables,$$tmp,$(SPEC_TABLES)); } && \
	echo "spec-tables-verify: $(words $(SPEC_TABLES)) tables reproduced"

.PHONY: av1-quant-tables-test av1-cdf-tables-test av2-cdf-tables-test tables-verify spec-tables spec-tables-verify

tests/mixed_workload_bench: tests/mixed_workload_bench.c \
                             lib/sequence/sort_u64.o lib/crypto/sha256.o \
                             lib/compression/zstd.o lib/compression/zstd_encode.o
	$(CC) $(HOST_CFLAGS) -O2 -no-pie -o $@ $^

mixed-workload-bench: tests/mixed_workload_bench
	./tests/mixed_workload_bench

tests/video_bench: tests/video_bench.c $(AV1_ENC_OBJS) $(AV1_DEC_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ $^ -lm

video-bench: tests/video_bench
	./tests/video_bench

.PHONY: bench-gate alternative-bench mixed-workload-bench video-bench aes-gcm-bench

# Same-feature comparisons and representative native families.  Each target
# runs its own correctness checks; this gate requires every family to finish.
bench-gate: alternative-bench mixed-workload-bench video-bench filter-fuse-bench \
             biquad-cascade-bench select-bench kernels-bench \
             sequence-bench render-bench topo-bench aes-gcm-bench

# Impairing network peers (tests/peer.h); OpenSSL's libcrypto is the host's
# independent SHA-256.
tests/peer.o: tests/peer.c tests/peer.h
	$(CC) $(HOST_CFLAGS) -c -o $@ tests/peer.c

tests/%_peer.o: tests/%_peer.c tests/peer.h
	$(CC) $(HOST_CFLAGS) -c -o $@ $<

tests/%_peer: tests/%_peer.o tests/peer.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lcrypto

peers: $(PEERS)

tests/toolchain_workspace_test: tests/toolchain_workspace_test.c tests/toolchain_boot_checks.o \
                                $(TOOLCHAIN_OBJS) lib/base/str_u8.o
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $^

toolchain-workspace-test: tests/toolchain_workspace_test
	./tests/toolchain_workspace_test > /dev/null

# The same FASM-dialect sources assembled by fasm (flat binary) and by the
# toolchain (object linked at base 0) must give identical bytes; plus the
# negative diagnostics (macro limits, undefined symbol, if nesting, short).
tests/toolchain_fasm_test: tests/toolchain_fasm_test.c system/toolchain/toolchain.o \
                           $(TOOLCHAIN_OBJS) lib/base/str_u8.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

toolchain-fasm-test: tests/toolchain_fasm_test
	./tests/toolchain_fasm_test > /dev/null

tests/debugger_bp_test: tests/debugger_bp_test.c system/toolchain/debugger_bp.o \
                        system/toolchain/toolchain.o $(TOOLCHAIN_OBJS) lib/base/str_u8.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

debugger-bp-test: tests/debugger_bp_test
	./tests/debugger_bp_test

# Filesystem host tests: the BOOT_DIAGNOSTICS fs object on its RAM volume or
# a device double, with host doubles (tests/fs_host.c, tests/fs_host_stubs.asm)
# for the kernel services it imports and its unit graphs on the real
# executor (runtime/exec.o on tests/host_exec.c worker threads).
FS_HOST_OBJS := tests/fs_boot_checks.o tests/fs_host_stubs.o lib/base/crc32c.o \
                lib/compression/zstd.o lib/compression/zstd_encode.o \
                lib/containers/s3fifo_cache.o runtime/exec.o lib/containers/dag.o \
                tests/host_cpu.o
FS_HOST_SRCS := tests/fs_host.c tests/fs_host.h tests/host_exec.c tests/host_exec.h tests/host_cpu.h

tests/fs_fuzz_test: tests/fs_fuzz_test.c $(FS_HOST_SRCS) $(FS_HOST_OBJS)
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

fs-fuzz-test: tests/fs_fuzz_test
	./tests/fs_fuzz_test > /dev/null

tests/fs_dict_test: tests/fs_dict_test.c $(FS_HOST_SRCS) $(FS_HOST_OBJS) \
                    lib/compression/zstd_dict.o
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

fs-dict-test: tests/fs_dict_test
	./tests/fs_dict_test > /dev/null

tests/fs_copy_count_test: tests/fs_copy_count_test.c $(FS_HOST_SRCS) $(FS_HOST_OBJS)
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

fs-copy-count-test: tests/fs_copy_count_test
	./tests/fs_copy_count_test

tests/fs_check_test: tests/fs_check_test.c $(FS_HOST_SRCS) $(FS_HOST_OBJS)
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

fs-check-test: tests/fs_check_test
	./tests/fs_check_test

# Readers on pinned root sets against a writer running writes, collection
# and snapshot deletion, on a device double that poisons freed blocks; and
# serial versus parallel unit graphs byte for byte.
tests/fs_concurrency_test: tests/fs_concurrency_test.c $(FS_HOST_SRCS) $(FS_HOST_OBJS)
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

fs-concurrency-test: tests/fs_concurrency_test
	./tests/fs_concurrency_test

# Provisioned guest disk: tools/disk_image runs fs_init's blank-media
# format of the fs host build on a host buffer and stores DISK_IMAGE_DOCS
# (<name>=<host-file>) as documents; disk-image-test mounts the result the
# way the guest does.  /bbb.webm is the 1080p30 AV1 + Opus fixture
# av1-realtime-probe plays.
DISK_IMAGE_MIB := 64
DISK_IMAGE_DOCS := /fixture.md=tests/notebook/fixture.md /bbb.webm=tests/media/bbb_1080p30_av1.webm \
                   /photo.jpg=tests/notebook/photo.jpg /photo.webp=tests/notebook/photo.webp \
                   /anim.gif=tests/notebook/anim.gif /tone.wav=tests/notebook/tone.wav \
                   /drawing.svg=tests/notebook/drawing.svg /bbb-credit.txt=assets/spec/video/SOURCE
DISK_IMAGE_FILES := $(foreach d,$(DISK_IMAGE_DOCS),$(lastword $(subst =, ,$(d))))

tools/disk_image: tools/disk_image.c $(FS_HOST_SRCS) $(FS_HOST_OBJS)
	$(CC) $(HOST_CFLAGS) -pthread -Itests -no-pie -o $@ $(filter-out %.h,$^)

tests/disk_image_test: tests/disk_image_test.c $(FS_HOST_SRCS) $(FS_HOST_OBJS)
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

disk-image-test: tools/disk_image tests/disk_image_test $(DISK_IMAGE_FILES)
	dir=$$(mktemp -d) && trap 'rm -rf "$$dir"' EXIT && \
	./tools/disk_image "$$dir/disk.img" $(DISK_IMAGE_MIB) $(DISK_IMAGE_DOCS) && \
	./tests/disk_image_test "$$dir/disk.img" $(DISK_IMAGE_MIB) $(DISK_IMAGE_DOCS)

tools/gen_gfx_tables: tools/gen_gfx_tables.c
	$(CC) $(HOST_CFLAGS) -o $@ $< -lm



tests/access_test: tests/access_test.o apps/access.o lib/base/str_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

access-test: tests/access_test
	./tests/access_test > /dev/null

tests/command_table_test: tests/command_table_test.o apps/command_table.o lib/base/str_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

command-table-test: tests/command_table_test
	./tests/command_table_test > /dev/null



COZETTE_RENDER_INPUTS := assets/cozette-full.inc runtime/cozette_lookup.inc
runtime/render.o tests/render_boot_checks.o: $(COZETTE_RENDER_INPUTS)





tests/lz4_test: tests/lz4_test.o lib/compression/lz4.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

lz4-test: tests/lz4_test
	./tests/lz4_test > /dev/null

tests/crc32c_test: tests/crc32c_test.o lib/base/crc32c.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

tests/crc32c_random_test: tests/crc32c_random_test.c lib/base/crc32c.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

crc-test: tests/crc32c_test tests/crc32c_random_test
	./tests/crc32c_test > /dev/null
	./tests/crc32c_random_test

# Work-stealing executor on host threads (runtime/exec.asm; fake WAIT and
# media doubles in the test), at 2, 4 and 8 workers.
tests/exec_test: tests/exec_test.c tests/host_exec.c tests/host_exec.h tests/host_cpu.h runtime/exec.o lib/containers/dag.o tests/host_cpu.o
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

exec-test: tests/exec_test
	./tests/exec_test 2
	./tests/exec_test 4
	./tests/exec_test 8

# Task graph validation (lib/containers/dag.asm) against a DFS reference.
tests/dag_test: tests/dag_test.c lib/containers/dag.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

dag-test: tests/dag_test
	./tests/dag_test

tests/heap_timer_test: tests/heap_timer_test.o lib/containers/heap_timer.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

heap-test: tests/heap_timer_test
	./tests/heap_timer_test > /dev/null

tests/zstd_test: tests/zstd_test.o lib/compression/zstd.o lib/compression/zstd_encode.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

zstd-test: tests/zstd_test
	./tests/zstd_test > /dev/null

tests/zstd_enc_test: tests/zstd_enc_test.o lib/compression/zstd.o lib/compression/zstd_encode.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

zstd-enc-test: tests/zstd_enc_test
	./tests/zstd_enc_test > /dev/null

tests/zstd_emit: tests/zstd_emit.o lib/compression/zstd.o lib/compression/zstd_encode.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

zstd-external: tests/zstd_emit
	bash -o pipefail -c './tests/zstd_emit | zstd -d > /dev/null'

tests/zstd_sequence_test: tests/zstd_sequence_test.c lib/compression/zstd.o assets/zstd_mixed_6003.zst
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ tests/zstd_sequence_test.c lib/compression/zstd.o

zstd-sequence-test: tests/zstd_sequence_test
	./tests/zstd_sequence_test > /dev/null

ZSTD_DICT_OBJS := lib/compression/zstd.o lib/compression/zstd_encode.o lib/compression/zstd_dict.o \
                  tests/zstd_dict_sizes.o

tests/zstd_dict_test: tests/zstd_dict_test.c tests/zstd_dict_corpus.h $(ZSTD_DICT_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ tests/zstd_dict_test.c $(ZSTD_DICT_OBJS)

zstd-dict-test: tests/zstd_dict_test
	./tests/zstd_dict_test > /dev/null

# Reference-zstd gate: the CLI decodes our dictionary frames with our
# dictionary, and our decoder decodes its frames (-3 and -19) made with a
# dictionary it trained on the same samples.  A missing CLI is a failure.
tests/zstd_dict_external_test: tests/zstd_dict_external_test.c tests/zstd_dict_corpus.h $(ZSTD_DICT_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ tests/zstd_dict_external_test.c $(ZSTD_DICT_OBJS)

zstd-dict-external-test: tests/zstd_dict_external_test
	@command -v zstd > /dev/null || { echo "zstd-dict-external-test: zstd CLI not found" >&2; exit 1; }
	@tmp=$$(mktemp -d) && trap 'rm -rf "$$tmp"' EXIT && \
	./tests/zstd_dict_external_test emit "$$tmp" > /dev/null && \
	for f in "$$tmp"/h_*.zst; do zstd -q -d -D "$$tmp/dict" -c "$$f" | cmp -s - "$${f%.zst}" || \
		{ echo "zstd-dict-external-test: reference decode of $$f failed" >&2; exit 1; }; done && \
	zstd -q --train "$$tmp"/s_* --maxdict=32768 -o "$$tmp/refdict" && \
	for f in "$$tmp"/h_[0-9][0-9][0-9]; do zstd -q -3 -D "$$tmp/refdict" -c "$$f" > "$$f.ref" && \
		zstd -q -19 -D "$$tmp/refdict" -c "$$f" > "$$f.r19" || exit 1; done && \
	./tests/zstd_dict_external_test verify "$$tmp" > /dev/null

tests/argon_test: tests/argon_test.o lib/crypto/asym.o lib/crypto/sha256.o lib/crypto/sha512.o lib/crypto/sha3.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

argon-test: tests/argon_test
	./tests/argon_test > /dev/null

tests/asym_curves_test: tests/asym_curves_test.c lib/crypto/asym.o lib/crypto/sha256.o lib/crypto/sha512.o lib/crypto/sha3.o
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ $^

asym-curves-test: tests/asym_curves_test
	./tests/asym_curves_test > /dev/null

tests/reed_solomon_test: tests/reed_solomon_test.o lib/coding/reed_solomon.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

tests/reed_solomon_kernels_test: tests/reed_solomon_kernels_test.c lib/coding/reed_solomon.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

rs-test: tests/reed_solomon_test tests/reed_solomon_kernels_test
	./tests/reed_solomon_test > /dev/null
	./tests/reed_solomon_kernels_test > /dev/null

tests/blake3_test: tests/blake3_test.o lib/crypto/blake3.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

tests/blake3_vectors_test: tests/blake3_vectors_test.c lib/crypto/blake3.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

tests/blake3_tree_test: tests/blake3_tree_test.c lib/crypto/blake3.o
	$(CC) $(HOST_CFLAGS) -no-pie -pthread -o $@ $^

blake3-test: tests/blake3_test tests/blake3_vectors_test tests/blake3_tree_test
	./tests/blake3_test > /dev/null
	./tests/blake3_vectors_test > /dev/null
	./tests/blake3_tree_test > /dev/null

tests/sha3_test: tests/sha3_test.c lib/crypto/sha3.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

sha3-test: tests/sha3_test
	./tests/sha3_test > /dev/null

tests/md5_test: tests/md5_test.c lib/crypto/md5.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

md5-test: tests/md5_test
	./tests/md5_test > /dev/null

tests/sha256_test: tests/sha256_test.c lib/crypto/sha256.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

sha256-test: tests/sha256_test
	./tests/sha256_test > /dev/null

tests/sha512_test: tests/sha512_test.c lib/crypto/sha512.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

sha512-test: tests/sha512_test
	./tests/sha512_test > /dev/null

tests/hmac_hkdf_test: tests/hmac_hkdf_test.c lib/crypto/hmac.o lib/crypto/sha256.o lib/crypto/sha512.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

hmac-hkdf-test: tests/hmac_hkdf_test
	./tests/hmac_hkdf_test > /dev/null

tests/hmac_drbg_test: tests/hmac_drbg_test.c lib/crypto/hmac_drbg.o lib/crypto/hmac.o lib/crypto/sha256.o lib/crypto/sha512.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

hmac-drbg-test: tests/hmac_drbg_test
	./tests/hmac_drbg_test > /dev/null

tests/chacha20poly1305_test: tests/chacha20poly1305_test.c lib/crypto/chacha20poly1305.o lib/crypto/constant_time.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

chacha20poly1305-test: tests/chacha20poly1305_test
	./tests/chacha20poly1305_test > /dev/null

tests/aes_gcm_test: tests/aes_gcm_test.c lib/crypto/aes_gcm.o lib/crypto/constant_time.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

aes-gcm-test: tests/aes_gcm_test
	./tests/aes_gcm_test > /dev/null

tests/aes_gcm_bench: tests/aes_gcm_bench.c lib/crypto/aes_gcm.o lib/crypto/constant_time.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

aes-gcm-bench: tests/aes_gcm_bench
	./tests/aes_gcm_bench

tests/siphash24_test: tests/siphash24_test.c lib/crypto/siphash.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

siphash24-test: tests/siphash24_test
	./tests/siphash24_test > /dev/null

tests/merkle32_test: tests/merkle32_test.c lib/crypto/merkle32.o lib/crypto/blake3.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

merkle-test: tests/merkle32_test
	./tests/merkle32_test > /dev/null

tests/bitset_slots_test: tests/bitset_slots_test.o lib/containers/bitset_slots.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

bitset-test: tests/bitset_slots_test
	./tests/bitset_slots_test > /dev/null

tests/ring_spsc_test: tests/ring_spsc_test.o lib/containers/ring.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

ring-spsc-test: tests/ring_spsc_test
	./tests/ring_spsc_test > /dev/null

tests/map_connection_test: tests/map_connection_test.c lib/containers/map_connection.o lib/crypto/siphash.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

map-test: tests/map_connection_test
	./tests/map_connection_test > /dev/null

tests/checksum_test: tests/checksum_test.o lib/base/checksum.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

checksum-test: tests/checksum_test
	./tests/checksum_test > /dev/null

tests/png_probe: tests/png_probe.o tests/codec_png_boot_checks.o lib/compression/gzip.o lib/compression/deflate.o lib/base/checksum.o lib/compression/huffman_codes.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

png-test: tests/png_probe
	./tests/png_probe > /dev/null

# JPEG decoder (lib/media/codec_jpeg.asm) byte-exact against libjpeg-turbo
# 3.x at all four scales with both IDCT kernels, plus the undefined-RFLAGS
# audit of the object.  Fixtures are encoded at test time by the host
# cjpeg/jpegtran from images the test renders; the CMYK/YCCK (Adobe)
# fixtures come from libjpeg's compression API.  Every decode also runs its
# task graphs in a random topological order and on 4 executor threads.
JPEG_LIBS = $(shell pkg-config --cflags --libs libjpeg)
tests/jpeg_test: tests/jpeg_test.c tests/graph_drive.h tests/host_exec.c tests/host_exec.h tests/host_cpu.h \
		lib/media/codec_jpeg.o runtime/exec.o lib/containers/dag.o tests/host_cpu.o
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^) $(JPEG_LIBS)

jpeg-test: tests/jpeg_test tools/flags_audit
	./tools/flags_audit lib/media/codec_jpeg.o
	@command -v cjpeg > /dev/null && command -v jpegtran > /dev/null || \
		{ echo "jpeg-test: cjpeg/jpegtran (libjpeg-turbo) not found" >&2; exit 1; }
	@tmp=$$(mktemp -d) && trap 'rm -rf "$$tmp"' EXIT && \
	./tests/jpeg_test emit "$$tmp" && ( cd "$$tmp" && \
	for s in grad noise text; do for q in 50 90 100; do for f in 1x1 2x1 2x2; do \
		cjpeg -quality $$q -sample $$f -outfile b_$${s}_q$${q}_$$f.jpg $$s.ppm || exit 1; done; done; done && \
	for s in tiny odd small; do for f in 1x1 2x1 2x2; do \
		cjpeg -quality 90 -sample $$f -outfile b_$${s}_q90_$$f.jpg $$s.ppm || exit 1; done; done && \
	for s in grad noise text; do for f in 1x1 2x1 2x2; do \
		jpegtran -progressive -outfile p_$${s}_q90_$$f.jpg b_$${s}_q90_$$f.jpg || exit 1; done; done && \
	jpegtran -progressive -outfile p_odd_q90_2x1.jpg b_odd_q90_2x1.jpg && \
	jpegtran -progressive -outfile p_tiny_q90_2x2.jpg b_tiny_q90_2x2.jpg && \
	jpegtran -progressive -restart 5B -outfile p_small_rst_2x2.jpg b_small_q90_2x2.jpg && \
	cjpeg -quality 75 -sample 2x2 -progressive -restart 2B -outfile p_noise_rst_2x2.jpg noise.ppm && \
	cjpeg -quality 75 -sample 2x2 -restart 1 -outfile r_text_rows_2x2.jpg text.ppm && \
	cjpeg -quality 75 -sample 2x1 -restart 3B -outfile r_noise_3b_2x1.jpg noise.ppm && \
	cjpeg -quality 75 -sample 1x1 -restart 1B -outfile r_grad_1b_1x1.jpg grad.ppm && \
	cjpeg -quality 50 -grayscale -outfile g_grad_q50.jpg grad.ppm && \
	cjpeg -quality 90 -grayscale -outfile g_text_q90.jpg text.ppm && \
	cjpeg -quality 90 -outfile g_gray_q90.jpg gray.pgm && \
	cjpeg -quality 80 -progressive -outfile g_gray_prog.jpg gray.pgm && \
	cjpeg -quality 80 -restart 2B -outfile g_gray_rst.jpg gray.pgm && \
	cjpeg -quality 90 -rgb -outfile o_noise_rgb.jpg noise.ppm && \
	cjpeg -quality 90 -sample 2x2 -optimize -outfile o_text_opt_2x2.jpg text.ppm && \
	cjpeg -quality 85 -sample 1x2 -outfile s_noise_1x2.jpg noise.ppm && \
	cjpeg -quality 85 -sample 4x1 -outfile s_text_4x1.jpg text.ppm && \
	cjpeg -quality 85 -sample 4x2 -outfile s_grad_4x2.jpg grad.ppm && \
	cjpeg -quality 85 -sample 2x2 -outfile m_mix_q85_2x2.jpg mix.ppm && \
	jpegtran -progressive -outfile m_mix_prog.jpg m_mix_q85_2x2.jpg && \
	cjpeg -quality 85 -sample 2x2 -restart 2B -outfile r_mix_2b_2x2.jpg mix.ppm && \
	jpegtran -progressive -restart 7B -outfile p_mix_rst.jpg m_mix_q85_2x2.jpg && \
	printf '0;\n1;\n2;\n' > seq_sep.txt && printf '0;\n1 2;\n' > seq_y_cbcr.txt && \
	jpegtran -scans seq_sep.txt -outfile q_seq_sep.jpg b_text_q90_2x2.jpg && \
	jpegtran -scans seq_y_cbcr.txt -outfile q_seq_y_cbcr.jpg b_noise_q90_2x1.jpg && \
	cjpeg -grayscale -sample 2x2 -outfile g_gray_s22.jpg gray.pgm && \
	cjpeg -quality 1 -sample 2x2 -outfile e_text_q1_2x2.jpg text.ppm 2> /dev/null && \
	cjpeg -quality 5 -outfile e_noise_q5.jpg noise.ppm 2> /dev/null && \
	cjpeg -arithmetic -outfile x_3_arith.jpg text.ppm && \
	cjpeg -precision 12 -outfile x_3_prec12.jpg text.ppm && \
	cjpeg -lossless 1 -outfile x_3_lossless.jpg text.ppm ) && \
	./tests/jpeg_test verify "$$tmp" 4 > /dev/null

# WebP decoder (lib/media/codec_webp.inc) byte-exact against libwebp 1.6
# (WebPDecodeRGBA / WebPAnimDecoder, default fancy upsampling).  Fixtures
# are encoded at test time through libwebp's encoder, mux and animation
# encoder APIs - the library behind cwebp/img2webp/webpmux, whose command
# line front ends are not installed on the host - plus hand-built
# many-group VP8L streams for the work-memory retry path.  Every file is
# also decoded with its frame graphs in a random topological order and on 4
# executor threads; all schedules must agree byte for byte.
WEBP_OBJS := lib/media/codec_webp.o lib/media/webp_vp8.o lib/media/webp_vp8l.o
WEBP_LIBS = $(shell pkg-config --cflags --libs libwebpmux libwebpdemux libwebp)
tests/webp_test: tests/webp_test.c tests/graph_drive.h tests/host_exec.c tests/host_exec.h tests/host_cpu.h \
		$(WEBP_OBJS) runtime/exec.o lib/containers/dag.o tests/host_cpu.o
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^) $(WEBP_LIBS) -lm

webp-test: tests/webp_test tools/flags_audit
	./tools/flags_audit $(WEBP_OBJS)
	@tmp=$$(mktemp -d) && trap 'rm -rf "$$tmp"' EXIT && \
	./tests/webp_test gen "$$tmp" > /dev/null && \
	./tests/webp_test check "$$tmp" 4 > /dev/null

tests/fenwick_test: tests/fenwick_test.o lib/containers/fenwick_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

fenwick-test: tests/fenwick_test
	./tests/fenwick_test > /dev/null

tests/lifecycle_test: tests/lifecycle_test.o runtime/lifecycle.o tests/host_cpu.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

lifecycle-test: tests/lifecycle_test
	./tests/lifecycle_test > /dev/null

tests/lifecycle_concurrent_test: tests/lifecycle_concurrent_test.c tests/host_cpu.h runtime/lifecycle.o tests/host_cpu.o
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

lifecycle-concurrent-test: tests/lifecycle_concurrent_test
	./tests/lifecycle_concurrent_test > /dev/null

tests/checked_test: tests/checked_test.o lib/base/checked.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

tests/trigram_index_u8_test: tests/trigram_index_u8_test.c lib/text/trigram_index_u8.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

trigram-index-u8-test: tests/trigram_index_u8_test
	./tests/trigram_index_u8_test > /dev/null

tests/utf8_test: tests/utf8_test.o lib/text/utf8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

utf8-test: tests/utf8_test
	./tests/utf8_test > /dev/null

tests/grapheme_test: tests/grapheme_test.o lib/text/unicode_grapheme.o lib/text/utf8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

grapheme-test: tests/grapheme_test
	./tests/grapheme_test > /dev/null


tests/composition_u32_test: tests/composition_u32_test.o lib/text/composition_u32.o  		apps/ime_cmds.o lib/text/utf8.o lib/text/unicode_grapheme.o  		lib/text/dict_fst.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

composition-u32-test: tests/composition_u32_test
	./tests/composition_u32_test > /dev/null

tests/word_test: tests/word_test.o lib/text/unicode_word.o  		lib/text/unicode_grapheme.o lib/text/utf8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

word-test: tests/word_test
	./tests/word_test > /dev/null

tests/normalization_test: tests/normalization_test.o lib/text/unicode_normalization.o lib/text/utf8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

unicode-normalization-test: tests/normalization_test
	./tests/normalization_test > /dev/null


tests/unicode_case_test: tests/unicode_case_test.o lib/text/unicode_case.o lib/text/utf8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

unicode-case-test: tests/unicode_case_test
	./tests/unicode_case_test > /dev/null


tests/unicode_bidi_test: tests/unicode_bidi_test.o lib/text/unicode_bidi.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

unicode-bidi-test: tests/unicode_bidi_test
	./tests/unicode_bidi_test > /dev/null


tests/unicode_sentence_test: tests/unicode_sentence_test.o lib/text/unicode_sentence.o lib/text/utf8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

unicode-sentence-test: tests/unicode_sentence_test
	./tests/unicode_sentence_test > /dev/null


tests/linebreak_test: tests/linebreak_test.o lib/text/unicode_linebreak.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

linebreak-test: tests/linebreak_test
	./tests/linebreak_test > /dev/null


tests/unicode_script_test: tests/unicode_script_test.o lib/text/unicode_script.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

unicode-script-test: tests/unicode_script_test
	./tests/unicode_script_test > /dev/null


tests/unicode_ident_test: tests/unicode_ident_test.o lib/text/unicode_ident.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

unicode-ident-test: tests/unicode_ident_test
	./tests/unicode_ident_test > /dev/null


tests/json_test: tests/json_test.o lib/language/json.o lib/coding/base64_hex.o lib/text/utf8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

json-test: tests/json_test
	./tests/json_test > /dev/null

tests/base64_hex_test: tests/base64_hex_test.o lib/coding/base64_hex.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

base64-hex-test: tests/base64_hex_test
	./tests/base64_hex_test > /dev/null

tests/rank_bits_test: tests/rank_bits_test.o lib/bits/rank_bits.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

rank-bits-test: tests/rank_bits_test
	./tests/rank_bits_test > /dev/null

tests/bits_u64_test: tests/bits_u64_test.o lib/bits/bits_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

bits-u64-test: tests/bits_u64_test
	./tests/bits_u64_test > /dev/null

tests/select_bits_test: tests/select_bits_test.o lib/bits/select_bits.o lib/bits/rank_bits.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

select-bits-test: tests/select_bits_test
	./tests/select_bits_test > /dev/null

tests/streamvbyte_u32_test: tests/streamvbyte_u32_test.o lib/sequence/streamvbyte_u32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

streamvbyte-test: tests/streamvbyte_u32_test
	./tests/streamvbyte_u32_test > /dev/null

tests/elias_fano_test: tests/elias_fano_test.o lib/index/elias_fano_u64.o lib/bits/rank_bits.o lib/bits/select_bits.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

elias-fano-test: tests/elias_fano_test
	./tests/elias_fano_test > /dev/null

tests/gzip_test: tests/gzip_test.o lib/compression/gzip.o lib/compression/deflate.o lib/base/checksum.o lib/compression/huffman_codes.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

gzip-test: tests/gzip_test
	./tests/gzip_test > /dev/null

tests/http_test: tests/http_test.o lib/web/http.o lib/coding/base64_hex.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

http-test: tests/http_test
	./tests/http_test > /dev/null

tests/content_coding_test: tests/content_coding_test.c lib/web/content_coding.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

content-coding-test: tests/content_coding_test
	./tests/content_coding_test > /dev/null

tests/bloom_test: tests/bloom_test.o lib/containers/bloom.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

bloom-test: tests/bloom_test
	./tests/bloom_test > /dev/null

tests/art_u64_test: tests/art_u64_test.c lib/containers/art_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

art-u64-test: tests/art_u64_test
	./tests/art_u64_test > /dev/null

tests/catalog_store_test: tests/catalog_store_test.c lib/catalog/catalog.o \
                           apps/catalog_cmds.o lib/containers/art_u64.o \
                           lib/base/crc32c.o
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $^

catalog-test: tests/catalog_store_test
	./tests/catalog_store_test > /dev/null

tests/strmap_u64_test: tests/strmap_u64_test.c lib/containers/strmap_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

strmap-u64-test: tests/strmap_u64_test
	./tests/strmap_u64_test > /dev/null

tests/filter_fuse_test: tests/filter_fuse_test.o lib/containers/filter_fuse8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

filter-fuse-test: tests/filter_fuse_test
	./tests/filter_fuse_test > /dev/null

tests/filter_fuse16_test: tests/filter_fuse16_test.c lib/containers/filter_fuse16.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

filter-fuse16-test: tests/filter_fuse16_test
	./tests/filter_fuse16_test > /dev/null

tests/filter_fuse_bench: tests/filter_fuse_bench.o lib/containers/filter_fuse8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

filter-fuse-bench: tests/filter_fuse_bench
	./tests/filter_fuse_bench

HTTP_BODY_TEST_OBJS := lib/web/http_body.o lib/web/http.o lib/coding/base64_hex.o lib/compression/gzip.o lib/compression/deflate.o lib/base/checksum.o lib/compression/huffman_codes.o lib/compression/brotli_decode.o lib/compression/brotli_dictionary_data.o lib/compression/brotli_dictionary.o lib/compression/brotli_transform.o lib/compression/brotli_prefix.o lib/compression/brotli_block.o lib/compression/brotli_command.o lib/compression/brotli_distance.o lib/compression/brotli_context.o lib/compression/brotli_context_map.o lib/base/bitstream_u8.o lib/compression/brotli_encode.o lib/compression/brotli_store_encode.o
tests/http_body_test: tests/http_body_test.c $(HTTP_BODY_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ tests/http_body_test.c $(HTTP_BODY_TEST_OBJS)

http-body-test: tests/http_body_test
	./tests/http_body_test > /dev/null

tests/deflate_test: tests/deflate_test.o lib/compression/deflate.o lib/base/checksum.o lib/compression/huffman_codes.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

deflate-test: tests/deflate_test
	./tests/deflate_test > /dev/null

tests/deflate_dynamic_test: tests/deflate_dynamic_test.o lib/compression/deflate.o lib/compression/huffman_codes.o lib/base/checksum.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

deflate-dynamic-test: tests/deflate_dynamic_test
	./tests/deflate_dynamic_test > /dev/null

# DEFLATE decoder against zlib: zlib-made streams over every decode path,
# span splits, truncations and corrupted streams with zlib's verdict.
ZLIB_LIBS = $(shell pkg-config --cflags --libs zlib)
tests/inflate_test: tests/inflate_test.c lib/compression/deflate.o lib/compression/huffman_codes.o
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ $^ $(ZLIB_LIBS)

inflate-test: tests/inflate_test
	./tests/inflate_test > /dev/null

# Parallel PNG encode/decode with the segment index and chunked gzip, against
# libpng and zlib, every parts schedule (tests/parts_harness.h).
PNG_PAR_LIBS = $(shell pkg-config --cflags --libs libpng zlib)
PNG_PAR_OBJS = lib/media/codec_png.o lib/compression/gzip.o lib/compression/deflate.o \
	lib/compression/huffman_codes.o lib/base/checksum.o
# The checksum objects export zlib's names (adler32, crc32_combine,
# adler32_combine) with other conventions; the linked-together library is
# renamed to cs_* so libpng/zlib keep their own.
tests/png_parallel_lib: $(PNG_PAR_OBJS)
	$(LD) -r -o $@ $^
	objcopy --redefine-sym adler32=cs_adler32 --redefine-sym adler32_combine=cs_adler32_combine \
		--redefine-sym crc32_combine=cs_crc32_combine $@

tests/png_parallel_test: tests/png_parallel_test.c tests/parts_harness.h tests/png_parallel_lib
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -pthread -o $@ tests/png_parallel_test.c tests/png_parallel_lib $(PNG_PAR_LIBS)

png-parallel-test: tests/png_parallel_test
	./tests/png_parallel_test > /dev/null

tests/http_request_test: tests/http_request_test.o lib/web/http_request.o lib/web/http.o lib/coding/base64_hex.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

http-request-test: tests/http_request_test
	./tests/http_request_test > /dev/null

tests/welford_test: tests/welford_test.o lib/statistics/welford.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

welford-test: tests/welford_test
	./tests/welford_test > /dev/null

tests/count_min_test: tests/count_min_test.o lib/statistics/count_min.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

count-min-test: tests/count_min_test
	./tests/count_min_test > /dev/null

tests/url_test: tests/url_test.o lib/web/url.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

url-test: tests/url_test
	./tests/url_test > /dev/null

tests/sort_u64_test: tests/sort_u64_test.o lib/sequence/sort_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

sort-u64-test: tests/sort_u64_test
	./tests/sort_u64_test > /dev/null

.PHONY: boot-memory-ranges-test
tests/boot_memory_ranges_test: tests/boot_memory_ranges_test.c platform/memory_ranges.o lib/sequence/sort_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

boot-memory-ranges-test: tests/boot_memory_ranges_test
	./tests/boot_memory_ranges_test

tests/sort_ips4o_u64_test: tests/sort_ips4o_u64_test.c lib/sequence/sort_ips4o_u64.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

sort-ips4o-u64-test: tests/sort_ips4o_u64_test
	./tests/sort_ips4o_u64_test > /dev/null

tests/column_scan_u32_test: tests/column_scan_u32_test.c lib/sequence/column_scan_u32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

column-scan-u32-test: tests/column_scan_u32_test
	./tests/column_scan_u32_test > /dev/null

tests/merge_runs_u64_test: tests/merge_runs_u64_test.c lib/sequence/merge_runs_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

merge-runs-u64-test: tests/merge_runs_u64_test
	./tests/merge_runs_u64_test > /dev/null

tests/merge_join_u64_test: tests/merge_join_u64_test.c lib/sequence/merge_join_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

merge-join-u64-test: tests/merge_join_u64_test
	./tests/merge_join_u64_test > /dev/null

tests/hash_aggregate_u64_test: tests/hash_aggregate_u64_test.c lib/sequence/hash_aggregate_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

hash-aggregate-u64-test: tests/hash_aggregate_u64_test
	./tests/hash_aggregate_u64_test > /dev/null

tests/hash_join_u64_test: tests/hash_join_u64_test.c lib/sequence/hash_join_u64.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

hash-join-u64-test: tests/hash_join_u64_test
	./tests/hash_join_u64_test > /dev/null

tests/partitioned_aggregate_u64_test: tests/partitioned_aggregate_u64_test.c lib/sequence/partitioned_aggregate_u64.o lib/sequence/hash_aggregate_u64.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

partitioned-aggregate-u64-test: tests/partitioned_aggregate_u64_test
	./tests/partitioned_aggregate_u64_test > /dev/null

tests/sequence_bench: tests/sequence_bench.c lib/sequence/merge_join_u64.o lib/sequence/hash_aggregate_u64.o lib/sequence/hash_join_u64.o lib/sequence/partitioned_aggregate_u64.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

sequence-bench: tests/sequence_bench
	./tests/sequence_bench

tests/hll_test: tests/hll_test.o lib/statistics/hll.o lib/numeric/f64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

hll-test: tests/hll_test
	./tests/hll_test > /dev/null

tests/alias_test: tests/alias_test.o lib/statistics/alias_u64.o lib/base/random_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

alias-test: tests/alias_test
	./tests/alias_test > /dev/null

tests/f64_test: tests/f64_test.o lib/numeric/f64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

f64-test: tests/f64_test
	./tests/f64_test > /dev/null

tests/f64_sin_cos_test: tests/f64_sin_cos_test.c lib/numeric/f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

f64-sin-cos-test: tests/f64_sin_cos_test
	./tests/f64_sin_cos_test > /dev/null

tests/f64_atan_test: tests/f64_atan_test.c lib/numeric/f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

f64-atan-test: tests/f64_atan_test
	./tests/f64_atan_test > /dev/null

tests/decimal_f64_test: tests/decimal_f64_test.c lib/numeric/decimal_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

decimal-f64-test: tests/decimal_f64_test
	./tests/decimal_f64_test > /dev/null

tests/brent_root_f64_test: tests/brent_root_f64_test.c lib/numeric/brent_root_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

brent-root-f64-test: tests/brent_root_f64_test
	./tests/brent_root_f64_test > /dev/null

tests/reservoir_test: tests/reservoir_test.o lib/statistics/reservoir_u64.o lib/base/random_u64.o lib/numeric/f64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

reservoir-test: tests/reservoir_test
	./tests/reservoir_test > /dev/null

tests/heavy_hitters_test: tests/heavy_hitters_test.c lib/statistics/heavy_hitters_u64.o lib/containers/map_connection.o lib/crypto/siphash.o lib/sequence/select_u64.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

heavy-hitters-test: tests/heavy_hitters_test
	./tests/heavy_hitters_test > /dev/null

tests/dds_test: tests/dds_test.o lib/statistics/dds_u64.o lib/numeric/f64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

dds-test: tests/dds_test
	./tests/dds_test > /dev/null

tests/dds_i64_test: tests/dds_i64_test.o lib/statistics/dds_i64.o lib/statistics/dds_u64.o lib/numeric/f64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

dds-i64-test: tests/dds_i64_test
	./tests/dds_i64_test > /dev/null

tests/wavelet_test: tests/wavelet_test.o lib/index/wavelet_u32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

wavelet-test: tests/wavelet_test
	./tests/wavelet_test > /dev/null

tests/rmq_test: tests/rmq_test.o lib/index/rmq_u32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

rmq-test: tests/rmq_test
	./tests/rmq_test > /dev/null

tests/suffix_array_test: tests/suffix_array_test.c lib/text/suffix_array_u8.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

suffix-array-test: tests/suffix_array_test
	./tests/suffix_array_test > /dev/null

tests/roaring_test: tests/roaring_test.o lib/containers/roaring_u32.o lib/containers/roaring_select_u32.o lib/containers/roaring_rank_u32.o lib/sequence/sort_ips4o_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

roaring-test: tests/roaring_test
	./tests/roaring_test > /dev/null

tests/polygon_test: tests/polygon_test.o lib/geometry/polygon_i32.o lib/geometry/orient_i32.o lib/base/checked.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

polygon-test: tests/polygon_test
	./tests/polygon_test > /dev/null

tests/jacobi_test: tests/jacobi_test.o lib/numeric/jacobi_eigen_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

jacobi-test: tests/jacobi_test
	./tests/jacobi_test > /dev/null

tests/jacobi_eigen_f64_test: tests/jacobi_eigen_f64_test.c lib/numeric/jacobi_eigen_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

jacobi-eigen-f64-test: tests/jacobi_eigen_f64_test
	./tests/jacobi_eigen_f64_test > /dev/null

tests/schur_f64_test: tests/schur_f64_test.c lib/numeric/schur_f64.o lib/numeric/jacobi_eigen_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

schur-f64-test: tests/schur_f64_test
	./tests/schur_f64_test > /dev/null

tests/matmul_f64_test: tests/matmul_f64_test.c lib/numeric/matmul_f64.o lib/numeric/gemv_f64.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^) -lm

matmul-f64-test: tests/matmul_f64_test
	./tests/matmul_f64_test > /dev/null

tests/packed_gemm_f64_test: tests/packed_gemm_f64_test.c lib/numeric/packed_gemm_f64.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -ffp-contract=off -pthread -no-pie -o $@ $(filter-out %.h,$^) -lm

packed-gemm-f64-test: tests/packed_gemm_f64_test
	./tests/packed_gemm_f64_test > /dev/null

tests/strassen_f64_test: tests/strassen_f64_test.c lib/numeric/strassen_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

strassen-f64-test: tests/strassen_f64_test
	./tests/strassen_f64_test > /dev/null

tests/winograd_f64_test: tests/winograd_f64_test.c lib/numeric/winograd_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

winograd-f64-test: tests/winograd_f64_test
	./tests/winograd_f64_test > /dev/null

tests/svd_jacobi_f64_test: tests/svd_jacobi_f64_test.c lib/numeric/svd_jacobi_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

svd-jacobi-f64-test: tests/svd_jacobi_f64_test
	./tests/svd_jacobi_f64_test > /dev/null

tests/lu_f64_test: tests/lu_f64_test.c lib/numeric/lu_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

lu-f64-test: tests/lu_f64_test
	./tests/lu_f64_test > /dev/null

tests/solve_adjoint_f64_test: tests/solve_adjoint_f64_test.c lib/numeric/solve_adjoint_f64.o lib/numeric/lu_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

solve-adjoint-f64-test: tests/solve_adjoint_f64_test
	./tests/solve_adjoint_f64_test > /dev/null

tests/cholesky_f64_test: tests/cholesky_f64_test.c lib/numeric/cholesky_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

cholesky-f64-test: tests/cholesky_f64_test
	./tests/cholesky_f64_test > /dev/null

tests/banded_cholesky_f64_test: tests/banded_cholesky_f64_test.c lib/numeric/banded_cholesky_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

banded-cholesky-f64-test: tests/banded_cholesky_f64_test
	./tests/banded_cholesky_f64_test > /dev/null

tests/ldlt_f64_test: tests/ldlt_f64_test.c lib/numeric/ldlt_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

ldlt-f64-test: tests/ldlt_f64_test
	./tests/ldlt_f64_test > /dev/null

tests/sym_func_f64_test: tests/sym_func_f64_test.c lib/numeric/sym_func_f64.o lib/numeric/jacobi_eigen_f64.o lib/numeric/f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

sym-func-f64-test: tests/sym_func_f64_test
	./tests/sym_func_f64_test > /dev/null

tests/expm_f64_test: tests/expm_f64_test.c lib/numeric/expm_f64.o lib/numeric/matmul_f64.o lib/numeric/lu_f64.o lib/numeric/sym_func_f64.o lib/numeric/jacobi_eigen_f64.o lib/numeric/f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

expm-f64-test: tests/expm_f64_test
	./tests/expm_f64_test > /dev/null

tests/trace_f64_test: tests/trace_f64_test.c lib/numeric/trace_f64.o lib/base/random_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

trace-f64-test: tests/trace_f64_test
	./tests/trace_f64_test > /dev/null

tests/attention_f32_test: tests/attention_f32_test.c lib/numeric/attention_f32.o lib/numeric/f64.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^) -lm

attention-f32-test: tests/attention_f32_test
	./tests/attention_f32_test > /dev/null

tests/qr_householder_f64_test: tests/qr_householder_f64_test.c lib/numeric/qr_householder_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

qr-householder-f64-test: tests/qr_householder_f64_test
	./tests/qr_householder_f64_test > /dev/null

tests/qr_rrqr_f64_test: tests/qr_rrqr_f64_test.c lib/numeric/qr_rrqr_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

qr-rrqr-f64-test: tests/qr_rrqr_f64_test
	./tests/qr_rrqr_f64_test > /dev/null

tests/cqrrt_f64_test: tests/cqrrt_f64_test.c lib/numeric/cqrrt_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

cqrrt-f64-test: tests/cqrrt_f64_test
	./tests/cqrrt_f64_test > /dev/null

tests/mrcqr_f64_test: tests/mrcqr_f64_test.c lib/numeric/mrcqr_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

mrcqr-f64-test: tests/mrcqr_f64_test
	./tests/mrcqr_f64_test > /dev/null

tests/aasen_f64_test: tests/aasen_f64_test.c lib/numeric/aasen_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

aasen-f64-test: tests/aasen_f64_test
	./tests/aasen_f64_test > /dev/null

tests/qrp_f64_test: tests/qrp_f64_test.c lib/numeric/qr_householder_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

qrp-f64-test: tests/qrp_f64_test
	./tests/qrp_f64_test > /dev/null

tests/tsqr_f64_test: tests/tsqr_f64_test.c lib/numeric/tsqr_f64.o lib/numeric/qr_householder_f64.o tests/tsqr_f64_test.h tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^) -lm

tsqr-f64-test: tests/tsqr_f64_test
	./tests/tsqr_f64_test > /dev/null

tests/tsqr_ls_f64_test: tests/tsqr_ls_f64_test.c lib/numeric/tsqr_f64.o lib/numeric/qr_householder_f64.o tests/tsqr_f64_test.h tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^) -lm

tsqr-ls-f64-test: tests/tsqr_ls_f64_test
	./tests/tsqr_ls_f64_test > /dev/null

tests/tridiag_chol_f64_test: tests/tridiag_chol_f64_test.c lib/numeric/tridiag_chol_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

tridiag-chol-f64-test: tests/tridiag_chol_f64_test
	./tests/tridiag_chol_f64_test > /dev/null

tests/pca_test: tests/pca_test.o lib/numeric/pca_f32.o lib/numeric/jacobi_eigen_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

pca-test: tests/pca_test
	./tests/pca_test > /dev/null

tests/adam_test: tests/adam_test.o lib/numeric/adam_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

adam-test: tests/adam_test
	./tests/adam_test > /dev/null

tests/fista_f32_test: tests/fista_f32_test.c lib/numeric/fista_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

fista-f32-test: tests/fista_f32_test
	./tests/fista_f32_test > /dev/null

tests/lbfgs_f32_test: tests/lbfgs_f32_test.c lib/numeric/lbfgs_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

lbfgs-f32-test: tests/lbfgs_f32_test
	./tests/lbfgs_f32_test > /dev/null

tests/chol_qr2_f32_test: tests/chol_qr2_f32_test.c lib/numeric/chol_qr2_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

chol-qr2-f32-test: tests/chol_qr2_f32_test
	./tests/chol_qr2_f32_test > /dev/null

tests/lm_f32_test: tests/lm_f32_test.c lib/numeric/lm_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

lm-f32-test: tests/lm_f32_test
	./tests/lm_f32_test > /dev/null

tests/newton_steihaug_f32_test: tests/newton_steihaug_f32_test.c lib/numeric/newton_steihaug_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

newton-steihaug-f32-test: tests/newton_steihaug_f32_test
	./tests/newton_steihaug_f32_test > /dev/null

tests/sqrtm_f64_test: tests/sqrtm_f64_test.c lib/numeric/sqrtm_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

sqrtm-f64-test: tests/sqrtm_f64_test
	./tests/sqrtm_f64_test > /dev/null

tests/pgm_test: tests/pgm_test.o lib/index/pgm_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

pgm-test: tests/pgm_test
	./tests/pgm_test > /dev/null

tests/pgm_u64_model_test: tests/pgm_u64_model_test.c lib/index/pgm_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

pgm-u64-model-test: tests/pgm_u64_model_test
	./tests/pgm_u64_model_test > /dev/null

tests/hnsw_test: tests/hnsw_test.c lib/index/hnsw_f32.o lib/numeric/vector_f32.o tests/hnsw_data.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^) -lm

hnsw-test: tests/hnsw_test
	./tests/hnsw_test > /dev/null

tests/rabitq_f32_test: tests/rabitq_f32_test.c lib/index/rabitq_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

rabitq-f32-test: tests/rabitq_f32_test
	./tests/rabitq_f32_test > /dev/null

tests/vamana_f32_test: tests/vamana_f32_test.c lib/index/vamana_f32.o lib/sequence/sort_ips4o_u64.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^) -lm

vamana-f32-test: tests/vamana_f32_test
	./tests/vamana_f32_test > /dev/null

tests/vamana_paged_test: tests/vamana_paged_test.c lib/index/vamana_f32.o lib/sequence/sort_ips4o_u64.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^) -lm

vamana-paged-test: tests/vamana_paged_test
	./tests/vamana_paged_test > /dev/null

tests/autodiff_f32_test: tests/autodiff_f32_test.c lib/numeric/autodiff_f32.o lib/numeric/f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

autodiff-f32-test: tests/autodiff_f32_test
	./tests/autodiff_f32_test > /dev/null

tests/revolve_u32_test: tests/revolve_u32_test.c lib/numeric/revolve_u32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

revolve-u32-test: tests/revolve_u32_test
	./tests/revolve_u32_test > /dev/null

tests/tensor_contract_f32_test: tests/tensor_contract_f32_test.c lib/numeric/tensor_contract_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

tensor-contract-f32-test: tests/tensor_contract_f32_test
	./tests/tensor_contract_f32_test > /dev/null

tests/modular_u64_test: tests/modular_u64_test.c lib/numeric/modular_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

modular-u64-test: tests/modular_u64_test
	./tests/modular_u64_test > /dev/null

tests/mod_matrix_test: tests/mod_matrix_test.c lib/numeric/mod_matrix.o lib/numeric/modular_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ tests/mod_matrix_test.c lib/numeric/mod_matrix.o lib/numeric/modular_u64.o

mod-matrix-test: tests/mod_matrix_test
	./tests/mod_matrix_test > /dev/null

tests/gf2_matrix_test: tests/gf2_matrix_test.c lib/numeric/gf2_matrix.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ tests/gf2_matrix_test.c lib/numeric/gf2_matrix.o

gf2-matrix-test: tests/gf2_matrix_test
	./tests/gf2_matrix_test > /dev/null

tests/codec_audio_roundtrip_test: tests/codec_audio_roundtrip_test.c tests/codec_audio_boot_checks.o lib/crypto/md5.o \
		$(OPUS_OBJS) lib/numeric/f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

codec-audio-roundtrip-test: tests/codec_audio_roundtrip_test
	./tests/codec_audio_roundtrip_test > /dev/null

tests/media_cmds_test: tests/media_cmds_test.o tests/media_cmds_boot_checks.o \
		lib/media/codec_audio.o lib/crypto/md5.o $(OPUS_OBJS) $(AV1_DEC_OBJS) $(AV1_ENC_OBJS) \
		apps/media_av2.o $(filter-out lib/media/av1_cdef.o lib/media/av_common.o,$(AV2_DEC_OBJS)) $(AV2_ENC_OBJS) \
		lib/media/yuv_planes.o lib/media/sniff.o tests/host_tlsf.o \
		lib/media/codec_png.o lib/compression/gzip.o lib/compression/deflate.o \
		lib/base/checksum.o lib/compression/huffman_codes.o \
		lib/numeric/stft_f32.o lib/numeric/fft_f32.o \
		lib/numeric/spectral_summary_f32.o lib/numeric/f64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

media-cmds-test: tests/media_cmds_test
	./tests/media_cmds_test > /dev/null

tests/ivf_pq_test: tests/ivf_pq_test.c tests/hnsw_data.o lib/index/ivf_pq_f32.o lib/containers/heap_u64.o lib/numeric/vector_f32.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^) -lm

ivf-pq-test: tests/ivf_pq_test
	./tests/ivf_pq_test > /dev/null

tests/svd_test: tests/svd_test.o lib/numeric/svd_f32.o lib/numeric/jacobi_eigen_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

svd-test: tests/svd_test
	./tests/svd_test > /dev/null

tests/dinic_test: tests/dinic_test.o lib/graph/dinic_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

dinic-test: tests/dinic_test
	./tests/dinic_test > /dev/null

tests/push_relabel_u64_test: tests/push_relabel_u64_test.c lib/graph/push_relabel_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

push-relabel-u64-test: tests/push_relabel_u64_test
	./tests/push_relabel_u64_test > /dev/null

tests/sat_test: tests/sat_test.o lib/optimization/sat_cnf.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

sat-test: tests/sat_test
	./tests/sat_test > /dev/null

tests/sat_cnf_test: tests/sat_cnf_test.c lib/optimization/sat_cnf.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

sat-cnf-test: tests/sat_cnf_test
	./tests/sat_cnf_test > /dev/null

tests/egraph_test: tests/egraph_test.o lib/optimization/egraph.o  		lib/containers/union_find_u32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

egraph-test: tests/egraph_test
	./tests/egraph_test > /dev/null

tests/hungarian_test: tests/hungarian_test.o lib/graph/hungarian_i64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

hungarian-test: tests/hungarian_test
	./tests/hungarian_test > /dev/null

tests/fm_test: tests/fm_test.o lib/text/fm_index_u8.o lib/text/suffix_array_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

fm-test: tests/fm_test
	./tests/fm_test > /dev/null

tests/dict_fst_test: tests/dict_fst_test.o lib/text/dict_fst.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

dict-fst-test: tests/dict_fst_test
	./tests/dict_fst_test > /dev/null

tests/floyd_test: tests/floyd_test.o lib/graph/floyd_warshall_i64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

floyd-test: tests/floyd_test
	./tests/floyd_test > /dev/null

tests/net_id_test: tests/net_id_test.o lib/net/net_id.o lib/crypto/siphash.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

tests/dsp_audio_test: tests/dsp_audio_test.c lib/media/dsp_audio.o lib/numeric/f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

dsp-audio-test: tests/dsp_audio_test
	./tests/dsp_audio_test > /dev/null

tests/audio_engine_test: tests/audio_engine_test.c runtime/audio.o lib/media/dsp_audio.o lib/numeric/f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

audio-engine-test: tests/audio_engine_test
	./tests/audio_engine_test > /dev/null

tests/sched_test: tests/sched_test.c runtime/sched.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

sched-test: tests/sched_test
	./tests/sched_test

net-id-test: tests/net_id_test
	./tests/net_id_test > /dev/null

tests/inet_csum_test: tests/inet_csum_test.c lib/net/inet_csum.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

inet-csum-test: tests/inet_csum_test
	./tests/inet_csum_test > /dev/null

tests/seq_gaps_test: tests/seq_gaps_test.c lib/net/seq_gaps.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

tests/reassembly_test: tests/reassembly_test.c lib/net/reassembly.o
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ tests/reassembly_test.c lib/net/reassembly.o

reassembly-test: tests/reassembly_test
	./tests/reassembly_test > /dev/null

seq-gaps-test: tests/seq_gaps_test
	./tests/seq_gaps_test > /dev/null

# Transmit offsets, TCP states and resolver constants for the DNS host test.
tests/dns_offsets.gen.h: tests/dns_offsets.asm runtime/net/net.inc runtime/net/tcp.inc runtime/net/dns.inc \
		drivers/net.inc drivers/virtio.inc runtime/wait.inc
	$(FASM) $< $@

tests/dns_test: tests/dns_test.c tests/dns_offsets.gen.h runtime/net/dns.o lib/net/inet_csum.o
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ tests/dns_test.c runtime/net/dns.o lib/net/inet_csum.o

dns-test: tests/dns_test
	./tests/dns_test > /dev/null


tests/utf16_test: tests/utf16_test.o lib/text/utf16.o lib/text/utf8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

utf16-test: tests/utf16_test
	./tests/utf16_test > /dev/null

tests/resample_test: tests/resample_test.o lib/numeric/resample_linear_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

resample-test: tests/resample_test
	./tests/resample_test > /dev/null

tests/levenshtein_test: tests/levenshtein_test.o lib/text/levenshtein_u8.o lib/text/banded_edit_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

levenshtein-test: tests/levenshtein_test
	./tests/levenshtein_test > /dev/null

tests/banded_edit_u8_test: tests/banded_edit_u8_test.c lib/text/banded_edit_u8.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

banded-edit-u8-test: tests/banded_edit_u8_test
	./tests/banded_edit_u8_test > /dev/null

tests/wfa_i32_test: tests/wfa_i32_test.c lib/text/wfa_i32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

wfa-i32-test: tests/wfa_i32_test
	./tests/wfa_i32_test > /dev/null

tests/bounded_edit_test: tests/bounded_edit_test.o lib/text/bounded_edit_u8.o lib/text/levenshtein_u8.o lib/text/banded_edit_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

bounded-edit-test: tests/bounded_edit_test
	./tests/bounded_edit_test > /dev/null

tests/bounded_edit_bench: tests/bounded_edit_bench.o lib/text/bounded_edit_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

bounded-edit-bench: tests/bounded_edit_bench
	./tests/bounded_edit_bench

tests/huffman_test: tests/huffman_test.o lib/compression/huffman_codes.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

huffman-test: tests/huffman_test
	./tests/huffman_test > /dev/null

tests/rans_u8_test: tests/rans_u8_test.c lib/compression/rans_u8.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

rans-u8-test: tests/rans_u8_test
	./tests/rans_u8_test > /dev/null

tests/huffman_lengths_test: tests/huffman_lengths_test.o lib/compression/huffman_codes.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

huffman-lengths-test: tests/huffman_lengths_test
	./tests/huffman_lengths_test > /dev/null

tests/cdc_test: tests/cdc_test.o lib/compression/cdc_u8.o lib/base/random_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

cdc-test: tests/cdc_test
	./tests/cdc_test > /dev/null


tests/incremental_backup_test: tests/incremental_backup_test.o lib/backup/incremental.o  		lib/compression/cdc_u8.o lib/base/random_u64.o lib/crypto/sha256.o  		lib/crypto/merkle32.o lib/crypto/blake3.o lib/base/crc32c.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

tests/incremental_backup_app_test: tests/incremental_backup_app_test.c apps/backup_cmds.o lib/base/str_u8.o  		lib/backup/incremental.o lib/compression/cdc_u8.o lib/base/random_u64.o  		lib/crypto/sha256.o lib/crypto/merkle32.o lib/crypto/blake3.o lib/base/crc32c.o  		runtime/parts.o tests/host_exec_model.c tests/host_exec.h
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $(filter-out %.h,$^)

incremental-backup-test: tests/incremental_backup_test tests/incremental_backup_app_test
	./tests/incremental_backup_test
	./tests/incremental_backup_app_test

tests/random_u64_test: tests/random_u64_test.o lib/base/random_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

random-u64-test: tests/random_u64_test
	./tests/random_u64_test > /dev/null

tests/csr_f32_test: tests/csr_f32_test.c lib/numeric/csr_f32.o lib/numeric/repro_reduce_f64.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^) -lm

csr-f32-test: tests/csr_f32_test
	./tests/csr_f32_test > /dev/null

tests/sparse_f32_test: tests/sparse_f32_test.c lib/numeric/sparse_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ tests/sparse_f32_test.c lib/numeric/sparse_f32.o

sparse-f32-test: tests/sparse_f32_test
	./tests/sparse_f32_test > /dev/null

tests/edt1d_test: tests/edt1d_test.o lib/numeric/edt1d_sq_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

edt1d-test: tests/edt1d_test
	./tests/edt1d_test > /dev/null

tests/edt2d_test: tests/edt2d_test.o lib/numeric/edt2d_sq_f32.o lib/numeric/edt1d_sq_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

edt2d-test: tests/edt2d_test
	./tests/edt2d_test > /dev/null

tests/resample_poly_test: tests/resample_poly_test.o lib/numeric/resample_poly_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

resample-poly-test: tests/resample_poly_test
	./tests/resample_poly_test > /dev/null

tests/sliding_extreme_test: tests/sliding_extreme_test.o lib/numeric/sliding_extreme_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

sliding-extreme-test: tests/sliding_extreme_test
	./tests/sliding_extreme_test > /dev/null

tests/cg_csr_test: tests/cg_csr_test.o lib/numeric/cg_csr_f32.o lib/numeric/csr_f32.o lib/numeric/repro_reduce_f64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

cg-csr-test: tests/cg_csr_test
	./tests/cg_csr_test > /dev/null

tests/bicgstab_test: tests/bicgstab_test.o lib/numeric/bicgstab_csr_f32.o lib/numeric/csr_f32.o lib/numeric/repro_reduce_f64.o lib/numeric/vector_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

bicgstab-test: tests/bicgstab_test
	./tests/bicgstab_test > /dev/null

tests/gmres_test: tests/gmres_test.o lib/numeric/gmres_csr_f32.o lib/numeric/csr_f32.o lib/numeric/repro_reduce_f64.o lib/numeric/vector_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

gmres-test: tests/gmres_test
	./tests/gmres_test > /dev/null

tests/gmres_ir5_f64_test: tests/gmres_ir5_f64_test.c lib/numeric/gmres_ir5_f64.o lib/numeric/lu_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

gmres-ir5-f64-test: tests/gmres_ir5_f64_test
	./tests/gmres_ir5_f64_test > /dev/null

tests/lsqr_test: tests/lsqr_test.o lib/numeric/lsqr_csr_f32.o lib/numeric/csr_f32.o lib/numeric/repro_reduce_f64.o lib/numeric/vector_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

lsqr-test: tests/lsqr_test
	./tests/lsqr_test > /dev/null

tests/ldlt_test: tests/ldlt_test.o lib/numeric/ldlt_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

ldlt-test: tests/ldlt_test
	./tests/ldlt_test > /dev/null

tests/chol_update_test: tests/chol_update_test.o lib/numeric/chol_update_f32.o lib/numeric/cholesky_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

chol-update-test: tests/chol_update_test
	./tests/chol_update_test > /dev/null

tests/qr_row_append_test: tests/qr_row_append_test.o lib/numeric/qr_row_append_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

qr-row-append-test: tests/qr_row_append_test
	./tests/qr_row_append_test > /dev/null

tests/minres_test: tests/minres_test.o lib/numeric/minres_csr_f32.o lib/numeric/csr_f32.o lib/numeric/repro_reduce_f64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

minres-test: tests/minres_test
	./tests/minres_test > /dev/null

tests/cholesky_cf32_test: tests/cholesky_cf32_test.o lib/numeric/cholesky_cf32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

cholesky-cf32-test: tests/cholesky_cf32_test
	./tests/cholesky_cf32_test > /dev/null

tests/lu_cf32_test: tests/lu_cf32_test.o lib/numeric/lu_cf32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

lu-cf32-test: tests/lu_cf32_test
	./tests/lu_cf32_test > /dev/null

tests/matmul_cf32_test: tests/matmul_cf32_test.o lib/numeric/matmul_cf32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

matmul-cf32-test: tests/matmul_cf32_test
	./tests/matmul_cf32_test > /dev/null

tests/gemv_cf32_test: tests/gemv_cf32_test.o lib/numeric/gemv_cf32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

gemv-cf32-test: tests/gemv_cf32_test
	./tests/gemv_cf32_test > /dev/null

tests/qr_cf32_test: tests/qr_cf32_test.o lib/numeric/qr_cf32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

qr-cf32-test: tests/qr_cf32_test
	./tests/qr_cf32_test > /dev/null

tests/woodbury_test: tests/woodbury_test.o lib/numeric/woodbury_f32.o lib/numeric/lu_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

woodbury-test: tests/woodbury_test
	./tests/woodbury_test > /dev/null

tests/tridiag_chol_test: tests/tridiag_chol_test.o lib/numeric/tridiag_chol_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

tridiag-chol-test: tests/tridiag_chol_test
	./tests/tridiag_chol_test > /dev/null

tests/matmul_cf64_test: tests/matmul_cf64_test.o lib/numeric/matmul_cf64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

matmul-cf64-test: tests/matmul_cf64_test
	./tests/matmul_cf64_test > /dev/null

tests/gemv_cf64_test: tests/gemv_cf64_test.o lib/numeric/gemv_cf64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

gemv-cf64-test: tests/gemv_cf64_test
	./tests/gemv_cf64_test > /dev/null

tests/cholesky_cf64_test: tests/cholesky_cf64_test.o lib/numeric/cholesky_cf64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

cholesky-cf64-test: tests/cholesky_cf64_test
	./tests/cholesky_cf64_test > /dev/null

tests/lu_cf64_test: tests/lu_cf64_test.o lib/numeric/lu_cf64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

lu-cf64-test: tests/lu_cf64_test
	./tests/lu_cf64_test > /dev/null

tests/qr_cf64_test: tests/qr_cf64_test.o lib/numeric/qr_cf64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

qr-cf64-test: tests/qr_cf64_test
	./tests/qr_cf64_test > /dev/null

tests/brotli_prefix_test: tests/brotli_prefix_test.o lib/compression/brotli_prefix.o lib/base/bitstream_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

brotli-prefix-test: tests/brotli_prefix_test
	./tests/brotli_prefix_test > /dev/null

tests/brotli_context_map_test: tests/brotli_context_map_test.o lib/compression/brotli_context_map.o lib/compression/brotli_prefix.o lib/base/bitstream_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

brotli-context-map-test: tests/brotli_context_map_test
	./tests/brotli_context_map_test > /dev/null

tests/brotli_block_test: tests/brotli_block_test.o lib/compression/brotli_block.o lib/compression/brotli_prefix.o lib/base/bitstream_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

brotli-block-test: tests/brotli_block_test
	./tests/brotli_block_test > /dev/null

tests/brotli_command_test: tests/brotli_command_test.o lib/compression/brotli_command.o lib/compression/brotli_prefix.o lib/base/bitstream_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

brotli-command-test: tests/brotli_command_test
	./tests/brotli_command_test > /dev/null

tests/brotli_distance_test: tests/brotli_distance_test.o lib/compression/brotli_distance.o lib/compression/brotli_prefix.o lib/base/bitstream_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

brotli-distance-test: tests/brotli_distance_test
	./tests/brotli_distance_test > /dev/null

tests/brotli_context_test: tests/brotli_context_test.o lib/compression/brotli_context.o lib/base/bitstream_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

brotli-context-test: tests/brotli_context_test
	./tests/brotli_context_test > /dev/null

tests/brotli_transform_test: tests/brotli_transform_test.o lib/compression/brotli_transform.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

brotli-transform-test: tests/brotli_transform_test
	./tests/brotli_transform_test > /dev/null

tests/brotli_dictionary_test: tests/brotli_dictionary_test.o lib/compression/brotli_decode.o lib/compression/brotli_dictionary_data.o lib/compression/brotli_dictionary.o lib/compression/brotli_transform.o lib/compression/brotli_prefix.o lib/compression/brotli_block.o lib/compression/brotli_command.o lib/compression/brotli_distance.o lib/compression/brotli_context.o lib/compression/brotli_context_map.o lib/base/bitstream_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

brotli-dictionary-test: tests/brotli_dictionary_test
	./tests/brotli_dictionary_test > /dev/null

lib/compression/brotli_dictionary_data.o: assets/brotli_dictionary.bin

tests/brotli_dictionary_data_test: tests/brotli_dictionary_data_test.o lib/compression/brotli_dictionary.o lib/compression/brotli_transform.o lib/compression/brotli_dictionary_data.o lib/base/checksum.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

brotli-dictionary-data-test: tests/brotli_dictionary_data_test
	./tests/brotli_dictionary_data_test > /dev/null

tests/brotli_decode_test: tests/brotli_decode_test.o lib/compression/brotli_decode.o lib/compression/brotli_dictionary_data.o lib/compression/brotli_dictionary.o lib/compression/brotli_transform.o lib/compression/brotli_prefix.o lib/compression/brotli_block.o lib/compression/brotli_command.o lib/compression/brotli_distance.o lib/compression/brotli_context.o lib/compression/brotli_context_map.o lib/base/bitstream_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

brotli-decode-test: tests/brotli_decode_test
	./tests/brotli_decode_test > /dev/null

tests/brotli_store_encode_test: tests/brotli_store_encode_test.o lib/compression/brotli_store_encode.o lib/compression/brotli_decode.o lib/compression/brotli_dictionary_data.o lib/compression/brotli_dictionary.o lib/compression/brotli_transform.o lib/compression/brotli_prefix.o lib/compression/brotli_block.o lib/compression/brotli_command.o lib/compression/brotli_distance.o lib/compression/brotli_context.o lib/compression/brotli_context_map.o lib/base/bitstream_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

brotli-store-encode-test: tests/brotli_store_encode_test
	./tests/brotli_store_encode_test > /dev/null

tests/brotli_encode_test: tests/brotli_encode_test.o lib/compression/brotli_encode.o lib/compression/brotli_decode.o lib/compression/brotli_dictionary_data.o lib/compression/brotli_dictionary.o lib/compression/brotli_transform.o lib/compression/brotli_prefix.o lib/compression/brotli_block.o lib/compression/brotli_command.o lib/compression/brotli_distance.o lib/compression/brotli_context.o lib/compression/brotli_context_map.o lib/base/bitstream_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

brotli-encode-test: tests/brotli_encode_test
	./tests/brotli_encode_test > /dev/null

tests/http_accept_test: tests/http_accept_test.o lib/web/http_accept.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

http-accept-test: tests/http_accept_test
	./tests/http_accept_test > /dev/null

tests/http_response_test: tests/http_response_test.o lib/web/http_response_build.o lib/web/http_date.o lib/web/http_accept.o lib/web/http.o lib/coding/base64_hex.o lib/web/http_body.o lib/compression/gzip.o lib/compression/deflate.o lib/base/checksum.o lib/compression/huffman_codes.o lib/compression/brotli_encode.o lib/compression/brotli_store_encode.o lib/compression/brotli_decode.o lib/compression/brotli_dictionary_data.o lib/compression/brotli_dictionary.o lib/compression/brotli_transform.o lib/compression/brotli_prefix.o lib/compression/brotli_block.o lib/compression/brotli_command.o lib/compression/brotli_distance.o lib/compression/brotli_context.o lib/compression/brotli_context_map.o lib/base/bitstream_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

http-response-test: tests/http_response_test
	./tests/http_response_test > /dev/null

WEB_SERVER_TEST_OBJS := system/web_server.o lib/web/http_response_build.o lib/web/http_request_parse.o lib/web/http_date.o lib/web/http_accept.o lib/web/http_etag.o lib/web/http_range.o lib/web/http.o lib/coding/base64_hex.o lib/compression/gzip.o lib/compression/deflate.o lib/base/checksum.o lib/compression/huffman_codes.o lib/compression/brotli_encode.o lib/compression/brotli_dictionary_data.o lib/compression/brotli_dictionary.o lib/compression/brotli_transform.o lib/compression/brotli_prefix.o lib/compression/brotli_block.o lib/compression/brotli_command.o lib/compression/brotli_distance.o lib/compression/brotli_context.o lib/compression/brotli_context_map.o lib/base/bitstream_u8.o
tests/web_server_test: tests/web_server_test.c $(WEB_SERVER_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -Wl,--wrap=gzip_compress -Wl,--wrap=brotli_encode -o $@ tests/web_server_test.c $(WEB_SERVER_TEST_OBJS)

web-server-test: tests/web_server_test
	./tests/web_server_test > /dev/null

tests/http_request_parse_test: tests/http_request_parse_test.o lib/web/http_request_parse.o lib/web/http.o lib/coding/base64_hex.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

http-request-parse-test: tests/http_request_parse_test
	./tests/http_request_parse_test > /dev/null

tests/http_range_test: tests/http_range_test.o lib/web/http_range.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

http-range-test: tests/http_range_test
	./tests/http_range_test > /dev/null

tests/http_etag_test: tests/http_etag_test.o lib/web/http_etag.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

http-etag-test: tests/http_etag_test
	./tests/http_etag_test > /dev/null

tests/http_date_test: tests/http_date_test.o lib/web/http_date.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

http-date-test: tests/http_date_test
	./tests/http_date_test > /dev/null

tests/utf32_test: tests/utf32_test.o lib/text/utf32.o lib/text/utf8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

utf32-test: tests/utf32_test
	./tests/utf32_test > /dev/null

tests/lis_test: tests/lis_test.o lib/sequence/lis_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

lis-test: tests/lis_test
	./tests/lis_test > /dev/null

tests/union_find_test: tests/union_find_test.o lib/containers/union_find_u32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

union-find-test: tests/union_find_test
	./tests/union_find_test > /dev/null

tests/graph_csr_test: tests/graph_csr_test.o lib/graph/csr_traversal.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

graph-csr-test: tests/graph_csr_test
	./tests/graph_csr_test > /dev/null

tests/dominators_u32_test: tests/dominators_u32_test.c lib/graph/dominators_u32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

dominators-u32-test: tests/dominators_u32_test
	./tests/dominators_u32_test > /dev/null

tests/dominance_frontier_u32_test: tests/dominance_frontier_u32_test.c lib/graph/dominance_frontier_u32.o lib/graph/dominators_u32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

dominance-frontier-u32-test: tests/dominance_frontier_u32_test
	./tests/dominance_frontier_u32_test > /dev/null

tests/natural_loop_u32_test: tests/natural_loop_u32_test.c lib/graph/natural_loop_u32.o lib/graph/dominators_u32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

natural-loop-u32-test: tests/natural_loop_u32_test
	./tests/natural_loop_u32_test > /dev/null

tests/liveness_u32_test: tests/liveness_u32_test.c lib/graph/liveness_u32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

liveness-u32-test: tests/liveness_u32_test
	./tests/liveness_u32_test > /dev/null

tests/dirty_closure_u32_test: tests/dirty_closure_u32_test.c lib/graph/dirty_closure_u32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

dirty-closure-u32-test: tests/dirty_closure_u32_test
	./tests/dirty_closure_u32_test > /dev/null

tests/indexed_heap_test: tests/indexed_heap_test.o lib/containers/indexed_heap_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

indexed-heap-test: tests/indexed_heap_test
	./tests/indexed_heap_test > /dev/null

tests/dijkstra_test: tests/dijkstra_test.o lib/graph/dijkstra_u32.o lib/containers/indexed_heap_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

dijkstra-test: tests/dijkstra_test
	./tests/dijkstra_test > /dev/null

tests/astar_u32_test: tests/astar_u32_test.c lib/graph/astar_u32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

astar-u32-test: tests/astar_u32_test
	./tests/astar_u32_test > /dev/null

tests/regalloc_u32_test: tests/regalloc_u32_test.c lib/graph/regalloc_u32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

regalloc-u32-test: tests/regalloc_u32_test
	./tests/regalloc_u32_test > /dev/null

tests/kmp_test: tests/kmp_test.o lib/text/kmp_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

kmp-test: tests/kmp_test
	./tests/kmp_test > /dev/null

# CommonMark 0.31.2 + GFM parser conformance (assets/spec/commonmark/SOURCE);
# the differential fuzz uses the host libcmark 0.31.2.
COMMONMARK_SPEC_SHA256 := d431b29d97b6f73e69d547109cf5081578fac931e72afe95639ebe766c1b2a20
GFM_EXTENSIONS_SHA256 := ba2cd9cfb71e06c6984bc05aa8bba88a8c84034fe0b3e062602290ff68cd630b
# Notebook documents: incremental block reparse equals a full md_parse on
# random edits; Fenwick scroll mapping equals a linear scan; notebook
# persistence round trip (create, debounced save, reload).
tests/notebook_test: tests/notebook_test.c apps/notebook_doc.o apps/notebook.o lib/text/piece_tree.o lib/bits/rank_bits.o \
		lib/bits/select_bits.o lib/text/markdown.o lib/text/unicode_case.o lib/text/utf8.o \
		lib/containers/fenwick_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

notebook-test: tests/notebook_test
	./tests/notebook_test

tests/markdown_test: tests/markdown_test.c lib/text/markdown.o lib/text/unicode_case.o lib/text/utf8.o
	$(CC) $(HOST_CFLAGS) -no-pie -z noexecstack -o $@ $^ $$(pkg-config --libs libcmark)

markdown-test: tests/markdown_test
	@printf '%s  %s\n' $(COMMONMARK_SPEC_SHA256) assets/spec/commonmark/spec-0.31.2.json \
		$(GFM_EXTENSIONS_SHA256) assets/spec/commonmark/gfm-extensions.json | sha256sum -c --quiet -
	./tests/markdown_test assets/spec/commonmark/spec-0.31.2.json assets/spec/commonmark/gfm-extensions.json

tests/myers_diff_test: tests/myers_diff_test.o lib/text/myers_diff_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

myers-diff-test: tests/myers_diff_test
	./tests/myers_diff_test > /dev/null

tests/myers_diff_bench: tests/myers_diff_bench.o lib/text/myers_diff_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

myers-diff-bench: tests/myers_diff_bench
	./tests/myers_diff_bench

tests/two_way_test: tests/two_way_test.o lib/text/two_way_u8.o lib/text/kmp_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

two-way-test: tests/two_way_test
	./tests/two_way_test > /dev/null

tests/two_way_bench: tests/two_way_bench.o lib/text/two_way_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

two-way-bench: tests/two_way_bench
	./tests/two_way_bench

tests/scc_test: tests/scc_test.o lib/graph/scc_u32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

scc-test: tests/scc_test
	./tests/scc_test > /dev/null

tests/topo_test: tests/topo_test.o lib/graph/topo_u32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

topo-test: tests/topo_test
	./tests/topo_test > /dev/null

tests/topo_bench: tests/topo_bench.o lib/graph/topo_u32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

topo-bench: tests/topo_bench
	./tests/topo_bench

tests/dct8_test: tests/dct8_test.o lib/numeric/dct8_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

dct8-test: tests/dct8_test
	./tests/dct8_test > /dev/null

tests/ac_test: tests/ac_test.o lib/text/ac_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

ac-test: tests/ac_test
	./tests/ac_test > /dev/null

tests/topk_test: tests/topk_test.o lib/sequence/topk_u64.o lib/containers/heap_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

topk-test: tests/topk_test
	./tests/topk_test > /dev/null

tests/select_test: tests/select_test.o lib/sequence/select_u64.o lib/sequence/sort_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

select-test: tests/select_test
	./tests/select_test > /dev/null

tests/select_bench: tests/select_bench.o lib/sequence/select_u64.o lib/sequence/sort_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

select-bench: tests/select_bench
	./tests/select_bench

tests/segment_tree_test: tests/segment_tree_test.o lib/sequence/segment_tree_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

segment-tree-test: tests/segment_tree_test
	./tests/segment_tree_test > /dev/null

tests/bitstream_test: tests/bitstream_test.o lib/base/bitstream_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

bitstream-test: tests/bitstream_test
	./tests/bitstream_test > /dev/null

tests/geometry_test: tests/geometry_test.o lib/geometry/geometry_i32.o lib/geometry/orient_i32.o lib/base/checked.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

geometry-test: tests/geometry_test
	./tests/geometry_test > /dev/null

tests/orient_i32_test: tests/orient_i32_test.c lib/geometry/orient_i32.o lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

orient-i32-test: tests/orient_i32_test
	./tests/orient_i32_test > /dev/null

tests/incircle_i32_test: tests/incircle_i32_test.c lib/geometry/incircle_i32.o lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

incircle-i32-test: tests/incircle_i32_test
	./tests/incircle_i32_test > /dev/null

tests/mesh2d_i32_test: tests/mesh2d_i32_test.c lib/geometry/mesh2d_i32.o lib/geometry/orient_i32.o lib/geometry/incircle_i32.o lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

mesh2d-i32-test: tests/mesh2d_i32_test
	./tests/mesh2d_i32_test > /dev/null

tests/delaunay_i32_test: tests/delaunay_i32_test.c lib/geometry/delaunay_i32.o lib/geometry/polygon_i32.o lib/geometry/orient_i32.o lib/geometry/incircle_i32.o lib/base/checked.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

delaunay-i32-test: tests/delaunay_i32_test
	./tests/delaunay_i32_test > /dev/null

lib/graphics/color_srgb_tables.inc: tools/gen_gfx_tables
	./tools/gen_gfx_tables > $@.tmp && mv $@.tmp $@

lib/graphics/color_srgb.o: lib/graphics/color_srgb.asm lib/graphics/color_srgb_tables.inc

tests/color_srgb_test: tests/color_srgb_test.c lib/graphics/color_srgb.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

color-srgb-test: tests/color_srgb_test
	./tests/color_srgb_test > /dev/null

tests/kernels_bench: tests/kernels_bench.c lib/geometry/delaunay_i32.o lib/geometry/polygon_i32.o lib/geometry/orient_i32.o lib/geometry/incircle_i32.o lib/geometry/rational2_i128.o lib/graphics/color_srgb.o lib/numeric/sat_u32.o lib/numeric/downsample2_f32.o lib/numeric/pyramid_f32.o lib/graphics/transform2d_f32.o lib/geometry/ray_triangle_f32.o lib/numeric/u256.o lib/numeric/i256.o lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

kernels-bench: tests/kernels_bench
	./tests/kernels_bench

tests/sat_u32_test: tests/sat_u32_test.c lib/numeric/sat_u32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

sat-u32-test: tests/sat_u32_test
	./tests/sat_u32_test > /dev/null

tests/downsample2_f32_test: tests/downsample2_f32_test.c lib/numeric/downsample2_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

downsample2-f32-test: tests/downsample2_f32_test
	./tests/downsample2_f32_test > /dev/null

tests/pyramid_f32_test: tests/pyramid_f32_test.c lib/numeric/pyramid_f32.o lib/numeric/downsample2_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

pyramid-f32-test: tests/pyramid_f32_test
	./tests/pyramid_f32_test > /dev/null

tests/u256_test: tests/u256_test.c lib/numeric/u256.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

u256-test: tests/u256_test
	./tests/u256_test > /dev/null

tests/i256_test: tests/i256_test.c lib/numeric/i256.o lib/numeric/u256.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

i256-test: tests/i256_test
	./tests/i256_test > /dev/null

tests/i512_test: tests/i512_test.c lib/numeric/i512.o lib/numeric/u512.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

i512-test: tests/i512_test
	./tests/i512_test > /dev/null

tests/segment_y_at_x_i256_test: tests/segment_y_at_x_i256_test.c lib/geometry/segment_y_at_x_i256.o lib/numeric/i256.o lib/numeric/u256.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

segment-y-at-x-i256-test: tests/segment_y_at_x_i256_test
	./tests/segment_y_at_x_i256_test > /dev/null

tests/segment_cmp_at_x_i32_test: tests/segment_cmp_at_x_i32_test.c lib/geometry/segment_cmp_at_x_i32.o lib/geometry/segment_y_at_x_i256.o lib/numeric/i512.o lib/numeric/u512.o lib/numeric/i256.o lib/numeric/u256.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

segment-cmp-at-x-i32-test: tests/segment_cmp_at_x_i32_test
	./tests/segment_cmp_at_x_i32_test > /dev/null

tests/active_edge_set_i32_test: tests/active_edge_set_i32_test.c lib/geometry/active_edge_set_i32.o lib/geometry/segment_cmp_at_x_i32.o lib/geometry/segment_y_at_x_i256.o lib/numeric/i512.o lib/numeric/u512.o lib/numeric/i256.o lib/numeric/u256.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

active-edge-set-i32-test: tests/active_edge_set_i32_test
	./tests/active_edge_set_i32_test > /dev/null

tests/segment_sweep_endpoints_test: tests/segment_sweep_endpoints_test.c lib/geometry/segment_sweep_endpoints.o lib/geometry/sweep_event_heap.o lib/geometry/rational2_i128.o lib/numeric/i256.o lib/numeric/u256.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

segment-sweep-endpoints-test: tests/segment_sweep_endpoints_test
	./tests/segment_sweep_endpoints_test > /dev/null

tests/segment_sweep_i32_test: tests/segment_sweep_i32_test.c lib/geometry/segment_sweep_i32.o lib/geometry/segment_sweep_endpoints.o lib/geometry/sweep_event_heap.o lib/geometry/active_edge_set_i32.o lib/geometry/segment_cmp_at_x_i32.o lib/geometry/segment_y_at_x_i256.o lib/geometry/pairwise_segment_intersections.o lib/geometry/geometry_i32.o lib/geometry/orient_i32.o lib/geometry/rational2_i128.o lib/numeric/i512.o lib/numeric/u512.o lib/numeric/i256.o lib/numeric/u256.o lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

segment-sweep-i32-test: tests/segment_sweep_i32_test
	./tests/segment_sweep_i32_test > /dev/null

tests/segment_split_i32_test: tests/segment_split_i32_test.c lib/geometry/segment_split_i32.o lib/geometry/pairwise_segment_intersections.o lib/geometry/geometry_i32.o lib/geometry/orient_i32.o lib/geometry/rational2_i128.o lib/numeric/i256.o lib/numeric/u256.o lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

segment-split-i32-test: tests/segment_split_i32_test
	./tests/segment_split_i32_test > /dev/null

tests/segment_arrangement_graph_test: tests/segment_arrangement_graph_test.c lib/geometry/segment_arrangement_graph.o lib/geometry/segment_split_i32.o lib/geometry/pairwise_segment_intersections.o lib/geometry/geometry_i32.o lib/geometry/orient_i32.o lib/geometry/rational2_i128.o lib/numeric/i256.o lib/numeric/u256.o lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

segment-arrangement-graph-test: tests/segment_arrangement_graph_test
	./tests/segment_arrangement_graph_test > /dev/null

tests/hpoint_orient_test: tests/hpoint_orient_test.c lib/geometry/hpoint_direction.o lib/numeric/i512.o lib/numeric/i256.o lib/numeric/u512.o lib/numeric/u256.o lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

hpoint-orient-test: tests/hpoint_orient_test
	./tests/hpoint_orient_test > /dev/null

tests/hpoint_edge_parity_test: tests/hpoint_edge_parity_test.c lib/geometry/hpoint_edge_parity.o lib/geometry/hpoint_direction.o lib/geometry/rational2_i128.o lib/numeric/i512.o lib/numeric/i256.o lib/numeric/u512.o lib/numeric/u256.o lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

hpoint-edge-parity-test: tests/hpoint_edge_parity_test
	./tests/hpoint_edge_parity_test > /dev/null

tests/segment_arrangement_faces_test: tests/segment_arrangement_faces_test.c lib/geometry/segment_arrangement_faces.o lib/geometry/segment_arrangement_face_orientation.o lib/geometry/segment_arrangement_face_cycles.o lib/geometry/segment_arrangement_face_parity.o lib/geometry/segment_arrangement_boolean_faces.o lib/geometry/segment_arrangement_boolean_result.o lib/geometry/segment_arrangement_boolean_build.o lib/geometry/segment_arrangement_result_rings.o lib/geometry/segment_arrangement_ring_vertices.o lib/geometry/segment_arrangement_ring_orientation.o lib/geometry/segment_arrangement_nesting.o lib/geometry/hpoint_edge_parity.o lib/geometry/hpoint_direction.o lib/geometry/segment_arrangement_graph.o lib/geometry/segment_split_i32.o lib/geometry/pairwise_segment_intersections.o lib/geometry/geometry_i32.o lib/geometry/orient_i32.o lib/geometry/rational2_i128.o lib/numeric/i512.o lib/numeric/i256.o lib/numeric/u512.o lib/numeric/u256.o lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

segment-arrangement-faces-test: tests/segment_arrangement_faces_test
	./tests/segment_arrangement_faces_test > /dev/null

tests/pairwise_segment_intersections_test: tests/pairwise_segment_intersections_test.c lib/geometry/pairwise_segment_intersections.o lib/geometry/geometry_i32.o lib/geometry/orient_i32.o lib/geometry/rational2_i128.o lib/numeric/i256.o lib/numeric/u256.o lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

pairwise-segment-intersections-test: tests/pairwise_segment_intersections_test
	./tests/pairwise_segment_intersections_test > /dev/null

tests/transform2d_f32_test: tests/transform2d_f32_test.c lib/graphics/transform2d_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

transform2d-f32-test: tests/transform2d_f32_test
	./tests/transform2d_f32_test > /dev/null

tests/polygon_rings_i32_test: tests/polygon_rings_i32_test.c lib/geometry/polygon_rings_i32.o lib/geometry/orient_i32.o lib/geometry/polygon_i32.o lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

polygon-rings-i32-test: tests/polygon_rings_i32_test
	./tests/polygon_rings_i32_test > /dev/null

tests/sweep_event_heap_test: tests/sweep_event_heap_test.c lib/geometry/sweep_event_heap.o lib/geometry/rational2_i128.o lib/numeric/i256.o lib/numeric/u256.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

sweep-event-heap-test: tests/sweep_event_heap_test
	./tests/sweep_event_heap_test > /dev/null

tests/rational2_i128_test: tests/rational2_i128_test.c lib/geometry/rational2_i128.o lib/numeric/i256.o lib/numeric/u256.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

rational2-i128-test: tests/rational2_i128_test
	./tests/rational2_i128_test > /dev/null

tests/ray_triangle_f32_test: tests/ray_triangle_f32_test.c lib/geometry/ray_triangle_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

ray-triangle-f32-test: tests/ray_triangle_f32_test
	./tests/ray_triangle_f32_test > /dev/null

tests/bvh_f32_test: tests/bvh_f32_test.c lib/geometry/bvh_f32.o tests/parts_harness.h
	$(CC) $(HOST_CFLAGS) -pthread -no-pie -o $@ $(filter-out %.h,$^)

bvh-f32-test: tests/bvh_f32_test
	./tests/bvh_f32_test > /dev/null

tests/rtree_test: tests/rtree_test.o lib/geometry/rtree_i32.o lib/sequence/sort_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

rtree-test: tests/rtree_test
	./tests/rtree_test > /dev/null

tests/rtree_bench: tests/rtree_bench.o lib/geometry/rtree_i32.o lib/sequence/sort_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

rtree-bench: tests/rtree_bench
	./tests/rtree_bench

tests/cholesky_test: tests/cholesky_test.o lib/numeric/cholesky_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

cholesky-test: tests/cholesky_test
	./tests/cholesky_test > /dev/null

tests/lu_test: tests/lu_test.o lib/numeric/lu_f32.o lib/numeric/matrix_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

lu-test: tests/lu_test
	./tests/lu_test > /dev/null

tests/radix_heap_test: tests/radix_heap_test.o lib/containers/radix_heap_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

radix-heap-test: tests/radix_heap_test
	./tests/radix_heap_test > /dev/null

tests/mst_test: tests/mst_test.o lib/graph/mst_kruskal_u64.o lib/containers/radix_heap_u64.o lib/containers/union_find_u32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

mst-test: tests/mst_test
	./tests/mst_test > /dev/null

tests/sorted_set_test: tests/sorted_set_test.o lib/sequence/sorted_set_u32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

sorted-set-test: tests/sorted_set_test
	./tests/sorted_set_test > /dev/null

tests/sorted_gallop_test: tests/sorted_gallop_test.o lib/sequence/sorted_set_u32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

sorted-gallop-test: tests/sorted_gallop_test
	./tests/sorted_gallop_test > /dev/null

tests/sorted_gallop_bench: tests/sorted_gallop_bench.o lib/sequence/sorted_set_u32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

sorted-gallop-bench: tests/sorted_gallop_bench
	./tests/sorted_gallop_bench

tests/bipartite_matching_test: tests/bipartite_matching_test.o lib/graph/bipartite_matching.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

bipartite-matching-test: tests/bipartite_matching_test
	./tests/bipartite_matching_test > /dev/null

tests/qr_test: tests/qr_test.o lib/numeric/qr_householder_f32.o lib/numeric/matrix_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

qr-test: tests/qr_test
	./tests/qr_test > /dev/null

tests/philox_test: tests/philox_test.o lib/base/philox_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

philox-test: tests/philox_test
	./tests/philox_test > /dev/null

tests/vector_test: tests/vector_test.o lib/numeric/vector_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

vector-test: tests/vector_test
	./tests/vector_test > /dev/null

tests/scan_test: tests/scan_test.o lib/sequence/scan_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

scan-test: tests/scan_test
	./tests/scan_test > /dev/null

tests/kll_test: tests/kll_test.o lib/statistics/kll_u64.o lib/base/random_u64.o lib/numeric/f64.o lib/sequence/sort_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

kll-test: tests/kll_test
	./tests/kll_test > /dev/null

tests/eytzinger_test: tests/eytzinger_test.o lib/index/eytzinger_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

eytzinger-test: tests/eytzinger_test
	./tests/eytzinger_test > /dev/null

tests/covariance_test: tests/covariance_test.o lib/statistics/covariance.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

covariance-test: tests/covariance_test
	./tests/covariance_test > /dev/null

tests/hll_sparse_test: tests/hll_sparse_test.o lib/statistics/hll_sparse.o lib/statistics/hll.o lib/numeric/f64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

hll-sparse-test: tests/hll_sparse_test
	./tests/hll_sparse_test > /dev/null

tests/json_scan_test: tests/json_scan_test.o lib/language/json_scan.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

json-scan-test: tests/json_scan_test
	./tests/json_scan_test > /dev/null

tests/parallel_copy_u32_test: tests/parallel_copy_u32_test.c lib/language/parallel_copy_u32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

parallel-copy-u32-test: tests/parallel_copy_u32_test
	./tests/parallel_copy_u32_test > /dev/null

tests/linear_scan_u32_test: tests/linear_scan_u32_test.c lib/language/linear_scan_u32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

linear-scan-u32-test: tests/linear_scan_u32_test
	./tests/linear_scan_u32_test > /dev/null

tests/asm_lex_u8_test: tests/asm_lex_u8_test.c lib/language/asm_lex_u8.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

asm-lex-u8-test: tests/asm_lex_u8_test
	./tests/asm_lex_u8_test > /dev/null

tests/asm_expr_i64_test: tests/asm_expr_i64_test.c lib/language/asm_expr_i64.o lib/language/asm_lex_u8.o lib/containers/strmap_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

asm-expr-i64-test: tests/asm_expr_i64_test
	./tests/asm_expr_i64_test > /dev/null

tests/asm_line_u8_test: tests/asm_line_u8_test.c lib/language/asm_line_u8.o lib/language/asm_lex_u8.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

asm-line-u8-test: tests/asm_line_u8_test
	./tests/asm_line_u8_test > /dev/null

tests/asm_reloc_u64_test: tests/asm_reloc_u64_test.c lib/language/asm_reloc_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

asm-reloc-u64-test: tests/asm_reloc_u64_test
	./tests/asm_reloc_u64_test > /dev/null

tests/source_map_test: tests/source_map_test.c lib/language/source_map.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

source-map-test: tests/source_map_test
	./tests/source_map_test > /dev/null

tests/hex_simd_test: tests/hex_simd_test.o lib/coding/hex_simd.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

hex-simd-test: tests/hex_simd_test
	./tests/hex_simd_test > /dev/null

tests/filter_test: tests/filter_test.o lib/numeric/filter_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

filter-test: tests/filter_test
	./tests/filter_test > /dev/null

tests/biquad_cascade_test: tests/biquad_cascade_test.o lib/numeric/biquad_cascade_f32.o lib/numeric/filter_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

biquad-cascade-test: tests/biquad_cascade_test
	./tests/biquad_cascade_test > /dev/null

tests/biquad_cascade_bench: tests/biquad_cascade_bench.o lib/numeric/biquad_cascade_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

biquad-cascade-bench: tests/biquad_cascade_bench
	./tests/biquad_cascade_bench

tests/fft_test: tests/fft_test.o lib/numeric/fft_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

fft-test: tests/fft_test
	./tests/fft_test > /dev/null

tests/spectral_summary_f32_test: tests/spectral_summary_f32_test.c lib/numeric/spectral_summary_f32.o lib/numeric/fft_f32.o lib/numeric/f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

spectral-summary-f32-test: tests/spectral_summary_f32_test
	./tests/spectral_summary_f32_test > /dev/null

tests/fft_convolution_f32_test: tests/fft_convolution_f32_test.c lib/numeric/fft_convolution_f32.o lib/numeric/fft_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

fft-convolution-f32-test: tests/fft_convolution_f32_test
	./tests/fft_convolution_f32_test > /dev/null

tests/time_scale_f32_test: tests/time_scale_f32_test.c lib/numeric/time_scale_f32.o lib/numeric/fft_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

time-scale-f32-test: tests/time_scale_f32_test
	./tests/time_scale_f32_test > /dev/null

tests/bluestein_f32_test: tests/bluestein_f32_test.c lib/numeric/bluestein_f32.o lib/numeric/fft_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

bluestein-f32-test: tests/bluestein_f32_test
	./tests/bluestein_f32_test > /dev/null

tests/fft_mixed_test: tests/fft_mixed_test.o lib/numeric/fft_mixed_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

fft-mixed-test: tests/fft_mixed_test
	./tests/fft_mixed_test > /dev/null

tests/toeplitz_mul_f32_test: tests/toeplitz_mul_f32_test.c lib/numeric/toeplitz_mul_f32.o lib/numeric/fft_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

toeplitz-mul-f32-test: tests/toeplitz_mul_f32_test
	./tests/toeplitz_mul_f32_test > /dev/null

tests/cache_policy_bench: tests/cache_policy_bench.o lib/containers/s3fifo_cache.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

cache-policy-bench: tests/cache_policy_bench
	./tests/cache_policy_bench

tests/frequent_directions_test: tests/frequent_directions_test.o  		lib/numeric/frequent_directions_f32.o lib/numeric/jacobi_eigen_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

fd-test: tests/frequent_directions_test
	./tests/frequent_directions_test > /dev/null

tests/stft_test: tests/stft_test.o lib/numeric/stft_f32.o lib/numeric/fft_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

stft-test: tests/stft_test
	./tests/stft_test > /dev/null

tests/mdct_test: tests/mdct_test.o lib/numeric/mdct_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

mdct-test: tests/mdct_test
	./tests/mdct_test > /dev/null

tests/dct_test: tests/dct_test.o lib/numeric/dct_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

dct-test: tests/dct_test
	./tests/dct_test > /dev/null

tests/matrix_test: tests/matrix_test.o lib/numeric/matrix_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

matrix-test: tests/matrix_test
	./tests/matrix_test > /dev/null

tests/kronecker_apply_f32_test: tests/kronecker_apply_f32_test.c lib/numeric/kronecker_apply_f32.o lib/numeric/matrix_f32.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

kronecker-apply-f32-test: tests/kronecker_apply_f32_test
	./tests/kronecker_apply_f32_test > /dev/null

tests/gemm_u8_test: tests/gemm_u8_test.o lib/numeric/gemm_u8.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

gemm-u8-test: tests/gemm_u8_test
	./tests/gemm_u8_test > /dev/null

tests/rsvd_test: tests/rsvd_test.o lib/numeric/rsvd_f32.o  		lib/numeric/matrix_f32.o lib/numeric/svd_f32.o  		lib/numeric/jacobi_eigen_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

rsvd-test: tests/rsvd_test
	./tests/rsvd_test > /dev/null

tests/solve_test: tests/solve_test.o lib/numeric/solve_f32.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

solve-test: tests/solve_test
	./tests/solve_test > /dev/null

tests/heap_u64_test: tests/heap_u64_test.o lib/containers/heap_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

heap-u64-test: tests/heap_u64_test
	./tests/heap_u64_test > /dev/null

tests/reduce_test: tests/reduce_test.o lib/numeric/reduce_f64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

reduce-test: tests/reduce_test
	./tests/reduce_test > /dev/null

tests/repro_reduce_f64_test: tests/repro_reduce_f64_test.c lib/numeric/repro_reduce_f64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

repro-reduce-f64-test: tests/repro_reduce_f64_test
	./tests/repro_reduce_f64_test > /dev/null

checked-test: tests/checked_test
	./tests/checked_test > /dev/null

tests/checked_u128_div_test: tests/checked_u128_div_test.c lib/base/checked.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

checked-u128-div-test: tests/checked_u128_div_test
	./tests/checked_u128_div_test > /dev/null

tests/fixed_div_u64_test: tests/fixed_div_u64_test.c lib/base/fixed_div_u64.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

fixed-div-u64-test: tests/fixed_div_u64_test
	./tests/fixed_div_u64_test > /dev/null

tests/str_u8_test: tests/str_u8_test.c lib/base/str_u8.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

str-u8-test: tests/str_u8_test
	./tests/str_u8_test > /dev/null

tests/byte_buffer_test: tests/byte_buffer_test.c lib/base/byte_buffer.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

byte-buffer-test: tests/byte_buffer_test
	./tests/byte_buffer_test > /dev/null

tests/span_u8_test: tests/span_u8_test.c lib/base/span_u8.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

span-u8-test: tests/span_u8_test
	./tests/span_u8_test > /dev/null

tests/timing_wheel_test: tests/timing_wheel_test.o lib/containers/timing_wheel.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

tw-test: tests/timing_wheel_test
	./tests/timing_wheel_test > /dev/null

tests/s3fifo_cache_test: tests/s3fifo_cache_test.c lib/containers/s3fifo_cache.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

s3fifo-test: tests/s3fifo_cache_test
	./tests/s3fifo_cache_test > /dev/null

tests/static_hash_test: tests/static_hash_test.o lib/containers/static_hash_u64.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

# HarfBuzz is host reference equipment only; it is never linked into the guest.
tests/font_outline_test: tests/font_outline_test.c lib/graphics/font.o lib/graphics/path.o lib/graphics/image.o lib/graphics/color_srgb.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ $(shell pkg-config --cflags --libs harfbuzz) -lm

font-outline-test: tests/font_outline_test
	./tests/font_outline_test

# OpenType shaping (lib/text/shape, lib/graphics/font_layout) against HarfBuzz;
# ICU ubidi is the independent bidi reference.  Host equipment only.
# Scene-command dependencies of runtime/render.o beyond the label path, and
# its frame-memory test double (vmap pages + bump arena).
RENDER_SCENE_OBJS := lib/graphics/stroke.o lib/numeric/f64.o lib/graphics/transform2d_f32.o tests/host_arena.o
SHAPE_OBJS := lib/text/shape.o lib/graphics/font_layout.o lib/graphics/font.o lib/graphics/path.o \
	lib/graphics/image.o lib/graphics/color_srgb.o lib/text/unicode_bidi.o lib/text/unicode_script.o \
	lib/text/unicode_normalization.o lib/text/unicode_grapheme.o lib/text/utf8.o
tests/shape_test: tests/shape_test.c $(SHAPE_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ $(shell pkg-config --cflags --libs harfbuzz icu-uc) -lm

shape-test: tests/shape_test
	./tests/shape_test

# Production label path (render.o + glyph cache + shaper) against HarfBuzz
# shaping and hb-raster coverage; tlsf_* are test doubles in the test.
tests/shape_render_test: tests/shape_render_test.c runtime/render.o runtime/glyph_cache.o lib/containers/s3fifo_cache.o \
		runtime/text_faces.o lib/text/paragraph.o lib/text/unicode_linebreak.o $(SHAPE_OBJS) \
		$(RENDER_SCENE_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ $(HB_RASTER_LIBS) -lm
shape-render-test: tests/shape_render_test
	./tests/shape_render_test

# Paragraph layout (lib/text/paragraph) against a C model built on HarfBuzz
# shaping, ICU ubidi levels and the repository's UAX #14/#29 tables.
tests/paragraph_test: tests/paragraph_test.c lib/text/paragraph.o lib/text/unicode_linebreak.o $(SHAPE_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ $(shell pkg-config --cflags --libs harfbuzz icu-uc) -lm

paragraph-test: tests/paragraph_test
	./tests/paragraph_test

static-hash-test: tests/static_hash_test
	./tests/static_hash_test > /dev/null

tests/static_hash_ptr_test: tests/static_hash_ptr_test.c lib/index/static_hash_ptr.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

static-hash-ptr-test: tests/static_hash_ptr_test
	./tests/static_hash_ptr_test > /dev/null

tests/static_hash_compact_test: tests/static_hash_compact_test.c lib/index/static_hash_compact.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

static-hash-compact-test: tests/static_hash_compact_test
	./tests/static_hash_compact_test > /dev/null

tests/lifecycle_coord_test: tests/lifecycle_coord_test.o system/lifecycle_coord.o runtime/lifecycle.o tests/host_cpu.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

lifecycle-coord-test: tests/lifecycle_coord_test
	./tests/lifecycle_coord_test > /dev/null

tests/gfx_probe: tests/gfx_probe.o tests/image_boot_checks.o lib/graphics/color_srgb.o tests/raster_boot_checks.o tests/render_boot_checks.o tests/path_boot_checks.o tests/font_boot_checks.o lib/text/utf8.o \
		lib/text/shape.o lib/graphics/font_layout.o lib/text/unicode_bidi.o lib/text/unicode_script.o \
		lib/text/unicode_normalization.o lib/text/unicode_grapheme.o runtime/glyph_cache.o lib/containers/s3fifo_cache.o tests/host_tlsf.o \
		lib/text/unicode_linebreak.o runtime/text_faces.o lib/text/paragraph.o \
		$(RENDER_SCENE_OBJS)
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

tests/ring_probe: tests/ring_probe.o drivers/virtio.o tests/host_cpu.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

tests/gpu_probe: tests/gpu_probe.o drivers/gpu.o drivers/virtio.o tests/host_cpu.o
	$(LD) -m elf_x86_64 -z noexecstack -e _start -o $@ $^

gpu-test: tests/gpu_probe
	./tests/gpu_probe > /dev/null

tests/render16.o: runtime/render.asm $(COZETTE_RENDER_INPUTS) | tools/fas_deps
	$(call assemble,-dGFX_TILE_OVERRIDE=16 -dGFX_TILE_SHIFT_OVERRIDE=4 -dRENDER_BIN_EXPORT=1,runtime/render.asm,$@)

tests/render32.o: runtime/render.asm $(COZETTE_RENDER_INPUTS) | tools/fas_deps
	$(call assemble,-dGFX_TILE_OVERRIDE=32 -dRENDER_BIN_EXPORT=1,runtime/render.asm,$@)

tests/render64.o: runtime/render.asm $(COZETTE_RENDER_INPUTS) | tools/fas_deps
	$(call assemble,-dGFX_TILE_OVERRIDE=64 -dGFX_TILE_SHIFT_OVERRIDE=6 -dRENDER_BIN_EXPORT=1,runtime/render.asm,$@)

# Tile binning against a brute-force reference (render-bin-test) and the
# 1080p prepare/frame timings (render-bench), per tile size.
RENDER_BENCH_OBJS := runtime/glyph_cache.o runtime/text_faces.o lib/text/paragraph.o lib/containers/s3fifo_cache.o lib/crypto/siphash.o \
	tests/host_rng.o tests/host_tlsf.o lib/text/unicode_linebreak.o $(SHAPE_OBJS) $(RENDER_SCENE_OBJS)

tests/render_bench%: tests/render_bench.c tests/render%.o $(RENDER_BENCH_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -DTILE=$* -o $@ $^ -lm

render-bin-test: tests/render_bench16 tests/render_bench32 tests/render_bench64
	@for tile in 16 32 64; do ./tests/render_bench$$tile check || exit 1; done

render-bench: tests/render_bench16 tests/render_bench32 tests/render_bench64
	@for tile in 16 32 64; do ./tests/render_bench$$tile || exit 1; done

# Scene commands (fills, nested clips and layers, glyph runs, transformed
# images) through the real tile renderer, sequential and with parallel
# build jobs, against a double-precision reference compositor (1 LSB gate),
# per tile size.
tests/scene_test%: tests/scene_test.c tests/render%.o $(RENDER_BENCH_OBJS) tests/host_exec.c tests/host_exec.h \
		tests/host_cpu.h runtime/exec.o lib/containers/dag.o tests/host_cpu.o
	$(CC) $(HOST_CFLAGS) -ffp-contract=off -no-pie -pthread -DTILE=$* -o $@ $(filter-out %.h,$^) -lm

scene-test: tests/scene_test16 tests/scene_test32 tests/scene_test64
	@for tile in 16 32 64; do ./tests/scene_test$$tile || exit 1; done

# SVG compiler + paint walker through the real tile renderer against
# rsvg-convert references composited over white in linear light, on the
# pinned resvg fixtures of assets/spec/svg (tests/svg_test.c states the
# pixel classes and gates).  Needs rsvg-convert and libpng.
tests/svg_test: tests/svg_test.c tests/render32.o lib/graphics/svg.o runtime/svg_paint.o lib/numeric/decimal_f64.o \
		$(RENDER_BENCH_OBJS)
	$(CC) $(HOST_CFLAGS) -ffp-contract=off -no-pie -DTILE=32 $$(pkg-config --cflags libpng) -o $@ $^ \
		$$(pkg-config --libs libpng) -lm

svg-test: tests/svg_test
	cd assets/spec/svg && sha256sum --quiet -c SHA256SUMS
	./tests/svg_test assets/spec/svg assets/fonts

gfx-test: tests/gfx_probe
	./tests/gfx_probe > /dev/null

# Every image.asm blend span instance and the 1:1 blit paths against a
# double-precision source-over reference (1 LSB gate).
tests/blend_test: tests/blend_test.c lib/graphics/image.o lib/graphics/color_srgb.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm

blend-test: tests/blend_test
	./tests/blend_test > /dev/null

# stroke_expand outlines (nonzero fill, exact-area rasterizer) against Cairo
# 1.18 stroking, adjudicated by a definition reference where Cairo deviates,
# plus the 0.25 px tolerance contract (host reference equipment only; see
# the test header for every gate).
tests/stroke_test: tests/stroke_test.c lib/graphics/stroke.o lib/numeric/f64.o lib/graphics/path.o \
		lib/graphics/image.o lib/graphics/color_srgb.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ $(shell pkg-config --cflags --libs cairo) -lm

stroke-test: tests/stroke_test
	./tests/stroke_test > /dev/null

# Streaming container demuxers (IVF, Matroska/WebM, Ogg Opus/FLAC, WAV)
# against libavformat on fixtures made here with the host ffmpeg (host
# reference equipment only; see the test header for every check).
CONTAINERS_FF := SVT_LOG=1 ffmpeg -hide_banner -loglevel error -nostdin -y
CONTAINERS_LAV = $(shell pkg-config --cflags --libs libavformat libavcodec libavutil)
tests/containers_test: tests/containers_test.c lib/media/ivf.o lib/media/matroska.o \
		lib/media/ogg.o lib/media/wav.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ $(CONTAINERS_LAV)

containers-test: tests/containers_test
	@set -e; dir=$$(mktemp -d); trap 'rm -rf -- "$$dir"' EXIT; \
	$(CONTAINERS_FF) -f lavfi -i testsrc2=size=160x90:rate=30 \
		-f lavfi -i sine=frequency=440:sample_rate=48000 -t 3 \
		-c:v libsvtav1 -preset 12 -g 20 -c:a libopus -b:a 64k "$$dir"/av.webm; \
	$(CONTAINERS_FF) -i "$$dir"/av.webm -map 0:v -c copy "$$dir"/v.ivf; \
	$(CONTAINERS_FF) -i "$$dir"/av.webm -c copy -cues_to_front 1 "$$dir"/front.webm; \
	$(CONTAINERS_FF) -f lavfi -i sine=frequency=330:sample_rate=48000 -t 3 -ac 2 \
		-c:a libopus -b:a 48k -vbr off "$$dir"/cbr.webm; \
	$(CONTAINERS_FF) -f lavfi -i sine=frequency=440:sample_rate=44100 -t 2 \
		-c:a flac "$$dir"/flac.mkv; \
	$(CONTAINERS_FF) -f lavfi -i anoisesrc=d=30:c=pink:r=48000:a=0.3 -ac 2 \
		-c:a libopus -b:a 128k -page_duration 100000 "$$dir"/a.opus; \
	$(CONTAINERS_FF) -f lavfi -i sine=frequency=440:sample_rate=44100:duration=4 -ac 2 \
		-c:a flac -f ogg "$$dir"/a.oga; \
	$(CONTAINERS_FF) -i "$$dir"/a.opus -i "$$dir"/a.oga -map 0:a -map 1:a \
		-c copy -page_duration 100000 "$$dir"/two.opus; \
	$(CONTAINERS_FF) -f lavfi -i sine=frequency=440:sample_rate=44100 -t 1 -ac 2 \
		-c:a pcm_s16le "$$dir"/s16.wav; \
	$(CONTAINERS_FF) -f lavfi -i sine=frequency=440:sample_rate=48000 -t 1 -ac 1 \
		-c:a pcm_s24le "$$dir"/s24.wav; \
	$(CONTAINERS_FF) -f lavfi -i sine=frequency=440:sample_rate=48000 -t 1 -ac 2 \
		-c:a pcm_f32le "$$dir"/f32.wav; \
	$(CONTAINERS_FF) -f lavfi -i sine=frequency=440:sample_rate=48000 -t 1 -ac 6 \
		-c:a pcm_s24le "$$dir"/ext.wav; \
	$(CONTAINERS_FF) -f lavfi -i sine=frequency=440:sample_rate=48000 -t 1 -ac 6 \
		-c:a pcm_f32le "$$dir"/extf.wav; \
	./tests/containers_test "$$dir" > /dev/null

# image.asm paint sources (gradients, image patterns) and gradient_build
# against Cairo/pixman (sRGB linear and radial gradients) and double-precision
# references (1 LSB gate; see the test header).
PAINT_TEST_CAIRO = $(shell pkg-config --cflags --libs cairo)
tests/paint_test: tests/paint_test.c lib/graphics/image.o lib/graphics/color_srgb.o
	$(CC) $(HOST_CFLAGS) -ffp-contract=off -no-pie -o $@ $^ $(PAINT_TEST_CAIRO) -lm

paint-test: tests/paint_test
	./tests/paint_test

# GIF decoder/composer against giflib (host reference equipment; giflib
# ships no pkg-config file) on 30 generated fixtures plus truncation and
# error cases.
tests/gif_test: tests/gif_test.c lib/media/codec_gif.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lgif

# The image cache and media job queue against libpng/libjpeg-turbo/giflib/
# libwebp references with a fake task layer; also runs the boot self-test
# and checks its fixtures' expected values (assets/spec/image/SOURCE).
IMAGE_CACHE_TEST_OBJS := tests/image_cache_boot_checks.o runtime/media_task.o tests/host_cpu.o \
                         lib/containers/s3fifo_cache.o lib/media/sniff.o lib/media/codec_png.o \
                         lib/compression/gzip.o lib/compression/deflate.o lib/base/checksum.o \
                         lib/compression/huffman_codes.o lib/media/codec_jpeg.o lib/media/codec_gif.o \
                         $(WEBP_OBJS) lib/graphics/image.o lib/graphics/color_srgb.o
tests/image_cache_test: tests/image_cache_test.c tests/host_exec_model.c tests/host_exec.h $(IMAGE_CACHE_TEST_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $(filter-out %.h,$^) $(shell pkg-config --cflags --libs libpng libjpeg) $(WEBP_LIBS) -lgif -lm

image-cache-test: tests/image_cache_test
	./tests/image_cache_test assets/spec/image

gif-test: tests/gif_test
	./tests/gif_test > /dev/null

# media_sniff against a per-kind table of byte prefixes and negative cases.
tests/sniff_test: tests/sniff_test.c lib/media/sniff.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^

sniff-test: tests/sniff_test
	./tests/sniff_test > /dev/null

# Frame-incremental FLAC decoding (flac_meta_block, flac_frame_decode,
# flac_frame_sync, flac_seek_point) against libFLAC 1.5 encodes and decodes,
# fixed and variable blocking (host reference equipment only).
tests/flac_stream_test: tests/flac_stream_test.c $(OPUS_API_OBJS)
	$(CC) $(HOST_CFLAGS) -D_DEFAULT_SOURCE -no-pie -o $@ $^ $(shell pkg-config --cflags --libs flac) -lm

flac-stream-test: tests/flac_stream_test
	./tests/flac_stream_test > /dev/null

# Streaming playback decode (lib/media/audio_stream.asm: WAV, FLAC, Ogg
# Opus/FLAC, Matroska Opus/FLAC) and the peak pyramid against ffmpeg decodes
# and a libogg + libopus RFC 7845 reference, on fixtures made here with the
# host ffmpeg (host reference equipment only; see the test header).
AUDIO_PLAY_FF := ffmpeg -hide_banner -loglevel error -nostdin -y
AUDIO_PLAY_SRC2 = -f lavfi -i "aevalsrc=0.5*sin(2*PI*440*t)+0.2*(random(0)-0.5)|0.4*sin(2*PI*660*t*(1+t/20))+0.1*(random(1)-0.5)
tests/audio_playback_test: tests/audio_playback_test.c lib/media/audio_stream.o lib/media/peaks.o \
		lib/media/ogg.o lib/media/wav.o lib/media/matroska.o lib/media/sniff.o $(OPUS_API_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ $(shell pkg-config --cflags --libs ogg opus) -lm

audio-playback-test: tests/audio_playback_test
	@set -e; dir=$$(mktemp -d); trap 'rm -rf -- "$$dir"' EXIT; \
	$(AUDIO_PLAY_FF) $(AUDIO_PLAY_SRC2):s=44100:d=12" -c:a pcm_s16le "$$dir"/s16.wav; \
	$(AUDIO_PLAY_FF) -i "$$dir"/s16.wav -f s16le "$$dir"/s16.raw; \
	$(AUDIO_PLAY_FF) -f lavfi -i "aevalsrc=0.7*sin(2*PI*1000*t*t)+0.1*(random(0)-0.5):s=48000:d=5" \
		-c:a pcm_s24le "$$dir"/s24.wav; \
	$(AUDIO_PLAY_FF) -i "$$dir"/s24.wav -f s32le "$$dir"/s24.raw; \
	$(AUDIO_PLAY_FF) $(AUDIO_PLAY_SRC2):s=48000:d=3" -c:a pcm_f32le "$$dir"/f32.wav; \
	$(AUDIO_PLAY_FF) -i "$$dir"/f32.wav -f f32le "$$dir"/f32.raw; \
	$(AUDIO_PLAY_FF) $(AUDIO_PLAY_SRC2):s=96000:d=4" -c:a pcm_s24le "$$dir"/ext24.wav; \
	$(AUDIO_PLAY_FF) -i "$$dir"/ext24.wav -f s32le "$$dir"/ext24.raw; \
	$(AUDIO_PLAY_FF) $(AUDIO_PLAY_SRC2):s=44100:d=20" -sample_fmt s16 -c:a flac "$$dir"/a16.flac; \
	$(AUDIO_PLAY_FF) -i "$$dir"/a16.flac -f s16le "$$dir"/a16.raw; \
	$(AUDIO_PLAY_FF) -i "$$dir"/a16.flac -c copy -f ogg "$$dir"/a16.oga; \
	$(AUDIO_PLAY_FF) -i "$$dir"/a16.flac -c copy "$$dir"/a16.mka; \
	$(AUDIO_PLAY_FF) -f lavfi -i "aevalsrc=0.6*sin(2*PI*300*t)+0.3*(random(0)-0.5):s=96000:d=6" \
		-sample_fmt s32 -c:a flac "$$dir"/a24.flac; \
	$(AUDIO_PLAY_FF) -i "$$dir"/a24.flac -f s32le "$$dir"/a24.raw; \
	$(AUDIO_PLAY_FF) $(AUDIO_PLAY_SRC2):s=44100:d=10" -c:a libopus -b:a 96k "$$dir"/st.opus; \
	$(AUDIO_PLAY_FF) -i "$$dir"/st.opus -c copy "$$dir"/st.webm; \
	$(AUDIO_PLAY_FF) -f lavfi -i "aevalsrc=0.5*sin(2*PI*200*t)*sin(2*PI*3*t)+0.05*(random(0)-0.5):s=16000:d=8" \
		-c:a libopus -b:a 24k -application voip "$$dir"/mono.opus; \
	$(AUDIO_PLAY_FF) -i "$$dir"/mono.opus -c copy "$$dir"/mono.webm; \
	./tests/audio_playback_test "$$dir" > /dev/null

# Runtime glyph cache masks against HarfBuzz hb-raster coverage (host
# reference equipment only; see the tolerance derivation in the test).
HB_RASTER_LIBS = $(shell pkg-config --cflags --libs harfbuzz-raster harfbuzz)
tests/glyph_cache_test: tests/glyph_cache_test.c runtime/glyph_cache.o runtime/text_faces.o lib/text/paragraph.o \
		lib/containers/s3fifo_cache.o lib/text/unicode_linebreak.o $(SHAPE_OBJS)
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ $(HB_RASTER_LIBS)
glyph-cache-test: tests/glyph_cache_test
	./tests/glyph_cache_test > /dev/null

# Notebook block layouts made in parallel (apps/notebook_layout.asm
# nbl_prefetch: one exec node per missed block and per table cell, on
# runtime/exec.asm host workers) equal the serial nbl_block layouts byte for
# byte over 200 random documents x 5 widths.
tests/notebook_layout_par_test: tests/notebook_layout_par_test.c tests/host_exec.c tests/host_exec.h tests/host_cpu.h \
		apps/notebook_layout.o apps/notebook_doc.o lib/text/piece_tree.o lib/bits/rank_bits.o \
		lib/bits/select_bits.o lib/text/markdown.o lib/text/unicode_case.o lib/containers/fenwick_u64.o \
		lib/containers/s3fifo_cache.o runtime/text_faces.o lib/text/paragraph.o lib/text/unicode_linebreak.o \
		$(SHAPE_OBJS) runtime/exec.o lib/containers/dag.o tests/host_cpu.o
	$(CC) $(HOST_CFLAGS) -no-pie -pthread -o $@ $(filter-out %.h,$^) -lm

notebook-layout-par-test: tests/notebook_layout_par_test
	./tests/notebook_layout_par_test

# Sparse-strip rasterizer (lib/graphics/path) against exact per-pixel
# winding integrals in double precision, plus path_flatten bounds.
tests/strip_test: tests/strip_test.c lib/graphics/path.o lib/graphics/image.o lib/graphics/color_srgb.o
	$(CC) $(HOST_CFLAGS) -no-pie -o $@ $^ -lm
strip-test: tests/strip_test
	./tests/strip_test

ring-test: tests/ring_probe
	./tests/ring_probe > /dev/null

ap_tramp.bin: boot/ap_tramp.asm
	$(FASM) -m 262144 $< $@

platform/smp.o: platform/smp.asm ap_tramp.bin

kernel.elf: $(OBJS) boot/linker.ld
	$(LD) $(LDFLAGS) -o $@ $(OBJS)


tests/kernel_boot_checks.elf: $(DIAGNOSTIC_OBJS) boot/linker.ld
	$(LD) $(LDFLAGS) -o $@ $(DIAGNOSTIC_OBJS)

# This is persistent guest data after first launch, not a rebuildable object.
disk.img: | tools/disk_image $(DISK_IMAGE_FILES)
	test -e "$@" || ./tools/disk_image "$@" $(DISK_IMAGE_MIB) $(DISK_IMAGE_DOCS)

run: $(QEMU_CHECK) kernel.elf disk.img
	$(QEMU) $(QEMU_BASE) $(QEMU_DEV) -display gtk,gl=off,zoom-to-fit=on

headless: $(QEMU_CHECK) kernel.elf disk.img
	$(QEMU) $(QEMU_BASE) $(QEMU_DEV) -display none

# Keep the pathname short for AF_UNIX and free of QEMU option separators.
# The private directory protects the unauthenticated endpoints.
qemu_socket_dir = umask 077; dir=$$(mktemp -d /tmp/assembly-agent.XXXXXX) || exit; \
	trap 'rm -rf -- "$$dir"' EXIT

vnc: $(QEMU_CHECK) kernel.elf disk.img
	@$(qemu_socket_dir); \
	printf 'VNC socket: %s/vnc.sock\n' "$$dir"; \
	$(QEMU) $(QEMU_BASE) $(QEMU_DEV) -vnc "unix:$$dir/vnc.sock"

debug: $(QEMU_CHECK) kernel.elf disk.img
	@$(qemu_socket_dir); \
	printf 'GDB socket: %s/gdb.sock\n' "$$dir"; \
	$(QEMU) $(QEMU_BASE) $(QEMU_DEV) -display gtk,gl=off -S \
		-chardev "socket,id=gdb0,path=$$dir/gdb.sock,server=on,wait=off" -gdb chardev:gdb0

trace: $(QEMU_CHECK) kernel.elf disk.img
	$(QEMU) $(QEMU_BASE) $(QEMU_DEV) -display none \
	  -d guest_errors,cpu_reset -D qemu.log

blob-run: $(QEMU_CHECK) kernel.elf disk.img
	$(QEMU) -machine $(QEMU_MACHINE),i8042=off,hpet=on,memory-backend=mem1 \
	  $(QEMU_ACCEL) -m 2G -nodefaults -smp $(QEMU_SMP) -kernel kernel.elf \
	  -serial mon:stdio -no-reboot -no-shutdown \
	  -object memory-backend-memfd,id=mem1,size=2G \
	  $(QEMU_DEV_BASE) -device virtio-gpu-pci,blob=on,disable-legacy=on,xres=1920,yres=1080 \
	  -display gtk,gl=off

venus-run: $(QEMU_CHECK) kernel.elf disk.img
	$(QEMU) -machine $(QEMU_MACHINE),i8042=off,hpet=on,memory-backend=mem1 \
	  $(QEMU_ACCEL) -m 2G -nodefaults -smp $(QEMU_SMP) -kernel kernel.elf \
	  -serial mon:stdio -no-reboot -no-shutdown \
	  -object memory-backend-memfd,id=mem1,size=2G \
	  $(QEMU_DEV_BASE) \
	  -device virtio-gpu-gl-pci,venus=on,blob=on,hostmem=256M,disable-legacy=on,xres=1920,yres=1080 \
	  -display egl-headless,gl=on

machine-report:
	@echo "machine: $(QEMU_MACHINE)"
	@$(QEMU) --version | sed -n '1p'
	@echo "accel: $(ACCEL) cpu: $(CPU) vcpus: $(QEMU_SMP) memory: 2G default-backend"
	@echo "frontends: gtk,gl=off; none; vnc"
	@grep -m1 '^flags' /proc/cpuinfo

clean:
	find . -path ./.git -prune -o \( -name '*.o' -o -name '*.d' -o -name '*.d.tmp' -o -name '*.fas' \) -type f -print0 | xargs -0 rm -f
	find tests tools -maxdepth 1 -type f ! -name '*.*' -delete
	rm -f kernel.elf kernel.bin ap_tramp.bin disk.img qemu.log tests/*.elf \
	      assets/cozette-full.inc assets/cozette-full.inc.tmp \
	      lib/graphics/color_srgb_tables.inc

.PHONY: hpoint-edge-parity-test hpoint-orient-test segment-arrangement-faces-test segment-arrangement-graph-test segment-split-i32-test segment-sweep-i32-test segment-sweep-endpoints-test hmac-drbg-test siphash24-test aes-gcm-test chacha20poly1305-test hmac-hkdf-test sha512-test sha256-test sha3-test pairwise-segment-intersections-test active-edge-set-i32-test segment-cmp-at-x-i32-test segment-y-at-x-i256-test all run headless vnc debug trace blob-run venus-run clean check-kvm gfx-test ring-test gpu-test render-bench machine-report peers lz4-test crc-test heap-test zstd-test zstd-enc-test zstd-external argon-test rs-test blake3-test merkle-test bitset-test ring-spsc-test map-test checksum-test png-test fenwick-test lifecycle-test checked-test checked-u128-div-test byte-buffer-test span-u8-test utf8-test grapheme-test word-test unicode-normalization-test unicode-case-test unicode-bidi-test unicode-sentence-test linebreak-test unicode-script-test unicode-ident-test bicgstab-test gmres-test lsqr-test ldlt-test chol-update-test qr-row-append-test minres-test cholesky-cf32-test lu-cf32-test matmul-cf32-test gemv-cf32-test qr-cf32-test woodbury-test tridiag-chol-test matmul-cf64-test f64-sin-cos-test f64-atan-test gemv-cf64-test cholesky-cf64-test lu-cf64-test qr-cf64-test json-test parallel-copy-u32-test linear-scan-u32-test asm-lex-u8-test asm-expr-i64-test asm-line-u8-test asm-reloc-u64-test source-map-test base64-hex-test rank-bits-test bits-u64-test select-bits-test streamvbyte-test elias-fano-test gzip-test http-test content-coding-test http-body-test http-request-test http-etag-test http-date-test deflate-test bloom-test art-u64-test strmap-u64-test filter-fuse-test filter-fuse-bench static-hash-test welford-test count-min-test hll-test alias-test f64-test brent-root-f64-test reservoir-test heavy-hitters-test dds-test dds-i64-test wavelet-test rmq-test suffix-array-test roaring-test polygon-test jacobi-test jacobi-eigen-f64-test schur-f64-test matmul-f64-test svd-jacobi-f64-test lu-f64-test solve-adjoint-f64-test cholesky-f64-test banded-cholesky-f64-test ldlt-f64-test sym-func-f64-test expm-f64-test trace-f64-test attention-f32-test qr-householder-f64-test qrp-f64-test tsqr-f64-test tsqr-ls-f64-test tridiag-chol-f64-test pca-test adam-test pgm-test svd-test hnsw-test ivf-pq-test dinic-test push-relabel-u64-test sat-test egraph-test hungarian-test fm-test floyd-test utf16-test resample-test levenshtein-test banded-edit-u8-test bounded-edit-test bounded-edit-bench huffman-test rans-u8-test utf32-test lis-test union-find-test graph-csr-test dominators-u32-test dominance-frontier-u32-test natural-loop-u32-test liveness-u32-test dirty-closure-u32-test indexed-heap-test dijkstra-test kmp-test two-way-test two-way-bench myers-diff-test myers-diff-bench scc-test topo-test topo-bench dct8-test ac-test topk-test select-test select-bench segment-tree-test bitstream-test geometry-test orient-i32-test incircle-i32-test mesh2d-i32-test delaunay-i32-test color-srgb-test kernels-bench sat-u32-test downsample2-f32-test pyramid-f32-test u256-test i256-test i512-test transform2d-f32-test ray-triangle-f32-test rational2-i128-test polygon-rings-i32-test merge-join-u64-test hash-aggregate-u64-test hash-join-u64-test partitioned-aggregate-u64-test sequence-bench bvh-f32-test rtree-test rtree-bench cholesky-test lu-test radix-heap-test mst-test sorted-set-test sorted-gallop-test sorted-gallop-bench dict-fst-test bipartite-matching-test qr-test philox-test vector-test scan-test kll-test eytzinger-test covariance-test hll-sparse-test json-scan-test hex-simd-test filter-test biquad-cascade-test biquad-cascade-bench fft-test bluestein-f32-test fft-mixed-test toeplitz-mul-f32-test fd-test stft-test mdct-test dct-test matrix-test kronecker-apply-f32-test gemm-u8-test rsvd-test solve-test heap-u64-test reduce-test url-test sort-u64-test merge-runs-u64-test tw-test s3fifo-test lifecycle-coord-test deps-check
