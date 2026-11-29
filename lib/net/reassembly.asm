; reassembly.asm - IP datagram reassembly (contract in reassembly.inc).
;
; Algorithm: the hole-descriptor list of D. Clark, "IP Datagram Reassembly
; Algorithms", RFC 815 (1982).  The missing byte ranges ("holes") of a
; datagram form a list ordered by offset, and each hole's descriptor
; {u32 end, u32 next} is stored in the first 8 bytes of the hole itself, so
; the per-datagram state outside the buffer is one list head.  Every
; fragment but the last carries a multiple of 8 bytes at an offset that is a
; multiple of 8 (RFC 791, RFC 8200 section 4.5), so every hole that a later
; fragment can still fill starts on an 8-byte boundary and spans at least 8
; bytes; the only short hole is a tail [x, total) with total - x < 8, whose
; descriptor lands in the 8 spare bytes after RA_LIMIT.
;
; Insertion walks the holes in order once: the fragment's bytes that fall
; in a hole are copied with one block move per hole and the hole is split
; into at most a left and a right remainder; the bytes that fall in already
; received data are compared with it.  Identical overlap (a retransmitted
; fragment) is accepted; differing overlap, a length that contradicts the
; known total, or data beyond the total discards the whole datagram, the
; policy of RFC 5722 (IPv6) applied to IPv4 as well, which closes the
; overlapping-fragment ambiguity attack (Shankar and Paxson, "Active
; Mapping", IEEE S&P 2003).  Cost per fragment: O(holes + fragment bytes);
; the hole count is bounded by the fragments received.
;
; Alternatives rejected: a per-byte bitmap (the previous IPv4/IPv6 code,
; O(bytes) bit operations and byte copies per fragment, 1/8 extra memory and
; no conflict detection) and an interval tree (O(log h) but more state, for
; hole counts that are tiny in practice).

format ELF64
use64

include 'reassembly.inc'

public reasm_find
public reasm_insert
public reasm_expire

section '.text' executable

; Contract in reassembly.inc.
reasm_find:
    push rbx
    push r12
    mov r8, rdi
    mov r9d, esi
    mov r10, rdx
    mov r11, rcx
    ; Pass 1: an active slot with this key, wherever it is in the array.
    mov rbx, r8
    mov r12d, r9d
.match:
    test r12d, r12d
    jz .claim
    cmp byte [rbx + RA_ACTIVE], 0
    je .match_next
    lea rdi, [rbx + RA_KEY]
    mov rsi, r10
    mov ecx, RA_KEY_BYTES / 8
    repe cmpsq
    je .found
.match_next:
    add rbx, RA_SIZE
    dec r12d
    jmp .match
.claim:
    ; Pass 2: the first inactive slot.
    mov rbx, r8
    mov r12d, r9d
.free:
    test r12d, r12d
    jz .none
    cmp byte [rbx + RA_ACTIVE], 0
    je .new
    add rbx, RA_SIZE
    dec r12d
    jmp .free
.new:
    lea rdi, [rbx + RA_KEY]
    mov rsi, r10
    mov ecx, RA_KEY_BYTES / 8
    rep movsq
    mov byte [rbx + RA_ACTIVE], 1
    mov byte [rbx + RA_FRESH], 1
    mov dword [rbx + RA_TOTAL], RA_UNKNOWN
    mov dword [rbx + RA_HIGH], 0
    mov dword [rbx + RA_HEAD], 0
    mov [rbx + RA_TIME], r11
.found:
    mov rax, rbx
    pop r12
    pop rbx
    ret
.none:
    xor eax, eax
    pop r12
    pop rbx
    ret

; Contract in reassembly.inc.
; Registers: rbx slot, rbp buffer, r12 fragment data, r13d fragment start f,
; r14d fragment end e, r15d position (next fragment byte to account for),
; r9 address of the link that points at the current hole, r10d start of the
; received region before the current hole.
reasm_insert:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov r13d, ecx
    mov r14d, ecx
    add r14d, edx
    jc .drop
    test edx, edx
    jz .drop
    test r13d, 7
    jnz .drop
    cmp r14d, RA_LIMIT
    ja .drop
    mov rbp, [rbx + RA_BUF]
    cmp byte [rbx + RA_FRESH], 0
    je .listed
    mov byte [rbx + RA_FRESH], 0
    mov dword [rbp], RA_INF         ; one hole [0, infinity)
    mov dword [rbp + 4], RA_NONE
.listed:
    test r8d, r8d
    jz .last
    test edx, 7
    jnz .drop                       ; only the last fragment may be ragged
    cmp dword [rbx + RA_TOTAL], RA_UNKNOWN
    je .high
    cmp r14d, [rbx + RA_TOTAL]
    ja .drop
    jmp .high
.last:
    cmp dword [rbx + RA_TOTAL], RA_UNKNOWN
    je .first_last
    cmp r14d, [rbx + RA_TOTAL]
    jne .drop
    jmp .high
.first_last:
    cmp r14d, [rbx + RA_HIGH]
    jb .drop                        ; data already received beyond the end
    mov [rbx + RA_TOTAL], r14d
    ; Close the open-ended hole at the total: it is the last in the list.
    lea r9, [rbx + RA_HEAD]
.to_tail:
    mov eax, [r9]
    cmp eax, RA_NONE
    je .high
    cmp dword [rbp + rax], RA_INF
    je .tail
    lea r9, [rbp + rax + 4]
    jmp .to_tail
.tail:
    cmp eax, r14d
    jb .shorten
    mov ecx, [rbp + rax + 4]        ; empty: unlink it
    mov [r9], ecx
    jmp .high
.shorten:
    mov [rbp + rax], r14d
.high:
    cmp r14d, [rbx + RA_HIGH]
    jbe .walk
    mov [rbx + RA_HIGH], r14d
.walk:
    mov r15d, r13d
    lea r9, [rbx + RA_HEAD]
    xor r10d, r10d
.hole:
    mov eax, [r9]                   ; hole start hs, or RA_NONE
    mov r11d, RA_INF                ; hole end he
    mov r8d, RA_NONE                ; next hole
    cmp eax, RA_NONE
    je .data
    mov r11d, [rbp + rax]
    mov r8d, [rbp + rax + 4]
.data:
    ; Received region [r10d, hs) against [pos, e): compare.
    mov ecx, r15d
    cmp ecx, r10d
    jae .d_lo
    mov ecx, r10d
.d_lo:
    mov edx, r14d
    cmp edx, eax
    jbe .d_hi
    mov edx, eax
.d_hi:
    cmp ecx, edx
    jae .in_hole
    mov [rsp], eax
    lea rdi, [rbp + rcx]
    mov esi, ecx
    sub esi, r13d
    add rsi, r12
    mov r15d, edx
    sub edx, ecx
    mov ecx, edx
    repe cmpsb
    jne .drop                       ; conflicting overlap
    mov eax, [rsp]
.in_hole:
    cmp r15d, r14d
    jae .placed
    cmp eax, RA_NONE
    je .placed
    ; Hole [hs, he) against [pos, e): copy and split.
    mov ecx, r15d                   ; a = max(pos, hs)
    cmp ecx, eax
    jae .h_lo
    mov ecx, eax
.h_lo:
    mov edx, r14d                   ; b = min(e, he)
    cmp edx, r11d
    jbe .h_hi
    mov edx, r11d
.h_hi:
    cmp ecx, edx
    jb .fill
    lea r9, [rbp + rax + 4]         ; no bytes here: keep the hole
    jmp .advance
.fill:
    mov [rsp], eax
    mov r15d, edx
    lea rdi, [rbp + rcx]
    mov esi, ecx
    sub esi, r13d
    add rsi, r12
    sub edx, ecx
    xchg ecx, edx
    rep movsb                       ; edx = a
    mov eax, [rsp]
    cmp edx, eax
    ja .left
    ; No left remainder.
    cmp r15d, r11d
    jb .right_only
    mov [r9], r8d                   ; hole filled: unlink it
    jmp .advance
.right_only:
    mov [rbp + r15], r11d
    mov [rbp + r15 + 4], r8d
    mov [r9], r15d
    lea r9, [rbp + r15 + 4]
    jmp .advance
.left:
    mov [rbp + rax], edx            ; left [hs, a)
    cmp r15d, r11d
    jb .both
    mov [rbp + rax + 4], r8d
    lea r9, [rbp + rax + 4]
    jmp .advance
.both:
    mov [rbp + r15], r11d           ; right [b, he)
    mov [rbp + r15 + 4], r8d
    mov [rbp + rax + 4], r15d
    lea r9, [rbp + r15 + 4]
.advance:
    mov r10d, r11d                  ; received data resumes at he
    cmp r10d, RA_INF
    je .placed
    jmp .hole
.placed:
    cmp dword [rbx + RA_HEAD], RA_NONE
    jne .pending
    cmp dword [rbx + RA_TOTAL], RA_UNKNOWN
    je .pending
    mov byte [rbx + RA_ACTIVE], 0
    mov edx, [rbx + RA_TOTAL]
    mov eax, RA_DONE
    jmp .out
.pending:
    xor eax, eax
    jmp .out
.drop:
    mov byte [rbx + RA_ACTIVE], 0
    mov eax, RA_DROP
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Contract in reassembly.inc.
reasm_expire:
    mov r8, -1
.slot:
    test esi, esi
    jz .out
    cmp byte [rdi + RA_ACTIVE], 0
    je .next
    mov rax, rdx
    sub rax, [rdi + RA_TIME]
    cmp rax, rcx
    jb .live
    mov byte [rdi + RA_ACTIVE], 0
    jmp .next
.live:
    mov rax, [rdi + RA_TIME]
    add rax, rcx
    cmp rax, r8
    cmovb r8, rax
.next:
    add rdi, RA_SIZE
    dec esi
    jmp .slot
.out:
    mov rax, r8
    ret
