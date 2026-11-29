; virtio.asm - modern virtio-pci transport and asynchronous split virtqueues.
;
; Virtio 1.x devices only (OASIS virtio v1.2 cs01 §2.7 split virtqueues,
; §4.1 PCI transport): no transitional I/O BAR or pre-1.0 feature bits;
; VIRTIO_F_VERSION_1 is always negotiated, VIRTIO_F_EVENT_IDX when the driver
; asks for it. Request contract, ownership and locking: virtio.inc.
;
; Per-queue state lives in one 4 KiB page named by VQ_STATE. Every queue has
; one of two completion modes (virtio.inc):
;   VQ_MODE_REQUEST     descriptor free stack + bitmap (O(1) alloc/free,
;                       double-free detection) and a head -> VREQ map (O(1)
;                       completion lookup by used id); the MSI-X handler or a
;                       polling waiter consumes used entries and completes
;                       the request's WAIT.
;   VQ_MODE_RING_OWNER  the driver owns every descriptor as fixed slots; the
;                       bitmap marks published chain heads. The MSI-X
;                       handler only completes the owner WAIT; the owner task
;                       reads (id, length) pairs with virtio_ring_take and
;                       puts slots back with virtio_ring_republish.
; Both modes parse the used ring in one place (vqs_used_next): it checks
; (used.idx - last) <= queue size before reading an element (§2.7.8) and the
; mode validates every id (map entry / published bit), so a malformed device
; completion cannot complete an unrelated request or slot.
; With EVENT_IDX the driver re-arms interrupts by publishing used_event and
; suppresses notifications with vring_need_event (§2.7.10).

format ELF64
use64

include 'defs.inc'
include 'virtio.inc'
include 'platform/spinlock.inc'

extrn pmm_alloc_contig
extrn msix_alloc
extrn msix_program
extrn sched_current
extrn bsp_apic_id
extrn cpu_data
extrn cpu_count
extrn pci_msix_enable
extrn time_now_ns
extrn wait_prepare
extrn wait_park
extrn wait_complete
extrn wait_cancel
extrn panic

public virtio_queue_target
public virtio_init
public virtio_queue_irq            ; MSI-X handler, an IRQ-SSE audit root
public virtio_setup_queue
public virtio_finish
public virtio_qbase
public virtio_stop
public virtio_setup_config_irq
public virtio_desc_alloc_n
public virtio_desc_free
public virtio_desc_addr
public virtio_submit
public virtio_submit_quiet
public virtio_notify
public virtio_ring_owner
public virtio_ring_take
public virtio_ring_republish
public virtio_vector_queue
public virtio_await
public virtio_inflight
public virtio_reset_device

VIRTIO_F_EVENT_IDX = 29
VQ_SIZE_MAX        = 256
VIRTIO_RESET_NS    = 10000000000    ; device reset acknowledgement bound

; Queue state page. Lock: VQS_LOCK ticket lock, IRQs disabled while held;
; every other field is guarded by it.
VQS_LOCK      = 0                   ; ticket lock (platform/spinlock.inc)
VQS_PCI       = 8                   ; PCI record
VQS_VQ        = 16                  ; VQ record inside the PCI record
VQS_QUEUE     = 24                  ; dword queue index
VQS_SIZE      = 28                  ; dword ring size
VQS_TOP       = 32                  ; dword free descriptors on the stack
VQS_INFLIGHT  = 36                  ; dword mapped requests / published slots
VQS_MODE      = 40                  ; dword VQ_MODE_*
VQS_BROKEN    = 44                  ; dword: malformed used ring seen
VQS_OWNER_WAIT = 48                 ; ring-owner WAIT completed by the IRQ, or 0
VQS_BITMAP    = 64                  ; 256 bits: owned (request) / published (ring owner)
VQS_STACK     = 128                 ; u32[256] free descriptor ids
VQS_REQ       = VQS_STACK + VQ_SIZE_MAX * 4 ; u64[256] head -> VREQ
VQS_BYTES     = VQS_REQ + VQ_SIZE_MAX * 8

if VQS_BYTES > 4096
    err "virtio queue state exceeds a page"
end if

section '.text' executable
; rdi = PCI record. Returns only once the device acknowledges stopping DMA.
; The caller must not return borrowed buffers after an unacknowledged reset.
virtio_stop:
    push rbx
    push r12
    push r13
    mov rbx, [rdi + PCI_COMMON]
    test rbx, rbx
    jz .no_common
    mov byte [rbx + 0x14], 0
    ; A device acknowledges reset only after its in-flight requests have
    ; drained (virtio v1.2 section 2.4), which may take as long as its slowest request.
    call time_now_ns
    mov r12, rax
    mov r13, VIRTIO_RESET_NS
.wait:
    mov al, [rbx + 0x14]
    test al, al
    jz .reset_ok
    pause
    call time_now_ns
    sub rax, r12
    cmp rax, r13
    jb .wait
    jmp .reset_timeout
