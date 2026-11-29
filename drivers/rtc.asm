; rtc.asm - virtio-rtc wall-clock reader and monotonic association.
;
; time_now_ns (the HPET-calibrated TSC, platform/time.asm) remains the
; monotonic scheduler clock.  This driver supplies wall time
; as an epoch value plus a monotonic association and uncertainty bound; it is
; refreshed on demand, never used as a scheduler time base.

format ELF64
use64

include 'defs.inc'
include 'drivers/virtio.inc'

extrn pci_rtc_dev
extrn pci_found_rtc
extrn virtio_init
extrn virtio_setup_queue
extrn virtio_desc_alloc_n
extrn virtio_desc_addr
extrn virtio_submit
extrn virtio_await
extrn virtio_reset_device
extrn time_now_ns
extrn serial_print
extrn serial_putc
extrn serial_hex64

public rtc_init
public rtc_wall_ns
public rtc_ready
public rtc_clock_type
if defined BOOT_DIAGNOSTICS
public rtc_self_test
end if
public rtc_invalidate

RTC_TIMEOUT_NS     = 1000000000     ; one control request
RTC_REQ_CFG        = 0x1000
RTC_REQ_CLOCK_CAP  = 0x1001
RTC_REQ_READ       = 0x0001
RTC_TYPE_UTC       = 0

section '.text' executable
rtc_init:
    push rbx
    push r12
    cmp byte [pci_found_rtc], 0
    je .absent
    call rtc_device_start

    ; CFG: discover how many clocks exist
    mov rdi, rtc_req
    xor eax, eax
    mov ecx, 8
    rep stosq
    mov word [rtc_req], RTC_REQ_CFG
    mov edi, 8
    mov esi, 16
    call rtc_request
    test eax, eax
    jnz .absent
    movzx ebx, word [rtc_resp + 8]
    test ebx, ebx
    jz .absent

    ; CLOCK_CAP for clock 0
    mov rdi, rtc_req
    xor eax, eax
    mov ecx, 8
    rep stosq
    mov word [rtc_req], RTC_REQ_CLOCK_CAP
    mov word [rtc_req + 8], 0
    mov edi, 16
    mov esi, 16
    call rtc_request
    test eax, eax
    jnz .absent
    mov al, [rtc_resp + 8]
    mov [rtc_type], al
    cmp al, RTC_TYPE_UTC
    jne .absent
    mov byte [rtc_is_ready], 1
    call rtc_refresh
    test eax, eax
    jnz .absent
    mov rsi, msg_rtc_ready
    call serial_print
    mov rax, [rtc_wall]
    call serial_hex64
    mov al, 10
    call serial_putc
    xor eax, eax
    pop r12
    pop rbx
    ret
.absent:
    mov byte [rtc_is_ready], 0
    mov rsi, msg_rtc_absent
    call serial_print
    xor eax, eax
    pop r12
    pop rbx
    ret

; Bring up the request queue (boot and after a reset). virtio-rtc exposes no
; MSI-X table on q35, so DRIVER_OK is set without enabling MSI-X and requests
; complete by used-ring polling in virtio_await (a vectorless queue).
rtc_device_start:
    mov rdi, pci_rtc_dev
    xor esi, esi
    call virtio_init
    mov rdi, pci_rtc_dev
    xor esi, esi
    xor r8d, r8d                    ; interrupts on the BSP
    call virtio_setup_queue
    mov rax, [pci_rtc_dev + PCI_COMMON]
    or byte [rax + 0x14], 4         ; DRIVER_OK
    ret

; edi request length, esi response length -> eax 0 ok, -1 transport/status.
; One request (rtc_vreq naming rtc_req/rtc_resp) at a time, owned by the
; single rtc client context. A request that misses RTC_TIMEOUT_NS resets the
; device, which retires it, before rtc_req/rtc_resp are reused.
rtc_request:
    push rbx
    push r12
    push r13
    mov r12d, edi
    mov r13d, esi
    mov rdi, pci_rtc_dev
    xor esi, esi
    mov edx, 2
    lea rcx, [rtc_heads]
    call virtio_desc_alloc_n
    test eax, eax
    jz .fail
    mov eax, [rtc_heads]
    mov [rtc_vreq + VR_HEAD], eax
    mov dword [rtc_vreq + VR_FLAGS], 0
    mov rdi, pci_rtc_dev
    xor esi, esi
    mov edx, eax
    call virtio_desc_addr
    lea rdx, [rtc_req]
    mov [rax + 0], rdx
    mov [rax + 8], r12d
    mov word [rax + 12], VIRTQ_DESC_F_NEXT
    mov edx, [rtc_heads + 4]
    mov [rax + 14], dx
    mov rdi, pci_rtc_dev
    xor esi, esi
    call virtio_desc_addr
    lea rdx, [rtc_resp]
    mov [rax + 0], rdx
    mov [rax + 8], r13d
    mov word [rax + 12], VIRTQ_DESC_F_WRITE
    mov word [rax + 14], 0
    mov rdi, pci_rtc_dev
    xor esi, esi
    lea rdx, [rtc_vreq]
    call virtio_submit
    call time_now_ns
    mov rcx, RTC_TIMEOUT_NS
    add rcx, rax
    mov rdi, pci_rtc_dev
    xor esi, esi
    lea rdx, [rtc_vreq]
    call virtio_await
    cmp eax, VIO_OK
    jne .reset
    cmp byte [rtc_resp], 0
    jne .fail
    xor eax, eax
    jmp .out
