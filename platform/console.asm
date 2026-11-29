; console.asm - COM1 serial console and the fatal-stop path.
;
; Receive: the UART interrupts on every received byte (FIFO trigger level
; 1, IER receive-data-available) through the IOAPIC route platform/cpu.asm
; programs (vector IRQ_SERIAL, edge-triggered ISA IRQ 4). serial_rx_irq
; drains the receive FIFO until LSR.DR is clear, so the interrupt line drops
; and the next byte raises a new edge, into serial_rx_ring and completes the
; owner WAIT bound by serial_rx_bind. The ring is single-producer (the IRQ,
; BSP only) single-consumer (the owner task, serial_rx_take): each side
; writes only its own index, and x86 store order publishes a byte before the
; tail that covers it. Flow control is lossless: with the ring full the
; IRQ leaves the bytes in the UART and disables its receive interrupt
; (serial_rx_throttled), so the UART stops accepting from the line once its
; FIFO fills; serial_rx_take re-enables it after it frees a byte.
;
; Lines never interleave.  serial_lock (ticket lock, platform/spinlock.inc,
; IRQs disabled) makes each writer call one uninterrupted UART write between
; CPUs; serial_flags (holder only) keeps the holder's RFLAGS.  A line built
; from several calls (a label, then a number, then the newline) is made
; whole by task line assembly: once the scheduler runs (serial_lines_start),
; a task's bytes collect in its line record (LINE_*, defs.inc; CPU_LINE
; points at the running task's, 0 in IRQ handlers and idle) and reach the
; UART together when the line ends, so another task's line, written in
; between, lands before or after it, never inside it.  The scheduler
; flushes a partial line (a prompt) when its task blocks or exits, not when
; it is preempted.  A pending partial line longer than LINE_CAP bytes is
; written as it fills; one call is still never split.  The *_unlocked
; entries write without the lock and are used only by the panic path,
; after every other CPU has been stopped, because the stopped CPU may hold
; the lock; panic first writes the running task's pending partial line.
; panic_owner is claimed once with lock cmpxchg; it is never reset.

format ELF64
use64

include 'defs.inc'
include 'platform/spinlock.inc'

extrn pvpanic_event
extrn hex_encode
extrn wait_complete

public serial_init
public serial_putc
public serial_putc_raw
public serial_print
public serial_print_len
public serial_hex32
public serial_hex64
public serial_print_unlocked
public serial_hex32_unlocked
public serial_hex64_unlocked
public panic_enter
public panic_finish
public panic_owner
public panic_halt
public panic
public serial_acquire
public serial_rx_irq
public serial_rx_bind
public serial_rx_take
public serial_release
public serial_line_flush
public serial_lines_start

SERIAL_RX_RING = 256

section '.text' executable

; ---------------------------------------------------------------- serial ----
serial_init:
    mov dx, 0x3F9
    xor al, al
    out dx, al
    mov dx, 0x3FB
    mov al, 0x80
    out dx, al
    mov dx, 0x3F8
    mov al, 1
    out dx, al
    mov dx, 0x3F9
    xor al, al
    out dx, al
    mov dx, 0x3FB
    mov al, 3
    out dx, al
    mov dx, 0x3FA
    mov al, 0x07                    ; FIFO on and cleared, receive trigger 1 byte
    out dx, al
    mov dx, 0x3FC
    mov al, 0x0B
    out dx, al
    ret

; rdi = owner WAIT the receive interrupt completes. Enables the UART's
; receive interrupt; bytes already in its FIFO raise it at once.
serial_rx_bind:
    mov [serial_rx_wait], rdi
    mov dx, 0x3F9
    mov al, 1                       ; IER: receive data available
    out dx, al
    ret

; IRQ_SERIAL (IRQ context, no SSE): move every received byte into the ring,
; then wake the owner.
serial_rx_irq:
.byte:
    mov dx, 0x3FD
    in al, dx
    test al, 1
    jz .drained
    mov ecx, [serial_rx_tail]
    lea r8d, [rcx + 1]
    and r8d, SERIAL_RX_RING - 1
    cmp r8d, [serial_rx_head]
    je .full
    mov dx, 0x3F8
    in al, dx
    mov [serial_rx_ring + rcx], al
    mov [serial_rx_tail], r8d
    jmp .byte
.full:
    mov byte [serial_rx_throttled], 1
    mov dx, 0x3F9
    xor eax, eax                    ; IER off until serial_rx_take frees room
    out dx, al
