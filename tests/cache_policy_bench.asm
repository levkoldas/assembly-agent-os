; cache_policy_bench.asm - the production eviction policy, S3-FIFO
; (lib/containers/s3fifo_cache, Yang et al., SOSP 2023), against SIEVE
; (Zhang, Yang, Yue, Vigfusson, Rashmi, "SIEVE is Simpler than LRU", NSDI
; 2024), which exists only in this bench as the comparison baseline.  Both
; replay one skewed u64 trace at equal capacity through the same owner miss
; path (lookup; on a miss evict when full, then insert).  Each policy replays
; the trace REPLAYS times from an empty cache; the bench prints its hits and
; misses (identical every replay, checked) and the fewest TSC cycles of any
; replay, total and per access.
;
; SIEVE as published (Algorithm 1): one FIFO queue; a new object enters the
; head unvisited; a hit sets its visited bit; eviction starts at the hand (the
; tail when the hand is unset), walks toward the head clearing visited bits,
; evicts the first unvisited object and leaves the hand at that object's
; newer neighbour.  The reference uses the library's index scheme (u64
; slots holding record and hash tag, linear probing at load <= 1/2,
; backward-shift deletion, the same multiply-xorshift hash), so the cycle
; counts compare policies, not lookup structures.
format ELF64
use64
include '../lib/containers/s3fifo_cache.inc'
extrn s3_init
extrn s3_get
extrn s3_insert
extrn s3_evict
extrn s3_count

CAPACITY = 1024
ACCESSES = 1000000
REPLAYS  = 5
SV_SLOTS = 2048                         ; power of two >= 2 * CAPACITY
SV_SHIFT = 53                           ; 64 - log2(SV_SLOTS)
SV_NONE  = 0xFFFFFFFF
assert 1 shl (64 - SV_SHIFT) = SV_SLOTS & SV_SLOTS >= 2 * CAPACITY

s3_storage_bytes S3_BENCH_BYTES, CAPACITY

section '.text' executable
public _start
_start:
    cld
    and rsp, -16
    lea rbx, [s3_replay]
    lea rsi, [msg_s3]
    call measure
    lea rbx, [sv_replay]
    lea rsi, [msg_sieve]
    call measure
    xor edi, edi
    mov eax, 60
    syscall
fail:
    mov edi, 1
    mov eax, 60
    syscall

; rbx = replay routine (-> r12 hits, rax cycles), rsi = policy name.
; Runs REPLAYS replays and reports the hits and the fewest cycles.
measure:
    push rbp
    push rsi
    mov rbp, -1                         ; fewest cycles
    mov qword [first_hits], -1
    mov dword [replay], REPLAYS
.again:
    call rbx
    cmp rax, rbp
    cmovb rbp, rax
    cmp qword [first_hits], -1
    jne .check
    mov [first_hits], r12
.check:
    cmp [first_hits], r12
    jne fail
    dec dword [replay]
    jnz .again
    pop rsi
    mov rax, rbp
    call report
    pop rbp
    ret

; -> r12 hits, rax cycles.
s3_replay:
    lea rdi, [s3_ctx]
    lea rsi, [s3_buf]
    mov edx, CAPACITY
    call s3_init
    test eax, eax
    jnz fail
    call trace_reset
    xor r12d, r12d                      ; hits
    xor r13d, r13d                      ; accesses
    call tsc
    mov r14, rax
.loop:
    cmp r13d, ACCESSES
    jae .done
    call next_key
    mov r15, rax
    lea rdi, [s3_ctx]
    mov rsi, r15
    xor edx, edx
    call s3_get
    cmp eax, S3_NONE
    je .miss
    inc r12
    jmp .next
.miss:
    lea rdi, [s3_ctx]
    call s3_count
    cmp eax, CAPACITY
    jb .insert
    lea rdi, [s3_ctx]
    xor esi, esi
    call s3_evict
    cmp eax, S3_NONE
    je fail
.insert:
    lea rdi, [s3_ctx]
    mov rsi, r15
    xor edx, edx
    call s3_insert
    cmp eax, CAPACITY
    jae fail
