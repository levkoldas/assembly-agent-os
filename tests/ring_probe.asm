; Host probe for the virtio core (drivers/virtio.asm): descriptor ownership,
; 16-bit ring wrap, used-ring validation, EVENT_IDX notification
; suppression and re-arm, waiter completion through the queue interrupt,
; timeout abandonment and reset retirement on a request queue, and the
; ring-owner mode: owner-WAIT-only interrupts, take/republish across the
; 16-bit wrap, a burst larger than the ring, malformed completions, reset
; and wrong-mode use. It links the real guest object; every
; platform/runtime import is a fake below that logs its calls and can be
; told to fail. The probe plays the device by writing used-ring entries.
format ELF64
use64
include 'defs.inc'
include 'drivers/virtio.inc'

public _start
public pmm_alloc_contig
public msix_alloc
public msix_program
public bsp_apic_id
public cpu_data
public cpu_count
public time_now_ns
public pci_msix_enable
public sched_current
public wait_prepare
public wait_park
public wait_complete
public wait_cancel
public panic
extrn host_cpu_bind
extrn virtio_setup_queue
extrn virtio_desc_alloc_n
extrn virtio_desc_free
extrn virtio_desc_addr
extrn virtio_submit
extrn virtio_submit_quiet
extrn virtio_await
extrn virtio_inflight
extrn virtio_reset_device
extrn virtio_ring_owner
extrn virtio_ring_take
extrn virtio_ring_republish
extrn virtio_queue_irq
extrn virtio_vector_queue

QSIZE = 64
VIRTIO_F_EVENT_IDX = 29
VQ1 = PCI_QUEUES + VQ_STRIDE        ; ring-owner queue record offset
BATCH = 16                          ; burst take capacity

; expect cond, code: exit with `code` unless the flags satisfy `cond`
macro expect cond, code {
    j#cond @f
    mov edi, code
    jmp fail
@@:
}

; await req: polled waiter, WAIT_FOREVER -> eax VIO_*, edx length
macro await req {
    lea rdi, [pci]
    xor esi, esi
    lea rdx, [req]
    mov rcx, WAIT_FOREVER
    call virtio_await
}

section '.text' executable
_start:
    cld
    xor edi, edi
    call host_cpu_bind              ; GS: CPU record for ticket locks
    call host_cli_install
    call setup_device
    ; ---------------------------------------------------- 1. queue setup
    lea rdi, [pci]
    xor esi, esi
    xor r8d, r8d                    ; interrupts on the BSP
    call virtio_setup_queue
    cmp dword [pci + PCI_QUEUES + VQ_SIZE], QSIZE
    expect e, 1
    cmp qword [pci + PCI_QUEUES + VQ_STATE], 0
    expect ne, 1
    cmp word [common + 0x1C], 1     ; queue_enable
    expect e, 1
    cmp dword [pmm_calls], 4        ; desc, avail, used, state page
    expect e, 1

    ; ------------------------------------------ 2. descriptor ownership
    xor ebx, ebx
.ownership:
    cmp ebx, 131073
    jae .exhaust
    lea rdi, [pci]
    xor esi, esi
    mov edx, 2
    lea rcx, [ids]
    call virtio_desc_alloc_n
    test eax, eax
    expect nz, 2
    mov eax, [ids]
    cmp eax, [ids + 4]
    expect ne, 2
    lea rdi, [pci]
    xor esi, esi
    mov edx, [ids]
    call virtio_desc_free
    cmp eax, 1
    expect e, 2
    lea rdi, [pci]
    xor esi, esi
    mov edx, [ids + 4]
    call virtio_desc_free
    cmp eax, 1
    expect e, 2
    inc ebx
    jmp .ownership
.exhaust:
    ; all QSIZE descriptors, then one more must fail without side effects
    lea rdi, [pci]
    xor esi, esi
    mov edx, QSIZE
    lea rcx, [ids]
    call virtio_desc_alloc_n
    test eax, eax
    expect nz, 3
    lea rdi, [pci]
    xor esi, esi
    mov edx, 1
    lea rcx, [ids + QSIZE * 4]
    call virtio_desc_alloc_n
    test eax, eax
    expect z, 3
    ; a duplicate free is rejected
    lea rdi, [pci]
    xor esi, esi
    mov edx, [ids]
    call virtio_desc_free
    cmp eax, 1
    expect e, 3
    lea rdi, [pci]
    xor esi, esi
    mov edx, [ids]
    call virtio_desc_free
    test eax, eax
    expect z, 3
    xor ebx, ebx
