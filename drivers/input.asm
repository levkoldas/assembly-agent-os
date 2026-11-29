; input.asm - virtio keyboard, absolute tablet and multitouch intake.
;
; The wire event is an 8-byte {u16 type, u16 code, u32 value} record.  Reports
; are coalesced by the device; this module keeps physical key state separate
; from the text/layout pipeline and exposes a bounded character ring plus a
; pointer snapshot.  Multitouch frames and gestures run through the pure
; lib/input/mt_contact state machine with a fixed contact array, so event
; handling never allocates.  Each eventq is a ring-owner queue
; (drivers/virtio.inc): slot i is descriptor i naming the 8-byte event i of
; the device's event page, fixed at setup.  Every eventq's owner WAIT, and the
; COM1 receive ring's (platform/console.asm serial_rx_bind), is the one
; input_init receives: the input owner task's.  input_poll, on that task,
; takes used (slot, length) pairs, handles each event in place, republishes
; the slots in one batch and moves received serial bytes into the character
; ring.
;
; Ownership: init and drain are serialised by input_lock; mt_state is owned by
; the drain path.  Readers use the snapshot accessors and accept that a field
; pair may straddle a commit.  The character ring is single-producer
; (key_push, under input_lock on the owner task) single-consumer
; (input_get_char, the UI task): each side writes only its own index and x86
; store order publishes an entry before the tail that covers it.  Wire values
; are signed where the protocol says so (tracking id, absolute position).

format ELF64
use64

include 'defs.inc'
include 'platform/spinlock.inc'
include 'drivers/virtio.inc'
include 'lib/input/mt_contact.inc'
include 'lib/input/pointer_map.inc'

extrn pci_in_dev
extrn pci_in_count
extrn pci_found_kbd
extrn pci_found_ptr
extrn pci_found_mt
extrn pci_found_mouse
extrn virtio_init
extrn virtio_setup_queue
extrn virtio_finish
extrn virtio_desc_addr
extrn virtio_ring_owner
extrn virtio_ring_take
extrn virtio_ring_republish
extrn pmm_alloc_contig
extrn serial_print
extrn serial_putc
extrn serial_hex32
extrn serial_rx_bind
extrn serial_rx_take
extrn wait_complete
extrn time_now_ns
extrn mt_contact_config
extrn mt_contact_reset
extrn mt_contact_event
extrn mt_contact_sync
extrn mt_contact_lost
extrn mt_contact_count
extrn mt_contact_event_copy

public input_init
public input_poll
public input_has_char
public input_get_char
public input_key_held
public input_modifiers
public input_pointer_snapshot
public input_pointer_ready
public input_pointer_peek
public input_quiesce
public input_resume
public input_reset
public input_mt_ready
public input_mt_snapshot
public input_gesture_snapshot

EV_SYN     = 0
EV_KEY     = 1
EV_REL     = 2
EV_ABS     = 3
EV_MSC     = 4
SYN_REPORT  = 0
SYN_DROPPED = 3
ABS_X      = 0
ABS_Y      = 1
REL_X      = 0
REL_Y      = 1
REL_WHEEL  = 8
BTN_LEFT   = 0x110
BTN_RIGHT  = 0x111
BTN_MIDDLE = 0x112
KEY_LSHIFT = 42
KEY_RSHIFT = 54
KEY_LCTRL  = 29
KEY_RCTRL  = 97
KEY_LALT   = 56
KEY_RALT   = 100
KEY_LMETA  = 125
KEY_RMETA  = 126
; Held-key tests use a byte displacement: BT with an immediate bit offset
; on memory takes the offset modulo the operand width (Intel SDM BT).
KEY_CAPS   = 58
KEY_ENTER  = 28
KEY_BS     = 14
KEY_TAB    = 15
KEY_ESC    = 1
KEY_F1     = 59
KEY_UP     = 103
KEY_DOWN   = 108
KEY_LEFT   = 105
KEY_RIGHT  = 106
KEY_HOME   = 102
KEY_END    = 107
KEY_DEL    = 111
KEY_PGUP   = 104
KEY_PGDN   = 109

KEY_RING   = 256

ID_DEVCFG  = 0x12
ID_ABSINFO = 0x12
ID_EVBITS  = 0x11

CFG_EV_KEY = 1
CFG_EV_REL = 2
CFG_EV_ABS = 3

IN_NONE     = 0
IN_KEYBOARD = 1
IN_TABLET   = 2
IN_TOUCH    = 3
IN_MOUSE    = 4
; per-device record
IN_DEV     = 0
IN_EVENTS  = 8                      ; event page (IN_PAGE_*)
IN_COUNT   = 16                     ; dword queue size = event slots
IN_PEND_HEAD  = 20                  ; dword next taken pair to handle
IN_PEND_COUNT = 24                  ; dword taken pairs in IN_PAGE_PEND
IN_MINX    = 32
IN_MAXX    = 36
IN_MINY    = 40
IN_MAXY    = 44
IN_REC_SZ  = 64
KBD_MAX       = 4
IN_EVENTS_MAX = 64
; Event page (one 4 KiB page per device): IN_EVENTS_MAX device-written
; 8-byte events {u16 type, u16 code, u32 value}, slot i at i * 8, then the
; used pairs taken but not yet handled (a button edge stops a pass early).
IN_PAGE_PEND  = IN_EVENTS_MAX * 8
if IN_PAGE_PEND + IN_EVENTS_MAX * VU_SIZE > 4096
    err "input event page overflow"
end if
KBD_HELD_SZ   = 32                 ; 256 held-key bits per keyboard

section '.text' executable
; rdi = owner WAIT: completed by every eventq interrupt and every COM1
; receive interrupt.
input_init:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [input_owner_wait], rdi

    ticket_lock input_lock

    mov qword [key_head], 0
    mov qword [key_tail], 0
    mov qword [ptr_x], 0
    mov qword [ptr_y], 0
    mov dword [ptr_buttons], 0
    mov dword [ptr_wheel], 0
    mov dword [ptr_kind], 0
    mov dword [ptr_dx], 0
    mov dword [ptr_dy], 0
    mov byte [ptr_ready], 0
    mov dword [kbd_count], 0
    lea rdi, [kbd_rec]
    xor eax, eax
    mov ecx, KBD_MAX*IN_REC_SZ/8
    rep stosq
    mov byte [pci_found_ptr], 0
    mov byte [pci_found_mouse], 0
    mov byte [pci_found_mt], 0
    mov dword [mt_last_count], 0
    mov dword [mt_last_ovf], 0
    mov dword [mt_last_drop], 0

    xor ebx, ebx