.reset_ok:
    pop r13
    pop r12
    pop rbx
    ret
.no_common:
    mov rsi, msg_no_common
    jmp panic
.reset_timeout:
    mov rsi, msg_reset
    jmp panic

; rdi = PCI record, esi = driver feature bits (low 32)
virtio_init:
    push r12
    push r13
    mov r13, rdi
    call virtio_stop
    mov r12, [r13 + PCI_COMMON]
    mov byte [r12 + 0x14], 1        ; ACKNOWLEDGE
    or byte [r12 + 0x14], 2         ; DRIVER

    ; Feature page 0: device features are at 0x00/0x04; driver features
    ; are at 0x08/0x0C.
    mov dword [r12 + 0x00], 0
    and esi, [r12 + 0x04]
    mov [r13 + PCI_FEAT_LO], esi
    mov dword [r12 + 0x08], 0
    mov [r12 + 0x0C], esi

    ; Feature page 1: VERSION_1 is bit 32.
    mov dword [r12 + 0x00], 1
    mov eax, [r12 + 0x04]
    and eax, 1
    jz .bad_features
    mov [r13 + PCI_FEAT_HI], eax
    mov dword [r12 + 0x08], 1
    mov [r12 + 0x0C], eax

    or byte [r12 + 0x14], 8         ; FEATURES_OK
    mov al, [r12 + 0x14]
    test al, 8
    jz .bad_features

    mov word [r12 + 0x10], 0xFFFF   ; no config interrupt
    pop r13
    pop r12
    ret
.bad_features:
    mov rsi, msg_features
    call panic

; rdi = PCI record, esi = queue index, r8d = logical id of the CPU its
; MSI-X vector interrupts (CPU_APIC of cpu_data[r8d]; allocated by
; cpu_alloc, below cpu_count).  Panics when the queue cannot exist; a queue
; without an MSI-X vector is drained by its waiters and owner task.
virtio_setup_queue:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov [rsp], r8d                  ; interrupt target CPU
    mov r12, rdi
    mov r13d, esi
    mov r14, [r12 + PCI_COMMON]
    test r14, r14
    jz .no_common
    cmp r13d, 8
    jae .bad_queue

    mov [r14 + 0x16], r13w          ; queue_select
    movzx r15d, word [r14 + 0x18]   ; queue_size (device maximum)
    test r15d, r15d
    jz .no_queue
    cmp r15d, VQ_SIZE_MAX
    jbe .size_ok
    ; The driver may select any smaller power of two (§4.1.4.3).
    mov r15d, VQ_SIZE_MAX
    mov [r14 + 0x18], r15w
.size_ok:
    mov rdi, r12
    mov esi, r13d
    call virtio_qbase
    mov rbx, rax
    mov dword [rbx + VQ_LAST], 0
    mov dword [rbx + VQ_KICKED], 0
    mov dword [rbx + VQ_EVENT], 0
    test dword [r12 + PCI_FEAT_LO], 1 shl VIRTIO_F_EVENT_IDX
    jz .no_event_idx
    mov dword [rbx + VQ_EVENT], 1
.no_event_idx:
    ; A device reset keeps the guest queue records. Reuse their rings when
    ; the queue size is unchanged instead of leaking and allocating new pages.
    cmp dword [rbx + VQ_SIZE], r15d
    jne .fresh_queues
    cmp qword [rbx + VQ_DESC], 0
    je .fresh_queues
    mov rdi, [rbx + VQ_DESC]
    mov ecx, r15d
    shl ecx, 1
    xor eax, eax
    rep stosq
    mov rdi, [rbx + VQ_AVAIL]
    lea ecx, [r15d * 2 + 8]
    xor eax, eax
    rep stosb
    mov rdi, [rbx + VQ_USED]
    lea ecx, [r15d * 8 + 8]
    xor eax, eax
    rep stosb
    jmp .queues_ready

.fresh_queues:
    mov edi, r15d
    shl edi, 4
    call vq_alloc
    test rax, rax
    jz .oom
    mov [rbx + VQ_DESC], rax
    ; available ring + used_event
    lea edi, [r15d * 2 + 8]
    call vq_alloc
    test rax, rax
    jz .oom
    mov [rbx + VQ_AVAIL], rax
    ; used ring + avail_event
    lea edi, [r15d * 8 + 8]
    call vq_alloc
    test rax, rax
    jz .oom
    mov [rbx + VQ_USED], rax
.queues_ready:
    mov [rbx + VQ_SIZE], r15d
    mov rax, [rbx + VQ_STATE]
    test rax, rax
    jnz .have_state
    mov edi, VQS_BYTES
    call vq_alloc
    test rax, rax
    jz .oom
    mov [rbx + VQ_STATE], rax
