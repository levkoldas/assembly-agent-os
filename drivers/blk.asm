; blk.asm - virtio-blk: read, write, flush, discard and write-zeroes requests.
;
; Multi-queue (virtio v1.2 section 5.2, VIRTIO_BLK_F_MQ): blk_nq request
; queues, min(num_queues, ACPI CPUs, 8); queue q's MSI-X vector targets CPU q
; once that CPU is up (blk_spread_irqs after SMP bring-up; CPU 0 before), and
; a request goes to queue [gs:CPU_ID] mod blk_nq, so completions mostly land
; on the submitting CPU and no queue lock is shared by every CPU.  Each
; request is a BLK_REQ
; record from blk_req_cache (runtime/mem.inc slab cache) with an embedded
; VREQ (drivers/virtio.inc); its chain is header -> data or segment -> status.
; Up to queue-size / 3 requests can be outstanding: blk_submit publishes a
; request and returns its record, blk_finish waits for it and releases it.
; The synchronous entry points are blk_submit + blk_finish.
;
; Ownership. A submitted record, its header/segment/status bytes and the
; caller's data buffer belong to the device until blk_finish returns. A
; request that misses its deadline (or meets a malformed used ring) is left
; abandoned with its buffers; blk_finish then resets the device, which
; retires every outstanding request (their blk_finish returns
; BLK_ECANCELED), re-initialises the queue, and only then releases the
; abandoned record and returns BLK_ETIMEDOUT/BLK_EIO to the caller, whose
; buffer is from then on idle.
;
; Concurrency. Submission and completion follow virtio.asm's per-queue
; lock.  blk_admit (MUTEX) serialises publication against device reset:
; blk_publish holds it while it claims descriptors and publishes, and a reset
; holds it from virtio_reset_device through queue re-initialisation.  Every
; request records blk_gen at publication; a waiter that times out resets the
; device only when blk_gen still equals its request's generation (otherwise
; another waiter's reset already retired it), then increments blk_gen.
; blk_sectors/blk_blocks/blk_nq are written once at init.

format ELF64
use64

include 'defs.inc'
include 'runtime/mem.inc'
include 'drivers/virtio.inc'

extrn pci_blk_dev
extrn virtio_init
extrn virtio_setup_queue
extrn virtio_finish
extrn virtio_desc_alloc_n
extrn virtio_desc_addr
extrn virtio_submit
extrn virtio_submit_quiet
extrn virtio_notify
extrn virtio_await
extrn virtio_reset_device
extrn virtio_queue_target
extrn mutex_lock
extrn mutex_unlock
extrn acpi_cpu_count
extrn cpu_count
extrn slab_alloc
extrn slab_free
extrn time_now_ns
extrn serial_print
extrn panic
if defined BOOT_DIAGNOSTICS
extrn virtio_inflight
extrn tlsf_alloc
extrn tlsf_free
extrn serial_putc
extrn serial_hex32
extrn serial_hex64
public blk_self_test
public blk_timeout_self_test
end if

public blk_init
public blk_spread_irqs
public blk_submit
public blk_submit_deferred
public blk_kick
public blk_finish
public blk_read
public blk_write
public blk_flush
public blk_discard
public blk_write_zeroes
public blk_sectors
public blk_blocks

include 'drivers/blk.inc'

VIRTIO_BLK_F_MQ = 12
VIRTIO_BLK_F_FLUSH = 9
VIRTIO_BLK_F_DISCARD = 13
VIRTIO_BLK_F_WRITE_ZEROES = 14
VIRTIO_F_EVENT_IDX = 29
BLK_FEATURES = (1 shl VIRTIO_BLK_F_MQ) or (1 shl VIRTIO_BLK_F_FLUSH) or (1 shl VIRTIO_BLK_F_DISCARD) or (1 shl VIRTIO_BLK_F_WRITE_ZEROES) or (1 shl VIRTIO_F_EVENT_IDX)
VIRTIO_BLK_S_OK     = 0
VIRTIO_BLK_S_UNSUPP = 2
BLK_CFG_DISCARD_SECTORS = 36
BLK_CFG_DISCARD_SEGMENTS = 40
BLK_CFG_ZERO_SECTORS = 48
BLK_CFG_ZERO_SEGMENTS = 52
BLK_CFG_NUM_QUEUES = 34             ; u16, valid with VIRTIO_BLK_F_MQ
BLK_QUEUES_MAX = 8                  ; virtio.asm's queue records per device
BLK_TIMEOUT_NS = 10000000000        ; synchronous request deadline