.release:
    inc ebx
    cmp ebx, QSIZE
    jae .wrap_start
    lea rdi, [pci]
    xor esi, esi
    mov edx, [ids + rbx*4]
    call virtio_desc_free
    cmp eax, 1
    expect e, 3
    jmp .release

    ; ------------------- 3. submit/await (polled) across the 16-bit wrap
.wrap_start:
    xor ebx, ebx
.wrap:
    cmp ebx, 131073
    jae .chain
    lea r12, [req_a]
    mov rdi, r12
    call prepare_one
    mov word [notify], 0xFFFF
    lea rdi, [pci]
    xor esi, esi
    mov rdx, r12
    call virtio_submit
    cmp word [notify], 0            ; queue 0 notified
    expect e, 4
    cmp dword [r12 + VR_STATE], VRS_PENDING
    expect e, 4
    mov edi, [r12 + VR_HEAD]
    mov esi, 8
    call device_complete
    await req_a
    cmp eax, VIO_OK
    expect e, 4
    cmp edx, 8
    expect e, 4
    cmp dword [r12 + VR_STATE], VRS_DONE
    expect e, 4
    inc ebx
    jmp .wrap

    ; ---------- 4. chains are freed whole; out-of-order completion is exact
.chain:
    lea rdi, [pci]
    xor esi, esi
    mov edx, 3
    lea rcx, [ids]
    call virtio_desc_alloc_n
    test eax, eax
    expect nz, 5
    mov eax, [ids]
    mov [req_a + VR_HEAD], eax
    mov dword [req_a + VR_FLAGS], 0
    mov edx, [ids]
    mov ecx, [ids + 4]
    call link_desc
    mov edx, [ids + 4]
    mov ecx, [ids + 8]
    call link_desc
    mov edx, [ids + 8]
    mov ecx, -1
    call link_desc
    lea rdi, [req_b]
    call prepare_one
    lea rdi, [pci]
    xor esi, esi
    lea rdx, [req_a]
    call virtio_submit_quiet
    lea rdi, [pci]
    xor esi, esi
    lea rdx, [req_b]
    call virtio_submit_quiet
    lea rdi, [pci]
    xor esi, esi
    call virtio_inflight
    cmp eax, 2
    expect e, 5
    mov edi, [req_b + VR_HEAD]      ; device completes out of order
    mov esi, 1
    call device_complete
    mov edi, [req_a + VR_HEAD]
    mov esi, 2
    call device_complete
    await req_a                     ; one pass consumes both entries
    cmp eax, VIO_OK
    expect e, 5
    cmp edx, 2
    expect e, 5
    cmp dword [req_b + VR_STATE], VRS_DONE
    expect e, 5
    cmp dword [req_b + VR_LEN], 1
    expect e, 5
    await req_b
    cmp eax, VIO_OK
    expect e, 5
    cmp edx, 1
    expect e, 5
    ; every descriptor is free again
    lea rdi, [pci]
    xor esi, esi
    mov edx, QSIZE
    lea rcx, [ids]
    call virtio_desc_alloc_n
    test eax, eax
    expect nz, 5
    xor ebx, ebx
.chain_release:
    cmp ebx, QSIZE
    jae .malformed
    lea rdi, [pci]
    xor esi, esi
    mov edx, [ids + rbx*4]
    call virtio_desc_free
    inc ebx
    jmp .chain_release

    ; --------- 5. malformed used rings break the queue until a reset