.candidate:
    cmp ebx, [pci_in_count]
    jae .candidates_done
    mov eax, ebx
    imul eax, PCI_SIZE
    lea r12, [pci_in_dev + rax]
    mov rdi, r12
    call input_classify
    cmp eax, IN_KEYBOARD
    je .kbd
    cmp eax, IN_TABLET
    je .tablet
    cmp eax, IN_MOUSE
    je .mouse
    cmp eax, IN_TOUCH
    je .touch
    mov rsi, msg_unsupported
    call serial_print
    jmp .next
.kbd:
    mov eax, [kbd_count]
    cmp eax, KBD_MAX
    jae .next
    mov rdi, r12
    imul rax, IN_REC_SZ
    lea rsi, [kbd_rec + rax]
    call input_setup
    test eax, eax
    jz .kbd_fail
    inc dword [kbd_count]
    mov byte [pci_found_kbd], 1
    mov rsi, msg_kbd_ok
    call serial_print
    jmp .next
.kbd_fail:
    mov rsi, msg_kbd_fail
    call serial_print
    jmp .next
.tablet:
    cmp byte [pci_found_ptr], 0
    jne .next
    mov rdi, r12
    lea rsi, [ptr_rec]
    call input_setup
    test eax, eax
    jz .tablet_fail
    lea rdi, [ptr_rec]
    call tablet_read_abs
    mov eax, [ptr_rec + IN_MINX]
    add eax, [ptr_rec + IN_MAXX]
    sar eax, 1
    mov [ptr_x], rax
    mov eax, [ptr_rec + IN_MINY]
    add eax, [ptr_rec + IN_MAXY]
    sar eax, 1
    mov [ptr_y], rax
    mov byte [pci_found_ptr], 1
    mov byte [ptr_ready], 1
    mov dword [ptr_kind], POINTER_KIND_TABLET
    mov rsi, msg_ptr_ok
    call serial_print
    jmp .next
.tablet_fail:
    mov rsi, msg_ptr_fail
    call serial_print
    jmp .next
.mouse:
    cmp byte [pci_found_mouse], 0
    jne .next
    mov rdi, r12
    lea rsi, [mouse_rec]
    call input_setup
    test eax, eax
    jz .mouse_fail
    mov dword [ptr_kind], POINTER_KIND_MOUSE
    mov byte [pci_found_mouse], 1
    mov byte [ptr_ready], 1
    mov rsi, msg_mouse_ok
    call serial_print
    jmp .next
.mouse_fail:
    mov rsi, msg_mouse_fail
    call serial_print
    jmp .next
.touch:
    cmp byte [pci_found_mt], 0
    jne .next
    mov rdi, r12
    lea rsi, [mt_rec]
    call input_setup
    test eax, eax
    jz .touch_fail
    lea rdi, [mt_rec]
    call mt_read_caps
    test eax, eax
    jz .touch_fail
    mov byte [pci_found_mt], 1
    mov rsi, msg_mt_ok
    call serial_print
    lea rdi, [mt_state]
    call mt_trace_ready
    jmp .next
.touch_fail:
    mov rsi, msg_mt_fail
    call serial_print
.next:
    inc ebx
    jmp .candidate
.candidates_done:
    ticket_unlock input_lock
    mov rdi, [input_owner_wait]
    call serial_rx_bind
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = PCI record -> eax = IN_* from advertised capability bitmaps.  Names
; and PCI class codes are not used: keyboards, tablets, multitouch devices
; and relative mice share overlapping class/ID values.
input_classify:
    push rbx
    push r12
    sub rsp, 8
    mov r12, rdi
    mov rdi, [r12 + PCI_DEVCFG]
    test rdi, rdi
    jz .none
    mov esi, ID_EVBITS
    mov edx, CFG_EV_ABS
    lea rcx, [ev_bits]
    mov r8d, 32
    call input_cfg_read
    test eax, eax
    jz .check_key
    cmp eax, 6
    jb .abs_tablet
    test byte [ev_bits + 5], 1 shl 7     ; ABS_MT_SLOT = 0x2f
    jnz .touch
.abs_tablet:
    test byte [ev_bits + 0], 3           ; ABS_X | ABS_Y
    jnz .tablet
.check_key:
    mov rdi, [r12 + PCI_DEVCFG]
    mov esi, ID_EVBITS
    mov edx, CFG_EV_REL
    lea rcx, [ev_bits]
    mov r8d, 32
    call input_cfg_read
    test eax, eax
    jz .key_bits
    mov ecx, eax
    xor edx, edx
.rel_scan:
    cmp edx, ecx
    jae .key_bits
    cmp byte [ev_bits + rdx], 0
    je .rel_next
    test byte [ev_bits + 0], 3           ; REL_X | REL_Y
    jnz .mouse
    jmp .none                            ; wheel-only or unknown relative device
.rel_next:
    inc edx
    jmp .rel_scan
.key_bits:
    mov rdi, [r12 + PCI_DEVCFG]
    mov esi, ID_EVBITS
    mov edx, CFG_EV_KEY
    lea rcx, [ev_bits]
    mov r8d, 32
    call input_cfg_read
    test eax, eax
    jz .none
    mov ecx, eax
    xor edx, edx
.key_scan:
    cmp edx, ecx
    jae .none
    cmp byte [ev_bits + rdx], 0
    jne .keyboard
    inc edx
    jmp .key_scan
.keyboard:
    mov eax, IN_KEYBOARD
    jmp .out
.touch:
    mov eax, IN_TOUCH
    jmp .out
.tablet:
    mov eax, IN_TABLET
    jmp .out
.mouse:
    mov eax, IN_MOUSE
    jmp .out