; Request record (one per in-flight request).
BR_VREQ       = 0                   ; VREQ (drivers/virtio.inc)
BR_HDR        = 96                  ; virtio_blk_req: type u32, reserved u32, sector u64
BR_SEG        = 112                 ; discard/write-zeroes segment: sector u64, sectors u32, flags u32
BR_HEADS      = 128                 ; u32[3] descriptor ids
BR_STATUS     = 140                 ; u8 device-written status
BR_QUEUE      = 144                 ; u32 request queue
BR_GEN        = 148                 ; u32 blk_gen at publication
BR_SIZE       = 152

if BR_HDR < VR_SIZE
    err "BLK_REQ header overlaps its VREQ"
end if

section '.text' executable
blk_init:
    ; queue count: one unless MQ is offered; never more queues than CPUs or
    ; virtio.asm's queue records
    mov dword [blk_nq], 1
    call blk_device_start
    ; Read the negotiated capacity (512-byte units) from device config.
    mov rax, [pci_blk_dev + PCI_DEVCFG]
    test rax, rax
    jz .no_capacity
    mov rax, [rax]
    mov [blk_sectors], rax
    mov rcx, rax
    shr rcx, 3
    mov [blk_blocks], rcx
.no_capacity:
    ret

; Negotiate features and bring up the request queues (boot and after reset).
; The first start sizes blk_nq; a restart keeps it (same device, same
; features).  Queue q interrupts CPU q when that CPU exists, else CPU 0.
blk_device_start:
    push rbx
    mov rdi, pci_blk_dev
    mov esi, BLK_FEATURES
    call virtio_init
    cmp dword [blk_started], 0
    jne .queues
    mov dword [blk_started], 1
    test dword [pci_blk_dev + PCI_FEAT_LO], 1 shl VIRTIO_BLK_F_MQ
    jz .queues
    mov rax, [pci_blk_dev + PCI_DEVCFG]
    movzx eax, word [rax + BLK_CFG_NUM_QUEUES]
    mov ecx, [acpi_cpu_count]
    cmp eax, ecx
    cmova eax, ecx
    mov ecx, BLK_QUEUES_MAX
    cmp eax, ecx
    cmova eax, ecx
    test eax, eax
    jz .queues
    mov [blk_nq], eax
.queues:
    xor ebx, ebx
.queue:
    mov rdi, pci_blk_dev
    mov esi, ebx
    xor r8d, r8d
    cmp ebx, [cpu_count]
    cmovb r8d, ebx
    call virtio_setup_queue
    inc ebx
    cmp ebx, [blk_nq]
    jb .queue
    mov rdi, pci_blk_dev
    pop rbx
    jmp virtio_finish

; After SMP bring-up: point queue q's interrupt at CPU q.
blk_spread_irqs:
    push rbx
    mov ebx, 1
.queue:
    cmp ebx, [blk_nq]
    jae .done
    cmp ebx, [cpu_count]
    jae .done
    mov rdi, pci_blk_dev
    mov esi, ebx
    mov edx, ebx
    call virtio_queue_target
    inc ebx
    jmp .queue
.done:
    pop rbx
    ret

; rdi = sector, rsi = count, rdx = physical buffer, ecx = BLK_T_*
; -> rax BLK_REQ (submitted) or 0 with edx BLK_EREJECT (range, descriptors or
; record memory). The caller must pass the record to blk_finish.
blk_submit:
    xor r8d, r8d
    jmp blk_publish

; As blk_submit, but the request is only published: the device is not
; notified until blk_kick, so a batch of requests reaches the device together
; (one notification for the whole batch).
blk_submit_deferred:
    mov r8d, 1

; r8d = 1 to defer the notification
blk_publish:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov [rsp], r8d
    cmp ecx, BLK_T_FLUSH
    je .range_ok
    ; Check the half-open sector range without adding start to count.
    mov rax, [blk_sectors]
    sub rax, rdi
    jb .rejected
    test rsi, rsi
    jz .rejected
    cmp rsi, rax
    ja .rejected
    cmp ecx, BLK_T_WRITE
    ja .range_ok
    cmp rsi, 0xFFFFFFFF shr 9      ; one data descriptor, length is u32
    ja .rejected
