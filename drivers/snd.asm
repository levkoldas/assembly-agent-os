; snd.asm - virtio-sound playback and capture with explicit stream lifecycle.
;
; Control requests use queue 0, the event queue 1 is left idle, playback
; periods use the transmit queue 2 and capture periods the receive queue 3.
; The period queues are ring-owner queues (drivers/virtio.inc): period p is a
; fixed slot whose chain is descriptors 3p (xfer header) -> 3p+1 (PCM) ->
; 3p+2 (status). Its PCM span and status belong to the device while the
; slot is published (the period's busy byte is set) until virtio_ring_take
; returns it; the owner refills exactly those periods (snd.inc contract).
; Control requests are synchronous (virtio_await with a deadline); a timeout
; resets the device, which unpublishes every period, before any buffer is
; reused, and advances snd_resets so the owner reopens its streams.
;
; Ownership: all device state belongs to one owner context - the boot
; self-test, then runtime/audio.asm's audio_task, which snd_init's WAIT
; names.  Both period queues complete that WAIT, and the driver's waits
; (settle, the self-test's sleep) park on it with their deadline, taking
; completions after each wake; each wait re-checks its condition.  Without
; a task (boot) or without a queue vector they poll.  The capture ring is
; single-producer/single-consumer: snd_capture_drain (owner) writes bytes,
; then advances snd_cap_wr; snd_capture_read/flush (the one capture client)
; read snd_cap_wr, then the bytes, then advance snd_cap_rd.  Both counters
; are free-running u32 byte counts (ring index = count mod SND_CAP_RING);
; x86-64 keeps stores ordered with stores and loads with loads, so each
; side's plain counter store publishes the bytes before it.  A period that
; does not fit is dropped by the producer (the consumer's bytes are never
; overwritten) and counted in snd_cap_overruns.

format ELF64
use64

include 'defs.inc'
include 'drivers/virtio.inc'
include 'drivers/snd.inc'

extrn pci_snd_dev
extrn pci_found_snd
extrn virtio_init
extrn virtio_setup_queue
extrn virtio_finish
extrn virtio_desc_alloc_n
extrn virtio_desc_addr
extrn virtio_submit
extrn virtio_ring_owner
extrn virtio_ring_take
extrn virtio_ring_republish
extrn virtio_await
extrn virtio_reset_device
extrn serial_print
extrn serial_putc
extrn serial_hex32
extrn serial_hex64
extrn time_now_ns
extrn sched_current
extrn wait_prepare
extrn wait_park
extrn wait_complete

public snd_init
if defined BOOT_DIAGNOSTICS
public snd_self_test
end if
public snd_ready
public snd_reset_count
public snd_play_open
public snd_play_close
public snd_play_buffer
public snd_play_publish
public snd_play_take
public snd_capture_ready
public snd_capture_open
public snd_capture_drain
public snd_capture_read
public snd_capture_flush
public snd_capture_stop

SND_R_PCM_INFO       = 0x0100
SND_R_PCM_SET_PARAMS = 0x0101
SND_R_PCM_PREPARE    = 0x0102
SND_R_PCM_RELEASE    = 0x0103
SND_R_PCM_START      = 0x0104
SND_R_PCM_STOP       = 0x0105
SND_FMT_S16          = 5
SND_RATE_48000       = 7
SND_CAP_PERIOD_BYTES = 1024
SND_CAP_PERIODS      = 3
SND_CAP_RING         = 16384         ; 85 ms of stereo S16 for the client
SND_STATUS_BYTES     = 8             ; virtio_snd_pcm_status: status, latency_bytes
SND_Q_TX             = 2
SND_Q_RX             = 3
SND_TIMEOUT_NS       = 1000000000    ; control request / period settle bound
SND_PERIOD_DESCS     = 3             ; header, PCM, status
if SND_CAP_PERIODS > SND_PERIODS
    err "snd_queue_check sizes the period queues by SND_PERIODS"
end if
if SND_CAP_RING and (SND_CAP_RING - 1)
    err "the capture ring index is a mask"
end if

section '.text' executable
; rdi = owner WAIT (the period queues' interrupts complete it)
snd_init:
    push rbx
    push r12
    mov [snd_owner_wait], rdi
    cmp byte [pci_found_snd], 0
    je .absent
    call snd_device_start
    call snd_queue_check
    test eax, eax
    jz .absent
    ; configuration space: jacks, streams, chmaps, controls
    mov rax, [pci_snd_dev + PCI_DEVCFG]
    test rax, rax
    jz .absent
    mov eax, [rax + 4]
    mov [snd_streams], eax
    test eax, eax
    jz .absent
    ; choose the first output stream that offers S16 at 48 kHz
    xor ebx, ebx
.probe:
    cmp ebx, [snd_streams]
    jae .absent
    mov edi, ebx
    call snd_stream_probe
    test eax, eax
    jz .next
    mov [snd_stream], ebx
    mov byte [snd_is_ready], 1
    mov rsi, msg_snd_ready
    call serial_print
    mov eax, ebx
    call serial_hex32
    mov al, 10
    call serial_putc
    call snd_dump_streams
    call snd_find_capture
    xor eax, eax
    pop r12
    pop rbx
    ret
.next:
    inc ebx
    jmp .probe
.absent:
    mov rsi, msg_snd_absent
    call serial_print
    xor eax, eax
    pop r12
    pop rbx
    ret

; Negotiate and bring up the control, event, TX and RX queues (boot and
; after a reset).
snd_device_start:
    push rbx
    mov rdi, pci_snd_dev
    xor esi, esi
    call virtio_init
    xor ebx, ebx
.queues:
    cmp ebx, 4
    jae .queues_done
    mov rdi, pci_snd_dev
    mov esi, ebx
    xor r8d, r8d                    ; interrupts on the BSP
    call virtio_setup_queue
    inc ebx
    jmp .queues
.queues_done:
    lea rdi, [pci_snd_dev + PCI_QUEUES + SND_Q_TX * VQ_STRIDE]
    mov rsi, [snd_owner_wait]
    call virtio_ring_owner
    lea rdi, [pci_snd_dev + PCI_QUEUES + SND_Q_RX * VQ_STRIDE]
    mov rsi, [snd_owner_wait]
    call virtio_ring_owner
    mov rdi, pci_snd_dev
    call virtio_finish
    pop rbx
    ret

; -> eax 1 when both period queues hold every period's descriptor chain.
snd_queue_check:
    xor eax, eax
    cmp dword [pci_snd_dev + PCI_QUEUES + SND_Q_TX * VQ_STRIDE + VQ_SIZE], SND_PERIODS * SND_PERIOD_DESCS
    jb .out
    cmp dword [pci_snd_dev + PCI_QUEUES + SND_Q_RX * VQ_STRIDE + VQ_SIZE], SND_PERIODS * SND_PERIOD_DESCS
    jb .out
    inc eax
.out:
    ret

; Reset the device after a control timeout or malformed completion. Stops
; DMA, unpublishes every period and retires the control request, and brings
; the queues back up. Streams are released by the reset, so both stream
; states return to closed and no period is busy; snd_resets tells the owner
; to reopen what it had running.
snd_device_reset:
    mov rsi, msg_snd_reset
    call serial_print
    mov rdi, pci_snd_dev
    call virtio_reset_device
    mov byte [snd_cap_started], 0
    inc dword [snd_resets]
    xor eax, eax
    mov [snd_tx_busy], eax
    mov [snd_cap_busy], eax
    jmp snd_device_start

; Publish period esi on queue edx: header -> PCM -> status on descriptors
; 3p..3p+2. rcx = busy byte array, r8 = PCM base, r9d = period bytes,
; r10 = header, r11 = status base (stride SND_STATUS_BYTES). The PCM span is
; device-written on the RX queue.
snd_post_period:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12d, esi                   ; period
    mov r13d, edx                   ; queue
    mov byte [rcx + r12], 1
    mov eax, r12d
    imul eax, r9d
    lea r14, [r8 + rax]             ; PCM span
    mov r15d, r9d
    lea rbp, [r11 + r12*SND_STATUS_BYTES]
    mov [rsp], r10
    imul ebx, r12d, SND_PERIOD_DESCS ; chain head
    ; descriptor 3p: xfer header (stream id)
    mov rdi, pci_snd_dev
    mov esi, r13d
    mov edx, ebx
    call virtio_desc_addr
    mov rcx, [rsp]
    mov [rax + 0], rcx
    mov dword [rax + 8], 4
    mov word [rax + 12], VIRTQ_DESC_F_NEXT
    lea ecx, [ebx + 1]
    mov [rax + 14], cx
    ; descriptor 3p+1: PCM payload
    mov rdi, pci_snd_dev
    mov esi, r13d
    lea edx, [ebx + 1]
    call virtio_desc_addr
    mov [rax + 0], r14
    mov [rax + 8], r15d
    mov ecx, VIRTQ_DESC_F_NEXT
    cmp r13d, SND_Q_RX
    jne .pcm_flags
    or ecx, VIRTQ_DESC_F_WRITE
.pcm_flags:
    mov [rax + 12], cx
    lea ecx, [ebx + 2]
    mov [rax + 14], cx
    ; descriptor 3p+2: status
    mov rdi, pci_snd_dev
    mov esi, r13d
    lea edx, [ebx + 2]
    call virtio_desc_addr
    mov [rax + 0], rbp
    mov dword [rax + 8], SND_STATUS_BYTES
    mov word [rax + 12], VIRTQ_DESC_F_WRITE
    mov word [rax + 14], 0
    mov [rsp + 8 + VU_ID], ebx
    imul rdi, r13, VQ_STRIDE
    lea rdi, [pci_snd_dev + PCI_QUEUES + rdi]
    lea rsi, [rsp + 8]
    mov edx, 1
    call virtio_ring_republish
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; esi = period queue -> eax completed period index (its busy byte cleared),
; or -1 when none is ready. A malformed used ring resets the device (which
; unpublishes every period) and reports none.
snd_next_period:
    push rbx
    sub rsp, 16
    mov ebx, esi
    imul rdi, rbx, VQ_STRIDE
    lea rdi, [pci_snd_dev + PCI_QUEUES + rdi]
    mov rsi, rsp
    mov edx, 1
    call virtio_ring_take
    test eax, eax
    js .malformed
    jz .none
    mov eax, [rsp + VU_ID]
    xor edx, edx
    mov ecx, SND_PERIOD_DESCS
    div ecx
    lea rcx, [snd_tx_busy]
    lea rdx, [snd_cap_busy]
    cmp ebx, SND_Q_RX
    cmove rcx, rdx
    mov byte [rcx + rax], 0
    jmp .out
.malformed:
    call snd_device_reset
.none:
    mov eax, -1
.out:
    add rsp, 16
    pop rbx
    ret

; esi = queue, edx = periods, rcx = busy byte array: after STOP/RELEASE the
; device returns every pending period (virtio-sound section 5.14.6.6.5).
; Take until none is busy; reset the device if that misses SND_TIMEOUT_NS.
snd_settle:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov ebx, esi
    mov r12d, edx
    mov r13, rcx
    call time_now_ns
    mov r14, SND_TIMEOUT_NS
    add r14, rax
    call snd_can_park
    mov r15d, eax
.check:
    mov edi, r15d
    call snd_wait_prepare
    xor ecx, ecx
.scan:
    cmp ecx, r12d
    jae .settled
    cmp byte [r13 + rcx], 0
    jne .pending
    inc ecx
    jmp .scan
.pending:
    mov esi, ebx
    call snd_next_period
    test eax, eax
    jns .check
    call time_now_ns
    cmp rax, r14
    jae .late
    mov edi, r15d
    mov rsi, r14
    call snd_wait_park
    jmp .check
.late:
    call snd_device_reset
.settled:
    mov edi, r15d
    call snd_wait_done
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; -> eax 1 when a waiter can park on the owner WAIT: a task is running and
; the period queues have an MSI-X vector to complete it; 0 means poll.
snd_can_park:
    xor eax, eax
    cmp qword [snd_owner_wait], 0
    je .out
    cmp dword [pci_snd_dev + PCI_QUEUES + SND_Q_TX * VQ_STRIDE + VQ_VECTOR], 0
    je .out
    sub rsp, 8
    call sched_current
    add rsp, 8
    test rax, rax
    setnz al
    movzx eax, al
.out:
    ret

; edi = snd_can_park result. Prepared before completions are taken, so one
; that lands after the take still ends the park.
snd_wait_prepare:
    test edi, edi
    jz .out
    mov rdi, [snd_owner_wait]
    jmp wait_prepare
.out:
    ret

; edi = snd_can_park result: a finished wait on the owner task's WAIT may
; have absorbed a wake meant for the owner's loop (input, network, GPU), so
; it is re-posted and the loop polls once more before it parks.
snd_wait_done:
    test edi, edi
    jz .out
    mov rdi, [snd_owner_wait]
    xor esi, esi
    jmp wait_complete
.out:
    ret

; edi = snd_can_park result, rsi = absolute deadline ns: park until a
; completion, another event of the owner task or the deadline; polling
; callers only pause.
snd_wait_park:
    test edi, edi
    jz .poll
    mov rdi, [snd_owner_wait]
    jmp wait_park
.poll:
    pause
    ret

; Print each stream direction and the S16/48k capability bits.
snd_dump_streams:
    push rbx
    push r12
    xor ebx, ebx
.loop:
    cmp ebx, [snd_streams]
    jae .done
    mov rdi, snd_req
    xor eax, eax
    mov ecx, 8
    rep stosq
    mov dword [snd_req + 0], SND_R_PCM_INFO
    mov [snd_req + 4], ebx
    mov dword [snd_req + 8], 1
    mov dword [snd_req + 12], 32
    mov edi, 16
    mov esi, 48
    call snd_control
    test eax, eax
    jnz .next
    mov rsi, msg_snd_stream
    call serial_print
    mov eax, ebx
    call serial_hex32
    mov rsi, msg_snd_dir
    call serial_print
    movzx eax, byte [snd_resp + 28]
    call serial_hex32
    mov rsi, msg_snd_fmt
    call serial_print
    mov rax, [snd_resp + 12]
    call serial_hex64
    mov al, 10
    call serial_putc
.next:
    inc ebx
    jmp .loop
.done:
    pop r12
    pop rbx
    ret

; Find a S16/48k input stream and record its id.
snd_find_capture:
    push rbx
    push r12
    mov byte [snd_cap_ready], 0
    xor ebx, ebx
.loop:
    cmp ebx, [snd_streams]
    jae .done
    mov edi, ebx
    call snd_capture_probe
    test eax, eax
    jz .next
    mov [snd_cap_stream], ebx
    mov byte [snd_cap_ready], 1
    mov rsi, msg_snd_capture
    call serial_print
    mov eax, ebx
    call serial_hex32
    mov al, 10
    call serial_putc
    jmp .done
.next:
    inc ebx
    jmp .loop
.done:
    pop r12
    pop rbx
    ret

; edi stream id -> eax 1 if S16/48000 input
snd_capture_probe:
    push rbx
    push r12
    mov r12d, edi
    mov rdi, snd_req
    xor eax, eax
    mov ecx, 8
    rep stosq
    mov dword [snd_req + 0], SND_R_PCM_INFO
    mov [snd_req + 4], r12d
    mov dword [snd_req + 8], 1
    mov dword [snd_req + 12], 32
    mov edi, 16
    mov esi, 48
    call snd_control
    test eax, eax
    jnz .no
    mov rax, [snd_resp + 12]
    bt rax, SND_FMT_S16
    jnc .no
    mov rax, [snd_resp + 20]
    bt rax, SND_RATE_48000
    jnc .no
    cmp byte [snd_resp + 28], 1
    jne .no
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    pop r12
    pop rbx
    ret

snd_capture_ready:
    movzx eax, byte [snd_cap_ready]
    ret

snd_ready:
    movzx eax, byte [snd_is_ready]
    ret

snd_reset_count:
    mov eax, [snd_resets]
    ret

; Control request for the capture stream: edi = code
snd_cap_simple:
    push rdi
    mov rdi, snd_req
    xor eax, eax
    mov ecx, 4
    rep stosq
    pop rax
    mov [snd_req + 0], eax
    mov eax, [snd_cap_stream]
    mov [snd_req + 4], eax
    mov edi, 8
    mov esi, 4
    jmp snd_control

; Configure, prepare, post receive buffers, and start capture. The ring
; counters keep running across sessions; the client flushes at its start.
snd_capture_open:
    push rbx
    push r12
    sub rsp, 8
    cmp byte [snd_cap_ready], 0
    je .fail
    cmp byte [snd_cap_started], 0
    jne .ok
    mov eax, [snd_cap_stream]
    mov [snd_cap_hdr], eax
    mov rdi, snd_req
    xor eax, eax
    mov ecx, 8
    rep stosq
    mov dword [snd_req + 0], SND_R_PCM_SET_PARAMS
    mov eax, [snd_cap_stream]
    mov [snd_req + 4], eax
    mov dword [snd_req + 8], SND_CAP_PERIODS * SND_CAP_PERIOD_BYTES
    mov dword [snd_req + 12], SND_CAP_PERIOD_BYTES
    mov dword [snd_req + 16], 0
    mov byte [snd_req + 20], 2
    mov byte [snd_req + 21], SND_FMT_S16
    mov byte [snd_req + 22], SND_RATE_48000
    mov edi, 24
    mov esi, 4
    call snd_control
    test eax, eax
    jnz .fail
    mov edi, SND_R_PCM_PREPARE
    call snd_cap_simple
    test eax, eax
    jnz .fail
    xor ebx, ebx
.queue:
    cmp ebx, SND_CAP_PERIODS
    jae .start
    mov esi, ebx
    call snd_capture_queue
    inc ebx
    jmp .queue
.start:
    mov edi, SND_R_PCM_START
    call snd_cap_simple
    test eax, eax
    jnz .fail
    mov byte [snd_cap_started], 1
.ok:
    xor eax, eax
    jmp .out
.fail:
    mov eax, 1
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; Post one receive period: esi = period index.
snd_capture_queue:
    mov edx, SND_Q_RX
    lea rcx, [snd_cap_busy]
    lea r8, [snd_cap_pcm]
    mov r9d, SND_CAP_PERIOD_BYTES
    lea r10, [snd_cap_hdr]
    lea r11, [snd_cap_status]
    jmp snd_post_period

; Producer: move completed capture periods into the ring, then repost each
; period. A period with a non-OK status or no ring room is dropped.
snd_capture_drain:
    push rbx
    push r15
    sub rsp, 8
    cmp byte [snd_cap_started], 0
    je .done
.loop:
    mov esi, SND_Q_RX
    call snd_next_period
    test eax, eax
    js .done
    mov r15d, eax
    ; copy if the device reports VIRTIO_SND_S_OK (status is the last 8 bytes
    ; of the device-writable buffers, after exactly one period of PCM)
    cmp dword [snd_cap_status + r15*SND_STATUS_BYTES], SND_S_OK
    jne .repost
    mov ebx, [snd_cap_wr]
    mov eax, ebx
    sub eax, [snd_cap_rd]           ; bytes the client has not read
    cmp eax, SND_CAP_RING - SND_CAP_PERIOD_BYTES
    jbe .room
    inc dword [snd_cap_overruns]
    jmp .repost
.room:
    mov eax, r15d
    imul eax, SND_CAP_PERIOD_BYTES
    lea rsi, [snd_cap_pcm + rax]
    mov eax, ebx
    and eax, SND_CAP_RING - 1       ; periods divide the ring: no wrap inside
    lea rdi, [snd_cap_ring + rax]
    mov ecx, SND_CAP_PERIOD_BYTES
    rep movsb
    add ebx, SND_CAP_PERIOD_BYTES
    mov [snd_cap_wr], ebx           ; publishes the bytes above
.repost:
    mov esi, r15d
    call snd_capture_queue
    jmp .loop
.done:
    add rsp, 8
    pop r15
    pop rbx
    ret

; Consumer: rdi = buffer, esi = capacity -> eax bytes copied.
snd_capture_read:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rdi
    mov r13d, esi
    mov eax, [snd_cap_wr]
    mov r14d, [snd_cap_rd]
    sub eax, r14d                   ; unread bytes
    jz .none
    cmp eax, r13d
    jbe .have
    mov eax, r13d
.have:
    mov r13d, eax                   ; bytes to copy
    mov ecx, r14d
    and ecx, SND_CAP_RING - 1
    mov ebx, SND_CAP_RING
    sub ebx, ecx                    ; bytes before the wrap
    cmp ebx, r13d
    jbe .first
    mov ebx, r13d
.first:
    lea rsi, [snd_cap_ring + rcx]
    mov rdi, r12
    mov ecx, ebx
    rep movsb
    mov ecx, r13d
    sub ecx, ebx
    jz .advance
    lea rsi, [snd_cap_ring]
    rep movsb
.advance:
    add r14d, r13d
    mov [snd_cap_rd], r14d          ; the producer may reuse the bytes
    mov eax, r13d
    jmp .out
.none:
    xor eax, eax
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Consumer: drop every unread byte (start of a capture session).
snd_capture_flush:
    mov eax, [snd_cap_wr]
    mov [snd_cap_rd], eax
    ret

snd_capture_stop:
    sub rsp, 8
    cmp byte [snd_cap_started], 0
    je .done
    mov edi, SND_R_PCM_STOP
    call snd_cap_simple
    mov edi, SND_R_PCM_RELEASE
    call snd_cap_simple
    mov byte [snd_cap_started], 0
    mov esi, SND_Q_RX
    mov edx, SND_CAP_PERIODS
    lea rcx, [snd_cap_busy]
    call snd_settle
.done:
    xor eax, eax
    add rsp, 8
    ret

; edi stream id -> eax 1 if S16/48000 output
snd_stream_probe:
    push rbx
    push r12
    mov r12d, edi
    mov rdi, snd_req
    xor eax, eax
    mov ecx, 8
    rep stosq
    mov dword [snd_req + 0], SND_R_PCM_INFO
    mov dword [snd_req + 4], r12d
    mov dword [snd_req + 8], 1
    mov dword [snd_req + 12], 32
    mov edi, 16
    mov esi, 48
    call snd_control
    test eax, eax
    jnz .no
    ; response is a code word followed immediately by packed items
    mov rax, [snd_resp + 12]
    bt rax, SND_FMT_S16
    jnc .no
    mov rax, [snd_resp + 20]
    bt rax, SND_RATE_48000
    jnc .no
    cmp byte [snd_resp + 28], 0       ; output direction
    jne .no
    mov eax, 1
    pop r12
    pop rbx
    ret
.no:
    xor eax, eax
    pop r12
    pop rbx
    ret

; edi request bytes, esi response bytes -> eax 0 if S_OK. One control
; request (snd_ctl) at a time on the single snd client context. A request
; that misses SND_TIMEOUT_NS or meets a malformed used ring resets the
; device before snd_req/snd_resp are reused.
snd_control:
    push rbx
    push r12
    push r13
    mov r12d, edi
    mov r13d, esi
    mov rdi, pci_snd_dev
    xor esi, esi
    mov edx, 2
    lea rcx, [snd_heads]
    call virtio_desc_alloc_n
    test eax, eax
    jz .fail
    mov eax, [snd_heads]
    mov [snd_ctl + VR_HEAD], eax
    mov dword [snd_ctl + VR_FLAGS], 0
    mov rdi, pci_snd_dev
    xor esi, esi
    mov edx, eax
    call virtio_desc_addr
    lea rcx, [snd_req]
    mov [rax + 0], rcx
    mov [rax + 8], r12d
    mov word [rax + 12], VIRTQ_DESC_F_NEXT
    mov ecx, [snd_heads + 4]
    mov [rax + 14], cx
    mov rdi, pci_snd_dev
    xor esi, esi
    mov edx, [snd_heads + 4]
    call virtio_desc_addr
    lea rcx, [snd_resp]
    mov [rax + 0], rcx
    mov [rax + 8], r13d
    mov word [rax + 12], VIRTQ_DESC_F_WRITE
    mov word [rax + 14], 0
    mov rdi, pci_snd_dev
    xor esi, esi
    lea rdx, [snd_ctl]
    call virtio_submit
    call time_now_ns
    mov rcx, SND_TIMEOUT_NS
    add rcx, rax
    mov rdi, pci_snd_dev
    xor esi, esi
    lea rdx, [snd_ctl]
    call virtio_await
    cmp eax, VIO_OK
    jne .transport
    cmp dword [snd_resp + 0], SND_S_OK
    jne .fail
    xor eax, eax
    jmp .out
.transport:
    cmp eax, VIO_ECANCELED
    je .fail
    call snd_device_reset
.fail:
    mov eax, -1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; Configure, prepare and start the selected output stream. No period is
; published; the owner fills and publishes them (snd_play_publish).
snd_play_open:
    push rbx
    mov eax, -1
    cmp byte [snd_is_ready], 0
    je .out
    mov eax, [snd_stream]
    mov [snd_tx_hdr + 0], eax
    mov rdi, snd_req
    xor eax, eax
    mov ecx, 8
    rep stosq
    mov dword [snd_req + 0], SND_R_PCM_SET_PARAMS
    mov eax, [snd_stream]
    mov [snd_req + 4], eax
    mov dword [snd_req + 8], SND_PERIODS * SND_PERIOD_BYTES ; buffer bytes
    mov dword [snd_req + 12], SND_PERIOD_BYTES
    mov dword [snd_req + 16], 0
    mov byte [snd_req + 20], 2         ; channels
    mov byte [snd_req + 21], SND_FMT_S16
    mov byte [snd_req + 22], SND_RATE_48000
    mov edi, 24
    mov esi, 4
    call snd_control
    test eax, eax
    jnz .fail
    mov edi, SND_R_PCM_PREPARE
    call snd_simple
    test eax, eax
    jnz .fail
    mov edi, SND_R_PCM_START
    call snd_simple
    test eax, eax
    jnz .fail
    xor eax, eax
    jmp .out
.fail:
    mov eax, -1
.out:
    pop rbx
    ret

; edi = request code
snd_simple:
    push rdi
    mov rdi, snd_req
    xor eax, eax
    mov ecx, 4
    rep stosq
    pop rax
    mov [snd_req + 0], eax
    mov eax, [snd_stream]
    mov [snd_req + 4], eax
    mov edi, 8
    mov esi, 4
    jmp snd_control

; Stop and release the output stream and take back every published period
; (their PCM was not necessarily played).
snd_play_close:
    sub rsp, 8
    mov edi, SND_R_PCM_STOP
    call snd_simple
    mov edi, SND_R_PCM_RELEASE
    call snd_simple
    mov esi, SND_Q_TX
    mov edx, SND_PERIODS
    lea rcx, [snd_tx_busy]
    call snd_settle
    add rsp, 8
    ret

; edi = period -> rax its S16 PCM span (SND_PERIOD_BYTES, 16-byte aligned).
snd_play_buffer:
    mov eax, edi
    imul eax, SND_PERIOD_BYTES
    lea rax, [snd_pcm + rax]
    ret

; edi = period: publish it on the transmit queue.
snd_play_publish:
    mov esi, edi
    mov edx, SND_Q_TX
    lea rcx, [snd_tx_busy]
    lea r8, [snd_pcm]
    mov r9d, SND_PERIOD_BYTES
    lea r10, [snd_tx_hdr]
    lea r11, [snd_status]
    jmp snd_post_period

; rdi = SND_TAKEN record -> eax completed playback period or -1; the record
; receives the period's status code and the device's reported latency.
snd_play_take:
    push rbx
    mov rbx, rdi
    mov esi, SND_Q_TX
    call snd_next_period
    test eax, eax
    js .out
    mov ecx, [snd_status + rax*SND_STATUS_BYTES]
    mov [rbx + SND_TAKEN_STATUS], ecx
    mov ecx, [snd_status + rax*SND_STATUS_BYTES + 4]
    mov [rbx + SND_TAKEN_LATENCY], ecx
.out:
    pop rbx
    ret

if defined BOOT_DIAGNOSTICS
; Fill period esi with a 440 Hz square wave.
snd_fill_tone:
    mov eax, esi
    imul eax, SND_PERIOD_BYTES
    lea rdi, [snd_pcm + rax]
    mov ecx, SND_PERIOD_BYTES / 2
    mov edx, [snd_phase]
.loop:
    mov eax, edx
    shr eax, 31
    test eax, eax
    jz .neg
    mov ax, 0x1F40
    jmp .store
.neg:
    mov ax, 0xE0C0
.store:
    mov [rdi], ax
    add rdi, 2
    add edx, 197379                   ; 2^32 * 440 / 48000
    dec ecx
    jnz .loop
    mov [snd_phase], edx
    ret

; rdi = nanoseconds: sleep that long on the owner WAIT (periods keep
; completing; nothing is taken here).
snd_sleep:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    call time_now_ns
    add rbx, rax
    call snd_can_park
    mov r12d, eax
.loop:
    mov edi, r12d
    call snd_wait_prepare
    call time_now_ns
    cmp rax, rbx
    jae .out
    mov edi, r12d
    mov rsi, rbx
    call snd_wait_park
    jmp .loop
.out:
    mov edi, r12d
    call snd_wait_done
    add rsp, 8
    pop r12
    pop rbx
    ret

; Playback: open, keep the three periods filled with the tone for 60 ms,
; close; at least SND_TEST_MIN_PERIODS must complete with VIRTIO_SND_S_OK.
; Capture: 100 ms into the ring.  Runs at boot, before audio_task owns the
; device.
SND_TEST_PLAY_NS     = 60000000
SND_TEST_MIN_PERIODS = 4
snd_self_test:
    push rbx
    push r12
    push r13
    push r14
    push r15
    cmp byte [snd_is_ready], 0
    je .skip
    call snd_play_open
    test eax, eax
    jnz .play_fail
    mov dword [snd_phase], 0
    xor ebx, ebx
.prime:
    mov esi, ebx
    call snd_fill_tone
    mov edi, ebx
    call snd_play_publish
    inc ebx
    cmp ebx, SND_PERIODS
    jb .prime
    xor r13d, r13d                   ; periods completed with S_OK
    call time_now_ns
    mov r12, SND_TEST_PLAY_NS
    add r12, rax
    call snd_can_park
    mov r15d, eax
.play:
    mov edi, r15d
    call snd_wait_prepare
.take:
    lea rdi, [snd_taken]
    call snd_play_take
    test eax, eax
    js .taken
    mov ebx, eax
    cmp dword [snd_taken + SND_TAKEN_STATUS], SND_S_OK
    jne .refill
    inc r13d
.refill:
    mov esi, ebx
    call snd_fill_tone
    mov edi, ebx
    call snd_play_publish
    jmp .take
.taken:
    call time_now_ns
    cmp rax, r12
    jae .played
    mov edi, r15d
    mov rsi, r12
    call snd_wait_park
    jmp .play
.played:
    mov edi, r15d
    call snd_wait_done
    call snd_play_close
    mov rsi, msg_snd_played
    call serial_print
    mov eax, r13d
    call serial_hex32
    mov al, 10
    call serial_putc
    cmp r13d, SND_TEST_MIN_PERIODS
    jb .play_fail
    cmp byte [snd_cap_ready], 0
    je .skip
    call snd_capture_open
    test eax, eax
    jnz .cap_fail
    call snd_capture_flush
    mov rdi, 100000000               ; 100 ms
    call snd_sleep
    call snd_capture_drain
    lea rdi, [snd_cap_test_buf]
    mov esi, 1024
    call snd_capture_read
    mov ebx, eax
    call snd_capture_stop
    mov rsi, msg_snd_captured
    call serial_print
    mov eax, ebx
    call serial_hex32
    mov al, 10
    call serial_putc
    xor eax, eax
    jmp .out
.play_fail:
    mov eax, 1
    jmp .out
.cap_fail:
    mov rsi, msg_snd_capfail
    call serial_print
    mov eax, 2
    jmp .out
.skip:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
end if

section '.rodata'
msg_snd_ready:  db "snd: output stream ", 0
msg_snd_absent: db "snd: unavailable", 10, 0
msg_snd_stream: db "snd stream ", 0
msg_snd_dir:    db " dir=", 0
msg_snd_fmt:    db " fmt=", 0
msg_snd_capture: db "snd: capture stream ", 0
msg_snd_reset:  db "snd: request failed; device reset", 10, 0
if defined BOOT_DIAGNOSTICS
msg_snd_played: db "snd: periods played ", 0
msg_snd_captured: db "snd: captured bytes ", 0
msg_snd_capfail: db "snd: capture setup failed", 10, 0
end if

section '.bss' writeable align 64
snd_is_ready:   rb 1
snd_stream:     rd 1
snd_streams:    rd 1
snd_resets:     rd 1                ; device resets (owner writes, any reads)
align 16
snd_req:        rb 128
snd_resp:       rb 128
snd_heads:      rd 2
snd_tx_hdr:     rd 1
align 16
snd_pcm:        rb SND_PERIODS * SND_PERIOD_BYTES
snd_status:     rb SND_PERIODS * SND_STATUS_BYTES
snd_cap_stream: rd 1
snd_cap_ready:  rb 1
snd_cap_started: rb 1
align 16
snd_cap_hdr:    rd 1
snd_cap_status: rb SND_CAP_PERIODS * SND_STATUS_BYTES
snd_cap_pcm:    rb SND_CAP_PERIODS * SND_CAP_PERIOD_BYTES
snd_cap_ring:   rb SND_CAP_RING
align 64
snd_cap_wr:     rd 1                ; capture ring bytes written (owner)
snd_cap_overruns: rd 1              ; periods dropped for want of room (owner)
align 64
snd_cap_rd:     rd 1                ; capture ring bytes read (client)
align 16
snd_ctl:        rb VR_SIZE
align 16
snd_owner_wait: rq 1                ; owner task's WAIT (snd_init)
snd_tx_busy:    rd 1                ; byte per playback period: slot published
snd_cap_busy:   rd 1                ; byte per capture period: slot published
if defined BOOT_DIAGNOSTICS
snd_phase:      rd 1
snd_taken:      rb SND_TAKEN_SIZE
snd_cap_test_buf: rb 1024
end if