.none:
    xor eax, eax
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = input record.  Reads slot/tracking/axis ranges and configures the
; contact machine.  Advertised slot ranges beyond MT_SLOTS are clamped; events
; for higher slots are then rejected as overflow.
mt_read_caps:
    push rbx
    push r12
    sub rsp, 8
    mov r12, rdi
    mov rdi, [r12 + IN_DEV]
    mov rdi, [rdi + PCI_DEVCFG]
    test rdi, rdi
    jz .caps_fail
    mov esi, ID_ABSINFO
    mov edx, MT_ABS_MT_SLOT
    lea rcx, [abs_info]
    mov r8d, 20
    call input_cfg_read
    cmp eax, 12
    jb .caps_fail
    mov eax, [abs_info + 0]
    test eax, eax
    js .caps_fail
    mov [mt_cfg + 0], eax
    mov eax, [abs_info + 4]
    cmp eax, [mt_cfg + 0]
    jl .caps_fail
    mov ecx, eax
    sub ecx, [mt_cfg + 0]
    inc ecx
    cmp ecx, MT_SLOTS
    jbe .slots_ok
    mov eax, [mt_cfg + 0]
    add eax, MT_SLOTS - 1
    mov [mt_cfg + 4], eax
    mov rsi, msg_mt_clamped
    call serial_print
    jmp .slots_done
.slots_ok:
    mov [mt_cfg + 4], eax
.slots_done:
    mov rdi, [r12 + IN_DEV]
    mov rdi, [rdi + PCI_DEVCFG]
    mov esi, ID_ABSINFO
    mov edx, MT_ABS_MT_TRACKING_ID
    lea rcx, [abs_info]
    mov r8d, 20
    call input_cfg_read
    cmp eax, 12
    jb .tid_default
    mov eax, [abs_info + 0]
    mov [mt_cfg + 24], eax
    mov eax, [abs_info + 4]
    mov [mt_cfg + 28], eax
    jmp .pos_x
.tid_default:
    mov dword [mt_cfg + 24], 0
    mov dword [mt_cfg + 28], 0x7FFFFFFF
.pos_x:
    mov rdi, [r12 + IN_DEV]
    mov rdi, [rdi + PCI_DEVCFG]
    mov esi, ID_ABSINFO
    mov edx, MT_ABS_MT_POSITION_X
    lea rcx, [abs_info]
    mov r8d, 20
    call input_cfg_read
    cmp eax, 12
    jb .pos_x_default
    mov eax, [abs_info + 0]
    mov [mt_cfg + 8], eax
    mov eax, [abs_info + 4]
    mov [mt_cfg + 12], eax
    jmp .pos_y
.pos_x_default:
    mov dword [mt_cfg + 8], 0
    mov dword [mt_cfg + 12], 0x7FFF
.pos_y:
    mov rdi, [r12 + IN_DEV]
    mov rdi, [rdi + PCI_DEVCFG]
    mov esi, ID_ABSINFO
    mov edx, MT_ABS_MT_POSITION_Y
    lea rcx, [abs_info]
    mov r8d, 20
    call input_cfg_read
    cmp eax, 12
    jb .pos_y_default
    mov eax, [abs_info + 0]
    mov [mt_cfg + 16], eax
    mov eax, [abs_info + 4]
    mov [mt_cfg + 20], eax
    jmp .apply
.pos_y_default:
    mov dword [mt_cfg + 16], 0
    mov dword [mt_cfg + 20], 0x7FFF
.apply:
    lea rdi, [mt_state]
    lea rsi, [mt_cfg]
    call mt_contact_config
    test eax, eax
    jz .caps_fail
    lea rdi, [mt_state]
    call mt_contact_reset
    mov eax, 1
    add rsp, 8
    pop r12
    pop rbx
    ret
.caps_fail:
    xor eax, eax
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = PCI record, rsi = input record -> eax 1/0
input_setup:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov [r13 + IN_DEV], r12

    mov rdi, r12
    xor esi, esi
    call virtio_init
    mov rdi, r12
    xor esi, esi
    xor r8d, r8d                    ; interrupts on the BSP
    call virtio_setup_queue
    ; The input owner task owns the queue and parks on its WAIT.
    lea rdi, [r12 + PCI_QUEUES]
    mov rsi, [input_owner_wait]
    call virtio_ring_owner
    mov rdi, r12
    call virtio_finish

    mov r15d, [r12 + PCI_QUEUES + VQ_SIZE]
    cmp r15d, IN_EVENTS_MAX
    ja .fail
    mov [r13 + IN_COUNT], r15d
    mov dword [r13 + IN_PEND_HEAD], 0
    mov dword [r13 + IN_PEND_COUNT], 0
    mov edi, 1
    call pmm_alloc_contig
    test rax, rax
    jz .fail
    mov [r13 + IN_EVENTS], rax

    ; slot i: descriptor i -> device-writable event i; publish all slots
    mov r14, rax
    xor ebx, ebx
.fill:
    cmp ebx, r15d
    jae .publish
    mov rdi, r12
    xor esi, esi
    mov edx, ebx
    call virtio_desc_addr
    lea rdx, [r14 + rbx*8]
    mov [rax + 0], rdx
    mov dword [rax + 8], 8
    mov word [rax + 12], VIRTQ_DESC_F_WRITE
    mov word [rax + 14], 0
    mov [r14 + IN_PAGE_PEND + rbx*VU_SIZE + VU_ID], ebx
    inc ebx
    jmp .fill
.publish:
    lea rdi, [r12 + PCI_QUEUES]
    lea rsi, [r14 + IN_PAGE_PEND]
    mov edx, r15d
    call virtio_ring_republish
    mov eax, 1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.fail:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------- polling -----
; -> EAX bit 0: an ordered button transition stopped the pass (the UI must
; consume it before the next input_poll); bit 1: events or serial bytes
; were handled (new app-visible input).
input_poll:
    xor edi, edi
input_poll_mode:
    cmp byte [input_gated], 0
    jz .run
    xor eax, eax
    ret
.run:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r13d, edi
    ticket_lock input_lock
    mov byte [input_activity], 0

    cmp byte [pci_found_kbd], 0
    je .ptr
    xor r14d, r14d
.kbd_poll:
    cmp r14d, [kbd_count]
    jae .ptr
    mov r15d, r14d
    imul r15, IN_REC_SZ
    lea rdi, [kbd_rec + r15]
    mov esi, r13d
    call input_drain
    inc r14d
    jmp .kbd_poll
