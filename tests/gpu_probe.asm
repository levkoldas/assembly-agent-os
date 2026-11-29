; Host probe for the GPU request layer on the virtio core's ring-owner
; queues: waiter and asynchronous completion, deferred publication, fence/
; type/length validation, malformed used rings (bad id, impossible used
; index) -> device reset, a never-completing request -> timeout, reset, and
; buffer release only after the reset. Links the real
; drivers/gpu.o and drivers/virtio.o; every platform/runtime import is a fake
; below that keeps a call log and can be told to fail. The probe plays the
; device by writing responses and used-ring entries.
format ELF64
use64
include 'defs.inc'
include 'drivers/virtio.inc'
include 'drivers/gpu.inc'

public _start
public pci_gpu_dev
public pmm_alloc_contig
public pmm_free_contig
public vmap_phys_at
public serial_print
public serial_putc
public serial_hex32
public panic
public time_now_ns
public bsp_apic_id
public cpu_data
public cpu_count
public msix_alloc
public msix_program
public pci_msix_enable
public sched_current
public wait_prepare
public wait_park
public wait_complete
public wait_cancel

extrn host_cpu_bind
extrn virtio_inflight
extrn gpu_begin
extrn gpu_send
extrn gpu_drain
extrn gpu_wait_req
extrn gpu_req_state
extrn gpu_req_release
extrn gpu_reset
extrn gpu_flush_async
extrn gpu_attach_vmap
extrn gpu_query_failed
extrn gpu_defer_begin
extrn gpu_defer_end

QSIZE = 64                          ; QEMU: 2 descriptors x 32 records

; expect cond, code: exit with `code` unless the flags satisfy `cond`
macro expect cond, code {
    j#cond @f
    mov edi, code
    jmp fail
@@:
}

section '.text' executable
include 'tests/host_cli.inc'