.reset:
    cmp eax, VIO_ECANCELED
    je .fail                        ; already retired by a reset
    mov rsi, msg_rtc_reset
    call serial_print
    mov rdi, pci_rtc_dev
    call virtio_reset_device
    call rtc_device_start
.fail:
    mov eax, -1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; Read clock 0 and associate it with the monotonic counter midpoint.
rtc_refresh:
    push rbx
    push r12
    push r13
    cmp byte [rtc_is_ready], 0
    je .fail
    mov rdi, rtc_req
    xor eax, eax
    mov ecx, 8
    rep stosq
    mov word [rtc_req], RTC_REQ_READ
    mov word [rtc_req + 8], 0
    call time_now_ns
    mov r12, rax
    mov edi, 16
    mov esi, 16
    call rtc_request
    test eax, eax
    jnz .fail
    mov r13, [rtc_resp + 8]
    call time_now_ns
    sub rax, r12
    shr rax, 1
    add rax, 1000000                 ; 1 ms residual host/sampling error
    mov [rtc_uncertainty], rax
    add r12, rax
    mov [rtc_wall], r13
    mov [rtc_assoc], r12
    mov byte [rtc_valid], 1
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

; rdi = out epoch nanoseconds -> eax 0 ok, -1 invalid
rtc_wall_ns:
    push rbx
    push r12
    mov r12, rdi
    cmp byte [rtc_is_ready], 0
    je .fail
    cmp byte [rtc_valid], 0
    je .refresh
    ; refresh if older than one second of monotonic time
    call time_now_ns
    mov rbx, rax
    sub rax, [rtc_assoc]
    cmp rax, 1000000000
    jb .have
.refresh:
    call rtc_refresh
    test eax, eax
    jnz .fail
    call time_now_ns
    mov rbx, rax
.have:
    mov rax, rbx
    sub rax, [rtc_assoc]
    add rax, [rtc_wall]
    mov [r12], rax
    xor eax, eax
    pop r12
    pop rbx
    ret
.fail:
    mov eax, -1
    pop r12
    pop rbx
    ret

rtc_ready:
    movzx eax, byte [rtc_is_ready]
    ret

; Discard the monotonic/wall association.  The next rtc_wall_ns call performs
; a fresh read, so a resume/clone cannot reuse a pre-suspend offset.
rtc_invalidate:
    mov byte [rtc_valid], 0
    xor eax, eax
    ret

rtc_clock_type:
    movzx eax, byte [rtc_type]
    ret

if defined BOOT_DIAGNOSTICS
rtc_self_test:
    push rbx
    push r12
    cmp byte [rtc_is_ready], 0
    je .f1
    lea rdi, [rtc_test_out]
    call rtc_wall_ns
    test eax, eax
    jnz .f2
    mov rax, [rtc_test_out]
    test rax, rax
    jz .f3
    ; a second sample must not move backwards beyond uncertainty
    mov rbx, rax
    call rtc_refresh
    test eax, eax
    jnz .f4
    lea rdi, [rtc_test_out]
    call rtc_wall_ns
    test eax, eax
    jnz .f5
    mov r12, [rtc_test_out]
    mov rax, rbx
    sub rax, r12
    cmp rax, 1000000000
    jbe .sample_ok
    cmp rax, -1000000000
    jae .sample_ok
    jmp .f6
.sample_ok:
    xor eax, eax
    jmp .ret
.f1: mov eax, 1
    jmp .ret
.f2: mov eax, 2
    jmp .ret
.f3: mov eax, 3
    jmp .ret
.f4: mov eax, 4
    jmp .ret
.f5: mov eax, 5
    jmp .ret
.f6:
    mov rsi, msg_rtc_back
    call serial_print
    mov rax, rbx
    call serial_hex64
    mov al, ' '
    call serial_putc
    mov rax, r12
    call serial_hex64
    mov al, 10
    call serial_putc
    mov eax, 6
    jmp .ret
.ret:
    pop r12
    pop rbx
    ret
end if

section '.rodata'
msg_rtc_ready:  db "rtc: wall clock ns ", 0
msg_rtc_absent: db "rtc: unavailable", 10, 0
msg_rtc_reset:  db "rtc: request failed; device reset", 10, 0
if defined BOOT_DIAGNOSTICS
msg_rtc_back:   db "rtc samples: ", 0
end if

section '.bss' writeable align 16
rtc_is_ready:   rb 1
rtc_heads:      rd 2
rtc_valid:      rb 1
rtc_type:       rb 1
align 16
rtc_wall:        rq 1
rtc_assoc:       rq 1
rtc_uncertainty: rq 1
rtc_req:         rb 64
rtc_resp:        rb 64
rtc_vreq:        rb VR_SIZE
if defined BOOT_DIAGNOSTICS
rtc_test_out:    rq 1
end if