.have_state:
    cmp dword [rax + VQS_INFLIGHT], 0
    jne .mapped_requests
    mov [rax + VQS_PCI], r12
    mov [rax + VQS_VQ], rbx
    mov [rax + VQS_QUEUE], r13d
    mov [rax + VQS_SIZE], r15d
    mov rdi, rax
    call vqs_desc_reset

    mov eax, [rbx + VQ_DESC]
    mov [r14 + 0x20], eax
    mov eax, [rbx + VQ_DESC + 4]
    mov [r14 + 0x24], eax
    mov eax, [rbx + VQ_AVAIL]
    mov [r14 + 0x28], eax
    mov eax, [rbx + VQ_AVAIL + 4]
    mov [r14 + 0x2C], eax
    mov eax, [rbx + VQ_USED]
    mov [r14 + 0x30], eax
    mov eax, [rbx + VQ_USED + 4]
    mov [r14 + 0x34], eax

    movzx eax, word [r14 + 0x1E]    ; queue_notify_off
    mov [rbx + VQ_NOTIFY], eax
    mov word [r14 + 0x1A], 0xFFFF   ; no vector by default

    ; MSI-X table entry q, when available
    mov eax, [r12 + PCI_MSIX_ENTRIES]
    cmp r13d, eax
    jae .enable
    mov eax, [rbx + VQ_VECTOR]
    test eax, eax
    jnz .have_vector
    call msix_alloc
    test eax, eax
    jz .enable
    mov [rbx + VQ_VECTOR], eax
    ; runtime/irq.asm routes the vector here (virtio_queue_irq).
    sub eax, MSIX_FIRST
    mov rdx, [rbx + VQ_STATE]
    mov [virtio_vector_queue + rax*8], rdx
    mov eax, [rbx + VQ_VECTOR]
.have_vector:
    mov r8, [r12 + PCI_MSIX_TABLE]
    mov ecx, r13d
    shl ecx, 4
    add r8, rcx
    mov rdi, r8
    mov esi, eax
    mov edx, [rsp]
    cmp edx, [cpu_count]
    jae .bad_cpu
    imul rdx, rdx, CPU_SIZE
    mov edx, [cpu_data + rdx + CPU_APIC]
    call msix_program
    mov [r14 + 0x1A], r13w          ; queue_msix_vector = table index
    cmp word [r14 + 0x1A], 0xFFFF
    je .bad_vector
.enable:
    mov word [r14 + 0x1C], 1        ; queue_enable
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

.no_common:
    mov rsi, msg_no_common
    call panic
.bad_cpu:
    mov rsi, msg_bad_cpu
    call panic
.bad_queue:
    mov rsi, msg_bad_queue
    call panic
.no_queue:
    mov rsi, msg_no_queue
    call panic
.oom:
    mov rsi, msg_oom
    call panic
.mapped_requests:
    mov rsi, msg_mapped
    call panic
.bad_vector:
    mov rsi, msg_no_msix
    call panic

; rdi = PCI record
virtio_finish:
    push r12
    mov r12, [rdi + PCI_COMMON]
    mov al, [r12 + 0x14]
    or al, 4                        ; DRIVER_OK
    mov [r12 + 0x14], al
    call pci_msix_enable
    pop r12
    ret

; rdi = PCI record, esi = queue index -> rax = queue record
virtio_qbase:
    mov eax, esi
    imul eax, VQ_STRIDE
    add eax, PCI_QUEUES
    add rax, rdi
    ret

; rdi = PCI record, esi = queue -> rax VQ record, rdx state page (panics if
; the queue was never set up: a driver bug, not a device condition)
vq_lookup:
    call virtio_qbase
    mov rdx, [rax + VQ_STATE]
    test rdx, rdx
    jz .none
    ret
.none:
    mov rsi, msg_no_state
    jmp panic

; ------------------------------------------------------------------ lock ----
; rdi = state page -> rax saved RFLAGS.  Ticket lock (platform/spinlock.inc)
; with IRQs off while held.  Clobbers flags.
vqs_lock:
    ticket_lock_irq rdi + VQS_LOCK
    pop rax
    ret

; rdi = state page, rsi = saved RFLAGS.  Clobbers flags.
vqs_unlock:
    ticket_unlock rdi + VQS_LOCK
    push rsi
    popfq
    ret

; rdi = state page, lock held or queue offline. No mapped requests and no
; published slots. A request queue gets every descriptor back on its free
; stack; a ring-owner queue keeps all of them with the driver (empty stack).
vqs_desc_reset:
    mov ecx, [rdi + VQS_SIZE]
    mov [rdi + VQS_TOP], ecx
    mov dword [rdi + VQS_INFLIGHT], 0
    mov dword [rdi + VQS_BROKEN], 0
    xor eax, eax
    mov [rdi + VQS_BITMAP + 0], rax
    mov [rdi + VQS_BITMAP + 8], rax
    mov [rdi + VQS_BITMAP + 16], rax
    mov [rdi + VQS_BITMAP + 24], rax
    cmp dword [rdi + VQS_MODE], VQ_MODE_RING_OWNER
    jne .stack
    mov [rdi + VQS_TOP], eax
