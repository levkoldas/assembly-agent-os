; kernel.asm - boot info, PMM, page tables, serial, fw_cfg.
;
; Ring-0 only. Long mode cannot run without paging, so this is the minimum
; paging design: one 4-level identity map (VA == PA), built once, shared by
; all CPUs, never re-centred. No virtual memory, no higher half, no demand
; paging, no address-space switching.

format ELF64
use64

include 'defs.inc'
include 'system/lifecycle_coord.inc'
include 'runtime/image_cache.inc'
if defined BOOT_DIAGNOSTICS
include 'system/toolchain/toolchain.inc'
end if

extrn _kernel_start
extrn serial_init
extrn serial_putc
extrn serial_print
extrn serial_hex32
extrn serial_hex64
extrn serial_acquire
extrn panic
extrn _kernel_end
extrn _text_start
extrn _text_end
extrn _rodata_end
extrn boot_ram_ranges

BOOT_MAP_LIMIT = 128

extrn cpu_init_bsp
extrn cpu_data
extrn mem_init
extrn pmm_free_pages_count
extrn buddy_check
extrn pmm_alloc_page
extrn map_init
extrn map_2m
extrn map_4k_required
extrn map_4k_range
extrn paging_root
extrn acpi_init
extrn apic_init
extrn time_init
extrn workspace_start
extrn net_task_wait
extrn input_task_wait
extrn ui_task_wait
extrn audio_task_wait
extrn media_task_wait
extrn ui_fs_op
extrn media_init
extrn workers_start_wait
extrn imgc_init
if defined BOOT_DIAGNOSTICS
extrn sched_spawn
extrn sched_yield
extrn time_sleep_ns
extrn cpu_count
extrn cpu_caps
extrn sched_spawn_deadline
extrn sched_cbs_used
extrn time_now_ns
extrn ns_to_tsc_delta
end if
extrn ap_main
extrn acpi_cpu_count
extrn pci_init
extrn gpu_init
extrn display_init
extrn render_init
extrn input_init
extrn input_poll
extrn blk_init
if defined BOOT_DIAGNOSTICS
extrn blk_self_test
extrn blk_timeout_self_test
end if
extrn fs_init
extrn net_init
extrn web_server_init
extrn smp_init
extrn blk_spread_irqs
extrn rng_init
extrn rtc_init
extrn snd_init
if defined BOOT_DIAGNOSTICS
extrn pmm_alloc_contig
extrn pmm_free_contig
extrn mem_self_test
extrn mem_smp_stress_prepare
extrn mem_smp_stress
extrn mem_smp_stress_ap
extrn time_self_test
extrn display_self_test
extrn display_capture_self_test
extrn display_recovery_self_test
extrn fs_self_test
extrn backup_self_test
extrn fs_test_code
extrn crypto_self_test
extrn codec_self_test
extrn text_self_test
extrn text_self_test_workspace_bytes
extrn rng_self_test
extrn rtc_self_test
extrn snd_self_test
extrn crypto_asym_self_test
extrn codec_audio_self_test
extrn video_self_test
extrn video_self_test_workspace_bytes
extrn av2_self_test
extrn av2_self_test_workspace_bytes
extrn tlsf_alloc
extrn tlsf_free
extrn tls_self_test
extrn toolchain_self_test
extrn debugger_self_test
extrn raster_self_test
extrn render_self_test
extrn path_self_test
extrn font_self_test
extrn image_cache_self_test
end if
extrn fwcfg_init
extrn pvpanic_init
extrn vmgenid_init
extrn app_init
extrn lifecycle_coord_init
extrn lifecycle_host_set
extrn fwcfg_find
extrn app_poll
extrn ui_init
extrn ui_present
extrn ui_poll

public kmain
public boot_done

macro boot_probe message, entry {
    if defined BOOT_DIAGNOSTICS
        mov rsi, message
        call serial_print
        call entry
        call boot_report
    end if
}

macro boot_stack_probe message, entry {
    if defined BOOT_DIAGNOSTICS
        mov rsi, message
        call serial_print
        mov edi, entry
        call boot_test_on_stack
        call boot_report
    end if
}

section '.text' executable
kmain:
    cld
    mov r14, rdi                    ; hvm_start_info *
    ; GS addresses the BSP's CPU record (cpu_data[0]) before the first
    ; ticket lock (platform/spinlock.inc counts CPU_PREEMPT through it);
    ; cpu_init_bsp clears the record and loads the same base again.
    mov rax, cpu_data
    mov rdx, rax
    shr rdx, 32
    mov ecx, 0xC0000101             ; IA32_GS_BASE
    wrmsr
    call serial_init

    cmp r14, PMM_RAM_END - 56
    ja .bad
    cmp dword [r14], XEN_MAGIC
    jne .bad
    cmp dword [r14 + 4], 1
    jne .bad

if defined BOOT_DIAGNOSTICS
    call boot_copy_cmdline