.drained:
    mov rdi, [serial_rx_wait]
    test rdi, rdi
    jz .out
    xor esi, esi
    jmp wait_complete
.out:
    ret

; Owner task: -> eax next received byte, or -1 when the ring is empty.
; Re-enables a throttled receive interrupt once a byte is freed; IRQs are
; off around that so the IRQ's own IER write cannot interleave.
serial_rx_take:
    mov ecx, [serial_rx_head]
    cmp ecx, [serial_rx_tail]
    je .empty
    movzx eax, byte [serial_rx_ring + rcx]
    inc ecx
    and ecx, SERIAL_RX_RING - 1
    mov [serial_rx_head], ecx
    cmp byte [serial_rx_throttled], 0
    jne .unthrottle
    ret
.unthrottle:
    pushfq
    cli
    mov byte [serial_rx_throttled], 0
    push rax
    mov dx, 0x3F9
    mov al, 1
    out dx, al
    pop rax
    popfq
    ret
.empty:
    mov eax, -1
    ret

; The lock is held with interrupts disabled so a preempted or interrupted
; holder can never stall another context on the same CPU. The holder's
; RFLAGS live in serial_flags until release. Clobbers rax only.
serial_acquire:
    ticket_lock_irq serial_lock
    pop qword [serial_flags]
    ret

serial_release:
    push qword [serial_flags]
    ticket_unlock_irq serial_lock
    ret

serial_putc_raw:                    ; al = character, no locking
    push rdx
    push rax
    mov dx, 0x3FD
.wait:
    in al, dx
    test al, 0x20
    jz .wait
    pop rax
    mov dx, 0x3F8
    out dx, al
    pop rdx
    ret

serial_putc:                        ; al = character, locked
    push rax
    call serial_acquire
    pop rax
    call serial_emit
    jmp serial_release

serial_print:                       ; rsi = NUL-terminated, one lock hold
    push rsi
    call serial_acquire
    pop rsi
.loop:
    lodsb
    test al, al
    jz .done
    call serial_emit
    jmp .loop
.done:
    jmp serial_release

serial_print_unlocked:              ; rsi = NUL-terminated, no locking
.loop:
    lodsb
    test al, al
    jz .done
    call serial_putc_raw
    jmp .loop
.done:
    ret

serial_print_len:                   ; rsi = buffer, ecx = length, one lock hold
    push rsi
    push rcx
    call serial_acquire
    pop rcx
    pop rsi
.loop:
    test ecx, ecx
    jz .done
    mov al, [rsi]
    call serial_emit
    inc rsi
    dec ecx
    jmp .loop
.done:
    jmp serial_release

; al = byte; serial_lock held.  Task context (CPU_LINE set): the byte joins
; the running task's line record, which goes to the UART whole when the
; line ends or the record fills.  Otherwise it goes straight to the UART.
; Preserves every register.
serial_emit:
    cmp byte [serial_lines_on], 0
    je serial_putc_raw
    push rdi
    mov rdi, [gs:CPU_LINE]
    test rdi, rdi
    jz .raw
    push rcx
    mov ecx, [rdi + LINE_LEN]
    mov [rdi + LINE_BUF + rcx], al
    inc ecx
    mov [rdi + LINE_LEN], ecx
    cmp al, 10
    je .drain
    cmp ecx, LINE_CAP
    jb .kept
.drain:
    call line_drain
.kept:
    pop rcx
    pop rdi
    ret
.raw:
    pop rdi
    jmp serial_putc_raw

; rdi = line record: write its bytes to the UART and empty it.  Caller owns
; the UART (serial_lock, or the panic path).  Preserves every register.
line_drain:
    push rax
    push rcx
    push rsi
    mov ecx, [rdi + LINE_LEN]
    lea rsi, [rdi + LINE_BUF]
    test ecx, ecx
    jz .done
.put:
    lodsb
    call serial_putc_raw
    dec ecx
    jnz .put
.done:
    mov dword [rdi + LINE_LEN], 0
    pop rsi
    pop rcx
    pop rax
    ret

; rdi = line record of a task leaving the CPU blocked or dead: its partial
; line (a prompt, say) goes out now.  Clobbers rax.
serial_line_flush:
    push rdi
    call serial_acquire
    pop rdi
    call line_drain
    jmp serial_release

; Start task line assembly: from now on CPU_LINE of every CPU that writes
; is valid (GS is loaded before a CPU first prints or schedules).
serial_lines_start:
    mov byte [serial_lines_on], 1
    ret