.next:
    inc r13d
    jmp .loop
.done:
    call tsc
    sub rax, r14
    ret

; -> r12 hits, rax cycles.
sv_replay:
    call sv_init
    call trace_reset
    xor r12d, r12d
    xor r13d, r13d
    call tsc
    mov r14, rax
.loop:
    cmp r13d, ACCESSES
    jae .done
    call next_key
    mov rsi, rax
    call sv_access
    add r12, rax
    inc r13d
    jmp .loop
.done:
    call tsc
    sub rax, r14
    ret

tsc:
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    ret

; rsi = policy name, r12 = hits, rax = cycles.
report:
    push rax
    call print_str
    lea rsi, [msg_hits]
    call print_str
    mov rax, r12
    call print_u64
    lea rsi, [msg_misses]
    call print_str
    mov rax, ACCESSES
    sub rax, r12
    call print_u64
    lea rsi, [msg_cycles]
    call print_str
    mov rax, [rsp]
    call print_u64
    lea rsi, [msg_per_op]
    call print_str
    pop rax
    imul rax, rax, 10
    xor edx, edx
    mov ecx, ACCESSES
    div rcx                             ; tenths of a cycle per access
    xor edx, edx
    mov ecx, 10
    div rcx
    push rdx
    call print_u64
    lea rsi, [msg_dot]
    call print_str
    pop rax
    call print_u64
    lea rsi, [msg_nl]
    jmp print_str

trace_reset:
    mov rax, 0x9E3779B97F4A7C15
    mov [rng], rax
    ret

; -> rax key in [0, 2^16), skewed toward small keys: product of two
; uniform draws (density ~ -ln(x)).
next_key:
    mov rax, [rng]
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov [rng], rax
    mov edx, eax
    shr rax, 32
    imul rax, rdx
    shr rax, 64 - 16
    ret

print_str:                              ; rsi = NUL-terminated
    mov rdx, rsi
.len:
    cmp byte [rdx], 0
    je .write
    inc rdx
    jmp .len
.write:
    sub rdx, rsi
    mov edi, 1
    mov eax, 1
    syscall
    ret

print_u64:                              ; rax
    lea rsi, [numbuf + 31]
    mov byte [rsi], 0
    mov ecx, 10
.digit:
    xor edx, edx
    div rcx
    add dl, '0'
    dec rsi
    mov [rsi], dl
    test rax, rax
    jnz .digit
    jmp print_str

; ---------------------------------------------------------------- SIEVE --
; Queue links point toward the head (prev, newer) and the tail (next,
; older).  Slots fill 0..CAPACITY-1, then each miss reuses the victim's slot.