.ptr:
    xor r15d, r15d
    cmp byte [pci_found_ptr], 0
    je .mouse
    lea rdi, [ptr_rec]
    mov esi, r13d
    call input_drain
    mov r15d, eax
    test eax, eax
    jnz .mt
.mouse:
    cmp byte [pci_found_mouse], 0
    je .mt
    lea rdi, [mouse_rec]
    mov esi, r13d
    call input_drain
    mov r15d, eax
.mt:
    cmp byte [pci_found_mt], 0
    je .serial
    lea rdi, [mt_rec]
    mov esi, r13d
    call input_drain
.serial:
    ; Take a byte only when the character ring has room: a full ring leaves
    ; it with the UART flow control (platform/console.asm).
    mov eax, [key_tail]
    inc eax
    and eax, KEY_RING - 1
    cmp eax, [key_head]
    je .serial_blocked
    call serial_rx_take
    test eax, eax
    js .done
    mov byte [input_activity], 1
    mov edi, eax
    call key_push
    jmp .serial
.serial_blocked:
    mov byte [key_ring_blocked], 1  ; input_get_char wakes this task
.done:
    ticket_unlock input_lock
    movzx eax, byte [input_activity]
    add eax, eax
    or eax, r15d
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Drain the virtqueues, then stop consuming input for the suspended interval.
input_quiesce:
    mov edi, 1
    call input_poll_mode
    mov byte [input_gated], 1
    xor eax, eax
    ret

; Drop stale modifier/button/contact state that would otherwise appear held
; after a resume, then re-open the intake path.
input_resume:
    push rbx
    call input_reset
    mov byte [input_gated], 0
    pop rbx
    xor eax, eax
    ret

; RDI input record, ESI nonzero to drain without yielding (quiesce).
; Handles taken event slots in device order, republishing each handled batch
; with one call. At a pointer button edge (non-quiesce) the pass stops; the
; remaining taken pairs stay in IN_PAGE_PEND until UI/app consume this edge.
; A malformed used ring disables the device (its slots stay published into
; the never-freed event page, so late DMA lands harmlessly).
input_drain:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    mov r15, [r12 + IN_DEV]
    test r15, r15
    jz .out
    add r15, PCI_QUEUES             ; queue 0 record
    mov rbx, [r12 + IN_EVENTS]
.batch:
    mov r14d, [r12 + IN_PEND_HEAD]  ; first handled pair not yet republished
.next:
    mov eax, [r12 + IN_PEND_HEAD]
    cmp eax, [r12 + IN_PEND_COUNT]
    jae .refill
    lea ecx, [eax + 1]
    mov [r12 + IN_PEND_HEAD], ecx
    cmp dword [rbx + IN_PAGE_PEND + rax*VU_SIZE + VU_LEN], 8
    jb .next
    mov esi, [rbx + IN_PAGE_PEND + rax*VU_SIZE + VU_ID]
    lea rsi, [rbx + rsi*8]
    mov rdi, r12
    mov byte [input_activity], 1
    call input_event
    test eax, eax
    jz .next
    test r13d, r13d
    jnz .next
    ; Leave later events taken but unhandled until UI/app consume this edge.
    mov r13d, -1
    mov edx, [r12 + IN_PEND_HEAD]
    sub edx, r14d
    call .republish
    jmp .out
.refill:
    mov edx, eax
    sub edx, r14d
    call .republish
    mov rdi, r15
    lea rsi, [rbx + IN_PAGE_PEND]
    mov edx, [r12 + IN_COUNT]
    call virtio_ring_take
    test eax, eax
    js .malformed
    mov dword [r12 + IN_PEND_HEAD], 0
    mov [r12 + IN_PEND_COUNT], eax
    jnz .batch
    jmp .out
.malformed:
    mov dword [r12 + IN_PEND_COUNT], 0
    mov qword [r12 + IN_DEV], 0
    mov rsi, msg_malformed
    call serial_print
.out:
    xor eax, eax
    test r13d, r13d
    sets al
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; edx = handled pairs from r14d: give their slots back to the device.
.republish:
    mov rdi, r15
    lea rsi, [rbx + IN_PAGE_PEND + r14*VU_SIZE]
    jmp virtio_ring_republish

; RDI input record, RSI 8-byte event -> EAX 1 on a pointer button transition.
input_event:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    movzx eax, word [r13 + 0]        ; type
    movzx ebx, word [r13 + 2]        ; code
    mov ecx, [r13 + 4]               ; value
    lea rdx, [mt_rec]
    cmp r12, rdx
    je .mt
    cmp eax, EV_SYN
    je .done
    ; keyboard device: EV_KEY stream; identify the per-device record index
    push rax
    lea rdx, [kbd_rec]
    mov rax, r12
    sub rax, rdx
    cmp rax, KBD_MAX*IN_REC_SZ
    jae .not_kbd_pop
    push rcx
    xor edx, edx
    mov ecx, IN_REC_SZ
    div ecx
    mov r8d, eax
    pop rcx
    pop rax
    jmp .kbd
.not_kbd_pop:
    pop rax
    jmp .not_kbd
.not_kbd:
    ; tablet
    cmp eax, EV_ABS
    je .abs
    cmp eax, EV_REL
    je .rel
    cmp eax, EV_KEY
    je .btn
    jmp .done
.mt:
    cmp eax, EV_SYN
    je .mt_syn
    cmp eax, EV_ABS
    je .mt_abs
    cmp eax, EV_KEY
    jne .done
.mt_abs:
    lea rdi, [mt_state]
    movzx esi, word [r13 + 0]
    mov edx, ebx
    mov ecx, [r13 + 4]
    call mt_contact_event
    cmp eax, MT_EVENT_OVERFLOW
    jne .done
    lea rdi, [mt_state]
    call mt_trace_overflow
    jmp .done
.mt_syn:
    cmp ebx, SYN_REPORT
    je .mt_report
    cmp ebx, SYN_DROPPED
    je .mt_drop
    jmp .done
.mt_report:
    call time_now_ns
    mov rsi, rax
    lea rdi, [mt_state]
    call mt_contact_sync
    mov edi, eax
    call mt_trace_frame
    jmp .done