_start:
    cld
    xor edi, edi
    call host_cpu_bind              ; GS: CPU record for ticket locks
    call host_cli_install
    call setup_device

    ; ---- 1. msix_alloc returns 0: queues are polled, no config vector
    mov dword [msix_fail], 1
    call gpu_reset
    test eax, eax
    expect z, 1
    cmp dword [pci_gpu_dev + PCI_QUEUES + VQ_VECTOR], 0
    expect e, 1
    cmp dword [pci_gpu_dev + PCI_QUEUES + VQ_STRIDE + VQ_VECTOR], 0
    expect e, 1
    cmp dword [pci_gpu_dev + PCI_CONFIG_VECTOR], 0
    expect e, 1
    mov dword [msix_fail], 0

    ; ---- 2. vectors available: both queues and the config change
    call gpu_reset
    test eax, eax
    expect z, 2
    cmp dword [pci_gpu_dev + PCI_QUEUES + VQ_VECTOR], 0
    expect ne, 2
    cmp dword [pci_gpu_dev + PCI_QUEUES + VQ_STRIDE + VQ_VECTOR], 0
    expect ne, 2
    cmp dword [pci_gpu_dev + PCI_CONFIG_VECTOR], 0
    expect ne, 2

    ; ---- 3. a control queue too small for every record's fixed slot fails
    ; gpu_reset and leaves the device failed
    mov word [common + 0x18], 32    ; 32 < 2 * 32 descriptors
    call gpu_reset
    test eax, eax
    expect nz, 3
    call gpu_query_failed
    test eax, eax
    expect nz, 3
    mov word [common + 0x18], QSIZE
    call gpu_reset
    test eax, eax
    expect z, 3
    call gpu_query_failed
    test eax, eax
    expect z, 3

    ; ---- 4. waiter request: validated response type returned
    call begin_nodata
    mov r12, rax
    mov rdi, r12
    call gpu_send
    mov rdi, r12
    call respond_ok
    mov rdi, r12
    call gpu_wait_req
    cmp eax, GPU_RESP_OK_NODATA
    expect e, 4
    mov rdi, r12
    call gpu_req_release
    cmp dword [r12 + GQ_STATE], GQS_FREE
    expect e, 4
    call all_free
    expect e, 4

    ; ---- 5. deferred publication: one avail update at gpu_defer_end;
    ; asynchronous requests complete out of order through gpu_drain
    mov rax, [pci_gpu_dev + PCI_QUEUES + VQ_AVAIL]
    movzx ebx, word [rax + 2]
    call gpu_defer_begin
    call flush_req
    mov r12, rax
    call flush_req
    mov r13, rax
    mov rax, [pci_gpu_dev + PCI_QUEUES + VQ_AVAIL]
    cmp word [rax + 2], bx          ; nothing published yet
    expect e, 5
    call gpu_defer_end
    mov rax, [pci_gpu_dev + PCI_QUEUES + VQ_AVAIL]
    add ebx, 2
    cmp word [rax + 2], bx
    expect e, 5
    mov rdi, r13
    call respond_ok
    mov rdi, r12
    call respond_ok
    call gpu_drain
    cmp eax, 2
    expect e, 5
    mov rdi, r12
    call gpu_req_state
    cmp eax, GQS_DONE
    expect e, 5
    mov rdi, r13
    call gpu_req_state
    cmp eax, GQS_DONE
    expect e, 5
    mov rdi, r12
    call gpu_req_release
    mov rdi, r13
    call gpu_req_release
    call all_free
    expect e, 5

    ; ---- 6. wrong fence and wrong type are request errors, not device ones
    call flush_req
    mov r12, rax
    mov rdi, r12
    call respond_ok
    mov rax, [r12 + GQ_RESP]
    inc qword [rax + 8]
    call flush_req
    mov r13, rax
    mov rdi, r13
    call respond_ok
    mov rax, [r13 + GQ_RESP]
    mov dword [rax], GPU_RESP_OK_DISPLAY_INFO
    call gpu_drain
    cmp eax, 2
    expect e, 6
    cmp dword [r12 + GQ_STATE], GQS_ERROR
    expect e, 6
    cmp dword [r13 + GQ_STATE], GQS_ERROR
    expect e, 6
    call gpu_query_failed
    test eax, eax
    expect z, 6
    mov rdi, r12
    call gpu_req_release
    mov rdi, r13
    call gpu_req_release

    ; ---- 7. used length beyond the response buffer fails the device
    call flush_req
    mov r12, rax
    mov rdi, r12
    call respond_ok
    mov edi, [r12 + GQ_HEAD]
    mov esi, GPU_RESP_HEADER + 1
    call used_entry_fix
    call gpu_drain
    cmp eax, -1
    expect e, 7
    call gpu_query_failed
    test eax, eax
    expect nz, 7
    call begin_nodata_raw           ; admission closed while failed
    test rax, rax
    expect z, 7
    mov rdi, r12
    call gpu_req_release
    call gpu_reset
    test eax, eax
    expect z, 7

    ; ---- 8. bad used id -> EPROTO path: reset, request canceled
    call flush_req
    mov r12, rax
    mov edi, 200
    mov esi, GPU_RESP_HEADER
    call used_entry
    mov dword [stop_calls], 0
    call gpu_drain
    cmp eax, -1
    expect e, 8
    cmp dword [stop_calls], 0
    expect ne, 8
    cmp dword [r12 + GQ_PUBLISHED], 0
    expect e, 8
    cmp dword [r12 + GQ_STATE], GQS_ERROR
    expect e, 8
    call gpu_query_failed
    test eax, eax
    expect nz, 8
    mov rdi, r12
    call gpu_req_release
    call gpu_reset
    test eax, eax
    expect z, 8
    call all_free
    expect e, 8

    ; ---- 9. impossible used index on a waiter -> -1, reset, canceled
    call begin_nodata
    mov r12, rax
    mov rdi, r12
    call gpu_send
    mov [watch_req], r12
    mov r8, [pci_gpu_dev + PCI_QUEUES + VQ_USED]
    add word [r8 + 2], QSIZE + 1
    mov dword [stop_calls], 0
    mov rdi, r12
    call gpu_wait_req
    cmp eax, -1
    expect e, 9
    cmp dword [watch_pub], 1        ; reported while the device owned it
    expect e, 9
    cmp dword [stop_calls], 0
    expect ne, 9
    cmp dword [r12 + GQ_PUBLISHED], 0
    expect e, 9
    cmp dword [r12 + GQ_STATE], GQS_ERROR
    expect e, 9
    mov rdi, r12
    call gpu_req_release
    call gpu_reset
    test eax, eax
    expect z, 9

    ; ---- 10. never-completing waiter: timeout, reset, then release
    call begin_nodata
    mov r12, rax
    mov rdi, r12
    call gpu_send
    mov [watch_req], r12
    mov dword [watch_pub], -1
    mov dword [stop_calls], 0
    mov rdi, r12
    call gpu_wait_req
    cmp eax, -1
    expect e, 10
    ; At the timeout report the device still owned the buffers: the request
    ; was published, not releasable, and no reset had happened yet.
    cmp dword [watch_pub], 1
    expect e, 10
    cmp dword [watch_gq], GQS_PENDING
    expect e, 10
    cmp dword [watch_stops], 0
    expect e, 10
    cmp dword [stop_calls], 0
    expect ne, 10
    cmp dword [r12 + GQ_STATE], GQS_ERROR
    expect e, 10
    mov rdi, r12
    call gpu_req_release
    cmp dword [r12 + GQ_STATE], GQS_FREE
    expect e, 10
    mov qword [watch_req], 0
    call gpu_reset
    test eax, eax
    expect z, 10
    call all_free
    expect e, 10

    ; ---- 11. vmap_phys_at failure: -1, unpublished descriptors returned
    mov dword [vmap_fail], 1
    mov edi, 7
    mov esi, 0x10000
    mov edx, 4096
    call gpu_attach_vmap
    cmp eax, -1
    expect e, 11
    cmp dword [vmap_calls], 1
    expect e, 11
    call all_free
    expect e, 11
    mov dword [vmap_fail], 0

    ; ---- 12. descriptor exhaustion: gpu_begin returns 0
    xor ebx, ebx
