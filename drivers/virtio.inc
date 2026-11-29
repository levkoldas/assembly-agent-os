; virtio.inc - virtqueue contract (drivers/virtio.asm).
;
; One owner for every split virtqueue: descriptor bookkeeping, publication,
; used-ring parsing, completion and reset retirement all live in virtio.asm.
; Drivers own their request records, slots and the buffers named by the
; descriptors; virtio.asm never frees driver memory. Each queue has one mode.
;
; VQ_MODE_REQUEST (default): request/response traffic (blk, rng, rtc, snd
; control). A VREQ is embedded in (or is the head of) a driver request record:
;   1. virtio_desc_alloc_n claims descriptor ids; the driver fills the chain
;      (NEXT flags/links) and sets VR_HEAD and VR_FLAGS.
;   2. virtio_submit / virtio_submit_quiet publish the chain. Ownership of the
;      descriptors and of every buffer they name passes to the device.
;   3. The queue's MSI-X handler (virtio_queue_irq) or a polling
;      virtio_await consumes used entries: it frees the chain's descriptors,
;      stores the used length in VR_LEN, sets VR_STATE = VRS_DONE and
;      completes VR_WAIT when the waiter parked.
;   4. virtio_await(req, deadline) is the synchronous consumer. On timeout it
;      marks the request VRS_ABANDONED and returns VIO_ETIMEDOUT; the device
;      still owns the buffers. The caller must then call
;      virtio_reset_device, which stops DMA and retires every request still
;      mapped on the device with VRS_CANCELED (parked waiters get
;      VIO_ECANCELED). Only after the reset may the abandoned request's
;      buffers be freed or reused.
;
; VQ_MODE_RING_OWNER (virtio_ring_owner after virtio_setup_queue): streams of
; small completions consumed by one owner task (input events, GPU control
; and cursor, sound periods, net RX/TX). The driver owns every descriptor as
; fixed slots: a slot's chain head and links are chosen by the driver and
; never allocated or freed. The MSI-X handler does not touch the used ring;
; it only completes the owner WAIT, the owner task's own (or none for 0,
; which leaves the owner polling). The owner:
;   - wait_prepare(owner WAIT) when it will park, then virtio_ring_take, which
;     returns (VU_ID head, VU_LEN length) pairs in used order and marks
;     those slots unpublished: their descriptors and buffers are the
;     driver's again, handled in place;
;   - virtio_ring_republish puts slot heads (VU_ID of a pair array) back in
;     the avail ring under one lock acquisition with one notification.
; A device reset unpublishes every slot; the driver republishes after
; re-running queue setup.
;
; Locking: each queue's state page has a ticket lock (VQS lock, taken with
; IRQs disabled) that guards descriptor ownership, the avail/used rings and
; the head -> VREQ map. VR_STATE/VR_LEN are written only under that lock; a
; driver reads them after completion is observed. Completion wakes run under
; the queue lock (lock order: queue -> run queue).

include 'runtime/wait.inc'

VR_WAIT  = 0                        ; WAIT record (runtime/wait.inc)
VR_HEAD  = W_SIZE                   ; dword head descriptor id
VR_STATE = W_SIZE + 4               ; dword VRS_*
VR_LEN   = W_SIZE + 8               ; dword used length from the device
VR_FLAGS = W_SIZE + 12              ; dword VRF_*
VR_SIZE  = W_SIZE + 16

VRS_IDLE      = 0                   ; not submitted
VRS_PENDING   = 1                   ; device owns descriptors and buffers
VRS_DONE      = 2                   ; used entry consumed, VR_LEN valid
VRS_CANCELED  = 3                   ; retired by virtio_reset_device
VRS_ABANDONED = 4                   ; waiter timed out; device still owns buffers

VRF_PARKED = 1                      ; virtio.asm: waiter parked on VR_WAIT

VQ_MODE_REQUEST    = 0
VQ_MODE_RING_OWNER = 1

; Ring-owner used pair (the split-ring used element layout).
VU_ID   = 0                         ; dword slot chain head
VU_LEN  = 4                         ; dword device-written bytes
VU_SIZE = 8

; virtio_await / virtio_ring_take results
VIO_OK        = WAIT_OK
VIO_ETIMEDOUT = WAIT_ETIMEDOUT
VIO_ECANCELED = WAIT_ECANCELED
VIO_EPROTO    = 3                   ; malformed used ring: reset the device

VIO_DRAIN_BUDGET = 64               ; used entries per polling await pass

VIRTQ_DESC_F_NEXT     = 1
VIRTQ_DESC_F_WRITE    = 2

; Entry points (rdi = PCI record, esi = queue index unless stated):
;   virtio_desc_alloc_n(pci, q, edx count, rcx u32 out[]) -> eax 1/0
;   virtio_desc_free(pci, q, edx id) -> eax 1/0   (unsubmitted ids only)
;   virtio_desc_addr(pci, q, edx id) -> rax descriptor address
;   virtio_submit(pci, q, rdx req)        publish + notify (EVENT_IDX aware)
;   virtio_submit_quiet(pci, q, rdx req)  publish; a later virtio_notify kicks
;   virtio_notify(pci, q)
;   virtio_await(pci, q, rdx req, rcx absolute deadline ns | WAIT_FOREVER)
;       -> eax VIO_*, edx VR_LEN
;   virtio_inflight(pci, q) -> eax mapped requests / published slots
;   virtio_reset_device(rdi = pci)  stop DMA, retire every request,
;       unpublish every ring-owner slot
; Ring-owner entry points (rdi = VQ record, virtio_qbase):
;   virtio_ring_owner(vq, rsi owner WAIT | 0)
;   virtio_ring_take(vq, rsi VU pairs out, edx capacity) -> eax pairs, -1
;       malformed used ring (reset the device)
;   virtio_ring_republish(vq, rsi VU pairs, edx count)
;   virtio_queue_irq(rdi = state page)  MSI-X handler (runtime/irq.asm)