.mt_drop:
    call time_now_ns
    mov rsi, rax
    lea rdi, [mt_state]
    call mt_contact_lost
    mov edi, eax
    call mt_trace_frame
    lea rdi, [mt_state]
    call mt_trace_drop
    jmp .done
.kbd:
    cmp eax, EV_KEY
    jne .done
    call keyboard_event
    jmp .done
.abs:
    cmp ebx, ABS_X
    je .absx
    cmp ebx, ABS_Y
    je .absy
    jmp .done
.absx:
    mov eax, [ptr_rec + IN_MINX]
    cmp ecx, eax
    jge .absx_hi
    mov ecx, eax
.absx_hi:
    mov eax, [ptr_rec + IN_MAXX]
    cmp ecx, eax
    jle .absx_store
    mov ecx, eax
.absx_store:
    mov [ptr_x], ecx
    jmp .done
.absy:
    mov eax, [ptr_rec + IN_MINY]
    cmp ecx, eax
    jge .absy_hi
    mov ecx, eax
.absy_hi:
    mov eax, [ptr_rec + IN_MAXY]
    cmp ecx, eax
    jle .absy_store
    mov ecx, eax
.absy_store:
    mov [ptr_y], ecx
    jmp .done
.rel:
    cmp ebx, REL_WHEEL
    je .wheel
    cmp ebx, REL_X
    je .relx
    cmp ebx, REL_Y
    je .rely
    jmp .done
.wheel:
    add [ptr_wheel], ecx
    jmp .done
.relx:
    add [ptr_dx], ecx
    jno .done
    mov dword [ptr_dx], 0x7fffffff
    test ecx, ecx
    jns .done
    mov dword [ptr_dx], 0x80000000
    jmp .done
.rely:
    add [ptr_dy], ecx
    jno .done
    mov dword [ptr_dy], 0x7fffffff
    test ecx, ecx
    jns .done
    mov dword [ptr_dy], 0x80000000
    jmp .done
.btn:
    cmp ebx, BTN_LEFT
    je .left
    cmp ebx, BTN_RIGHT
    je .right
    cmp ebx, BTN_MIDDLE
    je .middle
    jmp .done
.left:
    mov r8d, 1
    jmp .setbtn
.right:
    mov r8d, 2
    jmp .setbtn
.middle:
    mov r8d, 4
.setbtn:
    test ecx, ecx
    jz .clear
    test [ptr_buttons], r8d
    jnz .done
    or [ptr_buttons], r8d
    jmp .edge
.clear:
    test [ptr_buttons], r8d
    jz .done
    not r8d
    and [ptr_buttons], r8d
.edge:
    mov eax, 1
    jmp .out
.done:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; eax type is EV_KEY, ebx code, ecx value (already known)
keyboard_event:
    push rbx
    push r12
    push r13
    mov r12d, ebx
    mov r13d, ecx
    mov eax, r8d
    imul eax, KBD_HELD_SZ
    lea r10, [kbd_held + rax]
    cmp r12d, 255
    ja .done
    test r13d, r13d
    jz .release
    ; press or repeat
    cmp r13d, 2
    ja .done
    cmp r13d, 1
    jne .emit
    bts qword [r10], r12
.emit:
    cmp r12d, KEY_LSHIFT
    je .done
    cmp r12d, KEY_RSHIFT
    je .done
    cmp r12d, KEY_LCTRL
    je .done
    cmp r12d, KEY_RCTRL
    je .done
    cmp r12d, KEY_LALT
    je .done
    cmp r12d, KEY_RALT
    je .done
    cmp r12d, KEY_LMETA
    je .done
    cmp r12d, KEY_RMETA
    je .done
    cmp r12d, KEY_CAPS
    je .caps
    mov edi, r12d
    call key_to_char
    test al, al
    jz .special
    test r13d, r13d
    jz .done
    movzx ebx, al
    call input_modifiers
    mov edi, ebx
    test eax, 2
    jz .super
    or edi, INPUT_KEY_CTRL
.super:
    test eax, 16
    jz .char_ready
    or edi, INPUT_KEY_SUPER
.char_ready:
    call key_push
    jmp .done
.special:
    cmp r12d, KEY_ENTER
    je .ret
    cmp r12d, KEY_BS
    je .bs
    cmp r12d, KEY_TAB
    je .tab
    cmp r12d, KEY_ESC
    je .esc
    cmp r12d, KEY_UP
    je .up
    cmp r12d, KEY_DOWN
    je .down
    cmp r12d, KEY_LEFT
    je .left
    cmp r12d, KEY_RIGHT
    je .right
    cmp r12d, KEY_HOME
    je .home
    cmp r12d, KEY_END
    je .end
    cmp r12d, KEY_DEL
    je .del
    cmp r12d, KEY_PGUP
    je .pgup
    cmp r12d, KEY_PGDN
    je .pgdn
    jmp .done
.caps:
    xor byte [kbd_caps], 1
    jmp .done
.ret:    mov edi, 13
         jmp .push
.bs:     mov edi, 8
         jmp .push
.tab:    mov edi, 9
         jmp .push
.esc:    mov edi, 27
         jmp .push
.up:     mov edi, 0x101
    jmp .movement
.down:   mov edi, 0x102
    jmp .movement
.left:   mov edi, 0x103
    jmp .movement
.right:  mov edi, 0x104
    jmp .movement
.home:   mov edi, 0x105
    jmp .movement
.end:    mov edi, 0x106
    jmp .movement
.del:    mov edi, 0x107
         jmp .push
.pgup:   mov edi, INPUT_KEY_PAGE_UP
         jmp .push
.pgdn:   mov edi, INPUT_KEY_PAGE_DOWN
    jmp .push
.movement:
    ; navigation keys carry Ctrl as they carry Shift (Ctrl+Home, Ctrl+End)
    push rdi
    call input_modifiers
    pop rdi
    test eax, 2
    jz .movement_shift
    or edi, INPUT_KEY_CTRL
.movement_shift:
    cmp dword [kbd_shift], 0
    jz .push
    or edi, INPUT_KEY_SHIFT
.push:
    call key_push
    jmp .done
.release:
    btr qword [r10], r12