.stack:
    cmp eax, ecx
    jae .map
    mov [rdi + VQS_STACK + rax*4], eax
    inc eax
    jmp .stack
.map:
    xor eax, eax
.clear:
    cmp eax, VQ_SIZE_MAX
    jae .done
    mov qword [rdi + VQS_REQ + rax*8], 0
    inc eax
    jmp .clear
.done:
    ret

; --------------------------------------------------------- ring owner ------
; rdi = VQ record (set up, nothing in flight), rsi = owner WAIT or 0.
; Switches the queue to VQ_MODE_RING_OWNER: every descriptor becomes a fixed
; driver slot, nothing is published, and the queue's MSI-X handler completes
; rsi instead of consuming used entries. The mode persists across
; virtio_reset_device; the driver republishes its slots after a reset.
virtio_ring_owner:
    push rbx
    push r12
    push r13
    mov r12, rsi
    mov rbx, [rdi + VQ_STATE]
    test rbx, rbx
    jz .no_state
    mov rdi, rbx
    call vqs_lock
    mov r13, rax
    cmp dword [rbx + VQS_INFLIGHT], 0
    jne .in_flight
    mov dword [rbx + VQS_MODE], VQ_MODE_RING_OWNER
    mov [rbx + VQS_OWNER_WAIT], r12
    mov rdi, rbx
    call vqs_desc_reset
    mov rdi, rbx
    mov rsi, r13
    call vqs_unlock
    pop r13
    pop r12
    pop rbx
    ret
.no_state:
    mov rsi, msg_no_state
    jmp panic
.in_flight:
    mov rsi, msg_mapped
    jmp panic

; rdi = VQ record, rsi = VU pair array, edx = capacity -> eax pairs written,
; -1 when the used ring is malformed (the queue stays broken until
; virtio_reset_device). Each pair is a used element of a published slot:
; VU_ID = chain head, VU_LEN = device-written bytes. The slot is no longer
; published; its descriptors and buffers are the driver's again. Fewer
; pairs than the capacity means the ring was empty and, with EVENT_IDX,
; used_event was re-armed; a full array means the owner must take again.
virtio_ring_take:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r13, rdi
    mov rbx, [r13 + VQ_STATE]
    mov r12, rsi
    mov r15d, edx
    mov rdi, rbx
    call vqs_lock
    mov [rsp], rax
    cmp dword [rbx + VQS_MODE], VQ_MODE_RING_OWNER
    jne .not_owner
    cmp dword [rbx + VQS_BROKEN], 0
    jne .bad
    mov r14, [r13 + VQ_USED]
    xor ebp, ebp
.loop:
    cmp ebp, r15d
    jae .unlock
    call vqs_used_next
    test eax, eax
    jz .unlock
    js .bad
    btr dword [rbx + VQS_BITMAP], edi
    jnc .bad                        ; not a published slot head
    dec dword [rbx + VQS_INFLIGHT]
    mov [r12 + rbp*8 + VU_ID], edi
    mov [r12 + rbp*8 + VU_LEN], r8d
    inc ebp
    jmp .loop
.unlock:
    mov rdi, rbx
    mov rsi, [rsp]
    call vqs_unlock
    mov eax, ebp
    jmp .out
.bad:
    mov dword [rbx + VQS_BROKEN], 1
    mov rdi, rbx
    mov rsi, [rsp]
    call vqs_unlock
    mov eax, -1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.not_owner:
    mov rsi, msg_not_owner
    jmp panic

; rdi = VQ record, rsi = VU pair array (VU_ID read), edx = count. Publishes
; each slot head in array order under one lock acquisition, then notifies
; once (EVENT_IDX aware). The driver wrote each slot's descriptors before
; the call; ownership of them and their buffers passes to the device.
; Publishing an id that is out of range or already published is a driver
; bug (panic).
virtio_ring_republish:
    test edx, edx
    jz .none
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r13, rdi
    mov rbx, [r13 + VQ_STATE]
    mov r12, rsi
    mov r15d, edx
    mov rdi, rbx
    call vqs_lock
    mov r14, rax
    cmp dword [rbx + VQS_MODE], VQ_MODE_RING_OWNER
    jne .not_owner
    mov r8, [r13 + VQ_AVAIL]
    movzx edx, word [r8 + 2]
    mov r9d, [rbx + VQS_SIZE]
    dec r9d
    xor ecx, ecx
.slot:
    cmp ecx, r15d
    jae .publish
    mov eax, [r12 + rcx*8 + VU_ID]
    cmp eax, [rbx + VQS_SIZE]
    jae .bad_head
    bts dword [rbx + VQS_BITMAP], eax
    jc .bad_head
    inc dword [rbx + VQS_INFLIGHT]
    mov r10d, edx
    and r10d, r9d
    mov [r8 + 4 + r10*2], ax
    inc edx
    inc ecx
    jmp .slot
.publish:
    ; Ring-slot stores precede the index store (x86-TSO store order).
    mov [r8 + 2], dx
    call vqs_notify_locked
    mov rdi, rbx
    mov rsi, r14
    call vqs_unlock
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
.none:
    ret