.range_ok:
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15d, ecx
    mov rdi, blk_req_cache
    call slab_alloc
    test rax, rax
    jz .rejected
    mov rbp, rax
    mov eax, [gs:CPU_ID]
    xor edx, edx
    div dword [blk_nq]
    mov [rbp + BR_QUEUE], edx
    mov rdi, blk_admit
    call mutex_lock
    mov eax, [blk_gen]
    mov [rbp + BR_GEN], eax

    mov dword [rbp + VR_FLAGS], 0
    mov [rbp + BR_HDR], r15d
    mov dword [rbp + BR_HDR + 4], 0
    xor eax, eax
    cmp r15d, BLK_T_WRITE
    cmovbe rax, r12
    mov [rbp + BR_HDR + 8], rax
    mov byte [rbp + BR_STATUS], 0xFF

    ; flush uses header+status; all other chains use three descriptors
    mov edx, 3
    cmp r15d, BLK_T_FLUSH
    jne .count_ready
    mov edx, 2
.count_ready:
    mov rdi, pci_blk_dev
    mov esi, [rbp + BR_QUEUE]
    lea rcx, [rbp + BR_HEADS]
    call virtio_desc_alloc_n
    test eax, eax
    jz .release_rejected
    mov eax, [rbp + BR_HEADS]
    mov [rbp + VR_HEAD], eax
    mov edx, eax
    call blk_desc
    mov rbx, rax                    ; header descriptor
    lea rax, [rbp + BR_HDR]
    mov [rbx + 0], rax
    mov dword [rbx + 8], 16
    mov word [rbx + 12], VIRTQ_DESC_F_NEXT
    mov eax, [rbp + BR_HEADS + 4]
    mov [rbx + 14], ax
    mov edx, eax
    call blk_desc
    mov rbx, rax                    ; second descriptor

    cmp r15d, BLK_T_FLUSH
    je .flush_chain
    cmp r15d, BLK_T_DISCARD
    je .unmap_chain
    cmp r15d, BLK_T_WRITE_ZEROES
    je .unmap_chain

    mov [rbx + 0], r14
    mov eax, r13d
    shl eax, 9
    mov [rbx + 8], eax
    mov eax, VIRTQ_DESC_F_NEXT
    cmp r15d, BLK_T_READ
    jne .no_write_flag
    or eax, VIRTQ_DESC_F_WRITE
.no_write_flag:
    mov [rbx + 12], ax
    jmp .status_desc

.unmap_chain:
    ; one segment: sector u64, num_sectors u32, flags u32
    mov [rbp + BR_SEG + 0], r12
    mov [rbp + BR_SEG + 8], r13d
    mov dword [rbp + BR_SEG + 12], 0
    lea rax, [rbp + BR_SEG]
    mov [rbx + 0], rax
    mov dword [rbx + 8], 16
    mov word [rbx + 12], VIRTQ_DESC_F_NEXT
.status_desc:
    mov eax, [rbp + BR_HEADS + 8]
    mov [rbx + 14], ax
    mov edx, eax
    call blk_desc
    mov rbx, rax
.flush_chain:
    lea rax, [rbp + BR_STATUS]
    mov [rbx + 0], rax
    mov dword [rbx + 8], 1
    mov word [rbx + 12], VIRTQ_DESC_F_WRITE
    mov word [rbx + 14], 0

    mov rdi, pci_blk_dev
    mov esi, [rbp + BR_QUEUE]
    mov rdx, rbp
    cmp dword [rsp], 0
    jne .deferred
    call virtio_submit
    jmp .published
.deferred:
    call virtio_submit_quiet
.published:
    mov rdi, blk_admit
    call mutex_unlock
    mov rax, rbp
    jmp .out
.release_rejected:
    mov rdi, blk_admit
    call mutex_unlock
    mov rdi, blk_req_cache
    mov rsi, rbp
    call slab_free
.rejected:
    xor eax, eax
    mov edx, BLK_EREJECT
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Notify the device of every request published by blk_submit_deferred: the
; submitter may have moved between CPUs, so every queue is offered a kick;
; virtio_notify skips queues with nothing new (EVENT_IDX).
blk_kick:
    push rbx
    xor ebx, ebx
.queue:
    mov rdi, pci_blk_dev
    mov esi, ebx
    call virtio_notify
    inc ebx
    cmp ebx, [blk_nq]
    jb .queue
    pop rbx
    ret

; edx = descriptor id, rbp = BLK_REQ -> rax descriptor address on its queue
blk_desc:
    mov rdi, pci_blk_dev
    mov esi, [rbp + BR_QUEUE]
    jmp virtio_desc_addr