.done:
    pop r13
    pop r12
    pop rbx
    ret

; eax = 1 when any keyboard holds either shift key.
kbd_shift_held:
    xor ecx, ecx
    xor edx, edx
.loop:
    cmp edx, [kbd_count]
    jae .done
    mov eax, edx
    imul eax, KBD_HELD_SZ
    lea r8, [kbd_held + rax]
    bt dword [r8 + (KEY_LSHIFT shr 3)], KEY_LSHIFT and 7
    jc .yes
    bt dword [r8 + (KEY_RSHIFT shr 3)], KEY_RSHIFT and 7
    jc .yes
    inc edx
    jmp .loop
.yes:
    mov ecx, 1
.done:
    mov eax, ecx
    ret

; edi keycode -> al ASCII (shifted when shift is held, caps for letters)
key_to_char:
    ; derive shift from all physical keyboards
    call kbd_shift_held
    mov ecx, eax
    mov [kbd_shift], ecx
    mov eax, edi
    cmp eax, keymap_len
    jae .none
    movzx eax, byte [keymap + rax]
    test al, al
    jz .none
    ; letters: apply shift xor caps
    cmp al, 'a'
    jb .upper
    cmp al, 'z'
    ja .upper
    mov ecx, [kbd_shift]
    movzx edx, byte [kbd_caps]
    xor ecx, edx
    test ecx, ecx
    jz .ret
    sub al, 32
    ret
.upper:
    cmp al, 'A'
    jb .shifted
    cmp al, 'Z'
    ja .shifted
    mov ecx, [kbd_shift]
    test ecx, ecx
    jnz .ret
    add al, 32
.ret:
    ret
.shifted:
    ; symbols with a shifted twin
    mov ecx, [kbd_shift]
    test ecx, ecx
    jz .ret2
    cmp al, '1'
    jb .ret2
    cmp al, '0'
    jbe .digits
    cmp al, '-'
    je .underscore
    cmp al, '='
    je .plus
    cmp al, '['
    je .brace_l
    cmp al, ']'
    je .brace_r
    cmp al, ';'
    je .colon
    cmp al, 39
    je .quote
    cmp al, ','
    je .lt
    cmp al, '.'
    je .gt
    cmp al, '/'
    je .q
    cmp al, 92
    je .pipe
.ret2:
    ret
.digits:
    sub al, '1'
    movzx eax, byte [shift_digits + rax]
    ret
.underscore: mov al, '_'
    ret
.plus: mov al, '+'
    ret
.brace_l: mov al, '{'
    ret
.brace_r: mov al, '}'
    ret
.colon: mov al, ':'
    ret
.quote: mov al, '"'
    ret
.lt: mov al, '<'
    ret
.gt: mov al, '>'
    ret
.q: mov al, '?'
    ret
.pipe: mov al, '|'
    ret
.none:
    xor al, al
    ret

; edi = byte (0..255), or extended code 0x101..0x109
key_push:
    push rax
    push rbx
    push rcx
    mov eax, [key_tail]
    mov ecx, [key_head]
    mov ebx, eax
    inc ebx
    and ebx, KEY_RING - 1
    cmp ebx, ecx
    je .full
    mov [key_ring + rax*4], edi
    mov [key_tail], ebx
.full:
    pop rcx
    pop rbx
    pop rax
    ret

input_has_char:
    mov eax, [key_tail]
    sub eax, [key_head]
    and eax, KEY_RING - 1
    ret

; -> eax next key, or -1 when the ring is empty. The consumer index is
; stored once, after the entry is read. Freeing an entry the serial intake
; was waiting for wakes the input owner task.
input_get_char:
    mov ecx, [key_head]
    cmp ecx, [key_tail]
    je .empty
    mov eax, [key_ring + rcx*4]
    inc ecx
    and ecx, KEY_RING - 1
    mov [key_head], ecx
    cmp byte [key_ring_blocked], 0
    jne .unblock
    ret
.unblock:
    mov byte [key_ring_blocked], 0
    push rax
    mov rdi, [input_owner_wait]
    xor esi, esi
    call wait_complete
    pop rax
    ret
.empty:
    mov eax, -1
    ret

input_key_held:
    mov r9d, edi
    cmp r9d, 255
    ja .no
    xor r8d, r8d
.loop:
    cmp r8d, [kbd_count]
    jae .no
    mov eax, r8d
    imul eax, KBD_HELD_SZ
    lea r10, [kbd_held + rax]
    bt qword [r10], r9
    jc .yes
    inc r8d
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

input_modifiers:
    xor r9d, r9d
    xor r8d, r8d
.loop:
    cmp r8d, [kbd_count]
    jae .caps
    mov eax, r8d
    imul eax, KBD_HELD_SZ
    lea r10, [kbd_held + rax]
    bt dword [r10 + (KEY_LSHIFT shr 3)], KEY_LSHIFT and 7
    jnc .rshift
    or r9d, 1
.rshift:
    bt dword [r10 + (KEY_RSHIFT shr 3)], KEY_RSHIFT and 7
    jnc .ctrl
    or r9d, 1
.ctrl:
    bt dword [r10 + (KEY_LCTRL shr 3)], KEY_LCTRL and 7
    jnc .rctrl
    or r9d, 2
.rctrl:
    bt dword [r10 + (KEY_RCTRL shr 3)], KEY_RCTRL and 7
    jnc .alt
    or r9d, 2
.alt:
    bt dword [r10 + (KEY_LALT shr 3)], KEY_LALT and 7
    jnc .ralt
    or r9d, 4
.ralt:
    bt dword [r10 + (KEY_RALT shr 3)], KEY_RALT and 7
    jnc .meta
    or r9d, 4
.meta:
    bt dword [r10 + (KEY_LMETA shr 3)], KEY_LMETA and 7
    jnc .rmeta
    or r9d, 16
.rmeta:
    bt dword [r10 + (KEY_RMETA shr 3)], KEY_RMETA and 7
    jnc .next_kbd
    or r9d, 16
.next_kbd:
    inc r8d
    jmp .loop
.caps:
    mov ecx, [kbd_caps]
    shl ecx, 3
    or ecx, r9d
    mov eax, ecx
    ret