end if
    mov rsi, msg_pvh
    call serial_print
    mov eax, [r14]
    call serial_hex32
    mov al, ' '
    call serial_putc
    mov eax, [r14 + 4]
    call serial_hex32
    mov al, 10
    call serial_putc

    mov rdi, [r14 + 40]             ; memmap_paddr
    mov esi, [r14 + 48]             ; memmap_entries
    test esi, esi
    jz .bad
    cmp esi, BOOT_MAP_LIMIT
    ja .bad
    test rdi, rdi
    jz .bad
    imul eax, esi, 24
    mov edx, PMM_RAM_END
    sub rdx, rax
    cmp rdi, rdx
    ja .bad
    mov edx, PMM_RAM_END
    mov rcx, boot_ranges
    mov r8, boot_sort_scratch
    call boot_ram_ranges
    test eax, eax
    jle .bad
    mov [boot_range_count], eax
    mov rsi, msg_memmap
    call serial_print
    mov eax, [r14 + 48]
    call serial_hex32
    mov al, 10
    call serial_putc

    mov rax, _kernel_end
    add rax, 4095
    and rax, -4096
    mov [kernel_end_round], rax
    mov rcx, rax
    mov edx, _kernel_start
    mov esi, [boot_range_count]
    mov rdi, boot_ranges
    call mem_init
    mov rsi, msg_buddy_init_check
    call serial_print
    call buddy_check
    call serial_hex32
    mov al, 10
    call serial_putc
    mov rsi, msg_free
    call serial_print
    call pmm_free_pages_count
    call serial_hex64
    mov al, 10
    call serial_putc

    call cpu_init_bsp


    call map_init
    xor edi, edi
    mov rsi, 0x200000
    mov rdx, PG_P + PG_RW + PG_NX
    call map_4k_range                ; low 2 MiB as 4 KiB pages
    call map_kernel
    call map_ram
    mov rsi, msg_buddy_after_map
    call serial_print
    call buddy_check
    call serial_hex32
    mov al, 10
    call serial_putc

    mov ecx, 0xC0000080             ; IA32_EFER
    rdmsr
    or eax, 1 shl 11                ; NXE
    wrmsr

    mov rax, [paging_root]
    mov cr3, rax

    mov rsi, msg_map
    call serial_print
    mov rax, [paging_root]
    call serial_hex64
    mov al, 10
    call serial_putc

    boot_probe msg_memtest, mem_self_test

    call acpi_init
    call apic_init
    mov rsi, msg_time
    call serial_print
    call time_init
    sti                             ; IDT, APIC and timers ready
    boot_probe msg_timetest, time_self_test
    call pci_init
    call fwcfg_init
    mov ebx, eax
    mov rsi, msg_fwcfg
    call serial_print
    mov eax, ebx
    call serial_hex32
    mov al, 10
    call serial_putc
    call pvpanic_init
    mov ebx, eax
    mov rsi, msg_pvpanic
    call serial_print
    mov eax, ebx
    call serial_hex32
    mov al, 10
    call serial_putc
    call vmgenid_init
    mov ebx, eax
    mov rsi, msg_vmgenid
    call serial_print
    mov eax, ebx
    call serial_hex32
    mov al, 10
    call serial_putc
    lea rdi, [ui_task_wait]         ; the GPU's owner task (work_dispatch)
    call gpu_init
    call display_init
    mov edi, [acpi_cpu_count]       ; render slots: one per exec worker (the
    call render_init                ; CPUs smp_init brings up)
    test eax, eax
    jnz .render_failed
    call ui_init
    lea rdi, [input_task_wait]
    call input_init
    call rng_init
    call rtc_init
    lea rdi, [audio_task_wait]      ; the sound device's owner task
    call snd_init
    call blk_init
if defined BOOT_DIAGNOSTICS
    mov rdi, cmd_blk_timeout
    call boot_switch
    test eax, eax
    jz .blk_checks
    boot_probe msg_blk_timeout_test, blk_timeout_self_test
    jmp boot_done
.blk_checks:
    boot_probe msg_blktest, blk_self_test
    mov rsi, msg_fstest
    call serial_print
    lea r9, [ui_fs_op]
    call fs_self_test
    mov ebx, eax
    test ebx, ebx
    jnz .fs_fail
    mov rsi, msg_pass
    call serial_print
    jmp .fs_ok
.fs_fail:
    mov rsi, msg_fail
    call serial_print
    mov eax, [fs_test_code]
    call serial_hex32
    mov al, 10
    call serial_putc
.fs_ok:
    boot_probe msg_backup_test, backup_self_test
end if
    mov edi, [acpi_cpu_count]       ; fs read-graph participants: the exec
    lea r9, [ui_fs_op]              ; workers smp_init brings up
    call fs_init
    test eax, eax
    jnz boot_done
    lea rdi, [net_task_wait]
    call net_init
    call web_server_init
    test eax, eax
    jnz .web_server_failed
    lea rdi, [media_task_wait]      ; bound before the last AP spawns it
    call media_init
    mov rdi, IMGC_BUDGET_BYTES
    call imgc_init
    test eax, eax
    jnz .image_cache_failed
    mov rdi, ap_main
    call smp_init
    call blk_spread_irqs            ; queue q's completions on CPU q
    call workers_start_wait