; rdi = BLK_REQ from blk_submit, rsi = absolute deadline ns -> eax BLK_*.
; Releases the record; see the header for the timeout and reset order.
blk_finish:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rcx, rsi
    mov rdi, pci_blk_dev
    mov esi, [rbx + BR_QUEUE]
    mov rdx, rbx
    call virtio_await
    cmp eax, VIO_OK
    je .status
    mov r12d, BLK_ECANCELED
    cmp eax, VIO_ECANCELED
    je .release
    mov r12d, BLK_ETIMEDOUT
    lea r13, [msg_blk_timeout]
    cmp eax, VIO_ETIMEDOUT
    je .reset
    mov r12d, BLK_EIO
    lea r13, [msg_blk_proto]
.reset:
    ; The device still owns this record and the caller's buffer, unless a
    ; reset since its publication retired it.
    mov rdi, blk_admit
    call mutex_lock
    mov eax, [blk_gen]
    cmp eax, [rbx + BR_GEN]
    jne .reset_done
    mov rsi, r13
    call serial_print
    mov rdi, pci_blk_dev
    call virtio_reset_device
    call blk_device_start
    inc dword [blk_gen]
    mov rsi, msg_blk_reset
    call serial_print
.reset_done:
    mov rdi, blk_admit
    call mutex_unlock
    jmp .release
.status:
    movzx eax, byte [rbx + BR_STATUS]
    xor r12d, r12d
    cmp eax, VIRTIO_BLK_S_OK
    je .release
    mov r12d, BLK_EUNSUPP
    cmp eax, VIRTIO_BLK_S_UNSUPP
    je .release
    mov r12d, BLK_EIO
.release:
    mov rdi, blk_req_cache
    mov rsi, rbx
    call slab_free
    mov eax, r12d
    pop r13
    pop r12
    pop rbx
    ret

; rdi = sector, rsi = count, rdx = buffer, ecx = type -> eax BLK_*
blk_rw:
    call blk_submit
    test rax, rax
    jz .rejected
    push rax
    call time_now_ns
    mov rsi, BLK_TIMEOUT_NS
    add rsi, rax
    pop rdi
    jmp blk_finish
.rejected:
    mov eax, edx
    ret

blk_read:                           ; rdi=sector, rsi=count, rdx=buf -> eax BLK_*
    mov ecx, BLK_T_READ
    jmp blk_rw

blk_write:                          ; rdi=sector, rsi=count, rdx=buf -> eax BLK_*
    mov ecx, BLK_T_WRITE
    jmp blk_rw

blk_flush:                          ; -> eax BLK_*
    mov eax, [pci_blk_dev + PCI_FEAT_LO]
    test eax, 1 shl VIRTIO_BLK_F_FLUSH
    jz .unsup
    xor edi, edi
    xor esi, esi
    xor edx, edx
    mov ecx, BLK_T_FLUSH
    jmp blk_rw
.unsup:
    mov eax, BLK_EUNSUPP
    ret

; rdi=sector, rsi=count -> eax BLK_*
blk_discard:
    mov eax, [pci_blk_dev + PCI_FEAT_LO]
    test eax, 1 shl VIRTIO_BLK_F_DISCARD
    jz .unsup
    mov rax, [pci_blk_dev + PCI_DEVCFG]
    cmp dword [rax + BLK_CFG_DISCARD_SEGMENTS], 0
    je .bad
    mov eax, [rax + BLK_CFG_DISCARD_SECTORS]
    cmp rsi, rax
    ja .bad
    xor edx, edx
    mov ecx, BLK_T_DISCARD
    jmp blk_rw
.unsup:
    mov eax, BLK_EUNSUPP
    ret
.bad:
    mov eax, BLK_EREJECT
    ret

; rdi=sector, rsi=count -> eax BLK_*
blk_write_zeroes:
    mov eax, [pci_blk_dev + PCI_FEAT_LO]
    test eax, 1 shl VIRTIO_BLK_F_WRITE_ZEROES
    jz .unsup
    mov rax, [pci_blk_dev + PCI_DEVCFG]
    cmp dword [rax + BLK_CFG_ZERO_SEGMENTS], 0
    je .bad
    mov eax, [rax + BLK_CFG_ZERO_SECTORS]
    cmp rsi, rax
    ja .bad
    xor edx, edx
    mov ecx, BLK_T_WRITE_ZEROES
    jmp blk_rw
