; net_cmds.asm - resumable bulk TCP transfer.
;
; See apps/net_cmds.inc for the contract and the shell dispatch mapping.
; There is no socket descriptor layer; the only state is the transfer
; record below.  The transfer moves no payload through a buffer of its own:
; received bytes are hashed in place in borrowed receive spans
; (net_tcp_peek/net_tcp_consume) and sent bytes are generated straight into
; borrowed send spans (net_tcp_reserve/net_tcp_commit), both under the
; connection lock.  A step handles at most what the connection holds when
; it runs (one receive ring or one send ring, NET_TCP_RCV_BUF /
; NET_TCP_SND_BUF bytes), so the shell's task stays responsive between
; steps.  Opening and closing go through net requests to the net owner
; task (runtime/net/net_req.inc).
;
; Owner: the application task that runs shell commands.

format ELF64
use64

include 'defs.inc'
include 'apps/net_cmds.inc'
include 'runtime/net/net_req.inc'
include 'runtime/wait.inc'
include 'lib/crypto/sha256.inc'

public app_net_transfer_start
public app_net_transfer_step
public app_net_transfer_cancel

extrn net_request
extrn net_tcp_state
extrn net_tcp_lock
extrn net_tcp_unlock
extrn net_tcp_peek
extrn net_tcp_consume
extrn net_tcp_reserve
extrn net_tcp_commit
extrn time_now_ns
extrn crypto_sha256_init
extrn cpu_caps
extrn crypto_sha256_update
extrn crypto_sha256_final

XFER_CONNECT_NS = 30000000000
XFER_STALL_NS   = 120000000000

; Phases (xfer_phase).
XP_IDLE         = 0
XP_CONNECT      = 1                 ; connect request with the net owner task
XP_HANDSHAKE    = 2
XP_RECV         = 3
XP_SEND         = 4
XP_FIN          = 5                 ; send: graceful close request in flight
XP_FIN_WAIT     = 6                 ; send: our FIN until TIME_WAIT
XP_CLOSE        = 7                 ; final close request; xfer_result holds the result

section '.text' executable

; Contract in net_cmds.inc.
app_net_transfer_start:
    mov [xfer_want], rdx
    mov [xfer_dir], ecx
    mov [xfer_out], r8
    mov qword [xfer_moved], 0
    mov dword [xfer_conn], -1
    mov byte [xfer_cancel], 0
    mov byte [xfer_left], 0
    mov rax, APP_XFER_SEED
    mov [xfer_gen], rax
    mov eax, edi
    mov [xfer_nrq + NRQ_ARG0], rax
    mov eax, esi
    mov [xfer_nrq + NRQ_ARG1], rax
    mov dword [xfer_nrq + NRQ_OP], NRQ_TCP_CONNECT
    sub rsp, 8
    lea rdi, [xfer_sha]
    mov esi, [cpu_caps]
    call crypto_sha256_init
    lea rdi, [xfer_nrq]
    call net_request
    add rsp, 8
    mov dword [xfer_phase], XP_CONNECT
    mov eax, APP_XFER_PENDING
    ret

app_net_transfer_cancel:
    mov byte [xfer_cancel], 1
    ret

; Contract in net_cmds.inc.
app_net_transfer_step:
    push rbx
    push r12
    sub rsp, 8
    mov eax, [xfer_phase]
    cmp eax, XP_CONNECT
    je .connect
    cmp eax, XP_FIN
    je .fin_req
    cmp eax, XP_CLOSE
    je .closing
    cmp byte [xfer_cancel], 0
    jne .cancel
    cmp eax, XP_HANDSHAKE
    je .handshake
    cmp eax, XP_RECV
    je .recv
    cmp eax, XP_SEND
    je .send
    cmp eax, XP_FIN_WAIT
    je .fin_wait
    mov ebx, APP_XFER_E_CONNECT     ; no transfer was started
    jmp .done

.connect:
    cmp dword [xfer_nrq + NRQ_STATE], NRQS_DONE
    jne .wait_event
    mov rax, [xfer_nrq + NRQ_RESULT]
    mov ebx, APP_XFER_E_CONNECT
    test eax, eax
    js .done
    mov [xfer_conn], eax
    cmp byte [xfer_cancel], 0
    jne .cancel
    call time_now_ns
    mov rcx, XFER_CONNECT_NS
    add rax, rcx
    mov [xfer_deadline], rax
    mov dword [xfer_phase], XP_HANDSHAKE
.handshake:
    mov edi, [xfer_conn]
    call net_tcp_state
    mov ebx, APP_XFER_E_CONNECT
    cmp eax, NET_TCP_ESTABLISHED
    je .established
    cmp eax, NET_TCP_SYN_SENT
    jne .abort
    call time_now_ns
    cmp rax, [xfer_deadline]
    jae .abort
    jmp .wait_deadline