if defined BOOT_DIAGNOSTICS
    call boot_panic_injection
    boot_probe msg_mem_smp_test, boot_mem_smp
    boot_probe msg_share_test, boot_sched_share
    boot_probe msg_ymm_test, boot_sched_ymm
    boot_probe msg_deadline_test, boot_sched_deadline
    boot_probe msg_time_smp_test, boot_time_smp
    boot_probe msg_lines_test, boot_console_lines
end if

if defined BOOT_DIAGNOSTICS
    boot_probe msg_display_selftest, display_self_test
    boot_probe msg_capture_selftest, display_capture_self_test
    boot_probe msg_recovery_selftest, display_recovery_self_test
    boot_probe msg_cryptotest, crypto_self_test
    boot_probe msg_codec_test, codec_self_test
    mov rsi, msg_text_test
    call serial_print
    call text_self_test_workspace_bytes
    add rax, 4095
    shr rax, 12
    mov r13, rax                    ; pages backing the test workspace
    mov rdi, rax
    call pmm_alloc_contig
    test rax, rax
    jz .text_oom
    mov r12, rax                    ; workspace (page aligned)
    mov rdi, r12
    call text_self_test
    mov ebx, eax
    mov rdi, r12
    mov rsi, r13
    call pmm_free_contig
    mov eax, ebx
    jmp .text_report
.text_oom:
    mov eax, -1
.text_report:
    call boot_report
    boot_probe msg_rng_test, rng_self_test
    boot_probe msg_rtc_test, rtc_self_test
    boot_probe msg_sndtest, snd_self_test
    boot_probe msg_asym_test, crypto_asym_self_test
    boot_stack_probe msg_audio_test, codec_audio_self_test
    ; The AV1 decoder and encoder need a 64-byte aligned work area; TLSF
    ; payloads are 16-byte aligned, so 48 bytes of slack cover the round-up.
    mov rsi, msg_video_test
    call serial_print
    call video_self_test_workspace_bytes
    lea rdi, [rax + 48]
    call tlsf_alloc
    test rax, rax
    jz .video_oom
    mov r12, rax                    ; TLSF block
    lea rdi, [rax + 63]
    and rdi, -64
    mov esi, [cpu_caps]
    and esi, CAP_AVX2               ; AV1_SIMD_AVX2 = 1
    call video_self_test
    mov ebx, eax
    mov rdi, r12
    call tlsf_free
    mov eax, ebx
    jmp .video_report
.video_oom:
    mov eax, -1
.video_report:
    call boot_report
    ; The AV2 decoder's work area, likewise 64-byte aligned from TLSF.
    mov rsi, msg_av2_test
    call serial_print
    call av2_self_test_workspace_bytes
    lea rdi, [rax + 48]
    call tlsf_alloc
    test rax, rax
    jz .av2_oom
    mov r12, rax                    ; TLSF block
    lea rdi, [rax + 63]
    and rdi, -64
    call av2_self_test
    mov ebx, eax
    mov rdi, r12
    call tlsf_free
    mov eax, ebx
    jmp .av2_report
.av2_oom:
    mov eax, -1
.av2_report:
    call boot_report
    boot_stack_probe msg_tls_test, tls_self_test
    boot_probe msg_raster_test, raster_self_test
    boot_probe msg_render_test, render_self_test
    boot_probe msg_path_test, path_self_test
    boot_probe msg_font_test, font_self_test
    mov rsi, msg_image_cache_test
    call serial_print
    lea r9, [ui_fs_op]
    call image_cache_self_test
    call boot_report
    mov rsi, msg_toolchain_test
    call serial_print
    mov edi, (TC_WORKSPACE_SIZE + TOOLCHAIN_SELFTEST_SCRATCH_BYTES + 4095) / 4096
    call pmm_alloc_contig
    test rax, rax
    jz .toolchain_oom
    mov r12, rax
    sub rsp, TC_SELF_REQ_SIZE
    mov [rsp + TC_SELF_REQ_WS], r12
    mov qword [rsp + TC_SELF_REQ_WS_CAP], TC_WORKSPACE_SIZE
    lea rax, [r12 + TC_WORKSPACE_SIZE]
    mov [rsp + TC_SELF_REQ_SCRATCH], rax
    mov qword [rsp + TC_SELF_REQ_SCRATCH_CAP], TOOLCHAIN_SELFTEST_SCRATCH_BYTES
    mov rsi, rsp
    mov edi, toolchain_self_test
    call boot_test_on_stack
    add rsp, TC_SELF_REQ_SIZE
    mov r13d, eax
    mov rdi, r12
    mov esi, (TC_WORKSPACE_SIZE + TOOLCHAIN_SELFTEST_SCRATCH_BYTES + 4095) / 4096
    call pmm_free_contig
    mov eax, r13d
    jmp .toolchain_report
.toolchain_oom:
    mov eax, -1
.toolchain_report:
    call boot_report
    boot_probe msg_debugger_test, debugger_self_test
end if
    call lifecycle_coord_init
    mov rdi, lc_host_name
    mov esi, lc_host_name_len
    call fwcfg_find
    mov edi, eax                    ; file index, -1 when QEMU has no channel
    call lifecycle_host_set
    call app_init
    test eax, eax
    jnz .app_failed

    mov rsi, msg_ok
    call serial_print
    jmp workspace_start
