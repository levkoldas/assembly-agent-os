; gpu.asm - concrete virtio-gpu 2D/cursor transport.
;
; The GPU module owns device ids, request records, fences, and response
; validation.  It does not own pixels, text, damage, or scanout policy.
; Descriptors, publication, used-ring parsing, queue interrupts and reset
; belong to drivers/virtio.asm (contract: virtio.inc).
;
; Both queues are ring-owner queues with fixed slots. Control request record
; i (gpu.inc GpuRequest) owns descriptors 2i (command) and 2i+1 (response);
; the cursor command owns cursor-queue descriptor 0. gpu_send writes a
; record's chain and publishes its head; every control completion is taken
; on the owner task by gpu_drain (virtio_ring_take), which validates and
; retires the record in place:
;   synchronous commands (create, attach, detach, unref, set scanout,
;       transfer, flush, display and capset queries): gpu_wait_req runs
;       gpu_drain until its record retires or GPU_WAIT_NS passes, parking on
;       the owner WAIT (gpu_init's argument: the GPU owner task's own WAIT,
;       which both queues' MSI-X handlers and gpu_config_irq complete; the
;       task's other event sources wake it too, so the wait re-checks, and
;       it re-posts the wake on exit because it may have absorbed one meant
;       for the owner's loop);
;       polling without a vector or task;
;   presentation commands the display coordinator polls
;       (transfer/flush/set_scanout*_async): gpu_drain retires them and the
;       coordinator observes GQ_STATE;
;   the cursor command: gpu_cursor_drain takes it and submits the latest
;       coalesced cursor state.
; A completion becomes GQS_DONE only after validation: used length within the
; response buffer, matching fence id, expected response type, full length.
;
; Ownership: every gpu_* entry point except gpu_config_irq runs on the GPU
; owner task (boot init, then the UI task: display_present, display
; recovery, display_has_work; the lifecycle task while the UI task is parked
; at the lifecycle gate). gpu_reqs (GQ_* fields), the cursor state,
; gpu_fence_next, the deferred publication list and gpu_device_failed have
; that single owner and no lock. gpu_config_pending is a byte the config IRQ
; sets and the owner clears.
;
; Failure rule: a waiter timeout or a malformed used ring leaves published
; records and their buffers on the device. The owner then runs
; gpu_transport_reset: virtio_reset_device stops DMA and unpublishes every
; slot, transport and queue setup is re-run, and only then are the formerly
; published records retired as GQS_ERROR, which lets gpu_req_release reuse
; their buffers. Host resources died with the device, so gpu_device_failed
; stays set until the coordinator rebuilds the epoch through gpu_reset.

format ELF64
use64

include 'defs.inc'
include 'graphics.inc'
include 'virtio.inc'
include 'gpu.inc'

extrn pci_gpu_dev
extrn virtio_init
extrn virtio_setup_queue
extrn virtio_finish
extrn virtio_setup_config_irq
extrn virtio_desc_addr
extrn virtio_ring_owner
extrn virtio_ring_take
extrn virtio_ring_republish
extrn virtio_reset_device
extrn sched_current
extrn wait_prepare
extrn wait_park
extrn wait_complete
extrn pmm_alloc_contig
extrn pmm_free_contig
extrn vmap_phys_at
extrn time_now_ns
extrn serial_print
extrn serial_putc
extrn serial_hex32
extrn panic

public gpu_init
public gpu_config_irq              ; MSI-X handler, an IRQ-SSE audit root
public gpu_width
public gpu_height
public gpu_pitch
public gpu_fb_size
public gpu_ready
public gpu_begin
public gpu_send
public gpu_drain
public gpu_wait_req
public gpu_req_release
public gpu_req_state
public gpu_req_type
public gpu_req_len
public gpu_create2d
public gpu_create_blob
public gpu_blob_supported
public gpu_find_capset
public gpu_set_scanout_blob
public gpu_set_scanout_blob_async
public gpu_attach_vmap
public gpu_detach
public gpu_unref
public gpu_set_scanout
public gpu_transfer
public gpu_transfer_async
public gpu_flush
public gpu_flush_async
public gpu_set_scanout_async
public gpu_cursor_create
public gpu_cursor_move
public gpu_cursor_update
public gpu_cursor_drain
public gpu_cursor_pixels
public gpu_cursor_position
public gpu_defer_begin
public gpu_defer_end
public gpu_has_completion
public gpu_cursor_busy
public gpu_config_pending_q
public gpu_take_config_event
public gpu_query_mode
public gpu_query_failed
public gpu_reset
if defined BOOT_DIAGNOSTICS
public gpu_test_fail
end if
public gpu_control_reset

GPU_FMT_BGRA                    = 1
; virtio_gpu_config.events_read bit (virtio 1.2 5.7.4); acknowledged via events_clear.
VIRTIO_GPU_EVENT_DISPLAY        = 1
GPU_FMT_BGRX                    = 2
GPU_FMT_RGBA                    = 67

GPU_CTRLQ                       = 0
GPU_CURSORQ                     = 1
; Every record owns a fixed two-descriptor slot, so all records must fit the
; control queue: QEMU's virtio-gpu control queue has 64 descriptors
; (31 inline records + the large record = 32 slots).
GPU_REQ_MAX                     = 31
GPU_CMD_MAX                     = 131072
GPU_CMD_INLINE_MAX              = 96
GPU_REQ_LARGE_INDEX             = GPU_REQ_MAX
; One reserved request owns large attachment storage until retirement/reset.
GPU_REQ_TOTAL                   = GPU_REQ_MAX + 1
GPU_CTRL_DESCS                  = 2 * GPU_REQ_TOTAL ; command + response per record
GPU_CURSOR_ID                   = 1
GPU_WAIT_NS                     = 2000000000 ; synchronous command deadline

section '.text' executable
; rdi = owner WAIT: the GPU owner task's, completed by both queues'
; interrupts and gpu_config_irq.
gpu_init:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [gpu_owner_wait], rdi
    call gpu_transport_setup
    call gpu_control_reset
    test eax, eax
    jnz .no_queue
    ; Record the actual acceleration surface exposed by this device.
    mov rax, [pci_gpu_dev + PCI_DEVCFG]
    test rax, rax
    jz .no_capsets
    mov eax, [rax + 12]
    mov [gpu_capsets], eax
    mov rsi, msg_gpu_capsets
    call serial_print
    mov eax, [gpu_capsets]
    call serial_hex32
    mov al, 10
    call serial_putc
.no_capsets:
    call gpu_get_display_info
    test eax, eax
    jz .no_mode
    mov eax, [gpu_resp_info + 24 + 8]
    test eax, eax
    jz .no_mode
    cmp eax, 16
    jb .no_mode
    cmp eax, 8192
    ja .no_mode
    mov [gpu_width], eax
    mov ebx, eax
    mov eax, [gpu_resp_info + 24 + 12]
    test eax, eax
    jz .no_mode
    cmp eax, 16
    jb .no_mode
    cmp eax, 8192
    ja .no_mode
    mov [gpu_height], eax
    imul ebx, eax
    jc .no_mode
    shl ebx, 2
    mov [gpu_fb_size], ebx
    mov eax, [gpu_width]
    shl eax, 2
    mov [gpu_pitch], eax
    call gpu_query_capsets
    mov rsi, msg_gpu_capset_list
    call serial_print
    xor ebx, ebx
.capset_log:
    cmp ebx, [gpu_capset_count]
    jae .capset_done
    mov eax, [gpu_capset_ids + rbx*4]
    call serial_hex32
    mov al, ':'
    call serial_putc
    mov eax, [gpu_capset_versions + rbx*4]
    call serial_hex32
    mov al, '/'
    call serial_putc
    mov eax, [gpu_capset_sizes + rbx*4]
    call serial_hex32
    mov al, ' '
    call serial_putc
    inc ebx
    jmp .capset_log
.capset_done:
    mov al, 10
    call serial_putc
    mov byte [gpu_ready], 1
    mov rsi, msg_gpu_mode
    call serial_print
    mov eax, [gpu_width]
    call serial_hex32
    mov al, 'x'
    call serial_putc
    mov eax, [gpu_height]
    call serial_hex32
    mov al, 10
    call serial_putc
    xor eax, eax
    jmp .out
.no_queue:
    mov rsi, msg_gpu_queue
    call serial_print
    mov eax, 1
    jmp .out
.no_mode:
    mov rsi, msg_no_mode
    call serial_print
    mov eax, 2
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Start a new request epoch. No record may be published: boot before the
; first submission, or after gpu_transport_reset retired them all. Returns 0
; on success, 1 when the control queue cannot hold every record's fixed
; two-descriptor slot.
gpu_control_reset:
    mov byte [gpu_device_failed], 1
    cmp dword [pci_gpu_dev + PCI_QUEUES + GPU_CTRLQ * VQ_STRIDE + VQ_SIZE], GPU_CTRL_DESCS
    jb .bad
    lea rdi, [gpu_reqs]
    xor eax, eax
    mov ecx, GPU_REQ_TOTAL * GQ_SIZE / 8
    rep stosq
    mov qword [gpu_fence_next], 1
    mov dword [gpu_defer_count], 0
    test dword [pci_gpu_dev + PCI_FEAT_LO], 1 shl VIRTIO_GPU_F_RESOURCE_BLOB
    setnz byte [gpu_blob_enabled]
    mov byte [gpu_device_failed], 0
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; ------------------------------------------------------------ requests ----
; esi = command length, edx = expected response -> rax request or 0.
; The record's fixed descriptors 2i/2i+1 are the driver's until gpu_send
; publishes them.
gpu_begin:
    push rbx
    push r12
    push r13
    push r14
    cmp byte [gpu_device_failed], 0
    jne .fail
    mov r12d, esi
    mov r13d, edx
    cmp r12d, GPU_RESP_HEADER
    jb .fail
    cmp r12d, GPU_CMD_MAX
    ja .fail
    cmp r12d, GPU_CMD_INLINE_MAX
    ja .large
    cmp r13d, GPU_RESP_OK_DISPLAY_INFO
    je .large
    xor ebx, ebx
.find:
    cmp ebx, GPU_REQ_MAX
    jae .fail
    imul rax, rbx, GQ_SIZE
    lea r14, [gpu_reqs + rax]
    cmp dword [r14 + GQ_STATE], GQS_FREE
    je .found
    inc ebx
    jmp .find
.large:
    mov ebx, GPU_REQ_LARGE_INDEX
    lea r14, [gpu_reqs + GPU_REQ_LARGE_INDEX * GQ_SIZE]
    cmp dword [r14 + GQ_STATE], GQS_FREE
    jne .fail
.found:
    lea eax, [ebx * 2]
    mov [r14 + GQ_HEAD], eax
    mov dword [r14 + GQ_PUBLISHED], 0
    mov [r14 + GQ_LEN], r12d
    mov [r14 + GQ_EXPECT], r13d
    lea rdx, [gpu_large_cmd]
    cmp ebx, GPU_REQ_LARGE_INDEX
    je .cmd_ready
    imul rax, rbx, GPU_CMD_INLINE_MAX
    lea rdx, [gpu_cmd_pool + rax]
.cmd_ready:
    mov [r14 + GQ_CMD], rdx
    lea rdx, [gpu_resp_info]
    mov eax, GPU_RESP_DISPLAY_BYTES
    cmp r13d, GPU_RESP_OK_DISPLAY_INFO
    je .response_ready
    imul rax, rbx, GPU_RESP_CAPSET_BYTES
    lea rdx, [gpu_resp_pool + rax]
    mov eax, GPU_RESP_HEADER
    cmp r13d, GPU_RESP_OK_CAPSET_INFO
    jne .response_ready
    mov eax, GPU_RESP_CAPSET_BYTES
.response_ready:
    mov [r14 + GQ_RESP], rdx
    mov [r14 + GQ_RESP_CAP], eax
    mov dword [r14 + GQ_STATE], GQS_PENDING
    mov dword [r14 + GQ_RESP_TYPE], 0
    mov dword [r14 + GQ_RESP_LEN], 0
    mov rax, r14
    jmp .out
.fail:
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = request from gpu_begin with its command payload written. Stamps a
; unique fence, builds the command -> response chain on the record's fixed
; descriptors and publishes it (or appends it to the deferred list between
; gpu_defer_begin and gpu_defer_end). The device owns both buffers until
; gpu_drain takes the completion or gpu_transport_reset unpublishes the slot.
gpu_send:
    push rbx
    sub rsp, 16
    mov rbx, rdi
    mov rax, [gpu_fence_next]
    mov [rbx + GQ_FENCE], rax
    inc rax
    jnz .fence_ok
    mov eax, 1                      ; fence ids are nonzero
.fence_ok:
    mov [gpu_fence_next], rax
    mov rdx, [rbx + GQ_CMD]
    mov dword [rdx + 4], GPU_FLAG_FENCE
    mov rax, [rbx + GQ_FENCE]
    mov [rdx + 8], rax
    mov dword [rdx + 16], 0
    mov dword [rdx + 20], 0
    mov rdi, pci_gpu_dev
    mov esi, GPU_CTRLQ
    mov edx, [rbx + GQ_HEAD]
    call virtio_desc_addr
    mov rdx, [rbx + GQ_CMD]
    mov [rax + 0], rdx
    mov ecx, [rbx + GQ_LEN]
    mov [rax + 8], ecx
    mov word [rax + 12], VIRTQ_DESC_F_NEXT
    mov ecx, [rbx + GQ_HEAD]
    inc ecx
    mov [rax + 14], cx
    ; the response descriptor directly follows the command descriptor
    mov rdx, [rbx + GQ_RESP]
    mov [rax + 16 + 0], rdx
    mov ecx, [rbx + GQ_RESP_CAP]
    mov [rax + 16 + 8], ecx
    mov word [rax + 16 + 12], VIRTQ_DESC_F_WRITE
    mov word [rax + 16 + 14], 0
    mov dword [rbx + GQ_STATE], GQS_PENDING
    mov dword [rbx + GQ_PUBLISHED], 1
    mov eax, [rbx + GQ_HEAD]
    cmp byte [gpu_defer_notify], 0
    jne .defer
    mov [rsp + VU_ID], eax
    lea rdi, [pci_gpu_dev + PCI_QUEUES + GPU_CTRLQ * VQ_STRIDE]
    mov rsi, rsp
    mov edx, 1
    call virtio_ring_republish
    jmp .out
.defer:
    mov ecx, [gpu_defer_count]
    mov [gpu_defer_ids + rcx*VU_SIZE + VU_ID], eax
    inc ecx
    mov [gpu_defer_count], ecx
.out:
    add rsp, 16
    pop rbx
    ret

; rdi = waiter request published by gpu_send -> eax response type when the
; expected response arrived, else -1 (error response, invalid completion,
; timeout or device reset). Retires the request; the caller releases it.
; Runs gpu_drain until the record retires, parking on the owner WAIT when
; the control queue has a vector and a task can park, else polling.
gpu_wait_req:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    xor r13d, r13d
    cmp dword [rbx + GQ_STATE], GQS_PENDING
    jne .settled
    call time_now_ns
    lea r12, [rax + GPU_WAIT_NS]
    cmp dword [pci_gpu_dev + PCI_QUEUES + GPU_CTRLQ * VQ_STRIDE + VQ_VECTOR], 0
    je .loop
    call sched_current
    test rax, rax
    setnz r13b
.loop:
    test r13d, r13d
    jz .take
    ; prepared before the take, so a completion IRQ after it is not lost
    mov rdi, [gpu_owner_wait]
    call wait_prepare
.take:
    call gpu_drain
    cmp dword [rbx + GQ_STATE], GQS_PENDING
    jne .settled
    call time_now_ns
    cmp rax, r12
    jae .timeout
    test r13d, r13d
    jz .spin
    mov rdi, [gpu_owner_wait]
    mov rsi, r12
    call wait_park
    jmp .loop
.spin:
    pause
    jmp .loop
.timeout:
    mov rsi, msg_timeout
    call serial_print
    ; The device still owns this request's buffers until the reset.
    call gpu_transport_reset        ; published -> GQS_ERROR
.settled:
    test r13d, r13d
    jz .result
    ; This nested wait used the owner task's WAIT: it may have absorbed a
    ; wake meant for the owner's loop and its gpu_drain may have retired
    ; records the loop's state machines already polled.  Re-post the wake
    ; so the loop polls once more before it parks.
    mov rdi, [gpu_owner_wait]
    xor esi, esi
    call wait_complete
.result:
    mov eax, -1
    cmp dword [rbx + GQ_STATE], GQS_DONE
    jne .out
    mov eax, [rbx + GQ_RESP_TYPE]
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rdi = request -> eax GQS_*
gpu_req_state:
    test rdi, rdi
    jz .bad
    mov eax, [rdi + GQ_STATE]
    ret
.bad:
    mov eax, GQS_ERROR
    ret

gpu_req_type:
    test rdi, rdi
    jz .bad
    mov eax, [rdi + GQ_RESP_TYPE]
    ret
.bad:
    xor eax, eax
    ret

gpu_req_len:
    test rdi, rdi
    jz .bad
    mov eax, [rdi + GQ_RESP_LEN]
    ret
.bad:
    xor eax, eax
    ret

; rdi = request; returns a retired (GQS_DONE/GQS_ERROR) record to the pool.
; Those states are set only once the record is unpublished (completion taken
; or device reset), or for a record that was never published.
gpu_req_release:
    test rdi, rdi
    jz .done
    cmp dword [rdi + GQ_STATE], GQS_DONE
    jb .done
    mov dword [rdi + GQ_STATE], GQS_FREE
.done:
    ret

; ------------------------------------------------------------- completion --
; rbx = request whose completion was taken (GQ_USED_LEN). Validates the
; response and sets GQ_STATE. -> eax 0, or -1 when the device reported a
; used length outside the response buffer (device marked failed).
gpu_retire_req:
    mov dword [rbx + GQ_STATE], GQS_ERROR
    mov edx, [rbx + GQ_USED_LEN]
    cmp edx, GPU_RESP_HEADER
    jb .malformed
    cmp edx, [rbx + GQ_RESP_CAP]
    ja .malformed
    mov [rbx + GQ_RESP_LEN], edx
    mov r8, [rbx + GQ_RESP]
    mov eax, [r8]
    mov [rbx + GQ_RESP_TYPE], eax
    mov rcx, [r8 + 8]
    cmp rcx, [rbx + GQ_FENCE]
    jne .settled
    cmp eax, [rbx + GQ_EXPECT]
    jne .settled
    cmp edx, [rbx + GQ_RESP_CAP]
    jne .settled
    mov dword [rbx + GQ_STATE], GQS_DONE
.settled:
    xor eax, eax
    ret
.malformed:
    mov byte [gpu_device_failed], 1
    mov rsi, msg_bad_completion
    call serial_print
    mov eax, -1
    ret

; Take control-queue completions on the owner task and validate each record
; in place. Returns eax = records retired, or -1 on a malformed used ring
; (the device was reset and every published record retired as GQS_ERROR)
; or a malformed response length.
gpu_drain:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    xor r12d, r12d                  ; retired
    xor r13d, r13d                  ; malformed response seen
.take:
    lea rdi, [pci_gpu_dev + PCI_QUEUES + GPU_CTRLQ * VQ_STRIDE]
    lea rsi, [gpu_ctrl_used]
    mov edx, GPU_REQ_TOTAL
    call virtio_ring_take
    test eax, eax
    js .malformed
    mov r14d, eax
    xor ebp, ebp
.slot:
    cmp ebp, r14d
    jae .batch_done
    mov eax, [gpu_ctrl_used + rbp*VU_SIZE + VU_ID]
    shr eax, 1                      ; record index of head 2i
    imul rbx, rax, GQ_SIZE
    add rbx, gpu_reqs
    mov dword [rbx + GQ_PUBLISHED], 0
    mov eax, [gpu_ctrl_used + rbp*VU_SIZE + VU_LEN]
    mov [rbx + GQ_USED_LEN], eax
    call gpu_retire_req
    or r13d, eax
    inc r12d
    inc ebp
    jmp .slot
.batch_done:
    cmp r14d, GPU_REQ_TOTAL
    je .take
    mov eax, r12d
    test r13d, r13d
    jz .out
    mov eax, -1
    jmp .out
.malformed:
    mov rsi, msg_bad_completion
    call serial_print
    call gpu_transport_reset
    mov eax, -1
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Batch control submissions: gpu_send collects heads until gpu_defer_end
; publishes them under one lock acquisition with one notification.
gpu_defer_begin:
    mov byte [gpu_defer_notify], 1
    ret

gpu_defer_end:
    cmp byte [gpu_defer_notify], 0
    je .done
    mov byte [gpu_defer_notify], 0
    lea rdi, [pci_gpu_dev + PCI_QUEUES + GPU_CTRLQ * VQ_STRIDE]
    lea rsi, [gpu_defer_ids]
    mov edx, [gpu_defer_count]
    mov dword [gpu_defer_count], 0
    jmp virtio_ring_republish
.done:
    ret

; -> eax 1 when control-queue completion work happened: requests retired or
; a failure was handled. Consumes completions through gpu_drain, so polled
; and interrupt-driven queues report alike.
gpu_has_completion:
    call gpu_drain
    test eax, eax
    setnz al
    movzx eax, al
    ret

gpu_cursor_busy:
    mov eax, [gpu_cursor_pending]
    ret

gpu_config_pending_q:
    movzx eax, byte [gpu_config_pending]
    ret

; eax=x, edx=y, ecx=hot_x, r8d=hot_y of the latest requested cursor state.
gpu_cursor_position:
    mov eax, [gpu_cursor_desired_x]
    mov edx, [gpu_cursor_desired_y]
    mov ecx, [gpu_cursor_desired_hotx]
    mov r8d, [gpu_cursor_desired_hoty]
    ret

; ------------------------------------------------------------- resources ---
; -> eax 1 when guest-backed blob resources are available.
gpu_blob_supported:
    movzx eax, byte [gpu_blob_enabled]
    ret

; Query capset identifiers/sizes advertised by this device.
gpu_query_capsets:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov dword [gpu_capset_count], 0
    xor r12d, r12d
    mov r13d, [gpu_capsets]
    cmp r13d, 4
    jbe .loop
    mov r13d, 4
.loop:
    cmp r12d, r13d
    jae .done
    mov esi, 32
    mov edx, GPU_RESP_OK_CAPSET_INFO
    call gpu_begin
    test rax, rax
    jz .done
    mov rbx, rax
    mov rdi, [rax + GQ_CMD]
    mov dword [rdi + 0], GPU_CMD_GET_CAPSET_INFO
    mov [rdi + 24], r12d
    mov dword [rdi + 28], 0
    mov rdi, rbx
    call gpu_send
    mov rdi, rbx
    call gpu_wait_req
    cmp eax, GPU_RESP_OK_CAPSET_INFO
    jne .fail_req
    mov rsi, [rbx + GQ_RESP]
    mov eax, [rsi + 24]
    mov [gpu_capset_ids + r12*4], eax
    mov eax, [rsi + 28]
    mov [gpu_capset_versions + r12*4], eax
    mov eax, [rsi + 32]
    mov [gpu_capset_sizes + r12*4], eax
    inc dword [gpu_capset_count]
    mov rdi, rbx
    call gpu_req_release
    jmp .next
.fail_req:
    mov rdi, rbx
    call gpu_req_release
.next:
    inc r12d
    jmp .loop
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

gpu_find_capset:
    xor eax, eax
.loop:
    cmp eax, [gpu_capset_count]
    jae .none
    cmp [gpu_capset_ids + rax*4], edi
    je .found
    inc eax
    jmp .loop
.found:
    ret
.none:
    mov eax, -1
    ret

; edi = resource, rsi = live vmap base, edx = backing bytes -> eax 0/-1.
gpu_create_blob:
    mov ecx, 56
    jmp gpu_backing_vmap

gpu_attach_vmap:
    mov ecx, 32
gpu_backing_vmap:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test edx, edx
    jz .fail
    test esi, 4095
    jnz .fail
    mov r12d, edi
    mov r15, rsi
    mov ebx, edx
    mov ebp, ecx
    mov esi, GPU_CMD_MAX
    mov edx, GPU_RESP_OK_NODATA
    call gpu_begin
    test rax, rax
    jz .fail
    mov r13, rax
    mov r14, [rax + GQ_CMD]
    lea rdi, [r14 + rbp]
    mov rsi, r15
    mov edx, ebx
    mov ecx, GPU_CMD_MAX
    sub ecx, ebp
    shr ecx, 4
    call gpu_emit_vmap_entries
    test eax, eax
    jz .cancel
    mov [r14 + 24], r12d
    cmp ebp, 56
    jne .attach
    mov dword [r14], GPU_CMD_RESOURCE_CREATE_BLOB
    mov dword [r14 + 28], GPU_BLOB_MEM_GUEST
    mov dword [r14 + 32], 0
    mov [r14 + 36], eax
    mov qword [r14 + 40], 0
    mov [r14 + 48], rbx
    jmp .send
.attach:
    mov dword [r14], GPU_CMD_RESOURCE_ATTACH_BACKING
    mov [r14 + 28], eax
.send:
    shl eax, 4
    add eax, ebp
    mov [r13 + GQ_LEN], eax
    mov rdi, r13
    call gpu_submit_sync
    jmp .out
.cancel:
    mov dword [r13 + GQ_STATE], GQS_ERROR ; request has not been published
    mov rdi, r13
    call gpu_req_release
.fail:
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = command payload, rsi = vmap base, edx = bytes, ecx = entry capacity.
; Return entry count, or zero on an invalid mapping or exhausted payload.
; Mapped entries cover complete pages for the host's udmabuf import.
gpu_emit_vmap_entries:
    push rbx
    push r12
    push r13
    push r14
    push r15
    xor ebx, ebx
    mov r12, rsi
    mov r13d, edx
    add r13, 4095
    shr r13, 12
    mov r14, rdi
    mov r15d, ecx
.page:
    test r13d, r13d
    jz .done
    mov rdi, r12
    call vmap_phys_at
    test rax, rax
    jz .fail
    test ebx, ebx
    jz .append
    mov ecx, [r14 - 8]
    add rcx, [r14 - 16]
    cmp rax, rcx
    jne .append
    add dword [r14 - 8], 4096
    jc .fail
    jmp .next
.append:
    cmp ebx, r15d
    jae .fail
    mov [r14], rax
    mov qword [r14 + 8], 4096
    add r14, 16
    inc ebx
.next:
    add r12, 4096
    dec r13d
    jmp .page
.fail:
    xor ebx, ebx
.done:
    mov eax, ebx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi=id, esi=format, edx=w, ecx=h -> eax 0 ok / -1
gpu_create2d:
    push rbx
    push r12
    push r13
    push r14
    mov r12d, edi
    mov r13d, esi
    mov r14d, edx
    mov ebx, ecx
    mov esi, 40
    mov edx, GPU_RESP_OK_NODATA
    call gpu_begin
    test rax, rax
    jz .fail
    mov rdi, rax
    mov rsi, [rdi + GQ_CMD]
    mov dword [rsi + 0], GPU_CMD_RESOURCE_CREATE_2D
    mov [rsi + 24], r12d
    mov [rsi + 28], r13d
    mov [rsi + 32], r14d
    mov [rsi + 36], ebx
    call gpu_submit_sync
    jmp .out
.fail:
    mov eax, -1
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi=scanout, esi=id, edx=x, ecx=y, r8d=w, r9d=h -> eax 0/-1
gpu_set_scanout_blob:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov r12d, edi
    mov r13d, esi
    mov r14d, edx
    mov r15d, ecx
    mov [rsp + 0], r8d
    mov [rsp + 4], r9d
    mov esi, 96
    mov edx, GPU_RESP_OK_NODATA
    call gpu_begin
    test rax, rax
    jz .fail
    mov rbx, rax
    mov rdi, [rax + GQ_CMD]
    mov dword [rdi + 0], GPU_CMD_SET_SCANOUT_BLOB
    mov [rdi + 24], r14d
    mov [rdi + 28], r15d
    mov eax, [rsp + 0]
    mov [rdi + 32], eax
    mov eax, [rsp + 4]
    mov [rdi + 36], eax
    mov [rdi + 40], r12d
    mov [rdi + 44], r13d
    mov eax, [rsp + 0]
    mov [rdi + 48], eax
    mov eax, [rsp + 4]
    mov [rdi + 52], eax
    mov dword [rdi + 56], GPU_FMT_BGRX
    mov dword [rdi + 60], 0
    mov eax, [rsp + 0]
    shl eax, 2
    mov [rdi + 64], eax
    mov qword [rdi + 68], 0
    mov qword [rdi + 76], 0
    mov qword [rdi + 84], 0
    mov qword [rdi + 92], 0
    mov rdi, rbx
    call gpu_submit_sync
    jmp .out
.fail:
    mov eax, -1
.out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi=scanout, esi=id, edx=x, ecx=y, r8d=w, r9d=h -> request or 0
gpu_set_scanout_blob_async:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov r12d, edi
    mov r13d, esi
    mov r14d, edx
    mov r15d, ecx
    mov [rsp + 0], r8d
    mov [rsp + 4], r9d
    mov esi, 96
    mov edx, GPU_RESP_OK_NODATA
    call gpu_begin
    test rax, rax
    jz .out
    mov rbx, rax
    mov rdi, [rax + GQ_CMD]
    mov dword [rdi + 0], GPU_CMD_SET_SCANOUT_BLOB
    mov [rdi + 24], r14d
    mov [rdi + 28], r15d
    mov eax, [rsp + 0]
    mov [rdi + 32], eax
    mov eax, [rsp + 4]
    mov [rdi + 36], eax
    mov [rdi + 40], r12d
    mov [rdi + 44], r13d
    mov eax, [rsp + 0]
    mov [rdi + 48], eax
    mov eax, [rsp + 4]
    mov [rdi + 52], eax
    mov dword [rdi + 56], GPU_FMT_BGRX
    mov dword [rdi + 60], 0
    mov eax, [rsp + 0]
    shl eax, 2
    mov [rdi + 64], eax
    mov qword [rdi + 68], 0
    mov qword [rdi + 76], 0
    mov qword [rdi + 84], 0
    mov qword [rdi + 92], 0
    mov rax, rbx
    call gpu_send_async
.out:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = resource, rsi = contiguous physical base, edx = bytes.
gpu_attach_linear:
    push r12
    push r13
    push r14
    mov r12d, edi
    mov r13, rsi
    mov r14d, edx
    mov esi, 48
    mov edx, GPU_RESP_OK_NODATA
    call gpu_begin
    test rax, rax
    jz .fail
    mov rdi, rax
    mov rsi, [rax + GQ_CMD]
    mov dword [rsi], GPU_CMD_RESOURCE_ATTACH_BACKING
    mov [rsi + 24], r12d
    mov dword [rsi + 28], 1
    mov [rsi + 32], r13
    mov [rsi + 40], r14
    call gpu_submit_sync
    jmp .out
.fail:
    mov eax, -1
.out:
    pop r14
    pop r13
    pop r12
    ret

; edi=id -> eax 0/-1
gpu_detach:
    push r12
    mov r12d, edi
    mov esi, 32
    mov edx, GPU_RESP_OK_NODATA
    call gpu_begin
    test rax, rax
    jz .fail
    mov rdi, rax
    mov rsi, [rdi + GQ_CMD]
    mov dword [rsi + 0], GPU_CMD_RESOURCE_DETACH_BACKING
    mov [rsi + 24], r12d
    mov dword [rsi + 28], 0
    call gpu_submit_sync
    jmp .out
.fail:
    mov eax, -1
.out:
    pop r12
    ret

; edi=id -> eax 0/-1
gpu_unref:
    push r12
    mov r12d, edi
    mov esi, 32
    mov edx, GPU_RESP_OK_NODATA
    call gpu_begin
    test rax, rax
    jz .fail
    mov rdi, rax
    mov rsi, [rdi + GQ_CMD]
    mov dword [rsi + 0], GPU_CMD_RESOURCE_UNREF
    mov [rsi + 24], r12d
    mov dword [rsi + 28], 0
    call gpu_submit_sync
    jmp .out
.fail:
    mov eax, -1
.out:
    pop r12
    ret

; edi=scanout, esi=id, edx=x, ecx=y, r8d=w, r9d=h -> eax 0/-1
gpu_set_scanout:
    push rbx
    sub rsp, 32
    mov [rsp + 0], edi
    mov [rsp + 4], esi
    mov [rsp + 8], edx
    mov [rsp + 12], ecx
    mov [rsp + 16], r8d
    mov [rsp + 20], r9d
    mov esi, 48
    mov edx, GPU_RESP_OK_NODATA
    call gpu_begin
    test rax, rax
    jz .fail
    mov rdi, rax
    mov rsi, [rdi + GQ_CMD]
    mov dword [rsi + 0], GPU_CMD_SET_SCANOUT
    mov eax, [rsp + 8]
    mov [rsi + 24], eax
    mov eax, [rsp + 12]
    mov [rsi + 28], eax
    mov eax, [rsp + 16]
    mov [rsi + 32], eax
    mov eax, [rsp + 20]
    mov [rsi + 36], eax
    mov eax, [rsp + 0]
    mov [rsi + 40], eax
    mov eax, [rsp + 4]
    mov [rsi + 44], eax
    call gpu_submit_sync
    jmp .out
.fail:
    mov eax, -1
.out:
    add rsp, 32
    pop rbx
    ret

; edi=scanout, esi=id, edx=x, ecx=y, r8d=w, r9d=h -> req
gpu_set_scanout_async:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov r12d, edi
    mov r13d, esi
    mov r14d, edx
    mov r15d, ecx
    mov [rsp + 0], r8d
    mov [rsp + 4], r9d
    mov esi, 48
    mov edx, GPU_RESP_OK_NODATA
    call gpu_begin
    test rax, rax
    jz .out
    mov rbx, rax
    mov rdi, [rax + GQ_CMD]
    mov dword [rdi + 0], GPU_CMD_SET_SCANOUT
    mov [rdi + 24], r14d
    mov [rdi + 28], r15d
    mov eax, [rsp + 0]
    mov [rdi + 32], eax
    mov eax, [rsp + 4]
    mov [rdi + 36], eax
    mov [rdi + 40], r12d
    mov [rdi + 44], r13d
    mov rax, rbx
    call gpu_send_async
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi=id, esi=x, edx=y, ecx=w, r8d=h -> published async request or 0 (gpu_drain retires)
gpu_flush_async:
    call gpu_flush_cmd
    jmp gpu_send_async

; edi=id, esi=x, edx=y, ecx=w, r8d=h -> eax 0 success / -1
gpu_flush:
    call gpu_flush_cmd
    jmp gpu_submit_built

; edi=id, esi=x, edx=y, ecx=w, r8d=h -> rax unpublished RESOURCE_FLUSH or 0
gpu_flush_cmd:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, edi
    mov r13d, esi
    mov r14d, edx
    mov r15d, ecx
    mov ebx, r8d
    mov esi, 48
    mov edx, GPU_RESP_OK_NODATA
    call gpu_begin
    test rax, rax
    jz .out
    mov rsi, [rax + GQ_CMD]
    mov dword [rsi + 0], GPU_CMD_RESOURCE_FLUSH
    mov [rsi + 24], r13d
    mov [rsi + 28], r14d
    mov [rsi + 32], r15d
    mov [rsi + 36], ebx
    mov [rsi + 40], r12d
    mov dword [rsi + 44], 0
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi=id, esi=x, edx=y, ecx=w, r8d=h, r9=offset -> published async request or 0
gpu_transfer_async:
    call gpu_transfer_cmd
    jmp gpu_send_async

; Synchronous transfer, same arguments -> eax 0 success / -1
gpu_transfer:
    call gpu_transfer_cmd
    jmp gpu_submit_built

; edi=id, esi=x, edx=y, ecx=w, r8d=h, r9=offset -> rax unpublished
; TRANSFER_TO_HOST_2D or 0
gpu_transfer_cmd:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov r12d, edi
    mov r13d, esi
    mov r14d, edx
    mov r15d, ecx
    mov ebx, r8d
    mov [rsp], r9
    mov esi, 56
    mov edx, GPU_RESP_OK_NODATA
    call gpu_begin
    test rax, rax
    jz .out
    mov rsi, [rax + GQ_CMD]
    mov dword [rsi + 0], GPU_CMD_TRANSFER_TO_HOST_2D
    mov [rsi + 24], r13d
    mov [rsi + 28], r14d
    mov [rsi + 32], r15d
    mov [rsi + 36], ebx
    mov rcx, [rsp]
    mov [rsi + 40], rcx
    mov [rsi + 48], r12d
    mov dword [rsi + 52], 0
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rax = unpublished request or 0 -> rax unchanged. Publishes it without
; waiting; gpu_drain retires it and the coordinator polls gpu_req_state.
gpu_send_async:
    test rax, rax
    jz .out
    push rax
    mov rdi, rax
    call gpu_send
    pop rax
.out:
    ret

; rax = unpublished waiter request or 0 -> eax 0 / -1 (gpu_submit_sync)
gpu_submit_built:
    test rax, rax
    jz .fail
    mov rdi, rax
    jmp gpu_submit_sync
.fail:
    mov eax, -1
    ret

; rdi = unpublished waiter request -> eax 0/-1.  Sends, waits, validates,
; releases.
gpu_submit_sync:
    push rbx
    push r12
    mov r12, rdi
    call gpu_send
    mov rdi, r12
    call gpu_wait_req
    cmp eax, [r12 + GQ_EXPECT]
    jne .fail
    mov rdi, r12
    call gpu_req_release
    xor eax, eax
    jmp .out
.fail:
    mov rsi, msg_sync_fail
    call serial_print
    mov eax, [r12 + GQ_RESP_TYPE]
    call serial_hex32
    mov al, ' '
    call serial_putc
    mov eax, [r12 + GQ_RESP_LEN]
    call serial_hex32
    mov al, 10
    call serial_putc
    mov rdi, r12
    call gpu_req_release
    mov eax, -1
.out:
    pop r12
    pop rbx
    ret

; --------------------------------------------------------- display info ----
gpu_get_display_info:
    push rbx
    push r12
    mov esi, 24
    mov edx, GPU_RESP_OK_DISPLAY_INFO
    call gpu_begin
    test rax, rax
    jz .fail
    mov r12, rax
    mov rdi, [r12 + GQ_CMD]
    mov dword [rdi + 0], GPU_CMD_GET_DISPLAY_INFO
    mov dword [rdi + 4], 0
    mov qword [rdi + 8], 0
    mov dword [rdi + 16], 0
    mov dword [rdi + 20], 0
    mov rdi, r12
    call gpu_send
    mov rdi, r12
    call gpu_wait_req
    cmp eax, GPU_RESP_OK_DISPLAY_INFO
    jne .fail_release
    mov rdi, r12
    call gpu_req_release
    mov eax, 1
    jmp .out
.fail_release:
    mov rdi, r12
    call gpu_req_release
.fail:
    xor eax, eax
.out:
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------- cursor ---
; Create the 64x64 straight-RGBA cursor resource.
gpu_cursor_create:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov dword [gpu_cursor_creating], 1
    mov ecx, 1000000
.retire_pending:
    cmp dword [gpu_cursor_pending], 0
    je .retired
    push rcx
    call gpu_cursor_drain
    pop rcx
    pause
    dec ecx
    jnz .retire_pending
    mov dword [gpu_cursor_creating], 0
    jmp .fail
.retired:
    mov dword [gpu_cursor_creating], 0
    mov edi, GPU_CURSOR_ID
    call gpu_unref
    ; A reset invalidates the old resource; release its CPU backing before
    ; allocating the replacement.
    mov rdi, [gpu_cursor_pixels]
    test rdi, rdi
    jz .no_old_cursor
    mov esi, 4
    call pmm_free_contig
    mov qword [gpu_cursor_pixels], 0
.no_old_cursor:
    mov dword [gpu_cursor_pending], 0
    mov dword [gpu_cursor_submitted_res], 0
    mov edi, 4
    call pmm_alloc_contig
    test rax, rax
    jz .fail
    mov r12, rax
    mov [gpu_cursor_pixels], rax
    ; The allocator already cleared the transparent background.
    ; Draw only the white arrow, in straight RGBA bytes.
    lea r13, [cursor_bits]
    xor r14d, r14d
.row:
    cmp r14d, 16
    jae .drawn
    movzx eax, byte [r13 + r14]
    xor r15d, r15d
.col:
    cmp r15d, 8
    jae .next_row
    test al, 0x80
    jz .skip
    mov ecx, r14d
    imul ecx, 64
    add ecx, r15d
    lea rdx, [r12 + rcx*4]
    mov dword [rdx], 0xFFFFFFFF
.skip:
    shl eax, 1
    inc r15d
    jmp .col
.next_row:
    inc r14d
    jmp .row
.drawn:
    ; resource 1
    mov edi, GPU_CURSOR_ID
    mov esi, GPU_FMT_RGBA
    mov edx, 64
    mov ecx, 64
    call gpu_create2d
    test eax, eax
    jnz .fail
    mov edi, GPU_CURSOR_ID
    mov rsi, r12
    mov edx, 64 * 64 * 4
    call gpu_attach_linear
    test eax, eax
    jnz .fail
    mov edi, GPU_CURSOR_ID
    xor esi, esi
    xor edx, edx
    mov ecx, 64
    mov r8d, 64
    xor r9d, r9d
    call gpu_transfer
    test eax, eax
    jnz .fail
    mov dword [gpu_cursor_desired_x], 0
    mov dword [gpu_cursor_desired_y], 0
    mov dword [gpu_cursor_desired_res], GPU_CURSOR_ID
    mov dword [gpu_cursor_desired_hotx], 0
    mov dword [gpu_cursor_desired_hoty], 0
    call gpu_cursor_kick
    xor eax, eax
    jmp .out
.fail:
    mov eax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi=x, esi=y -> coalesced move
gpu_cursor_move:
    push rbx
    mov [gpu_cursor_desired_x], edi
    mov [gpu_cursor_desired_y], esi
    cmp dword [gpu_cursor_pending], 0
    jne .done
    call gpu_cursor_kick
.done:
    pop rbx
    ret

; edi=resource, esi=hotx, edx=hoty, ecx=x, r8d=y
gpu_cursor_update:
    push rbx
    mov [gpu_cursor_desired_res], edi
    mov [gpu_cursor_desired_hotx], esi
    mov [gpu_cursor_desired_hoty], edx
    mov [gpu_cursor_desired_x], ecx
    mov [gpu_cursor_desired_y], r8d
    cmp dword [gpu_cursor_pending], 0
    jne .done
    call gpu_cursor_kick
.done:
    pop rbx
    ret

; Submit the desired cursor state when it differs from the submitted one and
; no cursor command is in flight (the single slot, cursor descriptor 0).
gpu_cursor_kick:
    push r12
    cmp dword [gpu_cursor_creating], 0
    jne .done
    cmp dword [gpu_cursor_pending], 0
    jne .done
    mov eax, [gpu_cursor_desired_res]
    cmp eax, [gpu_cursor_submitted_res]
    jne .changed
    mov eax, [gpu_cursor_desired_x]
    cmp eax, [gpu_cursor_submitted_x]
    jne .changed
    mov eax, [gpu_cursor_desired_y]
    cmp eax, [gpu_cursor_submitted_y]
    jne .changed
    mov eax, [gpu_cursor_desired_hotx]
    cmp eax, [gpu_cursor_submitted_hotx]
    jne .changed
    mov eax, [gpu_cursor_desired_hoty]
    cmp eax, [gpu_cursor_submitted_hoty]
    jne .changed
    jmp .done
.changed:
    mov rdi, pci_gpu_dev
    mov esi, GPU_CURSORQ
    xor edx, edx
    call virtio_desc_addr
    mov r12, rax
    mov rdi, gpu_cursor_cmd
    mov [r12 + 0], rdi
    mov dword [r12 + 8], GPU_CURSOR_CMD_BYTES
    mov word [r12 + 12], 0
    mov word [r12 + 14], 0
    mov rdi, gpu_cursor_cmd
    xor eax, eax
    mov ecx, GPU_CURSOR_CMD_BYTES / 8
    rep stosq
    mov dword [gpu_cursor_cmd + 0], GPU_CMD_MOVE_CURSOR
    mov dword [gpu_cursor_cmd + 4], 0
    mov eax, [gpu_cursor_desired_res]
    test eax, eax
    jz .move_only
    mov dword [gpu_cursor_cmd + 0], GPU_CMD_UPDATE_CURSOR
    mov [gpu_cursor_cmd + 40], eax
    mov eax, [gpu_cursor_desired_hotx]
    mov [gpu_cursor_cmd + 44], eax
    mov eax, [gpu_cursor_desired_hoty]
    mov [gpu_cursor_cmd + 48], eax
    mov dword [gpu_cursor_cmd + 52], 0
.move_only:
    mov dword [gpu_cursor_cmd + 40], GPU_CURSOR_ID
    mov eax, [gpu_cursor_desired_x]
    mov [gpu_cursor_cmd + 28], eax
    mov eax, [gpu_cursor_desired_y]
    mov [gpu_cursor_cmd + 32], eax
    mov dword [gpu_cursor_cmd + 24], 0
    mov dword [gpu_cursor_cmd + 36], 0
    mov dword [gpu_cursor_used + VU_ID], 0
    lea rdi, [pci_gpu_dev + PCI_QUEUES + GPU_CURSORQ * VQ_STRIDE]
    lea rsi, [gpu_cursor_used]
    mov edx, 1
    call virtio_ring_republish
    mov dword [gpu_cursor_pending], 1
    mov eax, [gpu_cursor_desired_x]
    mov [gpu_cursor_submitted_x], eax
    mov eax, [gpu_cursor_desired_y]
    mov [gpu_cursor_submitted_y], eax
    mov eax, [gpu_cursor_desired_res]
    mov [gpu_cursor_submitted_res], eax
    mov eax, [gpu_cursor_desired_hotx]
    mov [gpu_cursor_submitted_hotx], eax
    mov eax, [gpu_cursor_desired_hoty]
    mov [gpu_cursor_submitted_hoty], eax
.done:
    pop r12
    ret

; Take the cursor command's completion on the owner task, then submit the
; latest coalesced cursor state. A malformed used ring resets the transport
; (which also clears gpu_cursor_pending).
gpu_cursor_drain:
    cmp dword [gpu_cursor_pending], 0
    je .out
    ; Capacity 2 for the single published slot: the take always ends on an
    ; empty ring, which re-arms used_event (virtio.inc), so the next cursor
    ; completion interrupts the owner task.
    lea rdi, [pci_gpu_dev + PCI_QUEUES + GPU_CURSORQ * VQ_STRIDE]
    lea rsi, [gpu_cursor_used]
    mov edx, 2
    call virtio_ring_take
    test eax, eax
    js .malformed
    jz .out
    mov dword [gpu_cursor_pending], 0
    ; cursor commands have no response payload
    cmp dword [gpu_cursor_used + VU_LEN], 0
    jne .bad_length
    jmp gpu_cursor_kick
.bad_length:
    mov byte [gpu_device_failed], 1
    mov rsi, msg_bad_cursor
    jmp serial_print
.malformed:
    mov rsi, msg_bad_cursor
    call serial_print
    jmp gpu_transport_reset
.out:
    ret

; --------------------------------------------------------------- console ---
gpu_config_irq:
    mov byte [gpu_config_pending], 1
    mov rdi, [gpu_owner_wait]
    test rdi, rdi
    jz .out
    xor esi, esi
    jmp wait_complete
.out:
    ret

; -> eax 1 when a display/config change was observed
gpu_take_config_event:
    xor eax, eax
    cmp byte [gpu_config_pending], 0
    je .done
    mov byte [gpu_config_pending], 0
    ; Write-1-to-clear every observed event bit (DISPLAY = VIRTIO_GPU_EVENT_DISPLAY).
    mov rax, [pci_gpu_dev + PCI_DEVCFG]
    test rax, rax
    jz .acked
    mov ecx, [rax]
    mov [rax + 4], ecx
.acked:
    mov eax, 1
.done:
    ret

; -> eax=width, edx=height, ecx=1 on success
gpu_query_mode:
    push rbx
    call gpu_get_display_info
    test eax, eax
    jz .fail
    mov eax, [gpu_resp_info + 24 + 8]
    mov edx, [gpu_resp_info + 24 + 12]
    test eax, eax
    jz .fail
    test edx, edx
    jz .fail
    mov ecx, 1
    pop rbx
    ret
.fail:
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
    pop rbx
    ret

gpu_query_failed:
    movzx eax, byte [gpu_device_failed]
    ret

if defined BOOT_DIAGNOSTICS
gpu_test_fail:
    mov byte [gpu_device_failed], 1
    ret
end if


; Full device reset and request epoch restart.  Resources from the old epoch
; are invalid; the display coordinator rebuilds them after this returns.
; -> eax 0, nonzero when the device cannot carry requests again.
gpu_reset:
    call gpu_transport_reset
    jmp gpu_control_reset

; Negotiate features, enable both queues as ring-owner queues (virtio.asm
; routes their MSI-X vectors; both complete the owner WAIT)
; and the config-change vector (runtime/irq.asm routes it to
; gpu_config_irq), then DRIVER_OK.
gpu_transport_setup:
    mov rdi, pci_gpu_dev
    mov esi, 1 shl VIRTIO_GPU_F_RESOURCE_BLOB
    call virtio_init
    mov rdi, pci_gpu_dev
    mov esi, GPU_CTRLQ
    xor r8d, r8d                    ; interrupts on the BSP
    call virtio_setup_queue
    mov rdi, pci_gpu_dev
    mov esi, GPU_CURSORQ
    xor r8d, r8d                    ; interrupts on the BSP
    call virtio_setup_queue
    lea rdi, [pci_gpu_dev + PCI_QUEUES + GPU_CTRLQ * VQ_STRIDE]
    mov rsi, [gpu_owner_wait]
    call virtio_ring_owner
    lea rdi, [pci_gpu_dev + PCI_QUEUES + GPU_CURSORQ * VQ_STRIDE]
    mov rsi, [gpu_owner_wait]
    call virtio_ring_owner
    mov rdi, pci_gpu_dev
    call virtio_setup_config_irq
    mov rdi, pci_gpu_dev
    jmp virtio_finish

; The failure rule (file header): stop DMA and unpublish every slot, re-run
; transport setup, and only then retire the formerly published records as
; GQS_ERROR and drop the cursor command and the deferred list. Leaves
; gpu_device_failed set.
gpu_transport_reset:
    sub rsp, 8
    mov byte [gpu_device_failed], 1
    mov rdi, pci_gpu_dev
    call virtio_reset_device
    call gpu_transport_setup
    add rsp, 8
    xor eax, eax
.record:
    cmp eax, GPU_REQ_TOTAL
    jae .records_done
    imul rcx, rax, GQ_SIZE
    cmp dword [gpu_reqs + rcx + GQ_PUBLISHED], 0
    je .next
    mov dword [gpu_reqs + rcx + GQ_PUBLISHED], 0
    mov dword [gpu_reqs + rcx + GQ_STATE], GQS_ERROR
.next:
    inc eax
    jmp .record
.records_done:
    mov dword [gpu_cursor_pending], 0
    mov dword [gpu_defer_count], 0
    ret

section '.rodata'
cursor_bits:
    db 0x80,0xC0,0xE0,0xF0,0xF8,0xFC,0xFE,0xFF,0xFC,0xF8,0xF0,0xD8,0x8C,0x04,0x00,0x00
msg_gpu_mode:       db "virtio-gpu mode ", 0
msg_gpu_capsets:    db "virtio-gpu capsets ", 0
msg_gpu_capset_list: db "virtio-gpu capset list ", 0
msg_no_mode:        db "virtio-gpu: no enabled scanout", 10, 0
msg_gpu_queue:      db "virtio-gpu: bad control queue", 10, 0
msg_bad_completion: db "virtio-gpu: malformed completion", 10, 0
msg_bad_cursor:     db "virtio-gpu: malformed cursor completion", 10, 0
msg_timeout:        db "virtio-gpu: request timeout", 10, 0
msg_sync_fail:      db "virtio-gpu response ", 0

section '.bss' writeable align 4096
gpu_width:      rd 1
gpu_height:     rd 1
gpu_pitch:      rd 1
gpu_fb_size:    rd 1
gpu_ready:      rb 1
gpu_config_pending: rb 1
gpu_device_failed: rb 1
gpu_defer_notify: rb 1
gpu_blob_enabled: rb 1
align 4
gpu_capsets:    rd 1
gpu_capset_count: rd 1
gpu_capset_ids: rd 4
gpu_capset_sizes: rd 4
gpu_capset_versions: rd 4
align 8
gpu_fence_next: rq 1
align 16
gpu_reqs:       rb GPU_REQ_TOTAL * GQ_SIZE
gpu_cmd_pool:   rb GPU_REQ_MAX * GPU_CMD_INLINE_MAX
gpu_large_cmd:  rb GPU_CMD_MAX
gpu_resp_pool:  rb GPU_REQ_TOTAL * GPU_RESP_CAPSET_BYTES
gpu_resp_info:  rb GPU_RESP_DISPLAY_BYTES
align 16
gpu_owner_wait: rq 1                ; owner task's WAIT (gpu_init)
gpu_ctrl_used:  rb GPU_REQ_TOTAL * VU_SIZE ; taken control completions
gpu_defer_ids:  rb GPU_REQ_TOTAL * VU_SIZE ; heads published by gpu_defer_end
gpu_defer_count: rd 1
gpu_cursor_used: rb 2 * VU_SIZE     ; cursor slot head / taken completion
gpu_cursor_pixels: rq 1
gpu_cursor_pending: rd 1
gpu_cursor_desired_x: rd 1
gpu_cursor_desired_y: rd 1
gpu_cursor_desired_res: rd 1
gpu_cursor_desired_hotx: rd 1
gpu_cursor_desired_hoty: rd 1
gpu_cursor_submitted_x: rd 1
gpu_cursor_submitted_y: rd 1
gpu_cursor_submitted_res: rd 1
gpu_cursor_submitted_hotx: rd 1
gpu_cursor_submitted_hoty: rd 1
gpu_cursor_creating: rd 1
gpu_cursor_cmd: rb GPU_CURSOR_CMD_BYTES