.malformed:
    lea rdi, [req_a]
    call prepare_one
    lea rdi, [pci]
    xor esi, esi
    lea rdx, [req_a]
    call virtio_submit
    mov edi, [req_a + VR_HEAD]
    xor edi, 1                      ; an id the driver never submitted
    xor esi, esi
    call device_complete
    await req_a
    cmp eax, VIO_EPROTO
    expect e, 6
    cmp dword [req_a + VR_STATE], VRS_ABANDONED
    expect e, 6
    lea rdi, [pci]
    call reset_and_setup
    cmp dword [req_a + VR_STATE], VRS_CANCELED
    expect e, 6
    lea rdi, [pci]
    xor esi, esi
    call virtio_inflight
    test eax, eax
    expect z, 6
    ; impossible used index
    lea rdi, [req_a]
    call prepare_one
    lea rdi, [pci]
    xor esi, esi
    lea rdx, [req_a]
    call virtio_submit
    mov rax, [pci + PCI_QUEUES + VQ_USED]
    add word [rax + 2], QSIZE + 1
    await req_a
    cmp eax, VIO_EPROTO
    expect e, 7
    lea rdi, [pci]
    call reset_and_setup

    ; ---------------- 6. polled waiter: timeout abandons, reset retires
    mov qword [fake_task], 0        ; boot context: no task to park
    lea rdi, [req_a]
    call prepare_one
    lea rdi, [pci]
    xor esi, esi
    lea rdx, [req_a]
    call virtio_submit
    test dword [req_a + VR_FLAGS], VRF_PARKED
    expect z, 8
    call time_now_ns
    mov rcx, 5000000000
    add rcx, rax
    lea rdi, [pci]
    xor esi, esi
    lea rdx, [req_a]
    call virtio_await
    cmp eax, VIO_ETIMEDOUT
    expect e, 8
    cmp dword [req_a + VR_STATE], VRS_ABANDONED
    expect e, 8
    lea rdi, [pci]
    xor esi, esi
    call virtio_inflight            ; the device still owns the request
    cmp eax, 1
    expect e, 8
    lea rdi, [pci]
    call reset_and_setup
    cmp dword [req_a + VR_STATE], VRS_CANCELED
    expect e, 8
    lea rdi, [pci]
    xor esi, esi
    call virtio_inflight
    test eax, eax
    expect z, 8
    ; a polled waiter that completes returns the used length
    lea rdi, [req_a]
    call prepare_one
    lea rdi, [pci]
    xor esi, esi
    lea rdx, [req_a]
    call virtio_submit
    mov edi, [req_a + VR_HEAD]
    mov esi, 17
    call device_complete
    await req_a
    cmp eax, VIO_OK
    expect e, 9
    cmp edx, 17
    expect e, 9

    ; ------------------ 7. EVENT_IDX: re-arm and notification suppression
    or dword [pci + PCI_FEAT_LO], 1 shl VIRTIO_F_EVENT_IDX
    lea rdi, [pci]
    call reset_and_setup
    cmp dword [pci + PCI_QUEUES + VQ_EVENT], 1
    expect e, 10
    ; avail_event = 5: publishing index 0 -> 1 needs no notification
    mov rax, [pci + PCI_QUEUES + VQ_USED]
    mov word [rax + 4 + QSIZE * 8], 5
    lea rdi, [req_a]
    call prepare_one
    mov word [notify], 0xFFFF
    lea rdi, [pci]
    xor esi, esi
    lea rdx, [req_a]
    call virtio_submit
    cmp word [notify], 0xFFFF
    expect e, 10
    mov edi, [req_a + VR_HEAD]
    xor esi, esi
    call device_complete
    await req_a
    cmp eax, VIO_OK
    expect e, 10
    mov rax, [pci + PCI_QUEUES + VQ_AVAIL]
    cmp word [rax + 4 + QSIZE * 2], 1   ; used_event re-armed at last
    expect e, 10
    ; avail_event = 1: publishing index 1 -> 2 crosses it and notifies
    mov rax, [pci + PCI_QUEUES + VQ_USED]
    mov word [rax + 4 + QSIZE * 8], 1
    lea rdi, [req_a]
    call prepare_one
    lea rdi, [pci]
    xor esi, esi
    lea rdx, [req_a]
    call virtio_submit
    cmp word [notify], 0
    expect e, 10
    lea rdi, [pci]
    call reset_and_setup
    and dword [pci + PCI_FEAT_LO], not (1 shl VIRTIO_F_EVENT_IDX)

    ; ------- 8. MSI-X queue: parked waiter completed by the queue IRQ
    mov dword [fake_vector], MSIX_FIRST + 3
    mov dword [pci + PCI_MSIX_ENTRIES], 1
    lea rdi, [pci]
    call reset_and_setup
    cmp dword [pci + PCI_QUEUES + VQ_VECTOR], MSIX_FIRST + 3
    expect e, 11
    mov rax, [virtio_vector_queue + 3 * 8]
    cmp rax, [pci + PCI_QUEUES + VQ_STATE]
    expect e, 11
    cmp word [common + 0x1A], 0     ; queue_msix_vector = table entry 0
    expect e, 11
    mov qword [fake_task], 1
    mov qword [log_len], 0
    lea rdi, [req_a]
    call prepare_one
    lea rdi, [pci]
    xor esi, esi
    lea rdx, [req_a]
    call virtio_submit
    test dword [req_a + VR_FLAGS], VRF_PARKED
    expect nz, 11
    mov dword [park_action], 1      ; the "device" completes while parked
    lea rax, [req_a]
    mov [park_req], rax
    await req_a
    cmp eax, VIO_OK
    expect e, 11
    cmp edx, 33
    expect e, 11
    lea rsi, [log_parked]
    call log_equals
    expect e, 11
    ; a reset cancels a parked waiter
    mov qword [log_len], 0
    lea rdi, [req_a]
    call prepare_one
    lea rdi, [pci]
    xor esi, esi
    lea rdx, [req_a]
    call virtio_submit
    mov dword [park_action], 2      ; reset while parked
    await req_a
    cmp eax, VIO_ECANCELED
    expect e, 12
    lea rsi, [log_canceled]
    call log_equals
    expect e, 12
    mov dword [park_action], 0
    mov qword [fake_task], 0

    ; ----------------- 9. ring-owner queue: setup, IRQ completes the owner
    mov dword [fake_vector], MSIX_FIRST + 4
    mov dword [pci + PCI_MSIX_ENTRIES], 2
    lea rdi, [pci]
    mov esi, 1
    xor r8d, r8d                    ; interrupts on the BSP
    call virtio_setup_queue
    lea rdi, [pci + VQ1]
    lea rsi, [owner_wait]
    call virtio_ring_owner
    mov rax, [virtio_vector_queue + 4 * 8]
    cmp rax, [pci + VQ1 + VQ_STATE]
    expect e, 15
    ; every descriptor belongs to the driver: nothing to allocate
    lea rdi, [pci]
    mov esi, 1
    mov edx, 1
    lea rcx, [ids]
    call virtio_desc_alloc_n
    test eax, eax
    expect z, 15
    ; publish every slot with one notification
    call publish_all
    lea rdi, [pci]
    mov esi, 1
    call virtio_inflight
    cmp eax, QSIZE
    expect e, 15
    mov rax, [pci + VQ1 + VQ_AVAIL]
    cmp word [rax + 2], QSIZE
    expect e, 15
    cmp word [notify], 1            ; queue 1 notified
    expect e, 15
    ; the IRQ completes the owner WAIT and leaves the used entry alone
    mov qword [log_len], 0
    lea rdi, [owner_wait]
    call wait_prepare
    mov edi, 5
    mov esi, 9
    call device_complete1
    mov rdi, [virtio_vector_queue + 4 * 8]
    call virtio_queue_irq
    cmp dword [owner_wait + W_STATE], WS_DONE
    expect e, 15
    cmp dword [pci + VQ1 + VQ_LAST], 0
    expect e, 15
    lea rsi, [log_owner]
    call log_equals
    expect e, 15
    call take1_batch
    cmp eax, 1
    expect e, 15
    cmp dword [pairs + VU_ID], 5
    expect e, 15
    cmp dword [pairs + VU_LEN], 9
    expect e, 15
    lea rdi, [pci]
    mov esi, 1
    call virtio_inflight
    cmp eax, QSIZE - 1
    expect e, 15
    mov eax, 1
    call republish_pairs

    ; ------ 10. take/republish across the 16-bit used and avail wrap
    xor ebx, ebx                    ; iteration