.web_server_failed:
    mov rsi, msg_web_server_init
    call panic
.image_cache_failed:
    mov rsi, msg_image_cache_init
    call panic
.app_failed:
    mov rsi, msg_app_init
    call panic
.render_failed:
    mov rsi, msg_render_init
    call panic
.bad:
    mov rsi, msg_bad
    call serial_print
    jmp boot_done

boot_done:
    cli
    hlt
    jmp boot_done

if defined BOOT_DIAGNOSTICS
; Boot-only: edi = test entry, rsi = optional request. The test returns
; before its stack can be reclaimed. Returns eax = test status or -1.
boot_test_on_stack:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12, rsi
    mov edi, 16
    call pmm_alloc_contig
    test rax, rax
    jz .no_stack
    mov r13, rax
    mov rdi, r12
    mov r12, rsp
    lea rsp, [r13 + 65536]
    call rbx
    mov rsp, r12
    mov ebx, eax
    mov rdi, r13
    mov esi, 16
    call pmm_free_contig
    mov eax, ebx
    jmp .out
.no_stack:
    mov eax, -1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; r14 = hvm_start_info. Keep the PVH command line (cmdline_paddr, +24)
; for diagnostic switches; it is copied before boot memory is reused.
boot_copy_cmdline:
    mov rsi, [r14 + 24]
    test rsi, rsi
    jz .done
    mov rdi, boot_cmdline
    mov ecx, BOOT_CMDLINE_MAX - 1
.copy:
    lodsb
    test al, al
    jz .done
    stosb
    dec ecx
    jnz .copy
.done:
    ret

; Memory SMP stress (runtime/mem.asm): one participant task pinned to each
; AP, then the BSP's own share; mem_smp_stress waits for every participant.
; A spawn failure leaves APs missing, which mem_smp_stress reports as a join
; timeout.  -> eax 0 pass or the stress failure code.
boot_mem_smp:
    push rbx
    call mem_smp_stress_prepare
    mov ebx, 1
.spawn:
    cmp ebx, [cpu_count]
    jae .run
    lea rdi, [mem_smp_stress_ap]
    xor esi, esi
    xor edx, edx
    mov ecx, ebx
    xor r8d, r8d
    call sched_spawn
    test rax, rax
    jz .run
    inc ebx
    jmp .spawn
.run:
    call mem_smp_stress
    pop rbx
    ret

; "panic-under-lock": panic while this CPU holds serial_lock with the APs
; online. The panic path must still print and raise the pvpanic event.
boot_panic_injection:
    mov rdi, cmd_panic_under_lock
    call boot_switch
    test eax, eax
    jnz .inject
    ret
.inject:
    call serial_acquire
    mov rsi, msg_injected_panic
    jmp panic

; rdi = switch name -> eax 1 when the PVH command line equals it.
boot_switch:
    mov rsi, boot_cmdline