.not_owner:
    mov rsi, msg_not_owner
    jmp panic
.bad_head:
    mov rsi, msg_bad_head
    jmp panic

; ------------------------------------------------------------ descriptors --
; rdi=PCI, esi=queue, edx=count, rcx=u32 output array -> eax 1/0
virtio_desc_alloc_n:
    push rbx
    push r12
    push r13
    push r14
    mov r12d, edx
    mov r13, rcx
    call vq_lookup
    mov rbx, rdx
    test r12d, r12d
    jz .fail_unlocked
    mov rdi, rbx
    call vqs_lock
    mov r14, rax
    mov eax, [rbx + VQS_TOP]
    cmp eax, r12d
    jb .fail
    sub eax, r12d
    mov [rbx + VQS_TOP], eax
    xor ecx, ecx
.copy:
    cmp ecx, r12d
    jae .ok
    lea edx, [eax + ecx]
    mov edx, [rbx + VQS_STACK + rdx*4]
    bts dword [rbx + VQS_BITMAP], edx
    jc .corrupt
    mov [r13 + rcx*4], edx
    inc ecx
    jmp .copy
.ok:
    mov rdi, rbx
    mov rsi, r14
    call vqs_unlock
    mov eax, 1
    jmp .out
.fail:
    mov rdi, rbx
    mov rsi, r14
    call vqs_unlock
.fail_unlocked:
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.corrupt:
    mov rsi, msg_desc_corrupt
    call panic

; rdi=PCI record, esi=queue, edx=id -> eax 1/0. Only for descriptors that were
; never submitted (a driver failing between allocation and submission).
virtio_desc_free:
    push rbx
    push r12
    push r13
    mov r12d, edx
    call vq_lookup
    mov rbx, rdx
    mov rdi, rbx
    call vqs_lock
    mov r13, rax
    mov edi, r12d
    call vqs_desc_put
    mov r12d, eax
    mov rdi, rbx
    mov rsi, r13
    call vqs_unlock
    mov eax, r12d
    pop r13
    pop r12
    pop rbx
    ret

; rbx = state page (locked), edi = id -> eax 1 freed, 0 not owned
vqs_desc_put:
    cmp edi, [rbx + VQS_SIZE]
    jae .bad
    btr dword [rbx + VQS_BITMAP], edi
    jnc .bad
    mov eax, [rbx + VQS_TOP]
    mov [rbx + VQS_STACK + rax*4], edi
    inc eax
    mov [rbx + VQS_TOP], eax
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; rdi=PCI record, esi=queue, edx=id -> rax descriptor address
virtio_desc_addr:
    push rdx
    call virtio_qbase
    pop rdx
    mov edx, edx
    shl rdx, 4
    add rdx, [rax + VQ_DESC]
    mov rax, rdx
    ret

; ------------------------------------------------------------- submission --
; rdi=PCI record, esi=queue, rdx=VREQ: publish and notify.
virtio_submit:
    mov ecx, 1
    jmp vq_submit

; rdi=PCI record, esi=queue, rdx=VREQ: publish; the caller notifies once
; after its batch (virtio_notify).
virtio_submit_quiet:
    xor ecx, ecx

; ecx = notify flag
vq_submit:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdx
    mov r15d, ecx
    call vq_lookup
    mov r13, rax                    ; VQ
    mov rbx, rdx                    ; state
    and dword [r12 + VR_FLAGS], not VRF_PARKED
    ; A waiter parks only when an interrupt will drain the queue and there
    ; is a task to wake; otherwise virtio_await polls the used ring.
    cmp dword [r13 + VQ_VECTOR], 0
    je .publish
    call sched_current
    test rax, rax
    jz .publish
    lea rdi, [r12 + VR_WAIT]
    call wait_prepare
    or dword [r12 + VR_FLAGS], VRF_PARKED
.publish:
    mov rdi, rbx
    call vqs_lock
    mov r14, rax
    cmp dword [rbx + VQS_MODE], VQ_MODE_REQUEST
    jne .bad_head
    mov eax, [r12 + VR_HEAD]
    cmp eax, [rbx + VQS_SIZE]
    jae .bad_head
    bt dword [rbx + VQS_BITMAP], eax
    jnc .bad_head
    cmp qword [rbx + VQS_REQ + rax*8], 0
    jne .bad_head
    mov [rbx + VQS_REQ + rax*8], r12
    inc dword [rbx + VQS_INFLIGHT]
    mov dword [r12 + VR_STATE], VRS_PENDING
    mov dword [r12 + VR_LEN], 0
    ; Descriptor and ring-slot stores precede the index store (x86-TSO keeps
    ; store order for write-back memory, so the device sees them first).
    mov r8, [r13 + VQ_AVAIL]
    movzx edx, word [r8 + 2]
    mov ecx, [r13 + VQ_SIZE]
    dec ecx
    and ecx, edx
    mov [r8 + 4 + rcx*2], ax
    inc edx
    mov [r8 + 2], dx
    test r15d, r15d
    jz .unlock
    call vqs_notify_locked