.unsup:
    mov eax, BLK_EUNSUPP
    ret
.bad:
    mov eax, BLK_EREJECT
    ret

if defined BOOT_DIAGNOSTICS
BLK_TEST_REQS = 64
BLK_TEST_SECTORS = 8                ; 4 KiB per request

; Sector 0 read, then BLK_TEST_REQS concurrent 4 KiB reads published as one
; deferred batch (blk_submit_deferred, then a single blk_kick) before any is
; awaited, so the device owns the whole batch at once regardless of how fast
; it completes requests. Each buffer must equal a synchronous re-read of the same
; range, and the peak number of requests simultaneously owned by the device
; must reach half the batch. -> eax 0 pass, else a failure code.
blk_self_test:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov edi, (BLK_TEST_REQS + 1) * 4096
    call tlsf_alloc
    test rax, rax
    jz .oom
    mov r12, rax                    ; buffers; the last one is the re-read
    xor edi, edi
    mov esi, 1
    mov rdx, r12
    call blk_read
    test eax, eax
    jnz .sector0
    mov rsi, msg_blk_sector
    call serial_print
    mov rax, [r12]
    call serial_hex64
    mov al, 10
    call serial_putc
    mov rsi, msg_blk_queues
    call serial_print
    mov eax, [blk_nq]
    call serial_hex32
    mov al, 10
    call serial_putc

    xor ebx, ebx
    xor r15d, r15d                  ; peak in flight
.submit:
    cmp ebx, BLK_TEST_REQS
    jae .awaited
    imul rdi, rbx, BLK_TEST_SECTORS
    mov esi, BLK_TEST_SECTORS
    mov rdx, rbx
    shl rdx, 12
    add rdx, r12
    mov ecx, BLK_T_READ
    call blk_submit_deferred
    test rax, rax
    jz .submit_failed
    mov [blk_test_reqs + rbx*8], rax
    mov rdi, pci_blk_dev
    mov esi, [rax + BR_QUEUE]
    call virtio_inflight
    cmp eax, r15d
    cmova r15d, eax
    inc ebx
    jmp .submit
.awaited:
    call blk_kick
    call time_now_ns
    mov r13, BLK_TIMEOUT_NS
    add r13, rax
    xor ebx, ebx
    xor r14d, r14d                  ; first failure status
.finish:
    cmp ebx, BLK_TEST_REQS
    jae .finished
    mov rdi, [blk_test_reqs + rbx*8]
    mov rsi, r13
    call blk_finish
    test eax, eax
    jz .next_finish
    test r14d, r14d
    jnz .next_finish
    lea r14d, [eax + 0x100]
.next_finish:
    inc ebx
    jmp .finish
.finished:
    mov rsi, msg_blk_peak
    call serial_print
    mov eax, r15d
    call serial_hex32
    mov al, 10
    call serial_putc
    mov eax, r14d
    test eax, eax
    jnz .out_free
    mov eax, 0x200
    cmp r15d, BLK_TEST_REQS / 2
    jb .out_free
    ; compare each buffer with a synchronous re-read
    xor ebx, ebx
.verify:
    cmp ebx, BLK_TEST_REQS
    jae .pass
    imul rdi, rbx, BLK_TEST_SECTORS
    mov esi, BLK_TEST_SECTORS
    lea rdx, [r12 + BLK_TEST_REQS * 4096]
    call blk_read
    test eax, eax
    jnz .reread_failed
    mov rsi, rbx
    shl rsi, 12
    add rsi, r12
    lea rdi, [r12 + BLK_TEST_REQS * 4096]
    mov ecx, 4096 / 8
    repe cmpsq
    jne .mismatch
    inc ebx
    jmp .verify
.pass:
    xor eax, eax
    jmp .out_free
.reread_failed:
    add eax, 0x300
    jmp .out_free
.mismatch:
    lea eax, [ebx + 0x400]
    jmp .out_free
.submit_failed:
    ; finish what was submitted before reporting
    mov r14d, ebx
    call blk_kick
    call time_now_ns
    mov r13, BLK_TIMEOUT_NS
    add r13, rax
    xor ebx, ebx
.drain_failed:
    cmp ebx, r14d
    jae .report_submit
    mov rdi, [blk_test_reqs + rbx*8]
    mov rsi, r13
    call blk_finish
    inc ebx
    jmp .drain_failed
.report_submit:
    lea eax, [r14d + 0x500]
    jmp .out_free
.sector0:
    add eax, 0x600