.owner_wrap:
    cmp ebx, 20000                  ; 140000 completions: both indices wrap
    jae .burst
    xor r12d, r12d
.owner_complete:
    imul edi, ebx, 7
    add edi, r12d
    and edi, QSIZE - 1
    lea esi, [r12d + 100]
    call device_complete1
    inc r12d
    cmp r12d, 7
    jb .owner_complete
    lea rdi, [pci + VQ1]            ; capacity 4: 4 then 3 (ring empty)
    lea rsi, [pairs]
    mov edx, 4
    call virtio_ring_take
    cmp eax, 4
    expect e, 16
    lea rdi, [pci + VQ1]
    lea rsi, [pairs + 4 * VU_SIZE]
    mov edx, 4
    call virtio_ring_take
    cmp eax, 3
    expect e, 16
    xor r12d, r12d
.owner_check:
    imul eax, ebx, 7
    add eax, r12d
    and eax, QSIZE - 1
    cmp [pairs + r12*VU_SIZE + VU_ID], eax
    expect e, 16
    lea eax, [r12d + 100]
    cmp [pairs + r12*VU_SIZE + VU_LEN], eax
    expect e, 16
    inc r12d
    cmp r12d, 7
    jb .owner_check
    mov eax, 7
    call republish_pairs
    inc ebx
    jmp .owner_wrap

    ; ------------- 11. a burst three times the ring, taken in batches