.unlock:
    mov rdi, rbx
    mov rsi, r14
    call vqs_unlock
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad_head:
    mov rsi, msg_bad_head
    call panic

; rdi=PCI record, esi=queue
virtio_notify:
    push rbx
    push r13
    push r14
    call vq_lookup
    mov r13, rax
    mov rbx, rdx
    mov rdi, rbx
    call vqs_lock
    mov r14, rax
    call vqs_notify_locked
    mov rdi, rbx
    mov rsi, r14
    call vqs_unlock
    pop r14
    pop r13
    pop rbx
    ret

; rbx = state (locked), r13 = VQ. Notifies unless EVENT_IDX says the device
; has not asked for this range: vring_need_event(avail_event, new, old).
vqs_notify_locked:
    mov r8, [r13 + VQ_AVAIL]
    movzx eax, word [r8 + 2]        ; new
    mov edx, [r13 + VQ_KICKED]      ; old
    mov [r13 + VQ_KICKED], eax
    cmp eax, edx
    je .done
    mfence                          ; avail.idx store before avail_event load
    cmp dword [r13 + VQ_EVENT], 0
    je .kick
    mov r9, [r13 + VQ_USED]
    mov ecx, [r13 + VQ_SIZE]
    movzx ecx, word [r9 + 4 + rcx*8] ; avail_event
    mov r10d, eax
    sub r10d, ecx
    dec r10d
    and r10d, 0xFFFF                ; new - event - 1
    sub eax, edx
    and eax, 0xFFFF                 ; new - old
    cmp r10d, eax
    jae .done
.kick:
    mov r9, [rbx + VQS_PCI]
    mov eax, [r13 + VQ_NOTIFY]
    imul eax, [r9 + PCI_NOTIFY_MULT]
    mov rdx, [r9 + PCI_NOTIFY]
    mov ecx, [rbx + VQS_QUEUE]
    mov [rdx + rax], cx
.done:
    ret

; ------------------------------------------------------------- completion --
; MSI-X handler (runtime/irq.asm routes the vector), rdi = queue state page,
; IRQs disabled. A ring-owner queue only completes its owner WAIT: the owner
; task takes the used entries. A request queue drains to empty: at most the
; ring size of entries can be outstanding, so the pass is bounded, and
; stopping early would strand a parked waiter whose completion sits behind
; the budget with no further interrupt to come (with EVENT_IDX the device
; only interrupts past the re-armed used_event).
virtio_queue_irq:
    cmp dword [rdi + VQS_MODE], VQ_MODE_RING_OWNER
    je .owner
    mov esi, [rdi + VQS_SIZE]
    jmp vqs_drain
.owner:
    mov rdi, [rdi + VQS_OWNER_WAIT]
    test rdi, rdi
    jz .none
    xor esi, esi
    jmp wait_complete
.none:
    ret

; rbx = state (locked), r13 = VQ, r14 = used ring. The single used-ring
; parser. -> eax 1: edi = id (< queue size), r8d = length, VQ_LAST advanced;
; eax 0: ring empty (with EVENT_IDX used_event re-armed at VQ_LAST, then
; re-checked so an entry published before the device saw it is not
; stranded); eax -1: malformed used index or id. Clobbers ecx, r8.
vqs_used_next:
    movzx eax, word [r14 + 2]
    sub eax, [r13 + VQ_LAST]
    and eax, 0xFFFF
    jz .empty
    cmp eax, [rbx + VQS_SIZE]
    ja .bad
    ; x86-TSO orders the element load after the index load.
    mov eax, [r13 + VQ_LAST]
    mov ecx, [rbx + VQS_SIZE]
    dec ecx
    and eax, ecx
    mov edi, [r14 + 4 + rax*8]      ; id
    mov r8d, [r14 + 8 + rax*8]      ; length
    cmp edi, [rbx + VQS_SIZE]
    jae .bad
    mov eax, [r13 + VQ_LAST]
    inc eax
    and eax, 0xFFFF
    mov [r13 + VQ_LAST], eax
    mov eax, 1
    ret
.empty:
    cmp dword [r13 + VQ_EVENT], 0
    je .none
    mov r8, [r13 + VQ_AVAIL]
    mov ecx, [r13 + VQ_SIZE]
    mov eax, [r13 + VQ_LAST]
    mov [r8 + 4 + rcx*2], ax        ; used_event
    mfence
    movzx eax, word [r14 + 2]
    cmp eax, [r13 + VQ_LAST]
    jne vqs_used_next
.none:
    xor eax, eax
    ret
.bad:
    mov eax, -1
    ret