.established:
    call xfer_progress
    mov dword [xfer_phase], XP_RECV
    cmp dword [xfer_dir], APP_XFER_SEND
    jne .recv
    mov dword [xfer_phase], XP_SEND
    jmp .send

.recv:
    call xfer_receive
    test eax, eax
    jnz .recv_state
    mov rax, [xfer_moved]
    cmp rax, [xfer_want]
    jb .stall_check
    ; Every byte read: close gracefully, then report.
    mov ebx, APP_XFER_OK
    mov r12d, NET_TCP_CLOSE_GRACEFUL
    jmp .close
.recv_state:
    ; Nothing readable and the connection left ESTABLISHED: xfer_receive
    ; already took every byte that preceded the peer's FIN.
    mov ebx, APP_XFER_E_CLOSED
    jmp .abort

.send:
    call xfer_send
    mov ebx, APP_XFER_E_CLOSED
    test eax, eax
    jnz .abort
    mov rax, [xfer_moved]
    cmp rax, [xfer_want]
    jb .stall_check
    ; Every byte queued: our FIN follows it.
    mov dword [xfer_nrq + NRQ_OP], NRQ_TCP_CLOSE
    mov eax, [xfer_conn]
    mov [xfer_nrq + NRQ_ARG0], rax
    mov qword [xfer_nrq + NRQ_ARG1], NET_TCP_CLOSE_GRACEFUL
    lea rdi, [xfer_nrq]
    call net_request
    mov dword [xfer_phase], XP_FIN
.fin_req:
    cmp dword [xfer_nrq + NRQ_STATE], NRQS_DONE
    jne .wait_event
    mov dword [xfer_phase], XP_FIN_WAIT
    cmp byte [xfer_cancel], 0
    jne .cancel
.fin_wait:
    mov edi, [xfer_conn]
    call net_tcp_state
    cmp eax, NET_TCP_TIME_WAIT
    je .sent
    mov ebx, APP_XFER_E_CLOSED
    cmp eax, NET_TCP_FIN_WAIT
    jne .abort
    jmp .stall_check
.sent:
    ; TIME_WAIT holds the 4-tuple; the stack frees it there.
    mov dword [xfer_conn], -1
    mov ebx, APP_XFER_OK
    jmp .done

.stall_check:
    call time_now_ns
    mov ebx, APP_XFER_E_STALL
    cmp rax, [xfer_deadline]
    jae .abort
.wait_deadline:
    mov rdx, [xfer_deadline]
    mov eax, APP_XFER_PENDING
    jmp .ret

.cancel:
    mov ebx, APP_XFER_E_CANCELED
.abort:
    mov r12d, NET_TCP_CLOSE_ABORT
; ebx = result, r12d = NET_TCP_CLOSE_*: close through the net owner task,
; then report.
.close:
    mov [xfer_result], ebx
    mov eax, [xfer_conn]
    test eax, eax
    js .done
    mov dword [xfer_conn], -1
    mov [xfer_nrq + NRQ_ARG0], rax
    mov eax, r12d
    mov [xfer_nrq + NRQ_ARG1], rax
    mov dword [xfer_nrq + NRQ_OP], NRQ_TCP_CLOSE
    lea rdi, [xfer_nrq]
    call net_request
    mov dword [xfer_phase], XP_CLOSE
.closing:
    cmp dword [xfer_nrq + NRQ_STATE], NRQS_DONE
    jne .wait_event
    mov ebx, [xfer_result]
.done:
    mov dword [xfer_phase], XP_IDLE
    test ebx, ebx
    jnz .report
    lea rdi, [xfer_sha]
    mov rsi, [xfer_out]
    call crypto_sha256_final
.report:
    mov eax, ebx
    mov rdx, [xfer_moved]
    jmp .ret
.wait_event:
    mov rdx, WAIT_FOREVER           ; the request always completes
    mov eax, APP_XFER_PENDING
.ret:
    add rsp, 8
    pop r12
    pop rbx
    ret

; Hash and release what the receive ring holds, up to the bytes wanted.
; -> eax 0 (progress resets the stall deadline), 1 when nothing is readable
; and the connection left ESTABLISHED.  The state is read only after an
; empty pass, then the ring is taken once more: bytes that precede the
; peer's FIN are all in it once the state shows the FIN.
xfer_receive:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    xor r14d, r14d                  ; state checked
.lock:
    mov edi, [xfer_conn]
    call net_tcp_lock
    mov r12, rax
    xor r13d, r13d                  ; bytes this hold
.span:
    mov rbx, [xfer_want]
    sub rbx, [xfer_moved]
    jz .unlock
    mov edi, [xfer_conn]
    call net_tcp_peek
    test rax, rax
    jz .unlock
    cmp rbx, rdx
    jbe .len
    mov ebx, edx
.len:
    lea rdi, [xfer_sha]
    mov rsi, rax
    mov edx, ebx
    call crypto_sha256_update
    mov edi, [xfer_conn]
    mov esi, ebx
    call net_tcp_consume
    add [xfer_moved], rbx
    add r13, rbx
    jmp .span
