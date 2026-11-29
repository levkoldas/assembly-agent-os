; Macro, conditional and branch-relaxation source shared by fasm 1.73.35
; (flat binary, origin 0) and the in-guest toolchain (object linked at base
; 0): tests/toolchain_fasm_test.c requires byte-identical output and checks
; the relaxation outcomes named in the comments below.
use64

ITEMS     = 3
STRIDE    = 8
FLAG_A    = 1
FLAG_B    = 4
MASK      = FLAG_A or FLAG_B shl 1          ; shl binds tighter: 9
TABLE_LEN = ITEMS * STRIDE

; ----------------------------------------------------------------------
; macros: parameters (one required), local labels, nesting, conditionals
; ----------------------------------------------------------------------

macro clear reg* {
    xor reg, reg
}

macro countdown reg, n {
    local .again
    mov reg, n
.again:
    dec reg
    jnz .again                              ; backward, stays short
}

macro save_clear r1, r2 {
    push r1
    clear r1                                ; nested invocation
    clear r2
    pop r1
}

macro load reg, value {
    if value = 0
        clear reg
    else if value < 128 & value >= -128
        push value
        pop reg
    else if defined WIDE_OK                 ; defined only further down
        mov reg, value
    else
        mov reg, value and 0xFFFFFFFF
    end if
}

macro guard reg, limit, target {
    local .ok
    cmp reg, limit
    jb .ok
    jmp target                              ; forward or backward by caller
.ok:
}

macro twice insn, a, b {
    insn a, b
    insn a, b
}

; ----------------------------------------------------------------------
; code
; ----------------------------------------------------------------------

start:
    clear eax
    countdown ecx, 10
    save_clear rbx, rdx
    load rax, 0
    load rsi, -5
    load rdi, 0x123456789
    load r8, 300
    twice add, r9, 1
    twice <mov qword>, [counter], ITEMS
    mov eax, MASK
    lea rsi, [message]
    mov rcx, [counter]
    add dword [counter], STRIDE
    mov rax, [table + STRIDE]
    guard rcx, TABLE_LEN, done              ; forward over the filler: near

@@:
    inc rdx
    cmp rdx, 4
    jb @b                                   ; anonymous, backward short
    jmp @f                                  ; anonymous, forward short
    nop
@@:
    test rdx, rdx
    jz .local_skip                          ; forward short
    nop
.local_skip:
    jnz start                               ; backward > 128 bytes: near
                                            ; (start lies far above)

if ~ defined NEVER_DEFINED
    mov r10, -1
else
    mov r10, 1
end if

if MASK = 9 & (ITEMS > 2 | ITEMS < 0)
    mov r11d, TABLE_LEN
end if

; relaxation chain: chain_a reaches chain_a_end only while chain_b is
; short; chain_b must be near (132 bytes), which pushes chain_a to 128 bytes
; and makes it near as well (Szymanski's monotone fixed point)
chain_a:
    jz chain_a_end
chain_b:
    jnz chain_b_end
    rb 122
chain_a_end:
    rb 10
chain_b_end:

; branches that stay short next to the chain
    jmp short near_end
    rb 100
near_end:
    js near_end                             ; backward 2-byte jump to itself

filler:
    rb 200                                  ; forces done and back_target near
done:
    ret
back:
    jmp filler                              ; backward over 200 bytes: near

; ----------------------------------------------------------------------
; data
; ----------------------------------------------------------------------

WIDE_OK = 1

align 8
counter  dq 0
message  db 'fasm and toolchain agree', 0
align 4
table    dq start, done, back, chain_b_end
         dd TABLE_LEN, MASK, -1
         dw 0xFFFF, 'ab'
block_start:
         db 1, 2, 3, ?, 'x'
block_size = $ - block_start
         db block_size

