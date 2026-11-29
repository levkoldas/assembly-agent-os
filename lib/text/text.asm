; text.asm - Thompson/Pike regex search over a piece-tree root.
;
; The document representation is lib/text/piece_tree.asm; UTF-8 scalar
; routines are owned by lib/text/utf8.asm, grapheme clusters by
; lib/text/unicode_grapheme.asm and literal byte search by lib/text/kmp_u8.asm.
;
; Conventions: System V register arguments RDI, RSI, RDX, RCX, R8, R9; result
; in RAX (plus RDX for match spans); RBX, RBP, R12-R15 preserved.  All storage
; is caller supplied; this file owns no writable data.
;
; Regex
; -----
; Bounded Thompson NFA (Thompson, CACM 1968; Cox, "Regular Expression
; Matching Can Be Simple And Fast", 2007 [S17]).  Supported syntax: literal
; bytes, escaping with '\', '.', character classes with ranges and '^'
; negation, '*', '+', '?', '|', grouping, and '^'/'$' only at the absolute
; pattern boundaries.  The engine simulates all active states at once with
; epsilon-closure deduplication (Pike style, start tags retained for
; leftmost-longest matching) and inserts the start thread during the same
; forward scan, so unanchored search is one pass.  It uses no backtracking.
; Input bytes come from a piece-tree span cursor (pt_seek/pt_next_span): the
; document is never flattened and matches may cross piece and chunk
; boundaries.  PATTERN_LIMIT bytes, REGEX_MAX_STATES NFA states and
; REGEX_MAX_CLASSES classes are accepted; anything larger is rejected before
; matching.
;
; Public entry points
; -------------------
;   text_regex_search(root,pat,patlen,start,scratch,scratch_bytes)
;       -> rax match start, rdx match end (exclusive); rax = -1 no match;
;          rax = -2 malformed pattern / budget exceeded.  Whole-match span
;          only.  The root must stay retained for the call; the cursor lives
;          on the stack.
;   text_regex_scratch_bytes() -> rax
;   text_self_test(workspace) -> eax 0 pass, else failing test id
;   text_self_test_workspace_bytes() -> rax workspace bytes required
;
; Complexity: O(text * states) time, O(states) scratch, plus O(B log_B p)
; to position the cursor and O(1) amortized per byte to advance it.
; --------------------------------------------------------------------------

format ELF64
use64

include 'defs.inc'
include 'lib/text/piece_tree.inc'

extrn pt_seek
extrn pt_next_span
if defined BOOT_DIAGNOSTICS
extrn utf8_valid
extrn utf8_decode
extrn utf8_encode
extrn utf8_count
extrn pt_pool_init
extrn pt_pool_add_nodes
extrn pt_pool_add_chunk
extrn pt_pool_seal
extrn pt_empty
extrn pt_insert
extrn pt_release
end if

public text_regex_search
public text_regex_scratch_bytes
if defined BOOT_DIAGNOSTICS
public text_self_test
public text_self_test_workspace_bytes
end if

; regex limits and scratch layout (all offsets from the caller buffer)
REGEX_MAX_STATES  = 256
REGEX_MAX_CLASSES = 8
PATTERN_LIMIT     = 256

RXS_STATES     = 0                                   ; 16 bytes each
RXS_CLASSES    = RXS_STATES + REGEX_MAX_STATES * 16  ; 32 bytes each
RXS_CLIST      = RXS_CLASSES + REGEX_MAX_CLASSES * 32
RXS_NLIST      = RXS_CLIST + REGEX_MAX_STATES * 16
RXS_SEEN       = RXS_NLIST + REGEX_MAX_STATES * 16    ; u64 per state
RXS_SLOT       = RXS_SEEN + REGEX_MAX_STATES * 8      ; u32 per state
RX_STACK_ENTRIES = REGEX_MAX_STATES * 4
RXS_STACK      = RXS_SLOT + REGEX_MAX_STATES * 4      ; 16 bytes per entry
RXS_PATCHNEXT  = RXS_STACK + RX_STACK_ENTRIES * 16
REGEX_SCRATCH_BYTES = RXS_PATCHNEXT + REGEX_MAX_STATES * 2 * 4

if defined BOOT_DIAGNOSTICS
; self-test workspace layout (offsets from the caller pointer, 64-aligned)
TSW_POOL       = 0
TSW_ROOT       = PTP_SIZE
TSW_NODES      = 128
TSW_NODE_BYTES = 64 * PT_NODE_BYTES + 2 * PT_NODE_ALIGN
TSW_CHUNK      = TSW_NODES + TSW_NODE_BYTES
TSW_CHUNK_BYTES = PT_CHUNK_SLOT + 64
TSW_BUF2       = TSW_CHUNK + TSW_CHUNK_BYTES
TSW_SCRATCH    = TSW_BUF2 + 320
TEXT_SELF_TEST_WORKSPACE = (TSW_SCRATCH + REGEX_SCRATCH_BYTES + 63) and -64

assert TSW_ROOT + 8 <= TSW_NODES
assert TSW_CHUNK mod 64 = 0 & TSW_SCRATCH mod 16 = 0
end if

; NFA instruction opcodes
RX_CHAR        = 0
RX_ANY         = 1
RX_CLASS       = 2
RX_SPLIT       = 3
RX_JMP         = 4
RX_MATCH       = 5

; instruction layout
RI_OP          = 0
RI_OUT1        = 4
RI_OUT2        = 8
RI_ARG         = 12
RI_SZ          = 16

; parser context (stack allocated by text_regex_search)
RC_PAT         = 0
RC_LEN         = 8
RC_POS         = 16
RC_NSTATES     = 24
RC_NCLASSES    = 32
RC_STATES      = 40
RC_CLASSES     = 48
RC_PATCHNEXT   = 56
RC_ERR         = 64
RC_ANCHOR_S    = 72
RC_ANCHOR_E    = 80
RC_DEPTH       = 88
RC_SCRATCH     = 96
RC_START       = 104
RC_SZ          = 112

section '.text' executable

; -------------------------------------------------------------- regex -----
; rx_alloc_state: rdi ctx, esi opcode, edx arg -> eax state index or -1
rx_alloc_state:
    mov rax, [rdi + RC_NSTATES]
    cmp rax, REGEX_MAX_STATES
    jae .fail
    mov r10, rax
    lea r8, [rax + 1]
    mov [rdi + RC_NSTATES], r8
    mov r9, [rdi + RC_STATES]
    shl rax, 4
    add r9, rax
    mov [r9 + RI_OP], esi
    mov dword [r9 + RI_OUT1], -1
    mov dword [r9 + RI_OUT2], -1
    mov [r9 + RI_ARG], edx
    mov r11, [rdi + RC_PATCHNEXT]
    mov dword [r11 + r10 * 8], -1
    mov dword [r11 + r10 * 8 + 4], -1
    mov eax, r10d
    ret
.fail:
    mov eax, -1
    ret

; rx_patch: rdi ctx, rsi patch-list head slot (-1 empty), edx target state
rx_patch:
    mov r8, [rdi + RC_PATCHNEXT]
.loop:
    cmp rsi, -1
    je .done
    movsxd r11, dword [r8 + rsi * 4]
    mov rcx, rsi
    and ecx, 1
    shr rsi, 1
    mov r9, [rdi + RC_STATES]
    shl rsi, 4
    add r9, rsi
    test ecx, ecx
    jnz .out2
    mov [r9 + RI_OUT1], edx
    jmp .next
.out2:
    mov [r9 + RI_OUT2], edx
.next:
    mov rsi, r11
    jmp .loop
.done:
    ret

; rx_class_byte: rdi pattern, rsi length, rdx &position -> rax byte or -1
rx_class_byte:
    mov rax, [rdx]
    cmp rax, rsi
    jae .fail
    movzx ecx, byte [rdi + rax]
    inc rax
    cmp ecx, '\'
    jne .plain
    cmp rax, rsi
    jae .fail
    movzx ecx, byte [rdi + rax]
    inc rax
    cmp ecx, 'n'
    jne .t
    mov ecx, 10
    jmp .plain
.t:
    cmp ecx, 't'
    jne .r
    mov ecx, 9
    jmp .plain
.r:
    cmp ecx, 'r'
    jne .plain
    mov ecx, 13
.plain:
    mov [rdx], rax
    movzx eax, cl
    ret
.fail:
    mov rax, -1
    ret

; rx_parse_atom: rdi ctx -> rax start, rdx out-list head, rcx out-list tail
rx_parse_atom:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov rax, [r12 + RC_POS]
    cmp rax, [r12 + RC_LEN]
    jae .err
    mov r13, [r12 + RC_PAT]
    movzx ebx, byte [r13 + rax]
    cmp ebx, '('
    je .group
    cmp ebx, '['
    je .class
    cmp ebx, '.'
    je .dot
    cmp ebx, '\'
    je .escape
    cmp ebx, '^'
    je .anchor_s
    cmp ebx, '$'
    je .anchor_e
    cmp ebx, ')'
    je .err
    cmp ebx, '|'
    je .err
    cmp ebx, '*'
    je .err
    cmp ebx, '+'
    je .err
    cmp ebx, '?'
    je .err
    ; literal byte
    inc rax
    mov [r12 + RC_POS], rax
    mov rdi, r12
    mov esi, RX_CHAR
    mov edx, ebx
    call rx_alloc_state
    jmp .frag
.dot:
    inc rax
    mov [r12 + RC_POS], rax
    mov rdi, r12
    mov esi, RX_ANY
    xor edx, edx
    call rx_alloc_state
    jmp .frag
.escape:
    inc rax
    cmp rax, [r12 + RC_LEN]
    jae .err
    movzx ebx, byte [r13 + rax]
    inc rax
    mov [r12 + RC_POS], rax
    cmp ebx, 'n'
    jne .esc_t
    mov ebx, 10
    jmp .esc_emit
.esc_t:
    cmp ebx, 't'
    jne .esc_r
    mov ebx, 9
    jmp .esc_emit
.esc_r:
    cmp ebx, 'r'
    jne .esc_emit
    mov ebx, 13
.esc_emit:
    mov rdi, r12
    mov esi, RX_CHAR
    mov edx, ebx
    call rx_alloc_state
    jmp .frag
.anchor_s:
    test rax, rax
    jnz .err
    mov qword [r12 + RC_ANCHOR_S], 1
    inc rax
    mov [r12 + RC_POS], rax
    mov rdi, r12
    mov esi, RX_JMP
    xor edx, edx
    call rx_alloc_state
    jmp .frag
.anchor_e:
    mov rcx, [r12 + RC_LEN]
    dec rcx
    cmp rax, rcx
    jne .err
    mov qword [r12 + RC_ANCHOR_E], 1
    inc rax
    mov [r12 + RC_POS], rax
    mov rdi, r12
    mov esi, RX_JMP
    xor edx, edx
    call rx_alloc_state
    jmp .frag
.group:
    inc rax
    mov [r12 + RC_POS], rax
    mov rcx, [r12 + RC_DEPTH]
    inc rcx
    cmp rcx, 32
    ja .err
    mov [r12 + RC_DEPTH], rcx
    mov rdi, r12
    call rx_parse_alt
    cmp qword [r12 + RC_ERR], 0
    jne .err
    mov r15, rax
    mov r14, rdx
    mov rbx, rcx
    mov rcx, [r12 + RC_POS]
    cmp rcx, [r12 + RC_LEN]
    jae .err
    mov r10, [r12 + RC_PAT]
    cmp byte [r10 + rcx], ')'
    jne .err
    inc rcx
    mov [r12 + RC_POS], rcx
    dec qword [r12 + RC_DEPTH]
    mov rax, r15
    mov rdx, r14
    mov rcx, rbx
    jmp .out
.class:
    mov rdi, r12
    call rx_parse_class
    cmp qword [r12 + RC_ERR], 0
    jne .err
    jmp .out
.frag:
    cmp eax, -1
    je .err
    mov r10d, eax
    mov rax, r10
    mov rdx, r10
    shl rdx, 1
    mov rcx, rdx
    jmp .out
.err:
    mov qword [r12 + RC_ERR], 1
    mov rax, -1
    mov rdx, -1
    mov rcx, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rx_parse_repeat: rdi ctx -> fragment
rx_parse_repeat:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    call rx_parse_atom
    cmp qword [r12 + RC_ERR], 0
    jne .out
    mov r13, rax                    ; start
    mov r14, rdx                    ; head
    mov r15, rcx                    ; tail
    mov rax, [r12 + RC_POS]
    cmp rax, [r12 + RC_LEN]
    jae .ret
    mov rbx, [r12 + RC_PAT]
    movzx ebx, byte [rbx + rax]
    cmp ebx, '*'
    je .star
    cmp ebx, '+'
    je .plus
    cmp ebx, '?'
    je .opt
.ret:
    mov rax, r13
    mov rdx, r14
    mov rcx, r15
    jmp .out
.star:
    inc rax
    mov [r12 + RC_POS], rax
    mov rdi, r12
    mov esi, RX_SPLIT
    xor edx, edx
    call rx_alloc_state
    cmp eax, -1
    je .err
    mov ebx, eax
    ; split.out1 = body start, out2 stays dangling
    mov r9, [r12 + RC_STATES]
    mov r10d, ebx
    shl r10, 4
    add r9, r10
    mov [r9 + RI_OUT1], r13d
    ; body exits -> split
    mov rdi, r12
    mov rsi, r14
    mov edx, ebx
    call rx_patch
    mov rax, rbx
    mov rdx, rbx
    shl rdx, 1
    or rdx, 1
    mov rcx, rdx
    jmp .out
.plus:
    inc rax
    mov [r12 + RC_POS], rax
    mov rdi, r12
    mov esi, RX_SPLIT
    xor edx, edx
    call rx_alloc_state
    cmp eax, -1
    je .err
    mov ebx, eax
    mov r9, [r12 + RC_STATES]
    mov r10d, ebx
    shl r10, 4
    add r9, r10
    mov [r9 + RI_OUT1], r13d
    mov rdi, r12
    mov rsi, r14
    mov edx, ebx
    call rx_patch
    mov rax, r13
    mov rdx, rbx
    shl rdx, 1
    or rdx, 1
    mov rcx, rdx
    jmp .out
.opt:
    inc rax
    mov [r12 + RC_POS], rax
    mov rdi, r12
    mov esi, RX_SPLIT
    xor edx, edx
    call rx_alloc_state
    cmp eax, -1
    je .err
    mov ebx, eax
    mov r9, [r12 + RC_STATES]
    mov r10d, ebx
    shl r10, 4
    add r9, r10
    mov [r9 + RI_OUT1], r13d
    ; body exits and the split's exit both continue after the optional atom
    mov rax, rbx
    shl rax, 1
    or rax, 1                       ; split out2 slot
    mov r10, [r12 + RC_PATCHNEXT]
    mov [r10 + r15 * 4], eax
    mov rax, rbx
    mov rdx, r14
    mov rcx, rax
    shl rcx, 1
    or rcx, 1
    jmp .out
.err:
    mov qword [r12 + RC_ERR], 1
    mov rax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rx_parse_concat: rdi ctx -> fragment
rx_parse_concat:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    xor r13d, r13d                  ; have fragment
    xor r14d, r14d                  ; aggregate start
    xor r15d, r15d                  ; aggregate head
    xor ebx, ebx                    ; aggregate tail
.loop:
    mov rax, [r12 + RC_POS]
    cmp rax, [r12 + RC_LEN]
    jae .done
    mov rcx, [r12 + RC_PAT]
    movzx ecx, byte [rcx + rax]
    cmp ecx, ')'
    je .done
    cmp ecx, '|'
    je .done
    mov rdi, r12
    call rx_parse_repeat
    cmp qword [r12 + RC_ERR], 0
    jne .err
    test r13d, r13d
    jnz .append
    mov r14, rax
    mov r15, rdx
    mov rbx, rcx
    mov r13d, 1
    jmp .loop
.append:
    ; previous exits continue at the new fragment's start
    push rax
    push rdx
    push rcx
    mov rdi, r12
    mov rsi, r15
    mov edx, eax
    call rx_patch
    pop rcx
    pop rdx
    pop rax
    mov r15, rdx                    ; new dangling head
    mov rbx, rcx                    ; new dangling tail
    jmp .loop
.done:
    test r13d, r13d
    jnz .ret
    ; empty concat: epsilon jump
    mov rdi, r12
    mov esi, RX_JMP
    xor edx, edx
    call rx_alloc_state
    cmp eax, -1
    je .err
    mov r10d, eax
    mov rax, r10
    mov rdx, r10
    shl rdx, 1
    mov rcx, rdx
    jmp .out
.ret:
    mov rax, r14
    mov rdx, r15
    mov rcx, rbx
    jmp .out
.err:
    mov qword [r12 + RC_ERR], 1
    mov rax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; rx_parse_alt: rdi ctx -> fragment
rx_parse_alt:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 48
    mov r12, rdi
    call rx_parse_concat
    cmp qword [r12 + RC_ERR], 0
    jne .err
    mov [rsp + 0], rax
    mov [rsp + 8], rdx
    mov [rsp + 16], rcx
.altloop:
    mov rax, [r12 + RC_POS]
    cmp rax, [r12 + RC_LEN]
    jae .done
    mov rcx, [r12 + RC_PAT]
    cmp byte [rcx + rax], '|'
    jne .done
    inc rax
    mov [r12 + RC_POS], rax
    mov rdi, r12
    call rx_parse_concat
    cmp qword [r12 + RC_ERR], 0
    jne .err
    mov [rsp + 24], rax
    mov [rsp + 32], rdx
    mov [rsp + 40], rcx
    mov rdi, r12
    mov esi, RX_SPLIT
    xor edx, edx
    call rx_alloc_state
    cmp eax, -1
    je .err
    mov ebx, eax
    mov r9, [r12 + RC_STATES]
    mov r10d, ebx
    shl r10, 4
    add r9, r10
    mov rax, [rsp + 0]
    mov [r9 + RI_OUT1], eax
    mov rax, [rsp + 24]
    mov [r9 + RI_OUT2], eax
    ; union of dangling lists: left then right
    mov r13, [rsp + 8]
    mov r14, [rsp + 16]
    mov r15, [rsp + 32]
    mov rbp, [rsp + 40]
    mov r8, [r12 + RC_PATCHNEXT]
    mov [r8 + r14 * 4], r15d
    mov rax, rbx                    ; start = split
    mov rdx, r13                    ; head = left head
    mov rcx, rbp                    ; tail = right tail
    mov [rsp + 0], rax
    mov [rsp + 8], rdx
    mov [rsp + 16], rcx
    jmp .altloop
.done:
    mov rax, [rsp + 0]
    mov rdx, [rsp + 8]
    mov rcx, [rsp + 16]
    jmp .out
.err:
    mov qword [r12 + RC_ERR], 1
    mov rax, -1
.out:
    add rsp, 48
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; rx_parse_class: rdi ctx -> fragment
rx_parse_class:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov rax, [r12 + RC_NCLASSES]
    cmp rax, REGEX_MAX_CLASSES
    jae .err
    mov r8, [r12 + RC_CLASSES]
    mov rcx, rax
    shl rcx, 5
    add r8, rcx
    mov rbx, r8                     ; bitmap
    mov rdi, rbx
    xor eax, eax
    mov ecx, 4
    rep stosq
    xor r13d, r13d                  ; negated
    xor ebp, ebp                    ; have member
    mov rax, [r12 + RC_POS]
    inc rax                         ; skip '['
    mov [r12 + RC_POS], rax
    cmp rax, [r12 + RC_LEN]
    jae .err
    mov rcx, [r12 + RC_PAT]
    cmp byte [rcx + rax], '^'
    jne .cstart
    mov r13d, 1
    inc rax
    mov [r12 + RC_POS], rax
.cstart:
    mov rax, [r12 + RC_POS]
    cmp rax, [r12 + RC_LEN]
    jae .err
    mov rcx, [r12 + RC_PAT]
    movzx eax, byte [rcx + rax]
    cmp eax, ']'
    jne .member
    test ebp, ebp
    jz .member                      ; leading ']' is a literal member
    jmp .close
.member:
    mov rdi, [r12 + RC_PAT]
    mov rsi, [r12 + RC_LEN]
    lea rdx, [r12 + RC_POS]
    call rx_class_byte
    cmp rax, -1
    je .err
    mov r15, rax                    ; first endpoint
    ; range?
    mov rcx, [r12 + RC_POS]
    cmp rcx, [r12 + RC_LEN]
    jae .single
    mov rdx, [r12 + RC_PAT]
    cmp byte [rdx + rcx], '-'
    jne .single
    lea r8, [rcx + 1]
    cmp r8, [r12 + RC_LEN]
    jae .single
    cmp byte [rdx + r8], ']'
    je .single
    ; consume '-'
    inc rcx
    mov [r12 + RC_POS], rcx
    mov rdi, [r12 + RC_PAT]
    mov rsi, [r12 + RC_LEN]
    lea rdx, [r12 + RC_POS]
    call rx_class_byte
    cmp rax, -1
    je .err
    cmp r15, rax
    ja .err
    mov r14, rax                    ; last endpoint
.rloop:
    bts qword [rbx], r15
    cmp r15, r14
    jae .rdone
    inc r15
    jmp .rloop
.rdone:
    mov ebp, 1
    jmp .cstart
.single:
    bts qword [rbx], r15
    mov ebp, 1
    jmp .cstart
.close:
    mov rax, [r12 + RC_POS]
    inc rax
    mov [r12 + RC_POS], rax
    test ebp, ebp
    jz .err
    test r13d, r13d
    jz .noclassneg
    xor ecx, ecx
.inv:
    cmp ecx, 4
    jae .noclassneg
    mov rax, [rbx + rcx * 8]
    not rax
    mov [rbx + rcx * 8], rax
    inc ecx
    jmp .inv
.noclassneg:
    mov rax, [r12 + RC_NCLASSES]
    mov r10, rax
    inc rax
    mov [r12 + RC_NCLASSES], rax
    mov rdi, r12
    mov esi, RX_CLASS
    mov edx, r10d
    call rx_alloc_state
    cmp eax, -1
    je .err
    mov r10d, eax
    mov rax, r10
    mov rdx, r10
    shl rdx, 1
    mov rcx, rdx
    jmp .out
.err:
    mov qword [r12 + RC_ERR], 1
    mov rax, -1
    mov rdx, -1
    mov rcx, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; rx_add_thread: rdi ctx, rsi list, rdx &count, rcx pc, r8 start offset
; Epsilon closure with a shared seen[] array; a smaller start tag replaces a
; larger one in place, so each state appears at most once in the list.
rx_add_thread:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov rbx, [r12 + RC_SCRATCH]
    lea r15, [rbx + RXS_SEEN]
    lea rbp, [rbx + RXS_SLOT]
    lea rbx, [rbx + RXS_STACK]
    xor r10d, r10d                  ; stack pointer
    mov [rbx], rcx
    mov [rbx + 8], r8
    inc r10
.loop:
    test r10, r10
    jz .done
    dec r10
    mov rax, r10
    shl rax, 4
    add rax, rbx
    mov r11, [rax]                  ; pc
    mov r9, [rax + 8]               ; start
    cmp r11, -1
    je .loop
    mov rax, [r12 + RC_STATES]
    mov rdx, r11
    shl rdx, 4
    add rax, rdx                    ; instruction
    mov rdx, [r15 + r11 * 8]
    test rdx, rdx
    jnz .improve
    ; first time this state is reached in this closure
    lea rcx, [r9 + 1]
    mov [r15 + r11 * 8], rcx
    mov ecx, [rax + RI_OP]
    cmp ecx, RX_SPLIT
    jb .append
    cmp ecx, RX_MATCH
    je .append
    jmp .push
.improve:
    dec rdx
    cmp r9, rdx
    jae .loop                       ; existing start is at least as good
    lea rcx, [r9 + 1]
    mov [r15 + r11 * 8], rcx
    mov ecx, [rax + RI_OP]
    cmp ecx, RX_SPLIT
    jb .update
    cmp ecx, RX_MATCH
    je .update
    jmp .push
.append:
    mov rdx, [r14]                  ; count
    cmp rdx, REGEX_MAX_STATES
    jae .loop
    lea rcx, [rdx + 1]
    mov [r14], rcx
    mov rcx, rdx
    shl rcx, 4
    add rcx, r13
    mov [rcx], r11
    mov [rcx + 8], r9
    mov [rbp + r11 * 4], edx
    jmp .loop
.update:
    mov edx, [rbp + r11 * 4]
    shl rdx, 4
    add rdx, r13
    mov [rdx + 8], r9
    jmp .loop
.push:
    mov ecx, [rax + RI_OP]
    cmp ecx, RX_SPLIT
    je .push_split
    cmp ecx, RX_JMP
    jne .loop
    cmp r10, RX_STACK_ENTRIES
    jae .loop
    movsxd rcx, dword [rax + RI_OUT1]
    mov rdx, r10
    shl rdx, 4
    add rdx, rbx
    mov [rdx], rcx
    mov [rdx + 8], r9
    inc r10
    jmp .loop
.push_split:
    lea rdx, [r10 + 2]
    cmp rdx, RX_STACK_ENTRIES
    ja .loop
    movsxd rcx, dword [rax + RI_OUT1]
    mov rdx, r10
    shl rdx, 4
    add rdx, rbx
    mov [rdx], rcx
    mov [rdx + 8], r9
    inc r10
    movsxd rcx, dword [rax + RI_OUT2]
    mov rdx, r10
    shl rdx, 4
    add rdx, rbx
    mov [rdx], rcx
    mov [rdx + 8], r9
    inc r10
    jmp .loop
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rx_match: rdi ctx, rsi root, rdx start offset -> rax start, rdx end or -1
; Leftmost-longest Pike simulation over a piece-tree span cursor.
L_CLIST        = 0
L_NLIST        = 8
L_CLISTN       = 16
L_NLISTN       = 24
L_BESTS        = 32
L_BESTE        = 40
L_POS          = 48
L_BYTE         = 56
L_SPTR         = 64                ; unread bytes of the current span
L_SLEN         = 72
L_CUR          = 80
L_FRAME        = L_CUR + PTC_SIZE + 8

rx_match:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_FRAME
    mov r12, rdi
    mov r13, rsi
    mov r14, [r12 + RC_STATES]
    mov r15, [r12 + RC_CLASSES]
    mov rbx, [r12 + RC_SCRATCH]
    lea rax, [rbx + RXS_CLIST]
    mov [rsp + L_CLIST], rax
    lea rax, [rbx + RXS_NLIST]
    mov [rsp + L_NLIST], rax
    mov qword [rsp + L_CLISTN], 0
    mov qword [rsp + L_BESTS], -1
    mov qword [rsp + L_BESTE], -1
    mov [rsp + L_POS], rdx
    mov rdi, r13
    mov rsi, rdx
    lea rdx, [rsp + L_CUR]
    call pt_seek
    test eax, eax
    jnz .nomatch
    mov qword [rsp + L_SLEN], 0
.posloop:
    ; seen[] reflects the current list, then optionally a new start thread
    lea rdi, [rbx + RXS_SEEN]
    xor eax, eax
    mov rcx, [r12 + RC_NSTATES]
    rep stosq
    mov r8, [rsp + L_CLIST]
    mov r9, [rsp + L_CLISTN]
    xor ecx, ecx
.seed:
    cmp rcx, r9
    jae .seeded
    mov rax, rcx
    shl rax, 4
    add rax, r8
    mov rdx, [rax]
    mov r10, [rax + 8]
    inc r10
    mov [rbx + RXS_SEEN + rdx * 8], r10
    inc rcx
    jmp .seed
.seeded:
    cmp qword [r12 + RC_ANCHOR_S], 0
    je .add_any
    cmp qword [rsp + L_POS], 0
    jne .scan
    xor r8d, r8d
    jmp .add
.add_any:
    mov r8, [rsp + L_POS]
.add:
    mov rdi, r12
    mov rsi, [rsp + L_CLIST]
    lea rdx, [rsp + L_CLISTN]
    mov ecx, [r12 + RC_START]
    call rx_add_thread
.scan:
    mov r8, [rsp + L_CLIST]
    mov r9, [rsp + L_CLISTN]
    xor ecx, ecx
.mloop:
    cmp rcx, r9
    jae .mdone
    mov r10, rcx
    shl r10, 4
    add r10, r8
    mov rax, [r10]                  ; pc
    mov r11, [r10 + 8]              ; tagged start
    mov rdx, rax
    shl rdx, 4
    add rdx, r14
    cmp dword [rdx + RI_OP], RX_MATCH
    jne .mnext
    cmp qword [r12 + RC_ANCHOR_E], 0
    je .candidate
    mov rdx, [r13 + PTN_BYTES]
    cmp [rsp + L_POS], rdx
    jne .mnext
.candidate:
    mov rdx, [rsp + L_BESTS]
    cmp rdx, -1
    je .setbest
    cmp r11, rdx
    jb .setbest
    ja .mnext
    mov rdx, [rsp + L_BESTE]
    cmp [rsp + L_POS], rdx
    jbe .mnext
.setbest:
    mov [rsp + L_BESTS], r11
    mov rax, [rsp + L_POS]
    mov [rsp + L_BESTE], rax
.mnext:
    inc rcx
    jmp .mloop
.mdone:
    mov rax, [rsp + L_POS]
    cmp rax, [r13 + PTN_BYTES]
    jae .finish
    ; fetch the next byte and build the next list
    cmp qword [rsp + L_SLEN], 0
    jne .span_byte
    lea rdi, [rsp + L_CUR]
    call pt_next_span
    test rdx, rdx
    jz .finish
    mov [rsp + L_SPTR], rax
    mov [rsp + L_SLEN], rdx
.span_byte:
    mov rdx, [rsp + L_SPTR]
    movzx eax, byte [rdx]
    inc rdx
    mov [rsp + L_SPTR], rdx
    dec qword [rsp + L_SLEN]
    mov [rsp + L_BYTE], rax
    lea rdi, [rbx + RXS_SEEN]
    xor eax, eax
    mov rcx, [r12 + RC_NSTATES]
    rep stosq
    mov qword [rsp + L_NLISTN], 0
    xor ebp, ebp                    ; index
.step:
    mov r8, [rsp + L_CLIST]
    mov r9, [rsp + L_CLISTN]
    cmp rbp, r9
    jae .stepped
    mov r10, rbp
    shl r10, 4
    add r10, r8
    mov rax, [r10]                  ; pc
    mov r11, [r10 + 8]              ; start
    mov rdx, rax
    shl rdx, 4
    add rdx, r14                    ; instruction
    mov ecx, [rdx + RI_OP]
    cmp ecx, RX_CHAR
    je .ischar
    cmp ecx, RX_ANY
    je .isany
    cmp ecx, RX_CLASS
    je .isclass
    jmp .snext
.ischar:
    mov ecx, [rdx + RI_ARG]
    cmp ecx, [rsp + L_BYTE]
    jne .snext
    jmp .emit
.isany:
    cmp dword [rsp + L_BYTE], 10
    je .snext
    jmp .emit
.isclass:
    mov ecx, [rdx + RI_ARG]
    mov rdx, rcx
    shl rdx, 5
    add rdx, r15
    mov ecx, [rsp + L_BYTE]
    bt qword [rdx], rcx
    jnc .snext
.emit:
    ; recover instruction pointer for out1
    mov rdx, rax
    shl rdx, 4
    add rdx, r14
    mov ecx, [rdx + RI_OUT1]
    mov rdi, r12
    mov rsi, [rsp + L_NLIST]
    lea rdx, [rsp + L_NLISTN]
    mov r8, r11
    call rx_add_thread
.snext:
    inc rbp
    jmp .step
.stepped:
    mov rax, [rsp + L_CLIST]
    mov rdx, [rsp + L_NLIST]
    mov [rsp + L_CLIST], rdx
    mov [rsp + L_NLIST], rax
    mov rax, [rsp + L_NLISTN]
    mov [rsp + L_CLISTN], rax
    inc qword [rsp + L_POS]
    jmp .posloop
.finish:
    mov rax, [rsp + L_BESTS]
    mov rdx, [rsp + L_BESTE]
    jmp .out
.nomatch:
    mov rax, -1
    mov rdx, -1
.out:
    add rsp, L_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; text_regex_scratch_bytes -> rax required scratch size
text_regex_scratch_bytes:
    mov eax, REGEX_SCRATCH_BYTES
    ret

; text_regex_search: rdi root, rsi pattern, rdx pattern length, rcx start offset,
;                    r8 scratch, r9 scratch bytes
; -> rax = match start, rdx = match end (exclusive); rax = -1 no match;
;    rax = -2 malformed pattern or budget exceeded.
text_regex_search:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 192
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov rbp, r9
    test r12, r12
    jz .bad
    cmp r14, PATTERN_LIMIT
    ja .bad
    test r14, r14
    jz .patok
    test r13, r13
    jz .bad
.patok:
    test rbx, rbx
    jz .bad
    cmp rbp, REGEX_SCRATCH_BYTES
    jb .bad
    cmp r15, [r12 + PTN_BYTES]
    ja .nomatch
    ; parser context at rsp
    mov [rsp + RC_PAT], r13
    mov [rsp + RC_LEN], r14
    mov qword [rsp + RC_POS], 0
    mov qword [rsp + RC_NSTATES], 0
    mov qword [rsp + RC_NCLASSES], 0
    lea rax, [rbx + RXS_STATES]
    mov [rsp + RC_STATES], rax
    lea rax, [rbx + RXS_CLASSES]
    mov [rsp + RC_CLASSES], rax
    lea rax, [rbx + RXS_PATCHNEXT]
    mov [rsp + RC_PATCHNEXT], rax
    mov qword [rsp + RC_ERR], 0
    mov qword [rsp + RC_ANCHOR_S], 0
    mov qword [rsp + RC_ANCHOR_E], 0
    mov qword [rsp + RC_DEPTH], 0
    mov [rsp + RC_SCRATCH], rbx
    mov rdi, rsp
    call rx_parse_alt
    cmp qword [rsp + RC_ERR], 0
    jne .bad
    mov rcx, [rsp + RC_POS]
    cmp rcx, [rsp + RC_LEN]
    jne .bad
    cmp rax, -1
    je .bad
    mov [rsp + 160], rax            ; fragment start
    mov [rsp + 168], rdx            ; fragment patch head
    mov rdi, rsp
    mov esi, RX_MATCH
    xor edx, edx
    call rx_alloc_state
    cmp eax, -1
    je .bad
    mov r11d, eax
    mov rdi, rsp
    mov rsi, [rsp + 168]
    mov edx, r11d
    push r11
    call rx_patch
    pop r11
    mov rax, [rsp + 160]
    mov [rsp + RC_START], rax
    mov rdi, rsp
    mov rsi, r12
    mov rdx, r15
    call rx_match
    jmp .out
.nomatch:
    mov rax, -1
    mov rdx, -1
    jmp .out
.bad:
    mov rax, -2
    mov rdx, -2
.out:
    add rsp, 192
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

if defined BOOT_DIAGNOSTICS
; ------------------------------------------------------------ self test ---
; mem_eq: rdi a, rsi b, rdx len -> eax 1 equal / 0 different
mem_eq:
    xor eax, eax
    xor ecx, ecx
.l:
    cmp rcx, rdx
    jae .yes
    mov r8b, [rdi + rcx]
    cmp r8b, [rsi + rcx]
    jne .no
    inc rcx
    jmp .l
.yes:
    mov eax, 1
.no:
    ret

; test_init: rdi buffer, rsi length -> rax root holding the bytes, or 0.
; Releases the previous test root.  Call only from text_self_test, with
; r15 = workspace.
test_init:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov rsi, [r15 + TSW_ROOT]
    test rsi, rsi
    jz .fresh
    mov qword [r15 + TSW_ROOT], 0
    lea rdi, [r15 + TSW_POOL]
    call pt_release
.fresh:
    lea rdi, [r15 + TSW_POOL]
    call pt_pool_seal
    lea rdi, [r15 + TSW_POOL]
    call pt_empty
    test rax, rax
    jz .out
    mov [r15 + TSW_ROOT], rax
    lea rdi, [r15 + TSW_POOL]
    mov rsi, rax
    xor edx, edx
    mov rcx, rbx
    mov r8, r12
    call pt_insert
    test eax, eax
    jnz .fail
    mov [r15 + TSW_ROOT], rdx
    mov rax, rdx
    jmp .out
.fail:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; test_regex: rdi root, rsi pat, rdx patlen, rcx start, r8 exp start,
;             r9 exp end -> eax 1 pass / 0 fail
; Call only from text_self_test, with r15 = workspace.
test_regex:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov rbx, r8
    mov rbp, r9
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    lea r8, [r15 + TSW_SCRATCH]
    mov r9, REGEX_SCRATCH_BYTES
    call text_regex_search
    cmp rax, rbx
    jne .no
    cmp rdx, rbp
    jne .no
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; text_self_test_workspace_bytes: -> rax bytes for text_self_test scratch
text_self_test_workspace_bytes:
    mov rax, TEXT_SELF_TEST_WORKSPACE
    ret

; text_self_test: rdi workspace (text_self_test_workspace_bytes() bytes,
; 16-byte aligned) -> eax 0 pass, else failing test id
text_self_test:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r15, rdi                    ; workspace for all test storage
    lea rdi, [r15 + TSW_POOL]
    call pt_pool_init
    mov qword [r15 + TSW_ROOT], 0
    lea rdi, [r15 + TSW_POOL]
    lea rsi, [r15 + TSW_NODES]
    mov edx, TSW_NODE_BYTES
    call pt_pool_add_nodes
    lea rdi, [r15 + TSW_POOL]
    lea rsi, [r15 + TSW_CHUNK]
    mov edx, TSW_CHUNK_BYTES
    call pt_pool_add_chunk

; --- 1: strict UTF-8 rejection -------------------------------------------
    lea rdi, [u_bad1]
    mov esi, 2
    call utf8_valid
    test eax, eax
    jnz .f1
    lea rdi, [u_bad2]
    mov esi, 3
    call utf8_valid
    test eax, eax
    jnz .f1
    lea rdi, [u_bad3]
    mov esi, 4
    call utf8_valid
    test eax, eax
    jnz .f1
    lea rdi, [u_bad4]
    mov esi, 3
    call utf8_valid
    test eax, eax
    jnz .f1
    lea rdi, [u_bad5]
    mov esi, 4
    call utf8_valid
    test eax, eax
    jnz .f1
    lea rdi, [u_bad6]
    mov esi, 2
    call utf8_valid
    test eax, eax
    jnz .f1
    lea rdi, [u_bad7]
    mov esi, 1
    call utf8_valid
    test eax, eax
    jnz .f1
    lea rdi, [u_bad8]
    mov esi, 1
    call utf8_valid
    test eax, eax
    jnz .f1
    lea rdi, [u_bad9]
    mov esi, 1
    call utf8_valid
    test eax, eax
    jnz .f1

; --- 2: decode / encode round trips --------------------------------------
    lea rdi, [u_emoji]
    mov esi, 4
    call utf8_decode
    cmp rax, 0x1F600
    jne .f2
    cmp rdx, 4
    jne .f2
    mov rdi, 0x1F600
    lea rsi, [r15 + TSW_BUF2]
    call utf8_encode
    cmp eax, 4
    jne .f2
    lea rdi, [r15 + TSW_BUF2]
    lea rsi, [u_emoji]
    mov edx, 4
    call mem_eq
    test eax, eax
    jz .f2
    lea rdi, [u_euro]
    mov esi, 3
    call utf8_decode
    cmp rax, 0x20AC
    jne .f2
    mov rdi, 0x20AC
    lea rsi, [r15 + TSW_BUF2]
    call utf8_encode
    cmp eax, 3
    jne .f2
    mov rdi, 0xD800
    lea rsi, [r15 + TSW_BUF2]
    call utf8_encode
    test eax, eax
    jnz .f2
    mov rdi, 0x110000
    lea rsi, [r15 + TSW_BUF2]
    call utf8_encode
    test eax, eax
    jnz .f2
    lea rdi, [u_bad1]
    mov esi, 2
    call utf8_decode
    cmp rax, -1
    jne .f2
    lea rdi, [u_maxcp]
    mov esi, 4
    call utf8_decode
    cmp rax, 0x10FFFF
    jne .f2

; --- 3: code point count --------------------------------------------------
    lea rdi, [u_mixed]
    mov esi, 10
    call utf8_count
    cmp rax, 4
    jne .f3
    lea rdi, [u_bad4]
    mov esi, 3
    call utf8_count
    cmp rax, -1
    jne .f3

; --- 8: NFA matching positions -------------------------------------------
    lea rdi, [s_xxabcxx]
    mov esi, 7
    call test_init
    test rax, rax
    jz .f8
    mov r12, rax
    mov rdi, r12
    lea rsi, [p_abc]
    mov edx, 3
    xor ecx, ecx
    mov r8d, 2
    mov r9d, 5
    call test_regex
    test eax, eax
    jz .f8
    mov rdi, r12
    lea rsi, [p_abc]
    mov edx, 3
    mov ecx, 2
    mov r8d, 2
    mov r9d, 5
    call test_regex
    test eax, eax
    jz .f8
    mov rdi, r12
    lea rsi, [p_abc]
    mov edx, 3
    mov ecx, 3
    mov r8, -1
    mov r9, -1
    call test_regex
    test eax, eax
    jz .f8
    mov rdi, r12
    lea rsi, [p_caret_abc]
    mov edx, 4
    xor ecx, ecx
    mov r8, -1
    mov r9, -1
    call test_regex
    test eax, eax
    jz .f8
    lea rdi, [s_xxabc]
    mov esi, 5
    call test_init
    test rax, rax
    jz .f8
    mov r12, rax
    mov rdi, r12
    lea rsi, [p_abc_dollar]
    mov edx, 4
    xor ecx, ecx
    mov r8d, 2
    mov r9d, 5
    call test_regex
    test eax, eax
    jz .f8
    mov rdi, r12
    lea rsi, [p_dotstar]
    mov edx, 2
    xor ecx, ecx
    xor r8d, r8d
    mov r9d, 5
    call test_regex
    test eax, eax
    jz .f8
    ; alternate document: "aaab"
    lea rdi, [s_aaab]
    mov esi, 4
    call test_init
    test rax, rax
    jz .f8
    mov r12, rax
    mov rdi, r12
    lea rsi, [p_aplusb]
    mov edx, 3
    xor ecx, ecx
    xor r8d, r8d
    mov r9d, 4
    call test_regex
    test eax, eax
    jz .f8
    mov rdi, r12
    lea rsi, [p_astar]
    mov edx, 2
    xor ecx, ecx
    xor r8d, r8d
    mov r9d, 3
    call test_regex
    test eax, eax
    jz .f8
    ; "ab" and "b" for '?'
    lea rdi, [s_ab]
    mov esi, 2
    call test_init
    mov r12, rax
    mov rdi, r12
    lea rsi, [p_aoptb]
    mov edx, 3
    xor ecx, ecx
    xor r8d, r8d
    mov r9d, 2
    call test_regex
    test eax, eax
    jz .f8
    lea rdi, [s_b]
    mov esi, 1
    call test_init
    mov r12, rax
    mov rdi, r12
    lea rsi, [p_aoptb]
    mov edx, 3
    xor ecx, ecx
    xor r8d, r8d
    mov r9d, 1
    call test_regex
    test eax, eax
    jz .f8
    ; alternation and grouping
    lea rdi, [s_xbc]
    mov esi, 3
    call test_init
    mov r12, rax
    mov rdi, r12
    lea rsi, [p_a_or_bc]
    mov edx, 4
    xor ecx, ecx
    mov r8d, 1
    mov r9d, 3
    call test_regex
    test eax, eax
    jz .f8
    lea rdi, [s_xabcd]
    mov esi, 5
    call test_init
    mov r12, rax
    mov rdi, r12
    lea rsi, [p_group]
    mov edx, 8
    xor ecx, ecx
    mov r8d, 1
    mov r9d, 5
    call test_regex
    test eax, eax
    jz .f8
    ; character class ranges and negation
    lea rdi, [s_zzabccx]
    mov esi, 7
    call test_init
    mov r12, rax
    mov rdi, r12
    lea rsi, [p_class]
    mov edx, 7
    xor ecx, ecx
    mov r8d, 2
    mov r9d, 7
    call test_regex
    test eax, eax
    jz .f8
    lea rdi, [s_12ab3]
    mov esi, 5
    call test_init
    mov r12, rax
    mov rdi, r12
    lea rsi, [p_negclass]
    mov edx, 7
    xor ecx, ecx
    mov r8d, 2
    mov r9d, 4
    call test_regex
    test eax, eax
    jz .f8
    ; '.' excludes newline
    lea rdi, [s_anl_c]
    mov esi, 3
    call test_init
    mov r12, rax
    mov rdi, r12
    lea rsi, [p_dot]
    mov edx, 3
    xor ecx, ecx
    mov r8, -1
    mov r9, -1
    call test_regex
    test eax, eax
    jz .f8
    ; regex across a piece boundary
    lea rdi, [s_abc]
    mov esi, 3
    call test_init
    test rax, rax
    jz .f8
    lea rdi, [r15 + TSW_POOL]
    mov rsi, rax
    mov edx, 3
    lea rcx, [s_123]
    mov r8d, 3
    call pt_insert
    test eax, eax
    jnz .f8
    mov [r15 + TSW_ROOT], rdx
    mov r12, rdx
    mov rdi, r12
    lea rsi, [s_c1]
    mov edx, 2
    xor ecx, ecx
    mov r8d, 2
    mov r9d, 4
    call test_regex
    test eax, eax
    jz .f8
    ; empty pattern and empty group
    mov rdi, r12
    lea rsi, [p_empty]
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    xor r9d, r9d
    call test_regex
    test eax, eax
    jz .f8
    mov rdi, r12
    lea rsi, [p_emptygroup]
    mov edx, 2
    xor ecx, ecx
    xor r8d, r8d
    xor r9d, r9d
    call test_regex
    test eax, eax
    jz .f8

; --- 9: malformed / over-budget regex rejection --------------------------
    mov rdi, r12
    lea rsi, [p_lparen]
    mov edx, 1
    xor ecx, ecx
    mov r8, -2
    mov r9, -2
    call test_regex
    test eax, eax
    jz .f9
    mov rdi, r12
    lea rsi, [p_lbracket]
    mov edx, 1
    xor ecx, ecx
    mov r8, -2
    mov r9, -2
    call test_regex
    test eax, eax
    jz .f9
    mov rdi, r12
    lea rsi, [p_star]
    mov edx, 1
    xor ecx, ecx
    mov r8, -2
    mov r9, -2
    call test_regex
    test eax, eax
    jz .f9
    mov rdi, r12
    lea rsi, [p_dstar]
    mov edx, 3
    xor ecx, ecx
    mov r8, -2
    mov r9, -2
    call test_regex
    test eax, eax
    jz .f9
    mov rdi, r12
    lea rsi, [p_badrange]
    mov edx, 5
    xor ecx, ecx
    mov r8, -2
    mov r9, -2
    call test_regex
    test eax, eax
    jz .f9
    mov rdi, r12
    lea rsi, [p_unclosed]
    mov edx, 2
    xor ecx, ecx
    mov r8, -2
    mov r9, -2
    call test_regex
    test eax, eax
    jz .f9
    mov rdi, r12
    lea rsi, [p_badclose]
    mov edx, 1
    xor ecx, ecx
    mov r8, -2
    mov r9, -2
    call test_regex
    test eax, eax
    jz .f9
    mov rdi, r12
    lea rsi, [p_badescape]
    mov edx, 1
    xor ecx, ecx
    mov r8, -2
    mov r9, -2
    call test_regex
    test eax, eax
    jz .f9
    mov rdi, r12
    lea rsi, [p_dollar_mid]
    mov edx, 2
    xor ecx, ecx
    mov r8, -2
    mov r9, -2
    call test_regex
    test eax, eax
    jz .f9
    mov rdi, r12
    lea rsi, [p_emptyclass]
    mov edx, 2
    xor ecx, ecx
    mov r8, -2
    mov r9, -2
    call test_regex
    test eax, eax
    jz .f9
    ; pattern length budget: 300 literal bytes
    xor ecx, ecx
.overfill:
    cmp ecx, 300
    jae .overfilled
    mov byte [r15 + TSW_BUF2 + rcx], 'a'
    inc ecx
    jmp .overfill
.overfilled:
    mov rdi, r12
    lea rsi, [r15 + TSW_BUF2]
    mov edx, 300
    xor ecx, ecx
    mov r8, -2
    mov r9, -2
    call test_regex
    test eax, eax
    jz .f9
    ; 256 literals pass the pattern limit but exceed the state budget
    mov rdi, r12
    lea rsi, [r15 + TSW_BUF2]
    mov edx, 256
    xor ecx, ecx
    mov r8, -2
    mov r9, -2
    call test_regex
    test eax, eax
    jz .f9

    ; every root released and the open chunk sealed: nothing stays live
    lea rdi, [r15 + TSW_POOL]
    mov rsi, [r15 + TSW_ROOT]
    call pt_release
    lea rdi, [r15 + TSW_POOL]
    call pt_pool_seal
    mov rax, [r15 + TSW_POOL + PTP_LIVE_NODES]
    or rax, [r15 + TSW_POOL + PTP_LIVE_CHUNKS]
    jnz .f8
    xor eax, eax
    jmp .out

.f1:  mov eax, 1
    jmp .out
.f2:  mov eax, 2
    jmp .out
.f3:  mov eax, 3
    jmp .out
.f8:  mov eax, 8
    jmp .out
.f9:  mov eax, 9
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
u_bad1:         db 0xC0, 0x80
u_bad2:         db 0xE0, 0x80, 0x80
u_bad3:         db 0xF0, 0x80, 0x80, 0x80
u_bad4:         db 0xED, 0xA0, 0x80
u_bad5:         db 0xF4, 0x90, 0x80, 0x80
u_bad6:         db 0xE2, 0x82
u_bad7:         db 0x80
u_bad8:         db 0xFF
u_bad9:         db 0xC2
u_emoji:        db 0xF0, 0x9F, 0x98, 0x80
u_euro:         db 0xE2, 0x82, 0xAC
u_maxcp:        db 0xF4, 0x8F, 0xBF, 0xBF
u_mixed:        db 'a', 0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80

s_xxabcxx:      db 'xxabcxx'
s_xxabc:        db 'xxabc'
s_aaab:         db 'aaab'
s_ab:           db 'ab'
s_b:            db 'b'
s_xbc:          db 'xbc'
s_xabcd:        db 'xabcd'
s_zzabccx:      db 'zzabccx'
s_12ab3:        db '12ab3'
s_anl_c:        db 'a', 10, 'c'
s_abc:          db 'abc'
s_123:          db '123'
s_c1:           db 'c1'

p_abc:          db 'abc'
p_caret_abc:    db '^abc'
p_abc_dollar:   db 'abc$'
p_dotstar:      db '.*'
p_aplusb:       db 'a+b'
p_astar:        db 'a*'
p_aoptb:        db 'a?b'
p_a_or_bc:      db 'a|bc'
p_group:        db 'a(b|c)+d'
p_class:        db '[a-c]+x'
p_negclass:     db '[^0-9]+'
p_dot:          db 'a.c'
p_empty:        db 0
p_emptygroup:   db '()'
p_lparen:       db '('
p_lbracket:     db '['
p_star:         db '*'
p_dstar:        db 'a**'
p_badrange:     db '[z-a]'
p_unclosed:     db '(a'
p_badclose:     db ')'
p_badescape:    db 0x5C
p_dollar_mid:   db '$a'
p_emptyclass:   db '[]'
end if
