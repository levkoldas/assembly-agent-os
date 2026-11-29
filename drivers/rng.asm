; rng.asm - virtio-rng entropy source and HMAC-DRBG (SP 800-90A).
;
; The host RNG is trusted under the QEMU threat model but is still rate
; limited; the guest therefore seeds a deterministic generator and never
; manufactures entropy from timing values.
;
; Ownership: drbg_ctx, rng_reseed_buf and rng_req belong to the single rng
; client context (boot, then the workspace task); rng_gated is written by the
; lifecycle coordinator on that same task.

format ELF64
use64

include 'defs.inc'
include 'lib/crypto/hmac_drbg.inc'
include 'drivers/virtio.inc'

extrn pci_rng_dev
extrn pci_found_rng
extrn virtio_init
extrn virtio_setup_queue
extrn virtio_finish
extrn virtio_desc_alloc_n
extrn virtio_desc_addr
extrn virtio_submit
extrn virtio_await
extrn virtio_reset_device
extrn time_now_ns
extrn hmac_drbg_init
extrn hmac_drbg_reseed
extrn hmac_drbg_generate
extrn serial_print
if defined BOOT_DIAGNOSTICS
extrn serial_putc
extrn serial_hex64
end if

public rng_init
public rng_bytes
public rng_seeded
if defined BOOT_DIAGNOSTICS
public rng_self_test
end if
public rng_wall_entropy
public rng_reseed
public rng_quiesce
public rng_resume

RNG_TIMEOUT_NS = 2000000000         ; one entropy request

section '.text' executable
rng_init:
    cmp byte [pci_found_rng], 0
    je .absent
    call rng_device_start
    mov byte [rng_dev], 1
    mov rsi, msg_rng_ready
    call serial_print
    ret
.absent:
    mov rsi, msg_rng_absent
    call serial_print
    ret

; Bring up the request queue (boot and after a reset).
rng_device_start:
    mov rdi, pci_rng_dev
    xor esi, esi
    call virtio_init
    mov rdi, pci_rng_dev
    xor esi, esi
    xor r8d, r8d                    ; interrupts on the BSP
    call virtio_setup_queue
    mov rdi, pci_rng_dev
    jmp virtio_finish

; rdi = borrowed physical output span, rsi = length -> eax 0 or -1.
; One request (rng_req) at a time; the device owns the span while it is
; submitted. A request that misses RNG_TIMEOUT_NS or returns an impossible
; length resets the device (retiring the request) before the span is
; returned to the caller; the call then fails with -1 and the device stays
; usable. On failure the span may be partially written.
rng_entropy:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    cmp byte [rng_dev], 0
    je .fail
    test r13, r13
    jz .ok
.loop:
    mov r15, r13
    cmp r15, 2048
    jbe .chunk
    mov r15, 2048
.chunk:
    mov rdi, pci_rng_dev
    xor esi, esi
    mov edx, 1
    lea rcx, [rng_req + VR_HEAD]
    call virtio_desc_alloc_n
    test eax, eax
    jz .fail
    mov rdi, pci_rng_dev
    xor esi, esi
    mov edx, [rng_req + VR_HEAD]
    call virtio_desc_addr
    mov [rax + 0], r12
    mov [rax + 8], r15d
    mov word [rax + 12], VIRTQ_DESC_F_WRITE
    mov word [rax + 14], 0
    mov dword [rng_req + VR_FLAGS], 0
    mov rdi, pci_rng_dev
    xor esi, esi
    lea rdx, [rng_req]
    call virtio_submit
    call time_now_ns
    mov rcx, RNG_TIMEOUT_NS
    add rcx, rax
    mov rdi, pci_rng_dev
    xor esi, esi
    lea rdx, [rng_req]
    call virtio_await
    cmp eax, VIO_OK
    jne .reset
    test edx, edx                   ; the device must supply at least one byte
    jz .fail
    cmp edx, r15d
    ja .fail
    add r12, rdx
    sub r13, rdx
    jnz .loop
.ok:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.reset:
    cmp eax, VIO_ECANCELED
    je .fail                        ; already retired by a reset
    mov rsi, msg_rng_reset
    call serial_print
    mov rdi, pci_rng_dev
    call virtio_reset_device
    call rng_device_start
.fail:
    mov eax, -1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Refresh the DRBG from the host entropy source. eax 0 ok, -1 unavailable.
rng_reseed:
    lea rdi, [rng_reseed_buf]
    mov esi, 64
    call rng_entropy
    test eax, eax
    jnz .fail_clear
    cmp byte [drbg_ready], 0
    je .init
    lea rdi, [drbg_ctx]
    lea rsi, [rng_reseed_buf]
    mov edx, 64
    call hmac_drbg_reseed
    jmp .check
.init:
    lea rdi, [drbg_ctx]
    lea rsi, [rng_reseed_buf]
    mov edx, 64
    call hmac_drbg_init
    test eax, eax
    jnz .fail_clear
    mov byte [drbg_ready], 1