.cmp:
    mov al, [rsi]
    cmp al, [rdi]
    jne .no
    test al, al
    jz .yes
    inc rsi
    inc rdi
    jmp .cmp
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; Weighted sharing on one AP: three CPU-bound tasks pinned to logical CPU 1
; with weights 1024, 2048 and 4096 run for 1 s; each one's share of their
; total execution time must be within 2 percentage points of w / sum(w).
; Each task measures the time it executes itself (share_spin), apart from
; the scheduler's accounting, so time the scheduler bills wrongly (a host
; preemption of the vCPU) shows as a skewed share. The measure is time, not
; loop iterations: the scheduler divides CPU time, while a vCPU's
; instruction rate follows the host core it runs on (P- or E-core, SMT
; sibling load, clock frequency).
; -> eax 0 pass, 1 spawn failure, 2 share out of bounds, BOOT_ONE_CPU.
SHARE_GAP_NS = 10000               ; longer TSC step: not executed (hwlat's default threshold)
boot_sched_share:
    push rbx
    push r12
    cmp dword [cpu_count], 2
    jb .no_smp
    mov byte [share_stop], 0
    mov edi, SHARE_GAP_NS
    call ns_to_tsc_delta
    mov [share_gap], rax
    xor ebx, ebx
.spawn:
    cmp ebx, 3
    jae .run
    mov qword [share_runtime + rbx*8], 0
    lea rdi, [share_spin]
    lea rsi, [share_runtime + rbx*8]
    mov edx, 1024
    mov ecx, ebx
    shl edx, cl
    mov ecx, 1
    xor r8d, r8d
    call sched_spawn
    test rax, rax
    jz .spawn_fail
    inc ebx
    jmp .spawn
.run:
    mov rdi, 1000000000
    call time_sleep_ns
    mov byte [share_stop], 1
    mov rax, [share_runtime]
    add rax, [share_runtime + 8]
    add rax, [share_runtime + 16]
    test rax, rax
    jz .bad
    mov r12, rax                    ; total
    ; report the measured per-mille shares
    xor ebx, ebx
.report:
    cmp ebx, 3
    jae .reported
    mov rax, [share_runtime + rbx*8]
    mov ecx, 1000
    mul rcx
    div r12
    call serial_hex32
    mov al, ' '
    call serial_putc
    inc ebx
    jmp .report
.reported:
    mov al, 10
    call serial_putc
    xor ebx, ebx
.check:
    cmp ebx, 3
    jae .pass
    ; share per-mille = runtime * 1000 / total; expected 1000 * 2^i / 7
    mov rax, [share_runtime + rbx*8]
    mov ecx, 1000
    mul rcx
    div r12
    mov ecx, [share_expect + rbx*4]
    sub eax, ecx
    cdq
    xor eax, edx
    sub eax, edx
    cmp eax, 20
    ja .bad
    inc ebx
    jmp .check
.pass:
    xor eax, eax
    jmp .out
.spawn_fail:
    mov byte [share_stop], 1
    mov eax, 1
    jmp .out
.bad:
    mov eax, 2
    jmp .out
.no_smp:
    mov eax, BOOT_ONE_CPU
.out:
    pop r12
    pop rbx
    ret

; Cross-CPU clock order (platform/time.asm relies on KVM keeping the TSC
; synchronised). For each AP a pinned task and the BSP alternate
; TIME_SMP_ROUNDS times: one side publishes its time_now_ns, the other reads
; its own clock after observing the publication; it must not be earlier.
; eax = 0, 1 spawn failed, 2 order violated, 3 single CPU, 4 AP silent 1 s,
; BOOT_ONE_CPU.
TIME_SMP_ROUNDS = 1000
boot_time_smp:
    push rbx
    push r12
    push r13
    push r14
    cmp dword [cpu_count], 2
    jb .no_smp
    mov ebx, 1
.cpu:
    cmp ebx, [cpu_count]
    jae .pass
    mov qword [tsmp_seq], 0
    mov byte [tsmp_bad], 0
    lea rdi, [tsmp_ap]
    xor esi, esi
    xor edx, edx
    mov ecx, ebx
    xor r8d, r8d
    call sched_spawn
    test rax, rax
    jz .spawn_fail
    xor r12d, r12d
.round:
    call time_now_ns
    mov [tsmp_value], rax
    lea rax, [r12 * 2 + 1]
    mov [tsmp_seq], rax              ; TSO: the value is visible first
    lea r13, [r12 * 2 + 2]
    call time_now_ns
    lea r14, [rax + 1000000000]
.wait:
    cmp [tsmp_seq], r13
    je .reply
    pause
    call time_now_ns
    cmp rax, r14
    jb .wait
    mov eax, 4
    jmp .out
.reply:
    call time_now_ns
    cmp rax, [tsmp_value]
    jb .bad
    inc r12d
    cmp r12d, TIME_SMP_ROUNDS
    jb .round
    cmp byte [tsmp_bad], 0
    jne .bad
    inc ebx
    jmp .cpu
.pass:
    xor eax, eax
    jmp .out
.spawn_fail:
    mov eax, 1
    jmp .out
.bad:
    mov eax, 2
    jmp .out
.no_smp:
    mov eax, BOOT_ONE_CPU
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; AP side of boot_time_smp: answer TIME_SMP_ROUNDS publications.
tsmp_ap:
    push rbx
    xor ebx, ebx
.round:
    lea rcx, [rbx * 2 + 1]
.wait:
    cmp [tsmp_seq], rcx
    je .take
    pause
    jmp .wait
.take:
    call time_now_ns
    cmp rax, [tsmp_value]
    jae .ordered
    mov byte [tsmp_bad], 1
.ordered:
    mov [tsmp_value], rax
    lea rcx, [rbx * 2 + 2]
    mov [tsmp_seq], rcx
    inc ebx
    cmp ebx, TIME_SMP_ROUNDS
    jb .round
    pop rbx
    ret

; Console line integrity (platform/console.asm task line assembly): three
; tasks, two sharing AP 1 and one on AP 2 (all on AP 1 with two CPUs; the
; BSP runs the boot checks and no task meanwhile), each write CLINE_LINES
; lines "console line T <i> <~i>" from five writer calls, yielding between
; the parts.  tests/boot_probe.c requires every line whole and present
; once.  eax = 0, 1 spawn failed, 2 not done in 5 s, BOOT_ONE_CPU.
CLINE_LINES = 64
boot_console_lines:
    push rbx
    push r12
    push r13
    mov eax, BOOT_ONE_CPU
    cmp dword [cpu_count], 2
    jb .out
    mov dword [cline_done], 0
    mov r12d, 1                     ; the shared CPU
    mov r13d, 1
    cmp dword [cpu_count], 3
    jb .spawn
    mov r13d, 2
.spawn:
    xor ebx, ebx
.next:
    cmp ebx, 3
    jae .wait
    lea rdi, [cline_writer]
    lea esi, [rbx + 'A']
    mov edx, 1024
    mov ecx, r12d
    cmp ebx, 2
    jne .cpu
    mov ecx, r13d
.cpu:
    xor r8d, r8d
    call sched_spawn
    test rax, rax
    jz .spawn_fail
    inc ebx
    jmp .next
.wait:
    mov ebx, 500
.poll:
    cmp dword [cline_done], 3
    je .pass
    dec ebx
    jz .late
    mov rdi, 10000000
    call time_sleep_ns
    jmp .poll
.pass:
    xor eax, eax
    jmp .out
.spawn_fail:
    mov eax, 1
    jmp .out
.late:
    mov eax, 2
.out:
    pop r13
    pop r12
    pop rbx
    ret

cline_writer:                       ; rdi = tag byte
    push rbx
    push r12
    sub rsp, 8
    mov r12d, edi
    xor ebx, ebx
.line:
    cmp ebx, CLINE_LINES
    jae .done
    mov rsi, msg_cline
    call serial_print
    mov eax, r12d
    call serial_putc
    mov al, ' '
    call serial_putc
    mov eax, ebx
    call serial_hex32
    call sched_yield
    mov al, ' '
    call serial_putc
    mov eax, ebx
    not eax
    call serial_hex32
    call sched_yield
    mov al, 10
    call serial_putc
    inc ebx
    jmp .line
.done:
    lock inc dword [cline_done]
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = execution time accumulator (TSC ticks). Reads the TSC in a tight
; loop and adds each step of at most share_gap ticks; a longer step is time
; this task did not execute (another task ran, or its vCPU was held off a
; host CPU) - the gap detection of Linux's hardware latency detector
; (kernel/trace/trace_hwlat.c). An interrupt shorter than the gap counts as
; the task's time, as it does in the scheduler's charge.
share_spin:
    mov rsi, [share_gap]
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r8, rax                     ; previous reading
.loop:
    cmp byte [share_stop], 0
    jne .done
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov rcx, rax
    sub rcx, r8
    mov r8, rax
    cmp rcx, rsi
    ja .loop
    add [rdi], rcx
    jmp .loop
.done:
    ret

; Two tasks pinned to CPU 1 each load a distinct pattern into ymm0-ymm14,
; then alternate through sched_yield YMM_ROUNDS times, comparing all 15
; registers against their pattern after every switch.  Timer preemption adds
; further switches.  Proves ctx_switch's XSAVEOPT/XRSTOR keeps AVX state per
; task.  -> eax 0 pass, 1 spawn failure, 2 corrupted register, BOOT_ONE_CPU,
; 4 no AVX2, 5 timeout.
YMM_ROUNDS = 5000                   ; per task: 10000 switches in total
boot_sched_ymm:
    push rbx
    cmp dword [cpu_count], 2
    jb .no_smp
    test dword [cpu_caps], CAP_AVX2
    je .no_avx
    mov dword [ymm_done], 0
    mov byte [ymm_bad], 0
    xor ebx, ebx
.spawn:
    cmp ebx, 2
    jae .wait
    lea rdi, [ymm_task]
    mov esi, ebx
    xor edx, edx
    mov ecx, 1
    xor r8d, r8d
    call sched_spawn
    test rax, rax
    jz .spawn_fail
    inc ebx
    jmp .spawn
.wait:
    call time_now_ns
    mov rbx, 5000000000
    add rbx, rax
.poll:
    cmp dword [ymm_done], 2
    je .finished
    mov rdi, 1000000
    call time_sleep_ns
    call time_now_ns
    cmp rax, rbx
    jb .poll
    mov eax, 5
    jmp .out
.finished:
    xor eax, eax
    cmp byte [ymm_bad], 0
    je .out
    mov eax, 2
    jmp .out
.spawn_fail:
    mov eax, 1
    jmp .out
.no_smp:
    mov eax, BOOT_ONE_CPU
    jmp .out
.no_avx:
    mov eax, 4
.out:
    pop rbx
    ret

; rdi = task index 0/1 selecting its 15 x 32-byte pattern in ymm_pattern.
ymm_task:
    push rbx
    push r12
    imul rbx, rdi, 15 * 32
    lea rbx, [ymm_pattern + rbx]
    vmovdqu ymm0, [rbx + 0 * 32]
    vmovdqu ymm1, [rbx + 1 * 32]
    vmovdqu ymm2, [rbx + 2 * 32]
    vmovdqu ymm3, [rbx + 3 * 32]
    vmovdqu ymm4, [rbx + 4 * 32]
    vmovdqu ymm5, [rbx + 5 * 32]
    vmovdqu ymm6, [rbx + 6 * 32]
    vmovdqu ymm7, [rbx + 7 * 32]
    vmovdqu ymm8, [rbx + 8 * 32]
    vmovdqu ymm9, [rbx + 9 * 32]
    vmovdqu ymm10, [rbx + 10 * 32]
    vmovdqu ymm11, [rbx + 11 * 32]
    vmovdqu ymm12, [rbx + 12 * 32]
    vmovdqu ymm13, [rbx + 13 * 32]
    vmovdqu ymm14, [rbx + 14 * 32]
    mov r12d, YMM_ROUNDS
.round:
    call sched_yield
    irp r, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14 {
        vpxor ymm15, ymm#r, [rbx + r * 32]
        vptest ymm15, ymm15
        jnz .bad
    }
    dec r12d
    jnz .round
    jmp .done
.bad:
    mov byte [ymm_bad], 1
.done:
    vzeroupper
    lock inc dword [ymm_done]
    pop r12
    pop rbx
    ret

; sched_spawn_deadline admits before the first wake: a 1 ms / 5.333 ms task
; on CPU 1 raises the admitted utilisation by 187 per mille while it lives,
; runs, and releases it on exit; a 5 ms / 5.333 ms request on top would
; exceed CBS_LIMIT and must return 0 with the total unchanged.
; -> eax 0 pass, 1 admitted spawn failed, 2 wrong utilisation, 3 over-limit
; spawn accepted, 4 task did not run, 5 bandwidth not released, BOOT_ONE_CPU.
DL_BUDGET_NS = 1000000
DL_PERIOD_NS = 5333333
boot_sched_deadline:
    push rbx
    push r12
    cmp dword [cpu_count], 2
    jb .no_smp
    mov ebx, [sched_cbs_used]
    mov byte [dl_ran], 0
    mov byte [dl_release], 0
    lea rdi, [dl_task]
    xor esi, esi
    mov edx, DL_BUDGET_NS
    mov ecx, DL_PERIOD_NS
    mov r8d, 1
    lea r9, [msg_deadline_name]
    call sched_spawn_deadline
    test rax, rax
    jz .spawn_fail
    lea eax, [rbx + 187]
    cmp [sched_cbs_used], eax
    jne .util
    lea rdi, [dl_task]
    xor esi, esi
    mov edx, 5000000
    mov ecx, DL_PERIOD_NS
    mov r8d, 1
    lea r9, [msg_deadline_name]
    call sched_spawn_deadline
    test rax, rax
    jnz .over
    lea eax, [rbx + 187]
    cmp [sched_cbs_used], eax
    jne .util
    call time_now_ns
    mov r12, 1000000000
    add r12, rax
.wait_run:
    cmp byte [dl_ran], 0
    jne .ran
    mov rdi, 1000000
    call time_sleep_ns
    call time_now_ns
    cmp rax, r12
    jb .wait_run
    mov eax, 4
    jmp .out
.ran:
    mov byte [dl_release], 1
    call time_now_ns
    mov r12, 1000000000
    add r12, rax
.wait_exit:
    cmp [sched_cbs_used], ebx
    je .pass
    mov rdi, 1000000
    call time_sleep_ns
    call time_now_ns
    cmp rax, r12
    jb .wait_exit
    mov eax, 5
    jmp .out
.pass:
    xor eax, eax
    jmp .out
.spawn_fail:
    mov eax, 1
    jmp .out
.util:
    mov byte [dl_release], 1
    mov eax, 2
    jmp .out
.over:
    mov byte [dl_release], 1
    mov eax, 3
    jmp .out
.no_smp:
    mov eax, BOOT_ONE_CPU
.out:
    pop r12
    pop rbx
    ret

; Deadline task: report it ran, then yield each period until released.
dl_task:
    mov byte [dl_ran], 1
.wait:
    cmp byte [dl_release], 0
    jne .done
    call sched_yield
    jmp .wait
.done:
    ret

; eax = probe result; preserve the numeric failure reason across printing.
boot_report:
    test eax, eax
    jnz .not_pass
    mov rsi, msg_pass
    jmp serial_print
.not_pass:
    cmp eax, BOOT_ONE_CPU
    jne .fail
    mov rsi, msg_one_cpu
    jmp serial_print
.fail:
    push rax
    mov rsi, msg_fail
    call serial_print
    pop rax
    call serial_hex32
    mov al, 10
    jmp serial_putc
end if

map_kernel:
    push r12
    push r13
    mov r12, _kernel_start
    mov r13, [kernel_end_round]
.loop:
    cmp r12, r13
    jae .done
    mov rsi, PG_P + PG_RW + PG_NX
    cmp r12, _text_start
    jb .set
    cmp r12, _text_end
    jae .rodata
    mov rsi, PG_P
    jmp .set
.rodata:
    cmp r12, _rodata_end
    jae .set
    mov rsi, PG_P + PG_NX
.set:
    mov rdi, r12
    mov rdx, rsi
    mov rsi, r12
    call map_4k_required
    add r12, 4096
    jmp .loop
.done:
    pop r13
    pop r12
    ret

map_ram:
    push r12
    push r13
    push r14
    xor r14d, r14d
.extent:
    cmp r14d, [boot_range_count]
    jae .done
    mov eax, r14d
    shl eax, 4
    mov r12, [boot_ranges + rax]
    mov r13, [boot_ranges + rax + 8]
    cmp r12, [kernel_end_round]
    cmovb r12, [kernel_end_round]
.page:
    cmp r12, r13
    jae .next
    test r12d, 0x1FFFFF
    jnz .small
    lea rax, [r12 + 0x200000]
    cmp rax, r13
    ja .small
    mov rdi, r12
    mov rsi, PG_P + PG_RW + PG_NX
    call map_2m
    add r12, 0x200000
    jmp .page
.small:
    mov rdi, r12
    mov rsi, r12
    mov rdx, PG_P + PG_RW + PG_NX
    call map_4k_required
    add r12, 4096
    jmp .page
.next:
    inc r14d
    jmp .extent
.done:
    pop r14
    pop r13
    pop r12
    ret

; ------------------------------------------------------------- read-only ----
section '.rodata'
msg_pvh:       db "PVH start_info magic/version ", 0
msg_memmap:    db "memmap entries ", 0
msg_free:      db "PMM free pages ", 0
msg_buddy_after_map: db "buddy after map ", 0
msg_buddy_init_check: db "buddy after init ", 0
msg_time:      db "time init", 10, 0
msg_render_init: db "renderer init failed (built-in faces or frame memory)", 10, 0
msg_image_cache_init: db "image cache init failed", 10, 0
msg_app_init:  db "notebook view init failed (layout cache or builders)", 10, 0
if defined BOOT_DIAGNOSTICS
msg_memtest:   db "mem self-test ", 0
msg_timetest:  db "time self-test ", 0
msg_blktest:   db "blk self-test ", 0
msg_blk_timeout_test: db "blk timeout self-test ", 0
msg_fstest:    db "fs self-test ", 0
msg_backup_test: db "backup self-test ", 0
msg_cryptotest: db "crypto self-test ", 0
msg_codec_test: db "codec self-test ", 0
msg_text_test: db "text self-test ", 0
msg_rng_test:  db "rng self-test ", 0
msg_rtc_test:  db "rtc self-test ", 0
msg_sndtest:   db "sound self-test ", 0
msg_asym_test: db "asym self-test ", 0
msg_audio_test: db "audio codec self-test ", 0
msg_video_test: db "video self-test ", 0
msg_av2_test:  db "av2 self-test ", 0
msg_tls_test:  db "tls self-test ", 0
msg_toolchain_test: db "toolchain self-test ", 0
msg_debugger_test: db "debugger self-test ", 0
msg_raster_test: db "raster self-test ", 0
msg_display_selftest: db "display resize self-test ", 0
msg_capture_selftest: db "display capture self-test ", 0
msg_recovery_selftest: db "display recovery self-test ", 0
msg_render_test: db "render self-test ", 0
msg_path_test: db "path self-test ", 0
msg_font_test: db "font self-test ", 0
msg_image_cache_test: db "image cache self-test ", 0
end if
msg_fwcfg:     db "fw_cfg files ", 0
msg_pvpanic:   db "pvpanic cap ", 0
msg_vmgenid:   db "vmgenid ", 0
if defined BOOT_DIAGNOSTICS
msg_pass:      db "PASS", 10, 0
msg_one_cpu:   db "SKIP one CPU", 10, 0
cmd_panic_under_lock: db "panic-under-lock", 0
cmd_blk_timeout: db "blk-timeout", 0
msg_mem_smp_test: db "mem smp self-test ", 0
msg_share_test: db "sched share self-test ", 0
msg_ymm_test:   db "sched ymm self-test ", 0
msg_deadline_test: db "sched deadline self-test ", 0
msg_deadline_name: db "deadline-check", 0
ymm_pattern:
    repeat 2 * 15 * 4
        dd (0x7F4A7C15 * % + 0x01234567) and 0xFFFFFFFF, 0x9E3779B9 xor (% shl 8)
    end repeat
msg_time_smp_test: db "time smp self-test ", 0
msg_lines_test: db "console lines self-test ", 0
msg_cline:     db "console line ", 0
share_expect: dd 143, 286, 571
msg_injected_panic: db "PANIC injected under serial lock", 10, 0
msg_fail:      db "FAIL ", 0
end if
msg_map:       db "identity map CR3 ", 0
msg_ok:        db "ok", 10, 0
msg_web_server_init: db "web server: listener table full or static body encoding failed", 10, 0
lc_host_name:  db LC_HOST_FWCFG_NAME
lc_host_name_len = $ - lc_host_name
msg_bad:       db "bad start_info", 10, 0

; ------------------------------------------------------------------- BSS ----
section '.bss' writeable align 4096
align 16
boot_range_count: rd 1
if defined BOOT_DIAGNOSTICS
BOOT_CMDLINE_MAX = 64
boot_cmdline:     rb BOOT_CMDLINE_MAX
align 8
ymm_done:         rd 1             ; boot_sched_ymm: tasks finished
ymm_bad:          rb 1             ; boot_sched_ymm: a register changed
dl_ran:           rb 1             ; boot_sched_deadline: task ran
dl_release:       rb 1             ; boot_sched_deadline: task may exit
align 8
share_runtime:    rq 3               ; boot_sched_share: TSC ticks each task executed
share_gap:        rq 1               ; SHARE_GAP_NS in TSC ticks
tsmp_seq:         rq 1               ; boot_time_smp turn: odd BSP, even AP
tsmp_value:       rq 1               ; last published time_now_ns
cline_done:       rd 1               ; boot_console_lines writers finished
share_stop:       rb 1
tsmp_bad:         rb 1
end if
align 16
boot_ranges:       rq BOOT_MAP_LIMIT * 2
boot_sort_scratch: rq BOOT_MAP_LIMIT * 2
kernel_end_round: rq 1