.burst:
    xor ebx, ebx                    ; device completions so far
    xor r12d, r12d                  ; owner pairs taken so far
    ; the device fills the whole ring first
.burst_fill:
    cmp ebx, QSIZE
    jae .burst_take
    mov edi, ebx
    and edi, QSIZE - 1
    lea esi, [ebx + 1]
    call device_complete1
    inc ebx
    jmp .burst_fill
.burst_take:
    cmp r12d, 3 * QSIZE
    jae .burst_done
    call take1_batch
    cmp eax, BATCH
    expect e, 17
    xor r13d, r13d
.burst_check:
    lea ecx, [r12d + r13d]
    mov eax, ecx
    and eax, QSIZE - 1
    cmp [pairs + r13*VU_SIZE + VU_ID], eax
    expect e, 17
    inc ecx
    cmp [pairs + r13*VU_SIZE + VU_LEN], ecx
    expect e, 17
    inc r13d
    cmp r13d, BATCH
    jb .burst_check
    add r12d, BATCH
    mov eax, BATCH
    call republish_pairs
    ; the device completes the republished slots again while the rest of
    ; the ring is still unconsumed
    xor r13d, r13d
.burst_refill:
    cmp r13d, BATCH
    jae .burst_take
    cmp ebx, 3 * QSIZE
    jae .burst_take
    mov edi, ebx
    and edi, QSIZE - 1
    lea esi, [ebx + 1]
    call device_complete1
    inc ebx
    inc r13d
    jmp .burst_refill
.burst_done:
    call take1_batch                ; drained
    test eax, eax
    expect z, 17
    lea rdi, [pci]
    mov esi, 1
    call virtio_inflight
    cmp eax, QSIZE
    expect e, 17

    ; ------------------------- 12. EVENT_IDX re-arm when a take empties
    mov dword [pci + VQ1 + VQ_EVENT], 1
    mov edi, 2
    mov esi, 1
    call device_complete1
    call take1_batch
    cmp eax, 1
    expect e, 18
    mov rax, [pci + VQ1 + VQ_AVAIL]
    mov ecx, [pci + VQ1 + VQ_LAST]
    cmp word [rax + 4 + QSIZE * 2], cx
    expect e, 18
    mov dword [pci + VQ1 + VQ_EVENT], 0
    mov eax, 1
    call republish_pairs

    ; ---- 13. malformed ring-owner completions break the queue; reset
    ; a completion for a slot that is not published
    call take_one_slot              ; slot 9 unpublished
    mov edi, 9
    xor esi, esi
    call device_complete1
    call take1_batch
    cmp eax, -1
    expect e, 19
    call take1_batch                ; stays broken
    cmp eax, -1
    expect e, 19
    call reset_owner
    lea rdi, [pci]
    mov esi, 1
    call virtio_inflight
    test eax, eax
    expect z, 19
    lea rdi, [pci]                  ; the mode survives the reset
    mov esi, 1
    mov edx, 1
    lea rcx, [ids]
    call virtio_desc_alloc_n
    test eax, eax
    expect z, 19
    call publish_all
    ; an id beyond the ring
    mov edi, QSIZE
    xor esi, esi
    call device_complete1
    call take1_batch
    cmp eax, -1
    expect e, 20
    call reset_owner
    call publish_all
    ; an impossible used index
    mov rax, [pci + VQ1 + VQ_USED]
    add word [rax + 2], QSIZE + 1
    call take1_batch
    cmp eax, -1
    expect e, 21
    call reset_owner
    call publish_all

    ; -------------------- 14. ring memory exhaustion reports the failure
    mov dword [pmm_fail], 1
    mov qword [pci + PCI_QUEUES + 2 * VQ_STRIDE + VQ_DESC], 0
    mov word [common + 0x18], QSIZE
    lea rax, [.after_oom_panic]
    mov [panic_resume], rax
    mov [panic_rsp], rsp
    lea rdi, [pci]
    mov esi, 2
    xor r8d, r8d                    ; interrupts on the BSP
    call virtio_setup_queue
    mov edi, 14
    jmp fail