.check:
    test eax, eax
    jnz .fail_clear
    lea rdi, [rng_reseed_buf]
    xor eax, eax
    mov ecx, 8
    rep stosq
    xor eax, eax
    ret
.fail_clear:
    lea rdi, [rng_reseed_buf]
    xor eax, eax
    mov ecx, 8
    rep stosq
    mov eax, -1
    ret


; Seed the generator from the device if needed.
rng_ensure_seeded:
    cmp byte [drbg_ready], 0
    jne .done
    jmp rng_reseed
.done:
    ret

; rdi buffer, rsi length -> eax 0 ok / -1 no entropy
rng_bytes:
    cmp byte [rng_gated], 0
    jne .gated
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    call rng_ensure_seeded
    cmp byte [drbg_ready], 0
    je .fail
    lea rdi, [drbg_ctx]
    xor esi, esi
    xor edx, edx
    mov rcx, r12
    mov r8, r13
    call hmac_drbg_generate
    test eax, eax
    jnz .fail
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    mov eax, -1
    pop r13
    pop r12
    pop rbx
    ret
.gated:
    mov eax, -1
    ret

rng_seeded:
    movzx eax, byte [drbg_ready]
    ret

; No output is admitted while the lifecycle is not running.
rng_quiesce:
    mov byte [rng_gated], 1
    xor eax, eax
    ret

; Reseed the DRBG from host entropy before random output resumes. The
; lifecycle coordinator refreshes the VM generation id first. A failed
; reseed keeps the gate closed.
rng_resume:
    call rng_reseed
    test eax, eax
    jnz .fail
    mov byte [rng_gated], 0
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

rng_wall_entropy:
    jmp rng_entropy

if defined BOOT_DIAGNOSTICS
; ------------------------------------------------------------- self test ---
rng_self_test:
    push rbx
    push r12
    push r13
    push r14
    ; deterministic DRBG KAT (seed 00..1f, first two blocks)
    lea rdi, [drbg_ctx]
    lea rsi, [kat_seed]
    mov edx, 32
    call hmac_drbg_init
    test eax, eax
    jnz .f1
    lea rdi, [drbg_ctx]
    xor esi, esi
    xor edx, edx
    lea rcx, [kat_out]
    mov r8d, 64
    call hmac_drbg_generate
    lea rsi, [kat_expected]
    lea rdi, [kat_out]
    mov ecx, 64
    cld
    repe cmpsb
    jne .f1
    cmp byte [rng_dev], 0
    je .f2
    lea rdi, [seed_buf]
    mov esi, 64
    call rng_entropy
    test eax, eax
    jnz .f2
    mov rax, [seed_buf]
    cmp rax, [seed_buf + 8]
    je .f2
    mov byte [drbg_ready], 0
    call rng_ensure_seeded
    cmp byte [drbg_ready], 0
    je .f2
    xor eax, eax
    jmp .ret
.f1:
    mov rsi, msg_drbg_fail
    call serial_print
    mov rax, [kat_out + 0]
    call serial_hex64
    mov al, ' '
    call serial_putc
    mov rax, [kat_out + 8]
    call serial_hex64
    mov al, ' '
    call serial_putc
    mov rax, [kat_out + 16]
    call serial_hex64
    mov al, ' '
    call serial_putc
    mov rax, [kat_out + 24]
    call serial_hex64
    mov al, 10
    call serial_putc
    mov eax, 1
    jmp .ret
.f2:
    mov eax, 2
.ret:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
end if

section '.rodata'
msg_rng_ready:  db "rng: entropy device ready", 10, 0
msg_rng_absent: db "rng: no entropy device", 10, 0
msg_rng_reset:  db "rng: request failed; device reset", 10, 0
if defined BOOT_DIAGNOSTICS
msg_drbg_fail:  db "rng drbg KAT: ", 0
kat_seed:       db 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
                db 16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
kat_expected:   db 0x32,0x26,0x43,0x7d,0xd9,0xf9,0x8b,0x17
                db 0x59,0x1a,0xad,0x73,0x13,0x83,0x30,0x32
                db 0x13,0x43,0x9f,0x64,0xd0,0x29,0xa5,0x76
                db 0x4e,0x84,0xe3,0x62,0x56,0xdd,0xeb,0x79
                db 0xe2,0xd0,0xf9,0xbb,0xba,0xc0,0x52,0x0e
                db 0xf7,0x31,0x9a,0xc9,0x50,0x9d,0x6e,0x04
                db 0x75,0x9f,0x5c,0x7b,0xb2,0x32,0x4f,0x9c
                db 0x0c,0x61,0xe4,0x86,0x9c,0xd2,0xf2,0xa8
end if

section '.bss' writeable align 16
rng_dev: rb 1
drbg_ready:     rb 1
rng_gated:      rb 1
align 16
drbg_ctx:       rb DRBG_SIZE
rng_reseed_buf: rb 64
if defined BOOT_DIAGNOSTICS
seed_buf:       rb 128
kat_out:        rb 64
end if
align 8
; Entropy request; owned by the single rng client context (the workspace
; task, or boot before the scheduler starts), like drbg_ctx.
rng_req:        rb VR_SIZE