; rdi = 48-byte snapshot; does not consume wheel or relative deltas.
input_pointer_peek:
    mov eax, [ptr_x]
    mov [rdi + PS_X], eax
    mov eax, [ptr_y]
    mov [rdi + PS_Y], eax
    mov eax, [ptr_buttons]
    mov [rdi + PS_BUTTONS], eax
    mov eax, [ptr_wheel]
    mov [rdi + PS_WHEEL], eax
    movzx eax, byte [ptr_ready]
    mov [rdi + PS_READY], eax
    mov eax, [ptr_kind]
    mov [rdi + PS_KIND], eax
    mov eax, [ptr_dx]
    mov [rdi + PS_DX], eax
    mov eax, [ptr_dy]
    mov [rdi + PS_DY], eax
    mov eax, [ptr_rec + IN_MINX]
    mov [rdi + PS_MINX], eax
    mov eax, [ptr_rec + IN_MAXX]
    mov [rdi + PS_MAXX], eax
    mov eax, [ptr_rec + IN_MINY]
    mov [rdi + PS_MINY], eax
    mov eax, [ptr_rec + IN_MAXY]
    mov [rdi + PS_MAXY], eax
    ret

; rdi = pointer snapshot laid out by lib/input/pointer_map.inc (48 bytes).
input_pointer_snapshot:
    call input_pointer_peek
    mov dword [ptr_wheel], 0
    mov dword [ptr_dx], 0
    mov dword [ptr_dy], 0
    cmp dword [rdi + PS_READY], 0
    je .zero_range
    ret
.zero_range:
    mov qword [rdi + PS_MINX], 0
    mov qword [rdi + PS_MINY], 0
    ret

input_pointer_ready:
    movzx eax, byte [ptr_ready]
    ret

; --------------------------------------------------- multitouch accessors ---
; rdi = out {u32 ready, slot_min, slot_max, count, frame, overflow, dropped,
;             flags, btn}.  Lock-free read used by the probe/UI; a field pair
; may straddle a commit, individual reads are aligned 32-bit values.
input_mt_snapshot:
    movzx eax, byte [pci_found_mt]
    mov [rdi + 0], eax
    mov eax, [mt_state + MT_SLOT_MIN]
    mov [rdi + 4], eax
    mov eax, [mt_state + MT_SLOT_MAX]
    mov [rdi + 8], eax
    mov eax, [mt_state + MT_COUNT]
    mov [rdi + 12], eax
    mov eax, [mt_state + MT_FRAME]
    mov [rdi + 16], eax
    mov eax, [mt_state + MT_OVERFLOW]
    mov [rdi + 20], eax
    mov eax, [mt_state + MT_DROPPED]
    mov [rdi + 24], eax
    mov eax, [mt_state + MT_FLAGS]
    mov [rdi + 28], eax
    mov eax, [mt_state + MT_BTN]
    mov [rdi + 32], eax
    ret

input_mt_ready:
    movzx eax, byte [pci_found_mt]
    ret

; rdi = out MtEvent (48 bytes) -> eax last committed gesture kind (0 = none)
input_gesture_snapshot:
    push rdi
    mov rsi, rdi
    lea rdi, [mt_state]
    call mt_contact_event_copy
    pop rdi
    ret

; Release all guest-held input state after a device loss, suspend resume or an
; explicit user recovery action.  Pending text is left for the reader; physical
; held state, buttons and touch contacts are cleared.
input_reset:
    push rbx
    ticket_lock input_lock
    lea rdi, [kbd_held]
    xor eax, eax
    mov ecx, 4 * KBD_MAX
    rep stosq
    mov dword [kbd_shift], 0
    mov byte [kbd_caps], 0
    mov dword [ptr_buttons], 0
    mov dword [ptr_wheel], 0
    cmp byte [pci_found_mt], 0
    je .reset_out
    call time_now_ns
    mov rsi, rax
    lea rdi, [mt_state]
    call mt_contact_lost
.reset_out:
    ticket_unlock input_lock
    pop rbx
    xor eax, eax
    ret

; ------------------------------------------------------------ mt trace -----
; Diagnostics are one short line per transition, never per event.  The QEMU
; probe parses these lines; normal keyboard/tablet use prints nothing.
mt_trace_ready:
    push rbx
    mov rbx, rdi
    mov rsi, msg_mt_state
    call serial_print
    mov eax, [rbx + MT_SLOT_MIN]
    call mt_put_hex
    mov eax, [rbx + MT_SLOT_MAX]
    call mt_put_hex
    mov eax, [rbx + MT_MAX_X]
    call mt_put_hex
    mov eax, [rbx + MT_MAX_Y]
    call serial_hex32
    mov al, 10
    call serial_putc
    pop rbx
    ret

; edi = gesture kind for this frame (0 = none)
mt_trace_frame:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, edi
    lea r12, [mt_state]
    mov eax, [r12 + MT_COUNT]
    cmp eax, [mt_last_count]
    je .count_done
    mov [mt_last_count], eax
    mov rsi, msg_mt_contacts
    call serial_print
    mov eax, [r12 + MT_COUNT]
    call serial_hex32
    mov al, 10
    call serial_putc
.count_done:
    test ebx, ebx
    jz .frame_done
    lea rdi, [mt_state]
    lea rsi, [mt_evbuf]
    call mt_contact_event_copy
    mov rsi, msg_mt_ev
    call serial_print
    mov eax, ebx
    call mt_put_hex
    mov eax, [mt_evbuf + MT_EV_SLOT]
    call mt_put_hex
    mov eax, [mt_evbuf + MT_EV_TID]
    call mt_put_hex
    mov eax, [mt_evbuf + MT_EV_X]
    call mt_put_hex
    mov eax, [mt_evbuf + MT_EV_Y]
    call mt_put_hex
    mov eax, [mt_evbuf + MT_EV_X2]
    call mt_put_hex
    mov eax, [mt_evbuf + MT_EV_Y2]
    call mt_put_hex
    mov eax, [mt_evbuf + MT_EV_RATIO]
    call mt_put_hex
    mov eax, [mt_evbuf + MT_EV_SEQ]
    call serial_hex32
    mov al, 10
    call serial_putc