.after_oom_panic:
    lea rdi, [panic_msg]
    lea rsi, [str_oom]
    call prefix_equals
    expect e, 14
    cmp dword [pmm_failures], 1
    expect e, 14
    mov dword [pmm_fail], 0

    ; ---- 15. wrong-mode use is a driver bug (panic). Each panics with its
    ; queue lock held, so each uses a queue nothing touches afterwards.
    ; republishing a published slot (queue 1)
    lea rax, [.after_dup_panic]
    mov [panic_resume], rax
    mov [panic_rsp], rsp
    mov dword [pairs + VU_ID], 3
    mov eax, 1
    call republish_pairs
    mov edi, 22
    jmp fail
.after_dup_panic:
    lea rdi, [panic_msg]
    lea rsi, [str_bad_head]
    call prefix_equals
    expect e, 22
    ; taking from a request queue (queue 0)
    lea rax, [.after_mode_panic]
    mov [panic_resume], rax
    mov [panic_rsp], rsp
    lea rdi, [pci + PCI_QUEUES]
    lea rsi, [pairs]
    mov edx, 1
    call virtio_ring_take
    mov edi, 23
    jmp fail
.after_mode_panic:
    lea rdi, [panic_msg]
    lea rsi, [str_not_owner]
    call prefix_equals
    expect e, 23
    mov qword [panic_resume], 0
    xor edi, edi
fail:
    mov eax, 60
    syscall

include 'tests/host_cli.inc'

; ------------------------------------------------------------- helpers ----
setup_device:
    lea rax, [common]
    mov [pci + PCI_COMMON], rax
    lea rax, [notify]
    mov [pci + PCI_NOTIFY], rax
    mov dword [pci + PCI_NOTIFY_MULT], 0
    lea rax, [msix_table]
    mov [pci + PCI_MSIX_TABLE], rax
    mov word [common + 0x18], QSIZE
    ret

; rdi = PCI record: reset retiring everything, then bring queue 0 back.
reset_and_setup:
    push rbx
    mov rbx, rdi
    call virtio_reset_device
    mov word [common + 0x18], QSIZE
    mov rdi, rbx
    xor esi, esi
    xor r8d, r8d                    ; interrupts on the BSP
    call virtio_setup_queue
    pop rbx
    ret

; rdi = VREQ: one descriptor (8-byte device-writable buffer), waiter.
prepare_one:
    push rbx
    mov rbx, rdi
    mov dword [rbx + VR_FLAGS], 0
    lea rdi, [pci]
    xor esi, esi
    mov edx, 1
    lea rcx, [rbx + VR_HEAD]
    call virtio_desc_alloc_n
    test eax, eax
    jnz .linked
    mov edi, 20
    jmp fail
.linked:
    mov edx, [rbx + VR_HEAD]
    mov ecx, -1
    call link_desc
    pop rbx
    ret

; edx = descriptor, ecx = next descriptor or -1
link_desc:
    push rcx
    lea rdi, [pci]
    xor esi, esi
    call virtio_desc_addr
    pop rcx
    lea rdx, [dma_buf]
    mov [rax + 0], rdx
    mov dword [rax + 8], 8
    cmp ecx, -1
    je .last
    mov word [rax + 12], VIRTQ_DESC_F_NEXT or VIRTQ_DESC_F_WRITE
    mov [rax + 14], cx
    ret
.last:
    mov word [rax + 12], VIRTQ_DESC_F_WRITE
    mov word [rax + 14], 0
    ret