; rdi = request-queue state page, esi = budget -> eax entries consumed, -1
; when the used ring is malformed (the queue stays broken until
; virtio_reset_device).
vqs_drain:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12d, esi
    call vqs_lock
    mov [rsp], rax
    cmp dword [rbx + VQS_BROKEN], 0
    jne .bad
    mov r13, [rbx + VQS_VQ]
    mov r14, [r13 + VQ_USED]
    xor ebp, ebp
.loop:
    cmp ebp, r12d
    jae .unlock
    call vqs_used_next
    test eax, eax
    jz .unlock
    js .bad
    mov r15, [rbx + VQS_REQ + rdi*8]
    test r15, r15
    jz .bad
    mov qword [rbx + VQS_REQ + rdi*8], 0
    dec dword [rbx + VQS_INFLIGHT]
    mov [r15 + VR_LEN], r8d
    call vqs_free_chain
    test eax, eax
    jz .bad
    mov dword [r15 + VR_STATE], VRS_DONE
    call vqs_finish
    inc ebp
    jmp .loop
.unlock:
    mov rdi, rbx
    mov rsi, [rsp]
    call vqs_unlock
    mov eax, ebp
    jmp .out
.bad:
    mov dword [rbx + VQS_BROKEN], 1
    mov rdi, rbx
    mov rsi, [rsp]
    call vqs_unlock
    mov eax, -1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rbx = state (locked), r13 = VQ, edi = head -> eax 1, 0 malformed chain.
; Walks NEXT links (bounded by the ring size) and frees every descriptor.
vqs_free_chain:
    mov r9, [r13 + VQ_DESC]
    mov r10d, [rbx + VQS_SIZE]
.next:
    mov r11d, edi
    shl r11, 4
    movzx ecx, word [r9 + r11 + 12] ; flags
    movzx edx, word [r9 + r11 + 14] ; next
    push rcx
    push rdx
    call vqs_desc_put
    pop rdx
    pop rcx
    test eax, eax
    jz .bad
    test ecx, VIRTQ_DESC_F_NEXT
    jz .ok
    mov edi, edx
    dec r10d
    jnz .next
.bad:
    xor eax, eax
    ret
.ok:
    mov eax, 1
    ret

; rbx = state (locked), r15 = VREQ with its final VR_STATE: a parked waiter
; is completed (DONE) or canceled; a polling waiter observes VR_STATE.
vqs_finish:
    test dword [r15 + VR_FLAGS], VRF_PARKED
    jz .done
    lea rdi, [r15 + VR_WAIT]
    cmp dword [r15 + VR_STATE], VRS_DONE
    jne .cancel
    mov esi, [r15 + VR_LEN]
    jmp wait_complete
.cancel:
    jmp wait_cancel
.done:
    ret

; rdi=PCI record, esi=queue -> eax mapped (in-flight) requests
virtio_inflight:
    call vq_lookup
    mov eax, [rdx + VQS_INFLIGHT]
    ret

; rdi=PCI record, esi=queue, rdx=waiter VREQ, rcx=absolute deadline ns or
; WAIT_FOREVER -> eax VIO_*, edx VR_LEN. Parks when the request was submitted
; with a waiter, else polls the used ring (boot context or vectorless queue).
; A request still pending at the deadline becomes VRS_ABANDONED: see
; virtio.inc for the mandatory reset before its buffers are released.
virtio_await:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdx
    mov r13, rcx
    call vq_lookup
    mov rbx, rdx
    test dword [r12 + VR_FLAGS], VRF_PARKED
    jz .poll
    lea rdi, [r12 + VR_WAIT]
    mov rsi, r13
    call wait_park
    jmp .settle
.poll:
    mov rdi, rbx
    mov esi, VIO_DRAIN_BUDGET
    call vqs_drain
    cmp eax, -1
    je .proto
    cmp dword [r12 + VR_STATE], VRS_PENDING
    jne .settle
    cmp r13, WAIT_FOREVER
    je .spin
    call time_now_ns
    cmp rax, r13
    jae .settle
.spin:
    pause
    jmp .poll
.proto:
    mov r15d, VIO_EPROTO
    jmp .abandon
.settle:
    mov r15d, VIO_ETIMEDOUT
.abandon:
    mov rdi, rbx
    call vqs_lock
    mov r14, rax
    mov eax, [r12 + VR_STATE]
    cmp eax, VRS_PENDING
    jne .final
    mov dword [r12 + VR_STATE], VRS_ABANDONED
    mov eax, r15d
    jmp .unlock
.final:
    cmp eax, VRS_DONE
    je .ok
    mov eax, VIO_ECANCELED
    cmp dword [r12 + VR_STATE], VRS_CANCELED
    je .unlock
    mov eax, r15d                   ; already abandoned by an earlier await
    jmp .unlock
.ok:
    xor eax, eax
.unlock:
    mov r15d, eax
    mov rdi, rbx
    mov rsi, r14
    call vqs_unlock
    mov eax, r15d
    mov edx, [r12 + VR_LEN]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = PCI record. Stops device DMA (virtio_stop), then retires every