serial_hex32:                       ; eax
    push rax
    call serial_acquire
    pop rax
    push rcx
    mov ecx, 4
    call serial_hex_emit
    pop rcx
    jmp serial_release

serial_hex32_unlocked:              ; eax, no locking
    push rcx
    mov ecx, 4
    call serial_hex_unlocked
    pop rcx
    ret

serial_hex64:                       ; rax
    push rax
    call serial_acquire
    pop rax
    push rcx
    mov ecx, 8
    call serial_hex_emit
    pop rcx
    jmp serial_release

serial_hex64_unlocked:              ; rax, no locking
    push rcx
    mov ecx, 8
    call serial_hex_unlocked
    pop rcx
    ret

; Low ecx (4 or 8) bytes of rax as 2*ecx lower-case hex digits, most
; significant first, formatted by hex_encode.  serial_hex_unlocked writes
; them to the UART (panic path), serial_hex_emit through serial_emit (lock
; held).  Both preserve every register except rcx; nothing is written if
; hex_encode rejects the span.
serial_hex_unlocked:
    push rax
    push rsi
    sub rsp, 16
    mov rsi, rsp
    call serial_hex_text
    test ecx, ecx
    jz .out
.put:
    lodsb
    call serial_putc_raw
    dec ecx
    jnz .put
.out:
    add rsp, 16
    pop rsi
    pop rax
    ret

serial_hex_emit:
    push rax
    push rsi
    sub rsp, 16
    mov rsi, rsp
    call serial_hex_text
    test ecx, ecx
    jz .out
.put:
    lodsb
    call serial_emit
    dec ecx
    jnz .put
.out:
    add rsp, 16
    pop rsi
    pop rax
    ret

; rax value, ecx bytes (4 or 8), rsi = 16-byte output -> ecx text length
; (0 when hex_encode rejects).  Preserves every other register.
serial_hex_text:
    push rax
    push rdx
    push rsi
    push rdi
    push r8
    sub rsp, 16                     ; [0,8) value, [8,16) length
    bswap rax
    mov [rsp], rax                  ; big-endian: the low ecx bytes end at +8
    lea rdi, [rsp + 8]
    sub rdi, rcx
    mov rdx, rsi
    mov esi, ecx
    mov ecx, 16
    lea r8, [rsp + 8]
    call hex_encode
    xor ecx, ecx
    test eax, eax
    jnz .out
    mov rcx, [rsp + 8]
.out:
    add rsp, 16
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rax
    ret

; Stop the machine for a fatal condition. Interrupts are disabled, one CPU
; claims panic_owner (losers halt), every other CPU receives an NMI that
; halts it, and only then is the serial port written without its lock: the
; lock holder may be one of the stopped CPUs. Returns to the winner only.
panic_enter:
    cli
    push rax
    push rcx
    push rdx
    mov ecx, 1
    xor eax, eax
    lock cmpxchg [panic_owner], ecx
    jnz panic_halt
    mov ecx, 0x1B                   ; IA32_APIC_BASE
    rdmsr
    test eax, 1 shl 10              ; x2APIC not yet enabled: no other CPUs run
    jz .stopped
    mov ecx, 0x830                  ; x2APIC ICR
    mov eax, 0x400 or (1 shl 14) or (3 shl 18) ; NMI, assert, all excluding self
    xor edx, edx
    wrmsr
.stopped:
    pop rdx
    pop rcx
    pop rax
    ret

panic_halt:
    cli
    hlt
    jmp panic_halt

; Called after panic_enter on the winning CPU.
panic_finish:
    mov edi, 1                      ; pvpanic PANICKED
    call pvpanic_event
    jmp panic_halt

panic:                              ; rsi = message
    call panic_enter
    cmp byte [serial_lines_on], 0   ; the running task's partial line first
    je .message
    mov rdi, [gs:CPU_LINE]
    test rdi, rdi
    jz .message
    call line_drain
.message:
    call serial_print_unlocked
    jmp panic_finish


section '.bss' writeable align 16
serial_lock:      rq 1              ; ticket lock
serial_flags:     rq 1
serial_rx_wait:   rq 1              ; owner WAIT (serial_rx_bind), 0 before
serial_rx_head:   rd 1              ; consumer index (owner task)
serial_rx_tail:   rd 1              ; producer index (serial_rx_irq)
serial_rx_throttled: rb 1           ; receive interrupt off: ring was full
serial_rx_ring:   rb SERIAL_RX_RING
panic_owner:      rd 1
serial_lines_on:  rb 1              ; serial_lines_start: CPU_LINE is valid