.out_free:
    mov [rsp], eax
    mov rdi, r12
    call tlsf_free
    mov eax, [rsp]
    jmp .out
.oom:
    mov eax, 0x700
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Boot switch "blk-timeout" (QEMU null-co backend whose every request takes
; longer than the test deadline): four requests share a 100 ms deadline.
; The first blk_finish must time out and reset the device; each of the other
; three must then report either completion (the device finished it while
; draining for the reset) or BLK_ECANCELED (retired by the reset). A read with a
; deadline past the backend latency must then succeed on the re-initialised
; queue. -> eax 0 pass, else a failure code.
BLK_TIMEOUT_TEST_NS = 100000000
BLK_RECOVER_NS = 10000000000

blk_timeout_self_test:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov edi, 4 * 4096
    call tlsf_alloc
    test rax, rax
    jz .oom
    mov r12, rax
    xor ebx, ebx
.submit:
    cmp ebx, 4
    jae .submitted
    imul rdi, rbx, BLK_TEST_SECTORS
    mov esi, BLK_TEST_SECTORS
    mov rdx, rbx
    shl rdx, 12
    add rdx, r12
    mov ecx, BLK_T_READ
    call blk_submit
    test rax, rax
    jz .submit_failed
    mov [blk_test_reqs + rbx*8], rax
    inc ebx
    jmp .submit
.submitted:
    call time_now_ns
    lea r13, [rax + BLK_TIMEOUT_TEST_NS]
    mov rdi, [blk_test_reqs]
    mov rsi, r13
    call blk_finish
    cmp eax, BLK_ETIMEDOUT
    jne .not_timed_out
    ; The device may legitimately complete the others while it drains for
    ; the reset; any it had not completed are retired as canceled.
    mov ebx, 1
    xor r14d, r14d                  ; retired count
.canceled:
    cmp ebx, 4
    jae .recover
    mov rdi, [blk_test_reqs + rbx*8]
    mov rsi, r13
    call blk_finish
    test eax, eax
    jz .settled
    cmp eax, BLK_ECANCELED
    jne .not_canceled
    inc r14d
.settled:
    inc ebx
    jmp .canceled
.recover:
    mov rsi, msg_blk_retired
    call serial_print
    mov eax, r14d
    call serial_hex32
    mov al, 10
    call serial_putc
    call time_now_ns
    mov rsi, BLK_RECOVER_NS
    add rsi, rax
    mov r13, rsi
    xor edi, edi
    mov esi, BLK_TEST_SECTORS
    mov rdx, r12
    mov ecx, BLK_T_READ
    call blk_submit
    test rax, rax
    jz .submit_failed
    mov rdi, rax
    mov rsi, r13
    call blk_finish
    test eax, eax
    jnz .recover_failed
    xor eax, eax
    jmp .free
.not_timed_out:
    add eax, 0x100
    jmp .free
.not_canceled:
    add eax, 0x200
    jmp .free
.recover_failed:
    add eax, 0x300
    jmp .free
.submit_failed:
    mov eax, 0x400
.free:
    mov [rsp], eax
    mov rdi, r12
    call tlsf_free
    mov eax, [rsp]
    jmp .out
.oom:
    mov eax, 0x500
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
end if

section '.rodata'
msg_blk_timeout: db "virtio-blk: request timed out; resetting the device", 10, 0
msg_blk_proto:   db "virtio-blk: malformed used ring; resetting the device", 10, 0
msg_blk_reset:   db "virtio-blk: device reset complete; abandoned request released", 10, 0
if defined BOOT_DIAGNOSTICS
msg_blk_sector:  db "virtio-blk sector0 ", 0
msg_blk_queues:  db "virtio-blk request queues ", 0
msg_blk_peak:    db "virtio-blk peak in flight ", 0
msg_blk_retired: db "virtio-blk: other requests settled by the reset; retired ", 0
end if

section '.data' writeable align 64
slab_cache blk_req_cache, BR_SIZE, 16

section '.bss' writeable align 8
blk_sectors: rq 1
blk_blocks:  rq 1
blk_nq:      rd 1                   ; request queues (init)
blk_started: rd 1                   ; blk_nq sized (init)
blk_gen:     rd 1                   ; device resets, blk_admit
align 8
blk_admit:   rb MUTEX_SIZE          ; publication vs reset
if defined BOOT_DIAGNOSTICS
blk_test_reqs: rq BLK_TEST_REQS
end if