.exhaust:
    call begin_nodata_raw
    test rax, rax
    jz .exhausted
    mov [held + rbx*8], rax
    inc ebx
    jmp .exhaust
.exhausted:
    cmp ebx, 31                     ; GPU_REQ_MAX inline records
    expect e, 12
.unhold:
    dec ebx
    js .unheld
    mov rdi, [held + rbx*8]
    mov dword [rdi + GQ_STATE], GQS_ERROR
    call gpu_req_release
    jmp .unhold
.unheld:
    call all_free
    expect e, 12

    ; ---- 13. pmm_alloc_contig returns 0: queue setup reports the failure
    mov word [common + 0x18], QSIZE / 2 ; new size forces fresh rings
    mov dword [pmm_fail], 1
    lea rax, [.oom]
    mov [panic_resume], rax
    mov [panic_rsp], rsp
    call gpu_reset
    mov edi, 13                     ; returned without reporting
    jmp fail
.oom:
    lea rdi, [panic_msg]
    lea rsi, [str_oom]
    call prefix_equals
    expect e, 13
    cmp dword [pmm_failures], 1
    expect e, 13

    xor edi, edi
fail:
    mov eax, 60
    syscall

; ------------------------------------------------------------- helpers ----
setup_device:
    lea rax, [common]
    mov [pci_gpu_dev + PCI_COMMON], rax
    lea rax, [notify]
    mov [pci_gpu_dev + PCI_NOTIFY], rax
    mov dword [pci_gpu_dev + PCI_NOTIFY_MULT], 0
    lea rax, [msix_table]
    mov [pci_gpu_dev + PCI_MSIX_TABLE], rax
    mov dword [pci_gpu_dev + PCI_MSIX_ENTRIES], 3
    mov dword [common + 0x04], 1 or (1 shl VIRTIO_GPU_F_RESOURCE_BLOB)
    mov word [common + 0x18], QSIZE
    ret

; -> rax waiter NODATA request (fails the probe on 0)
begin_nodata:
    call begin_nodata_raw
    test rax, rax
    jnz .ok
    mov edi, 20
    jmp fail
.ok:
    ret

begin_nodata_raw:
    mov esi, 32
    mov edx, GPU_RESP_OK_NODATA
    call gpu_begin
    test rax, rax
    jz .out
    mov rcx, [rax + GQ_CMD]
    mov dword [rcx], GPU_CMD_RESOURCE_UNREF
.out:
    ret

; -> rax published reap flush request
flush_req:
    mov edi, 3
    xor esi, esi
    xor edx, edx
    mov ecx, 16
    mov r8d, 16
    call gpu_flush_async
    test rax, rax
    jnz .ok
    mov edi, 21
    jmp fail
.ok:
    ret

; rdi = request: device writes a matching NODATA response and a used entry.
respond_ok:
    mov rax, [rdi + GQ_RESP]
    mov dword [rax + 0], GPU_RESP_OK_NODATA
    mov dword [rax + 4], GPU_FLAG_FENCE
    mov rcx, [rdi + GQ_FENCE]
    mov [rax + 8], rcx
    mov qword [rax + 16], 0
    mov esi, GPU_RESP_HEADER
    mov edi, [rdi + GQ_HEAD]