.frame_done:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = state
mt_trace_overflow:
    push rbx
    mov rbx, rdi
    mov eax, [rbx + MT_OVERFLOW]
    cmp eax, [mt_last_ovf]
    jbe .ovf_done
    mov [mt_last_ovf], eax
    mov rsi, msg_mt_ovf
    call serial_print
    mov eax, [rbx + MT_OVERFLOW]
    call serial_hex32
    mov al, 10
    call serial_putc
.ovf_done:
    pop rbx
    ret

; rdi = state
mt_trace_drop:
    push rbx
    mov rbx, rdi
    mov eax, [rbx + MT_DROPPED]
    cmp eax, [mt_last_drop]
    jbe .drop_done
    mov [mt_last_drop], eax
    mov rsi, msg_mt_drop
    call serial_print
    mov eax, [rbx + MT_DROPPED]
    call serial_hex32
    mov al, 10
    call serial_putc
.drop_done:
    pop rbx
    ret

; eax = value -> prints 8 hex digits and a space
mt_put_hex:
    sub rsp, 8
    call serial_hex32
    mov al, ' '
    call serial_putc
    add rsp, 8
    ret

; Read configuration selector 0x12 (abs info) for X and Y.
tablet_read_abs:
    push rbx
    mov rdi, [ptr_rec + IN_DEV]
    mov rdi, [rdi + PCI_DEVCFG]
    test rdi, rdi
    jz .defaults
    mov esi, ID_ABSINFO
    xor edx, edx
    mov rcx, abs_info
    mov r8d, 20
    call input_cfg_read
    cmp eax, 20
    jb .defaults
    mov eax, [abs_info + 0]
    mov [ptr_rec + IN_MINX], eax
    mov eax, [abs_info + 4]
    mov [ptr_rec + IN_MAXX], eax
    mov rdi, [ptr_rec + IN_DEV]
    mov rdi, [rdi + PCI_DEVCFG]
    mov esi, ID_ABSINFO
    mov edx, 1
    mov rcx, abs_info
    mov r8d, 20
    call input_cfg_read
    cmp eax, 20
    jb .defaults
    mov eax, [abs_info + 0]
    mov [ptr_rec + IN_MINY], eax
    mov eax, [abs_info + 4]
    mov [ptr_rec + IN_MAXY], eax
    pop rbx
    ret
.defaults:
    mov dword [ptr_rec + IN_MINX], 0
    mov dword [ptr_rec + IN_MAXX], 0x7FFF
    mov dword [ptr_rec + IN_MINY], 0
    mov dword [ptr_rec + IN_MAXY], 0x7FFF
    pop rbx
    ret

; rdi devcfg, esi select, edx subsel, rcx dst, r8 max -> eax bytes copied
input_cfg_read:
    push rbx
    push r12
    push r13
    push r14
    mov r12, rcx
    mov r13d, r8d
    mov [rdi + 0], sil
    mov [rdi + 1], dl
    mfence
    movzx eax, byte [rdi + 2]
    cmp eax, r13d
    jbe .size_ok
    mov eax, r13d
.size_ok:
    mov r14d, eax
    xor ebx, ebx
.copy:
    cmp ebx, r14d
    jae .done
    mov al, [rdi + 8 + rbx]
    mov [r12 + rbx], al
    inc ebx
    jmp .copy
.done:
    mov eax, r14d
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

section '.rodata'
msg_kbd_ok:  db "input: keyboard ready", 10, 0
msg_kbd_fail: db "input: keyboard setup failed", 10, 0
msg_ptr_ok:  db "input: tablet ready", 10, 0
msg_ptr_fail: db "input: tablet setup failed", 10, 0
msg_mouse_ok: db "input: mouse ready", 10, 0
msg_mouse_fail: db "input: mouse setup failed", 10, 0
msg_mt_ok:   db "input: multitouch ready", 10, 0
msg_mt_fail: db "input: multitouch setup failed", 10, 0
msg_unsupported: db "input: unsupported device", 10, 0
msg_malformed:   db "input: malformed used ring; device disabled", 10, 0
msg_mt_clamped: db "input: multitouch slots clamped", 10, 0
msg_mt_state: db "input: mt state min ", 0
msg_mt_contacts: db "input: mt contacts ", 0
msg_mt_ev:   db "input: mt ev ", 0
msg_mt_ovf:  db "input: mt overflow ", 0
msg_mt_drop: db "input: mt dropped ", 0
shift_digits: db '!@#$%^&*()'

; Linux evdev keycode -> unshifted ASCII.  0 means non-printing.
keymap:
    db 0,27,'1','2','3','4','5','6','7','8','9','0','-','=',8,9
    db 'q','w','e','r','t','y','u','i','o','p','[',']',13,0,'a','s'
    db 'd','f','g','h','j','k','l',';',39,'`',0,92,'z','x','c','v'
    db 'b','n','m',',','.','/',0,0,0,' ',0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    db 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
keymap_len = $ - keymap

section '.bss' writeable align 16
kbd_rec:      rb IN_REC_SZ * KBD_MAX
ptr_rec:      rb IN_REC_SZ
mouse_rec:    rb IN_REC_SZ
mt_rec:       rb IN_REC_SZ
mt_cfg:       rd 8
mt_state:     rb MT_SIZE
mt_evbuf:     rb MT_EVENT_SIZE
ev_bits:      rb 32
kbd_held:     rb KBD_HELD_SZ * KBD_MAX
kbd_count:    rd 1
kbd_shift:    rd 1
kbd_caps:     rb 1
key_head:     rd 1
key_tail:     rd 1
ptr_x:        rq 1
ptr_y:        rq 1
ptr_buttons:  rd 1
ptr_wheel:    rd 1
ptr_ready:    rb 1
ptr_kind:     rd 1
ptr_dx:       rd 1
ptr_dy:       rd 1
input_gated:  rb 1
input_activity: rb 1                ; input_poll pass handled something
key_ring_blocked: rb 1              ; serial intake stopped on a full ring
align 8
input_owner_wait: rq 1              ; owner task's WAIT (input_init)
align 8
input_lock:   rq 1                  ; ticket lock (platform/spinlock.inc)
mt_last_count: rd 1
mt_last_ovf:  rd 1
mt_last_drop: rd 1
abs_info:     rb 32
align 16
key_ring:     rd KEY_RING