.unlock:
    mov edi, [xfer_conn]
    mov rsi, r12
    call net_tcp_unlock
    test r13, r13
    jz .idle
    call xfer_progress
    xor eax, eax
    jmp .out
.idle:
    mov rax, [xfer_moved]
    cmp rax, [xfer_want]
    jae .open
    test r14d, r14d
    jnz .closed
    mov edi, [xfer_conn]
    call net_tcp_state
    cmp eax, NET_TCP_ESTABLISHED
    je .open
    mov r14d, 1
    jmp .lock
.closed:
    mov eax, 1
    jmp .out
.open:
    xor eax, eax
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Fill the free send-ring spans with the stream, up to the bytes wanted.
; -> eax 0, 1 when the connection cannot send.
xfer_send:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov edi, [xfer_conn]
    call net_tcp_lock
    mov r12, rax
    xor r13d, r13d                  ; bytes this hold
    xor r14d, r14d                  ; result
.span:
    mov rbx, [xfer_want]
    sub rbx, [xfer_moved]
    jz .unlock
    mov edi, [xfer_conn]
    call net_tcp_reserve
    test rax, rax
    jnz .fill
    cmp edx, -1
    jne .unlock                     ; ring full: an ACK makes room
    mov r14d, 1
    jmp .unlock
.fill:
    cmp rbx, rdx
    jbe .len
    mov ebx, edx
.len:
    mov [xfer_span], rax
    mov rdi, rax
    mov ecx, ebx
    call xfer_generate
    lea rdi, [xfer_sha]
    mov rsi, [xfer_span]
    mov edx, ebx
    call crypto_sha256_update
    mov edi, [xfer_conn]
    mov esi, ebx
    call net_tcp_commit
    test eax, eax
    jz .committed
    mov r14d, 1
    jmp .unlock
.committed:
    add [xfer_moved], rbx
    add r13, rbx
    jmp .span
.unlock:
    mov edi, [xfer_conn]
    mov rsi, r12
    call net_tcp_unlock
    test r13, r13
    jz .out
    call xfer_progress
.out:
    mov eax, r14d
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; xfer_deadline = now + XFER_STALL_NS.  Clobbers caller-saved.
xfer_progress:
    sub rsp, 8
    call time_now_ns
    mov rcx, XFER_STALL_NS
    add rax, rcx
    mov [xfer_deadline], rax
    add rsp, 8
    ret

; rdi = destination, ecx = length: the next ecx bytes of the splitmix64
; stream (Steele, Lea and Flood, "Fast splittable pseudorandom number
; generators", OOPSLA 2014), little-endian 8-byte words.  The unused tail of
; a word is kept in xfer_word/xfer_left so spans of any length continue the
; same byte stream.
xfer_generate:
    mov r8, 0x9E3779B97F4A7C15
    mov r9, 0xBF58476D1CE4E5B9
    mov r10, 0x94D049BB133111EB
.left:
    test ecx, ecx
    jz .out
    cmp byte [xfer_left], 0
    je .words
    mov rax, [xfer_word]
    mov [rdi], al
    shr rax, 8
    mov [xfer_word], rax
    inc rdi
    dec byte [xfer_left]
    dec ecx
    jmp .left
.words:
    mov rax, [xfer_gen]
.word:
    add rax, r8
    mov rdx, rax
    mov r11, rdx
    shr r11, 30
    xor rdx, r11
    imul rdx, r9
    mov r11, rdx
    shr r11, 27
    xor rdx, r11
    imul rdx, r10
    mov r11, rdx
    shr r11, 31
    xor rdx, r11
    cmp ecx, 8
    jb .tail
    mov [rdi], rdx
    add rdi, 8
    sub ecx, 8
    jnz .word
    mov [xfer_gen], rax
.out:
    ret
.tail:
    mov [xfer_gen], rax
    mov byte [xfer_left], 8
    mov [xfer_word], rdx
    jmp .left

section '.bss' writeable align 16
xfer_sha:       rb SHA256_CTX_SIZE
xfer_nrq:       rb NRQ_SIZE         ; connect / close request (net_req.inc)
xfer_out:       rq 1
xfer_want:      rq 1                ; bytes to move
xfer_moved:     rq 1                ; bytes moved
xfer_deadline:  rq 1                ; connect or stall bound (time_now_ns)
xfer_gen:       rq 1
xfer_word:      rq 1                ; unused bytes of the last stream word
xfer_span:      rq 1                ; send span being filled
xfer_phase:     rd 1                ; XP_*
xfer_dir:       rd 1                ; APP_XFER_RECEIVE / APP_XFER_SEND
xfer_conn:      rd 1                ; connection id, -1 when none is held
xfer_result:    rd 1                ; result while the final close runs
xfer_left:      rb 1                ; count of the xfer_word bytes
xfer_cancel:    rb 1                ; app_net_transfer_cancel was called