; edi = id, esi = length: publish one control-queue used element.
used_entry:
    mov r8, [pci_gpu_dev + PCI_QUEUES + VQ_USED]
    movzx eax, word [r8 + 2]
    mov ecx, eax
    and ecx, QSIZE - 1
    mov [r8 + 4 + rcx*8], edi
    mov [r8 + 8 + rcx*8], esi
    inc eax
    mov [r8 + 2], ax
    ret

; edi = id, esi = length: rewrite the most recent used element.
used_entry_fix:
    mov r8, [pci_gpu_dev + PCI_QUEUES + VQ_USED]
    movzx eax, word [r8 + 2]
    dec eax
    and eax, QSIZE - 1
    mov [r8 + 4 + rax*8], edi
    mov [r8 + 8 + rax*8], esi
    ret

; -> ZF set when no control slot is published.
all_free:
    lea rdi, [pci_gpu_dev]
    xor esi, esi
    call virtio_inflight
    test eax, eax
    ret

; rdi = string, rsi = expected prefix -> ZF set when rdi starts with rsi
prefix_equals:
    mov al, [rsi]
    test al, al
    jz .yes
    cmp al, [rdi]
    jne .out
    inc rdi
    inc rsi
    jmp prefix_equals
.yes:
    cmp al, al
.out:
    ret

; al = event letter
log_call:
    mov rcx, [log_len]
    cmp rcx, 255
    jae .full
    mov [call_log + rcx], al
    inc qword [log_len]
.full:
    ret

; ---------------------------------------------------------------- fakes ----
; Monotonic clock advancing one second per read; virtio_stop reads it once
; per device reset, which the probe counts as the reset witness.
time_now_ns:
    mov rax, [probe_ns]
    add qword [probe_ns], 1000000000
    cmp byte [common + 0x14], 0     ; status 0: reset in progress
    jne .out
    inc dword [stop_calls]
.out:
    ret

; Bump allocator over a page-aligned arena; pmm_fail injects exhaustion.
pmm_alloc_contig:
    push rax
    mov al, 'A'
    call log_call
    pop rax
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

pmm_free_contig:
    mov al, 'F'
    jmp log_call

; Identity map; vmap_fail makes the page unmapped.
vmap_phys_at:
    inc dword [vmap_calls]
    xor eax, eax
    cmp dword [vmap_fail], 0
    jne .out
    mov rax, rdi
.out:
    ret

; Records the watched request's state at the moment of the report.
serial_print:
    mov rax, [watch_req]
    test rax, rax
    jz .log
    mov ecx, [rax + GQ_PUBLISHED]
    mov [watch_pub], ecx
    mov ecx, [rax + GQ_STATE]
    mov [watch_gq], ecx
    mov ecx, [stop_calls]
    mov [watch_stops], ecx
.log:
    mov al, 'S'
    jmp log_call
serial_putc:
serial_hex32:
    ret

msix_alloc:
    xor eax, eax
    cmp dword [msix_fail], 0
    jne .out
    mov eax, [next_vector]
    test eax, eax
    jnz .have
    mov eax, MSIX_FIRST
.have:
    lea ecx, [eax + 1]
    mov [next_vector], ecx
.out:
    ret
msix_program:
pci_msix_enable:
    ret

; No current task: gpu_wait_req polls instead of parking.
sched_current:
    xor eax, eax
    ret
wait_prepare:
wait_park:
wait_complete:
wait_cancel:
    mov edi, 30                     ; polled waiters never park
    jmp fail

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
str_oom: db "virtio: queue alloc failed", 0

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
pmm_fail:     rd 1
pmm_failures: rd 1
msix_fail:    rd 1
next_vector:  rd 1
vmap_fail:    rd 1
vmap_calls:   rd 1
stop_calls:   rd 1
watch_pub:    rd 1
watch_gq:     rd 1
watch_stops:  rd 1
watch_req:    rq 1
panic_resume: rq 1
panic_rsp:    rq 1
log_len:      rq 1
call_log:     rb 256
panic_msg:    rb 64
held:         rq 40
align 16
pci_gpu_dev:  rb PCI_SIZE
align 16
common:       rb 64
notify:       rb 16
msix_table:   rb 64