; edi = id, esi = length: the device publishes one used element.
device_complete:
    mov r8, [pci + PCI_QUEUES + VQ_USED]
    movzx eax, word [r8 + 2]
    mov ecx, eax
    and ecx, QSIZE - 1
    mov [r8 + 4 + rcx*8], edi
    mov [r8 + 8 + rcx*8], esi
    inc eax
    mov [r8 + 2], ax
    ret

; edi = id, esi = length: the device publishes one used element on queue 1.
device_complete1:
    mov r8, [pci + VQ1 + VQ_USED]
    movzx eax, word [r8 + 2]
    mov ecx, eax
    and ecx, QSIZE - 1
    mov [r8 + 4 + rcx*8], edi
    mov [r8 + 8 + rcx*8], esi
    inc eax
    mov [r8 + 2], ax
    ret

; Point every queue-1 slot at dma_buf and publish all of them in one call.
publish_all:
    push rbx
    xor ebx, ebx
.slot:
    lea rdi, [pci]
    mov esi, 1
    mov edx, ebx
    call virtio_desc_addr
    lea rdx, [dma_buf]
    mov [rax + 0], rdx
    mov dword [rax + 8], 8
    mov word [rax + 12], VIRTQ_DESC_F_WRITE
    mov word [rax + 14], 0
    mov [pub + rbx*VU_SIZE + VU_ID], ebx
    inc ebx
    cmp ebx, QSIZE
    jb .slot
    mov word [notify], 0xFFFF
    lea rdi, [pci + VQ1]
    lea rsi, [pub]
    mov edx, QSIZE
    call virtio_ring_republish
    pop rbx
    ret

; -> eax virtio_ring_take(queue 1, pairs, BATCH)
take1_batch:
    lea rdi, [pci + VQ1]
    lea rsi, [pairs]
    mov edx, BATCH
    jmp virtio_ring_take

; eax = count: republish the first eax pairs on queue 1
republish_pairs:
    lea rdi, [pci + VQ1]
    lea rsi, [pairs]
    mov edx, eax
    jmp virtio_ring_republish

; Complete and take slot 9 so it is unpublished (driver-owned).
take_one_slot:
    mov edi, 9
    mov esi, 1
    call device_complete1
    call take1_batch
    cmp eax, 1
    je .ok
    mov edi, 24
    jmp fail
.ok:
    ret

; Reset the device, then bring queues 0 and 1 back (queue 1 stays ring-owner).
reset_owner:
    lea rdi, [pci]
    call reset_and_setup
    mov word [common + 0x18], QSIZE
    lea rdi, [pci]
    mov esi, 1
    xor r8d, r8d                    ; interrupts on the BSP
    jmp virtio_setup_queue

; rsi = expected NUL-terminated call log -> ZF set when equal
log_equals:
    lea rdi, [call_log]
    mov rcx, [log_len]
.cmp:
    test rcx, rcx
    jz .end
    mov al, [rdi]
    cmp al, [rsi]
    jne .out
    inc rdi
    inc rsi
    dec rcx
    jmp .cmp
.end:
    cmp byte [rsi], 0
.out:
    ret

; rdi = string, rsi = expected prefix -> ZF set when rdi starts with rsi
prefix_equals:
.cmp:
    mov al, [rsi]
    test al, al
    jz .yes
    cmp al, [rdi]
    jne .out
    inc rdi
    inc rsi
    jmp .cmp
.yes:
    cmp al, al
.out:
    ret

; al = event letter
log_call:
    mov rcx, [log_len]
    cmp rcx, 63
    jae .full
    mov [call_log + rcx], al
    inc qword [log_len]
.full:
    ret

; ---------------------------------------------------------------- fakes ----
time_now_ns:
    mov rax, [probe_ns]
    add qword [probe_ns], 1000000000
    ret

; Bump allocator over a page-aligned arena; pmm_fail injects exhaustion.
pmm_alloc_contig:
    inc dword [pmm_calls]
    cmp dword [pmm_fail], 0
    jne .fail
    mov rax, [arena_next]
    test rax, rax
    jnz .have
    lea rax, [arena]