; request still mapped on any of its queues with VRS_CANCELED and frees all
; descriptors. The driver re-runs virtio_init/setup_queue/finish afterwards.
virtio_reset_device:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    call virtio_stop
    xor ebp, ebp
.queue:
    cmp ebp, 8
    jae .done
    mov rdi, r12
    mov esi, ebp
    call virtio_qbase
    mov r13, rax
    mov rbx, [r13 + VQ_STATE]
    test rbx, rbx
    jz .next_queue
    mov rdi, rbx
    call vqs_lock
    mov [rsp], rax
    xor r14d, r14d
.slot:
    cmp r14d, VQ_SIZE_MAX
    jae .slots_done
    mov r15, [rbx + VQS_REQ + r14*8]
    test r15, r15
    jz .next_slot
    mov qword [rbx + VQS_REQ + r14*8], 0
    mov dword [r15 + VR_STATE], VRS_CANCELED
    call vqs_finish
.next_slot:
    inc r14d
    jmp .slot
.slots_done:
    mov rdi, rbx
    call vqs_desc_reset
    mov dword [r13 + VQ_LAST], 0
    mov dword [r13 + VQ_KICKED], 0
    mov rdi, rbx
    mov rsi, [rsp]
    call vqs_unlock
.next_queue:
    inc ebp
    jmp .queue
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = PCI record, esi = queue (set up, with an MSI-X entry or none), edx =
; logical CPU below cpu_count: retarget the queue's interrupt.  The entry is
; masked while its address changes (PCI Local Bus 3.0, 6.8.3.5: software
; must not modify an unmasked entry's address/data).
virtio_queue_target:
    cmp esi, [rdi + PCI_MSIX_ENTRIES]
    jae .none
    push rbx
    mov rax, [rdi + PCI_MSIX_TABLE]
    mov ecx, esi
    shl ecx, 4
    lea rbx, [rax + rcx]
    push rdx
    call virtio_qbase
    pop rdx
    mov esi, [rax + VQ_VECTOR]
    test esi, esi
    jz .unvectored
    or dword [rbx + 12], 1          ; mask
    imul rdx, rdx, CPU_SIZE
    mov edx, [cpu_data + rdx + CPU_APIC]
    mov rdi, rbx
    call msix_program               ; address, data, unmask
.unvectored:
    pop rbx
.none:
    ret

; ------------------------------------------------------------- config IRQ --
; rdi=PCI record -> eax vector or 0.  Reserves the final MSI-X table entry for
; configuration changes and leaves queue entries untouched.
virtio_setup_config_irq:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, [r12 + PCI_COMMON]
    test r13, r13
    jz .none
    mov eax, [r12 + PCI_MSIX_ENTRIES]
    cmp eax, 1
    jbe .none
    dec eax
    mov ebx, eax                    ; table index
    mov eax, [r12 + PCI_CONFIG_VECTOR]
    test eax, eax
    jnz .have_config_vector
    call msix_alloc
    test eax, eax
    jz .none
    mov [r12 + PCI_CONFIG_VECTOR], eax
.have_config_vector:
    mov r8d, eax                    ; vector
    mov r9, [r12 + PCI_MSIX_TABLE]
    mov ecx, ebx
    shl ecx, 4
    add r9, rcx
    mov rdi, r9
    mov esi, r8d
    mov edx, [bsp_apic_id]
    call msix_program
    mov [r13 + 0x10], bx            ; msix_config table index
    mov eax, r8d
    jmp .out
.none:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; edi = bytes -> rax page-aligned physical memory or 0. pmm_alloc_contig
; returns zeroed frames (runtime/mem.asm), which the rings rely on.
vq_alloc:
    add edi, 4095
    shr edi, 12
    jmp pmm_alloc_contig

section '.rodata'
msg_no_common:    db "virtio: no common cfg", 10, 0
msg_reset:        db "virtio: reset timeout", 10, 0
msg_features:     db "virtio: FEATURES_OK failed", 10, 0
msg_bad_queue:    db "virtio: bad queue", 10, 0
msg_bad_cpu:      db "virtio: queue interrupt target CPU not allocated", 10, 0
msg_no_queue:     db "virtio: queue unavailable", 10, 0
msg_oom:          db "virtio: queue alloc failed", 10, 0
msg_no_msix:      db "virtio: MSI-X vector rejected", 10, 0
msg_no_state:     db "virtio: queue used before setup", 10, 0
msg_mapped:       db "virtio: queue setup with requests in flight", 10, 0
msg_bad_head:     db "virtio: publish of an unowned or busy head", 10, 0
msg_not_owner:    db "virtio: ring-owner operation on the wrong queue mode", 10, 0
msg_desc_corrupt: db "virtio: descriptor stack corrupt", 10, 0

section '.bss' writeable align 8
; MSI-X vector -> queue state page. Written at queue setup (boot or device
; reset on the owning task), read by runtime/irq.asm in IRQ context.
virtio_vector_queue: rq MSIX_LAST - MSIX_FIRST + 1