; rsi = key -> rax hash (the library's s3_hash with key_hi = 0).
sv_hash:
    mov rax, 0x9E3779B97F4A7C15
    imul rax, rsi
    mov rcx, rax
    shr rcx, 29
    xor rax, rcx
    mov rcx, 0x165667B19E3779F9
    imul rax, rcx
    ret

; rsi = key -> eax slot or SV_NONE, ecx index position (or the empty one),
; r8d hash tag.  Index slots are u64 {slot + 1, tag = hash >> 32}, as in
; the library.
sv_find:
    call sv_hash
    mov r8, rax
    shr r8, 32
    shr rax, SV_SHIFT
    mov ecx, eax
.probe:
    mov eax, [sv_index + rcx * 8]
    test eax, eax
    jz .absent
    cmp [sv_index + rcx * 8 + 4], r8d
    jne .next
    dec eax
    cmp [sv_key + rax * 8], rsi
    je .found
.next:
    inc ecx
    and ecx, SV_SLOTS - 1
    jmp .probe
.absent:
    mov eax, SV_NONE
.found:
    ret

; ecx = index position: backward-shift deletion (Knuth 6.4 Algorithm R).
sv_unindex:
    mov r8d, ecx                        ; hole
    mov r9d, ecx                        ; scan
.shift:
    inc r9d
    and r9d, SV_SLOTS - 1
    mov rsi, [sv_index + r9 * 8]
    test esi, esi
    jz .clear
    mov rax, rsi
    shr rax, SV_SHIFT                   ; home: a prefix of the tag
    mov ecx, r9d
    sub ecx, eax
    and ecx, SV_SLOTS - 1
    mov edx, r9d
    sub edx, r8d
    and edx, SV_SLOTS - 1
    cmp ecx, edx
    jb .shift
    mov [sv_index + r8 * 8], rsi
    mov r8d, r9d
    jmp .shift
.clear:
    mov qword [sv_index + r8 * 8], 0
    ret

sv_init:
    lea rdi, [sv_index]
    xor eax, eax
    mov ecx, SV_SLOTS
    rep stosq
    mov dword [sv_head], SV_NONE
    mov dword [sv_tail], SV_NONE
    mov dword [sv_hand], SV_NONE
    mov dword [sv_count], 0
    ret

; -> eax victim slot, unlinked and unindexed.
sv_evict:
    mov eax, [sv_hand]
    cmp eax, SV_NONE
    jne .scan
    mov eax, [sv_tail]
.scan:
    cmp byte [sv_visited + rax], 0
    je .victim
    mov byte [sv_visited + rax], 0
    mov eax, [sv_prev + rax * 4]
    cmp eax, SV_NONE
    jne .scan
    mov eax, [sv_tail]
    jmp .scan
.victim:
    push rbx
    mov ebx, eax
    mov ecx, [sv_prev + rbx * 4]
    mov [sv_hand], ecx
    mov edx, [sv_next + rbx * 4]
    cmp ecx, SV_NONE
    je .new_head
    mov [sv_next + rcx * 4], edx
    jmp .prev_done
.new_head:
    mov [sv_head], edx
.prev_done:
    cmp edx, SV_NONE
    je .new_tail
    mov [sv_prev + rdx * 4], ecx
    jmp .next_done
.new_tail:
    mov [sv_tail], ecx
.next_done:
    mov rsi, [sv_key + rbx * 8]
    call sv_find
    call sv_unindex
    mov eax, ebx
    pop rbx
    ret

; rsi = key -> rax 1 hit, 0 miss (key admitted).
sv_access:
    push rbx
    push r12
    sub rsp, 8
    mov r12, rsi
    call sv_find
    cmp eax, SV_NONE
    je .miss
    mov byte [sv_visited + rax], 1
    mov eax, 1
    jmp .out
.miss:
    mov ebx, [sv_count]
    cmp ebx, CAPACITY
    jb .fresh
    call sv_evict
    mov ebx, eax
    jmp .place
.fresh:
    inc dword [sv_count]
.place:
    mov rsi, r12
    call sv_find                        ; empty position for the key
    shl r8, 32
    lea eax, [ebx + 1]
    or rax, r8
    mov [sv_index + rcx * 8], rax
    mov [sv_key + rbx * 8], r12
    mov byte [sv_visited + rbx], 0
    mov dword [sv_prev + rbx * 4], SV_NONE
    mov eax, [sv_head]
    mov [sv_next + rbx * 4], eax
    cmp eax, SV_NONE
    je .first
    mov [sv_prev + rax * 4], ebx
    jmp .linked
.first:
    mov [sv_tail], ebx
.linked:
    mov [sv_head], ebx
    xor eax, eax
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

section '.data' writeable
msg_s3:     db "s3fifo", 0
msg_sieve:  db "sieve ", 0
msg_hits:   db " hits ", 0
msg_misses: db " misses ", 0
msg_cycles: db " cycles ", 0
msg_per_op: db " cycles/op ", 0
msg_dot:    db ".", 0
msg_nl:     db 10, 0

section '.bss' writeable align 16
rng:        rq 1
first_hits: rq 1
replay:     rd 1
numbuf:     rb 32
s3_ctx:     rb S3_SIZE
s3_buf:     rb S3_BENCH_BYTES
sv_key:     rq CAPACITY
sv_prev:    rd CAPACITY
sv_next:    rd CAPACITY
sv_index:   rq SV_SLOTS
sv_visited: rb CAPACITY
sv_head:    rd 1
sv_tail:    rd 1
sv_hand:    rd 1
sv_count:   rd 1