.have:
    mov rcx, rdi
    shl rcx, 12
    add rcx, rax
    lea rdx, [arena + ARENA_BYTES]
    cmp rcx, rdx
    ja .fail
    mov [arena_next], rcx
    ret
.fail:
    inc dword [pmm_failures]
    xor eax, eax
    ret

msix_alloc:
    mov eax, [fake_vector]
    ret
msix_program:
    mov [msix_dest], edx
    ret
pci_msix_enable:
    ret
sched_current:
    mov rax, [fake_task]
    ret

wait_prepare:
    mov dword [rdi + W_STATE], WS_WAITING
    mov al, 'P'
    jmp log_call

; park_action 1: the device completes (length 33) and its MSI-X vector
; fires; 2: the device is reset. Returns from the WAIT state like wait_park.
wait_park:
    push rbx
    mov rbx, rdi
    mov al, 'K'
    call log_call
    cmp dword [park_action], 1
    jne .reset
    mov rax, [park_req]
    mov edi, [rax + VR_HEAD]
    mov esi, 33
    call device_complete
    mov eax, [pci + PCI_QUEUES + VQ_VECTOR]
    sub eax, MSIX_FIRST
    mov rdi, [virtio_vector_queue + rax*8]
    call virtio_queue_irq
    jmp .state
.reset:
    cmp dword [park_action], 2
    jne .state
    lea rdi, [pci]
    call reset_and_setup
.state:
    mov ecx, [rbx + W_STATE]
    xor eax, eax
    cmp ecx, WS_DONE
    je .out
    mov eax, WAIT_ECANCELED
    cmp ecx, WS_CANCELED
    je .out
    mov dword [rbx + W_STATE], WS_TIMEDOUT
    mov eax, WAIT_ETIMEDOUT
.out:
    mov rdx, [rbx + W_RESULT]
    pop rbx
    ret

wait_complete:
    cmp dword [rdi + W_STATE], WS_WAITING
    jne .log
    mov [rdi + W_RESULT], rsi
    mov dword [rdi + W_STATE], WS_DONE
.log:
    mov al, 'C'
    jmp log_call

wait_cancel:
    cmp dword [rdi + W_STATE], WS_WAITING
    jne .log
    mov dword [rdi + W_STATE], WS_CANCELED
.log:
    mov al, 'X'
    jmp log_call

; Expected panics resume at panic_resume; any other panic fails the probe.
panic:
    cmp qword [panic_resume], 0
    je .unexpected
    lea rdi, [panic_msg]
    mov ecx, 63
.copy:
    lodsb
    stosb
    test al, al
    jz .resume
    dec ecx
    jnz .copy
    mov byte [rdi], 0
.resume:
    mov rsp, [panic_rsp]
    jmp qword [panic_resume]
.unexpected:
    mov edi, 99
    jmp fail

section '.rodata'
log_parked:   db "PKC", 0
log_canceled: db "PKX", 0
log_owner:    db "PC", 0
str_oom:      db "virtio: queue alloc failed", 0
str_bad_head: db "virtio: publish of an unowned or busy head", 0
str_not_owner: db "virtio: ring-owner operation on the wrong queue mode", 0

section '.data' writeable align 16
bsp_apic_id: dd 0
cpu_count:   dd 1                ; one CPU record: logical 0, x2APIC id 0
align 16
cpu_data:    rb CPU_SIZE

section '.bss' writeable align 4096
ARENA_BYTES = 64 * 4096
arena:        rb ARENA_BYTES
arena_next:   rq 1
probe_ns:     rq 1
pmm_calls:    rd 1
pmm_fail:     rd 1
pmm_failures: rd 1
fake_vector:  rd 1
msix_dest:    rd 1
park_action:  rd 1
fake_task:    rq 1
park_req:     rq 1
panic_resume: rq 1
panic_rsp:    rq 1
log_len:      rq 1
call_log:     rb 64
panic_msg:    rb 64
align 16
pci:          rb PCI_SIZE
align 16
common:       rb 64
notify:       rb 16
msix_table:   rb 64
dma_buf:      rb 64
ids:          rd QSIZE + 1
align 16
req_a:        rb VR_SIZE
align 16
req_b:        rb VR_SIZE
align 16
owner_wait:   rb W_SIZE
pairs:        rb QSIZE * VU_SIZE
pub:          rb QSIZE * VU_SIZE
