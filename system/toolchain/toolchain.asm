; toolchain.asm - shared core of the native development toolchain.
;
; Owns the diagnostic sink used by the assembler (assembler.asm) and the
; linker (linker.asm), the diagnostic message table, the exported workspace
; constants and, under BOOT_DIAGNOSTICS, the boot self-test that drives the
; assembler, linker, debug lookups and disassembler end to end.  The ABI
; (requests, records, formats, workspace layout) is toolchain.inc.
;
; Conventions: System V arguments; status in EAX (TC_OK or TC_E_*); RBX,
; RBP and R12-R15 preserved by public entries.  Internal routines receive
; the caller-owned workspace in RBP.  No writable globals: independent
; requests on separate workspaces run concurrently.
;
; Internal entry points (callers: assembler.asm, linker.asm):
;   tc_sink_init(rbp=ws, rdi=records or 0, esi=capacity, edx=revision)
;   tc_diag_put(rbp=ws, edi=code, esi=offset, edx=length, ecx=line,
;               r8d=column, r9d=site)
; tc_diag_put counts every diagnostic (TCS_TOTAL) and stores it while
; capacity remains (TCS_COUNT records); severity is always 1 (error).
;
; Public entry points:
;   toolchain_diag_message(edi=code) -> rax text, rdx length
;   toolchain_self_test(TC_SELF_REQ) -> eax 0 pass, else failing check id
;   toolchain_workspace_bytes / toolchain_workspace_align: u64 constants
; --------------------------------------------------------------------------

format ELF64
use64

include 'toolchain.inc'

public tc_sink_init
public tc_diag_put
public toolchain_diag_message
public toolchain_workspace_bytes
public toolchain_workspace_align

section '.rodata' align 8
toolchain_workspace_bytes:
    dq TC_WORKSPACE_SIZE
toolchain_workspace_align:
    dq TOOLCHAIN_WORKSPACE_ALIGN

section '.text' executable

tc_sink_init:
    mov [rbp + TC_WS_SINK + TCS_PTR], rdi
    mov [rbp + TC_WS_SINK + TCS_CAP], esi
    mov dword [rbp + TC_WS_SINK + TCS_COUNT], 0
    mov dword [rbp + TC_WS_SINK + TCS_TOTAL], 0
    mov [rbp + TC_WS_SINK + TCS_REV], edx
    ret

tc_diag_put:
    inc dword [rbp + TC_WS_SINK + TCS_TOTAL]
    mov eax, [rbp + TC_WS_SINK + TCS_COUNT]
    cmp eax, [rbp + TC_WS_SINK + TCS_CAP]
    jae .out
    mov r10, [rbp + TC_WS_SINK + TCS_PTR]
    test r10, r10
    jz .out
    shl rax, 5
    add r10, rax
    mov [r10 + DG_CODE], edi
    mov dword [r10 + DG_SEV], 1
    mov eax, [rbp + TC_WS_SINK + TCS_REV]
    mov [r10 + DG_REV], eax
    mov [r10 + DG_OFF], esi
    mov [r10 + DG_LEN], edx
    mov [r10 + DG_LINE], ecx
    mov [r10 + DG_COL], r8d
    mov [r10 + DG_SITE], r9d
    inc dword [rbp + TC_WS_SINK + TCS_COUNT]
.out:
    ret
assert TC_DIAG_SIZE = 32

; edi = code -> rax = message, rdx = length
toolchain_diag_message:
    lea rax, [tc_msg_table]
    cmp edi, TC_E_MAX
    jbe .known
    lea rax, [tc_msg_unknown_rec]
    jmp .load
.known:
    mov ecx, edi
    shl ecx, 4
    add rax, rcx
.load:
    mov rdx, [rax + 8]
    mov rax, [rax]
    ret

section '.rodata' align 8
; (pointer, length) per TC code, in code order
tc_msg_table:
    dq tc_msg_0, tc_msg_0_end - tc_msg_0
    dq tc_msg_1, tc_msg_1_end - tc_msg_1
    dq tc_msg_2, tc_msg_2_end - tc_msg_2
    dq tc_msg_3, tc_msg_3_end - tc_msg_3
    dq tc_msg_4, tc_msg_4_end - tc_msg_4
    dq tc_msg_5, tc_msg_5_end - tc_msg_5
    dq tc_msg_6, tc_msg_6_end - tc_msg_6
    dq tc_msg_7, tc_msg_7_end - tc_msg_7
    dq tc_msg_8, tc_msg_8_end - tc_msg_8
    dq tc_msg_9, tc_msg_9_end - tc_msg_9
    dq tc_msg_10, tc_msg_10_end - tc_msg_10
    dq tc_msg_11, tc_msg_11_end - tc_msg_11
    dq tc_msg_12, tc_msg_12_end - tc_msg_12
    dq tc_msg_13, tc_msg_13_end - tc_msg_13
    dq tc_msg_14, tc_msg_14_end - tc_msg_14
    dq tc_msg_15, tc_msg_15_end - tc_msg_15
    dq tc_msg_16, tc_msg_16_end - tc_msg_16
    dq tc_msg_17, tc_msg_17_end - tc_msg_17
    dq tc_msg_18, tc_msg_18_end - tc_msg_18
    dq tc_msg_19, tc_msg_19_end - tc_msg_19
    dq tc_msg_20, tc_msg_20_end - tc_msg_20
    dq tc_msg_21, tc_msg_21_end - tc_msg_21
assert ($ - tc_msg_table) / 16 = TC_E_MAX + 1
tc_msg_unknown_rec:
    dq tc_msg_unknown, tc_msg_unknown_end - tc_msg_unknown
tc_msg_0: db 'ok'
tc_msg_0_end:
tc_msg_1: db 'syntax error'
tc_msg_1_end:
tc_msg_2: db 'instruction, operand or directive outside the supported subset'
tc_msg_2_end:
tc_msg_3: db 'value or branch displacement out of range'
tc_msg_3_end:
tc_msg_4: db 'duplicate symbol'
tc_msg_4_end:
tc_msg_5: db 'undefined symbol'
tc_msg_5_end:
tc_msg_6: db 'capacity exceeded'
tc_msg_6_end:
tc_msg_7: db 'writable and executable section'
tc_msg_7_end:
tc_msg_8: db 'entry point invalid or not in executable code'
tc_msg_8_end:
tc_msg_9: db 'invalid request'
tc_msg_9_end:
tc_msg_10: db 'expression nesting too deep'
tc_msg_10_end:
tc_msg_11: db 'malformed object'
tc_msg_11_end:
tc_msg_12: db 'misaligned workspace or invalid alignment'
tc_msg_12_end:
tc_msg_13: db 'division by zero'
tc_msg_13_end:
tc_msg_14: db 'value is not absolute or one symbol plus a constant'
tc_msg_14_end:
tc_msg_15: db 'operand size missing or mismatched'
tc_msg_15_end:
tc_msg_16: db 'macro expansion nested too deep'
tc_msg_16_end:
tc_msg_17: db 'macro invoked inside its own expansion'
tc_msg_17_end:
tc_msg_18: db 'macro expansion exceeds capacity'
tc_msg_18_end:
tc_msg_19: db 'invalid macro arguments'
tc_msg_19_end:
tc_msg_20: db 'unbalanced if/else/end if or macro braces'
tc_msg_20_end:
tc_msg_21: db 'layout did not converge (non-monotone span-dependent code)'
tc_msg_21_end:
tc_msg_unknown: db 'unknown diagnostic code'
tc_msg_unknown_end:

if defined BOOT_DIAGNOSTICS

extrn toolchain_assemble
extrn toolchain_link
extrn toolchain_disasm
extrn toolchain_debug_lookup_name
extrn toolchain_debug_lookup_addr

; ----------------------------------------------------------------------
; boot self-test: rbp = workspace, r15 = scratch (TC_SELF_REQ)
; ----------------------------------------------------------------------
; Failing check ids: 1 known-answer assembly (macro, local label, relaxed
; forward branch, RIP-relative data) against fasm 1.73.35's bytes, 2 link
; and entry, 3 debug name lookup, 4 debug address/line lookup (the macro
; body line), 5 disassembly round trip, 6 rel32 relaxation, 7 duplicate
; label, 8 unresolved extern, 9 relocation range, 10 W^X, 11 entry outside
; code, 12 recursive macro.

ST_LINK_BASE = 0x400000

section '.rodata'
st_ka_src:
    db 'use64', 10
    db 'entry start', 10
    db 'macro ret_if_zero r {', 10
    db '    local .skip', 10
    db '    test r, r', 10
    db '    jnz .skip', 10
    db '    ret', 10
    db '.skip:', 10
    db '}', 10
    db 'start:', 10
    db '    jmp done', 10
    db '    ret_if_zero rax', 10
    db '    lea rcx, [table]', 10
    db 'done:', 10
    db '    ret', 10
    db 'table dq 1', 10
st_ka_src_len = $ - st_ka_src
; fasm 1.73.35 output for the same source (flat, origin 0)
st_ka_bytes:
    db 0xEB, 0x0D, 0x48, 0x85, 0xC0, 0x75, 0x01, 0xC3
    db 0x48, 0x8D, 0x0D, 0x01, 0x00, 0x00, 0x00, 0xC3
    db 0x01, 0, 0, 0, 0, 0, 0, 0
st_ka_len = $ - st_ka_bytes
st_name_done db 'done'

st_round_src:
    db 'use64', 10
    db 'mov rax, 1', 10
    db 'mov rax, 0x1122334455667788', 10
    db 'mov eax, 0x12345678', 10
    db 'mov ax, 0x1234', 10
    db 'mov al, 0x12', 10
    db 'mov r8, 5', 10
    db 'mov rax, rbx', 10
    db 'mov r9, r10', 10
    db 'mov qword [rbx], rax', 10
    db 'mov qword [rbx+8], 0x55', 10
    db 'mov rax, qword [rbx+rcx*4-0x10]', 10
    db 'mov r8d, dword [r9]', 10
    db 'mov dword [rip+0x40], 7', 10
    db 'mov spl, byte [r12+r13*2]', 10
    db 'add rax, rbx', 10
    db 'add qword [rbx], 5', 10
    db 'add eax, 0x1234', 10
    db 'adc rcx, -3', 10
    db 'sub r8, r9', 10
    db 'sub byte [rbx], 1', 10
    db 'and rax, rbx', 10
    db 'or qword [rbx+16], 0x100', 10
    db 'xor eax, 0x7f', 10
    db 'cmp r8, 0x20', 10
    db 'cmp qword [rbx], 0x100', 10
    db 'test rax, rbx', 10
    db 'test qword [rbx], 0x100', 10
    db 'test al, 0x0f', 10
    db 'lea rax, [rbx+8]', 10
    db 'lea r9, [r10+r11*8-0x20]', 10
    db 'inc rax', 10
    db 'dec qword [rbx]', 10
    db 'neg ecx', 10
    db 'not byte [rsi]', 10
    db 'shl rax, 4', 10
    db 'shr qword [rbx], 1', 10
    db 'sar ecx, cl', 10
    db 'imul rax, rbx', 10
    db 'imul r8, qword [rbx+8]', 10
    db 'imul rax, rbx, 7', 10
    db 'imul r9, r10, 0x1234', 10
    db 'push rax', 10
    db 'push r15', 10
    db 'push 0x1234', 10
    db 'push -1', 10
    db 'pop r9', 10
    db 'call rax', 10
    db 'jmp qword [rbx+8]', 10
    db 'ret', 10
    db 'ret 16', 10
    db 'nop', 10
    db 'hlt', 10
    db 'int3', 10
    db 'cpuid', 10
    db 'rdtsc', 10
    db 'mfence', 10
    db 'lfence', 10
    db 'sfence', 10
    db 'clc', 10
    db 'stc', 10
    db 'cld', 10
    db 'std', 10
    db 'rep movsb', 10
    db 'rep stosq', 10
    db 'movsb', 10
st_round_src_len = $ - st_round_src

st_relax_src:
    db 'use64', 10, 'jmp x', 10, 'rb 200', 10, 'x:', 10
st_relax_src_len = $ - st_relax_src
st_dup_src:
    db 'use64', 10, 'x:', 10, ' nop', 10, 'x:', 10, ' ret', 10
st_dup_src_len = $ - st_dup_src
st_undef_src:
    db 'format ELF64', 10, 'extrn missing', 10
    db "section '.text' executable", 10, ' call missing', 10
st_undef_src_len = $ - st_undef_src
st_range_src:
    db 'format ELF64', 10, "section '.text' executable", 10
    db 'start:', 10, ' ret', 10
    db "section '.data' writeable", 10, 'val dd start', 10
st_range_src_len = $ - st_range_src
st_wx_src:
    db 'use64', 10, 'start:', 10, ' ret', 10
st_wx_src_len = $ - st_wx_src
st_entry_src:
    db 'format ELF64', 10, "section '.text' executable", 10, ' ret', 10
    db "section '.data' writeable", 10, 'foo dd 1', 10, 'entry foo', 10
st_entry_src_len = $ - st_entry_src
st_recurse_src:
    db 'macro a {', 10, ' b', 10, '}', 10
    db 'macro b {', 10, ' a', 10, '}', 10, 'a', 10
st_recurse_src_len = $ - st_recurse_src

section '.text' executable

; rsi = source, edx = length, rdi = object buffer (64 KiB) -> eax status,
; [r15 + SST_OUT] = object size
st_assemble:
    lea r8, [r15 + SST_REQ]
    push rdi
    mov rdi, r8
    xor eax, eax
    mov ecx, TC_ASM_REQ_SIZE / 8
    rep stosq
    pop rdi
    mov [r8 + TC_ASM_REQ_SRC], rsi
    mov [r8 + TC_ASM_REQ_LEN], rdx
    mov qword [r8 + TC_ASM_REQ_REV], 1
    mov [r8 + TC_ASM_REQ_OBJ], rdi
    mov qword [r8 + TC_ASM_REQ_OBJ_CAP], 65536
    lea rax, [r15 + SST_DIAG]
    mov [r8 + TC_ASM_REQ_DIAG], rax
    mov qword [r8 + TC_ASM_REQ_DIAG_CAP], 128
    lea rax, [r15 + SST_OUT]
    mov [r8 + TC_ASM_REQ_OUT_OBJ], rax
    lea rax, [r15 + SST_OUT + 8]
    mov [r8 + TC_ASM_REQ_OUT_DIAGS], rax
    mov [r8 + TC_ASM_REQ_WS], rbp
    mov qword [r8 + TC_ASM_REQ_WS_CAP], TC_WORKSPACE_SIZE
    mov rdi, r8
    jmp toolchain_assemble

; rdi = object, rsi = size, ecx = flags -> eax status; image at SST_IMG,
; [SST_OUT + 16] image size, [SST_OUT + 24] entry, TCDB at SST_DBG
st_link:
    mov [r15 + SST_OBJS], rdi
    mov [r15 + SST_SIZES], rsi
    lea rdi, [r15 + SST_REQ]
    xor eax, eax
    push rcx
    mov ecx, TC_LINK_REQ_SIZE / 8
    rep stosq
    pop rcx
    lea r8, [r15 + SST_REQ]
    lea rax, [r15 + SST_OBJS]
    mov [r8 + TC_LINK_REQ_OBJECTS], rax
    lea rax, [r15 + SST_SIZES]
    mov [r8 + TC_LINK_REQ_SIZES], rax
    mov dword [r8 + TC_LINK_REQ_COUNT], 1
    mov [r8 + TC_LINK_REQ_FLAGS], ecx
    mov [r8 + TC_LINK_REQ_BASE], rdx
    lea rax, [r15 + SST_IMG]
    mov [r8 + TC_LINK_REQ_IMAGE], rax
    mov qword [r8 + TC_LINK_REQ_IMAGE_CAP], 65536
    lea rax, [r15 + SST_DBG]
    mov [r8 + TC_LINK_REQ_DEBUG], rax
    mov qword [r8 + TC_LINK_REQ_DEBUG_CAP], 32768
    lea rax, [r15 + SST_DIAG]
    mov [r8 + TC_LINK_REQ_DIAG], rax
    mov qword [r8 + TC_LINK_REQ_DIAG_CAP], 128
    lea rax, [r15 + SST_OUT + 16]
    mov [r8 + TC_LINK_REQ_OUT_IMAGE], rax
    lea rax, [r15 + SST_OUT + 8]
    mov [r8 + TC_LINK_REQ_OUT_DIAGS], rax
    lea rax, [r15 + SST_OUT + 32]
    mov [r8 + TC_LINK_REQ_OUT_DEBUG], rax
    lea rax, [r15 + SST_OUT + 24]
    mov [r8 + TC_LINK_REQ_OUT_ENTRY], rax
    mov [r8 + TC_LINK_REQ_WS], rbp
    mov qword [r8 + TC_LINK_REQ_WS_CAP], TC_WORKSPACE_SIZE
    mov rdi, r8
    jmp toolchain_link

; rdi = object -> rax = .text bytes, edx = .text size
st_obj_text:
    mov eax, [rdi + OB_SEC_OFF]
    lea rdx, [rdi + rax]
    mov ecx, [rdx + OS_DATA_OFF]
    mov edx, [rdx + OS_DATA_SIZE]
    lea rax, [rdi + rcx]
    ret

; rdi, rsi, rdx = byte ranges -> ZF when equal
st_same:
    mov rcx, rdx
    repe cmpsb
    ret

toolchain_self_test:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov rbp, [rbx + TC_SELF_REQ_WS]
    test rbp, rbp
    jz .input
    cmp qword [rbx + TC_SELF_REQ_WS_CAP], TC_WORKSPACE_SIZE
    jb .input
    test rbp, TOOLCHAIN_WORKSPACE_ALIGN - 1
    jnz .align
    mov r15, [rbx + TC_SELF_REQ_SCRATCH]
    test r15, r15
    jz .input
    cmp qword [rbx + TC_SELF_REQ_SCRATCH_CAP], TOOLCHAIN_SELFTEST_SCRATCH_BYTES
    jb .input
    test r15, TOOLCHAIN_WORKSPACE_ALIGN - 1
    jnz .align

    ; 1: known answer against fasm
    mov r12d, 1
    lea rsi, [st_ka_src]
    mov edx, st_ka_src_len
    lea rdi, [r15 + SST_OBJ]
    call st_assemble
    test eax, eax
    jnz .fail
    ; 2: link with entry at ST_LINK_BASE; image equals fasm's bytes
    mov r12d, 2
    lea rdi, [r15 + SST_OBJ]
    mov rsi, [r15 + SST_OUT]
    mov edx, ST_LINK_BASE
    mov ecx, TC_LINK_F_ENTRY
    call st_link
    test eax, eax
    jnz .fail
    mov r12d, 1
    cmp qword [r15 + SST_OUT + 16], st_ka_len
    jne .fail
    lea rdi, [r15 + SST_IMG]
    lea rsi, [st_ka_bytes]
    mov edx, st_ka_len
    call st_same
    jne .fail
    mov r12d, 2
    cmp qword [r15 + SST_OUT + 24], ST_LINK_BASE
    jne .fail
    ; 3: debug name lookup
    mov r12d, 3
    lea rdi, [r15 + SST_DBG]
    lea rsi, [st_name_done]
    mov edx, 4
    call toolchain_debug_lookup_name
    test rax, rax
    jz .fail
    cmp qword [rax + DBS_ADDR], ST_LINK_BASE + 0x0F
    jne .fail
    ; 4: address lookup: base+3 is "test rax, rax" from the macro body
    ; (source line 5); the nearest symbol at or below is "start"
    mov r12d, 4
    lea rdi, [r15 + SST_DBG]
    mov esi, ST_LINK_BASE + 3
    lea rdx, [r15 + SST_OUT + 40]
    call toolchain_debug_lookup_addr
    test eax, eax
    jz .fail
    mov rax, [r15 + SST_OUT + 40 + TC_DBL_LINE]
    test rax, rax
    jz .fail
    cmp dword [rax + DBL_LINE], 5
    jne .fail
    mov rax, [r15 + SST_OUT + 40 + TC_DBL_SYM]
    test rax, rax
    jz .fail
    cmp qword [rax + DBS_ADDR], ST_LINK_BASE
    jne .fail
    ; 5: disassemble and re-assemble the round-trip source
    mov r12d, 5
    lea rsi, [st_round_src]
    mov edx, st_round_src_len
    lea rdi, [r15 + SST_OBJ]
    call st_assemble
    test eax, eax
    jnz .fail
    lea rdi, [r15 + SST_OBJ]
    call st_obj_text
    mov r13, rax
    mov r14d, edx
    lea rdi, [r15 + SST_REQ]
    xor eax, eax
    mov ecx, TC_DIS_REQ_SIZE / 8
    rep stosq
    lea r8, [r15 + SST_REQ]
    mov [r8 + TC_DIS_REQ_BYTES], r13
    mov [r8 + TC_DIS_REQ_LEN], r14
    lea rax, [r15 + SST_DIS + 6]    ; leave room for "use64\n"
    mov [r8 + TC_DIS_REQ_OUT], rax
    mov qword [r8 + TC_DIS_REQ_OUT_CAP], 65536 - 6
    lea rax, [r15 + SST_OUT + 48]
    mov [r8 + TC_DIS_REQ_OUT_LEN], rax
    lea rax, [r15 + SST_OUT + 56]
    mov [r8 + TC_DIS_REQ_CONSUMED], rax
    mov [r8 + TC_DIS_REQ_WS], rbp
    mov qword [r8 + TC_DIS_REQ_WS_CAP], TC_WORKSPACE_SIZE
    mov rdi, r8
    call toolchain_disasm
    test eax, eax
    jnz .fail
    cmp [r15 + SST_OUT + 56], r14
    jne .fail
    mov dword [r15 + SST_DIS], 'use6'
    mov word [r15 + SST_DIS + 4], '4' or (10 shl 8)
    lea rsi, [r15 + SST_DIS]
    mov rdx, [r15 + SST_OUT + 48]
    add rdx, 6
    lea rdi, [r15 + SST_OBJ2]
    call st_assemble
    test eax, eax
    jnz .fail
    lea rdi, [r15 + SST_OBJ2]
    call st_obj_text
    cmp edx, r14d
    jne .fail
    mov rdi, rax
    mov rsi, r13
    call st_same
    jne .fail
    ; 6: a forward jump over 200 bytes relaxes to rel32
    mov r12d, 6
    lea rsi, [st_relax_src]
    mov edx, st_relax_src_len
    lea rdi, [r15 + SST_OBJ]
    call st_assemble
    test eax, eax
    jnz .fail
    lea rdi, [r15 + SST_OBJ]
    call st_obj_text
    cmp edx, 205
    jne .fail
    cmp byte [rax], 0xE9
    jne .fail
    cmp dword [rax + 1], 200
    jne .fail
    ; 7: duplicate label
    mov r12d, 7
    lea rsi, [st_dup_src]
    mov edx, st_dup_src_len
    lea rdi, [r15 + SST_OBJ]
    call st_assemble
    cmp eax, TC_E_DUP
    jne .fail
    ; 8: unresolved extern at link time
    mov r12d, 8
    lea rsi, [st_undef_src]
    mov edx, st_undef_src_len
    lea rdi, [r15 + SST_OBJ]
    call st_assemble
    test eax, eax
    jnz .fail
    lea rdi, [r15 + SST_OBJ]
    mov rsi, [r15 + SST_OUT]
    xor edx, edx
    xor ecx, ecx
    call st_link
    cmp eax, TC_E_UNDEF
    jne .fail
    ; 9: a 32-bit signed field cannot hold an address above 2^31
    mov r12d, 9
    lea rsi, [st_range_src]
    mov edx, st_range_src_len
    lea rdi, [r15 + SST_OBJ]
    call st_assemble
    test eax, eax
    jnz .fail
    lea rdi, [r15 + SST_OBJ]
    mov rsi, [r15 + SST_OUT]
    mov rdx, 0x100000000
    xor ecx, ecx
    call st_link
    cmp eax, TC_E_RANGE
    jne .fail
    ; 10: a writable and executable section is rejected
    mov r12d, 10
    lea rsi, [st_wx_src]
    mov edx, st_wx_src_len
    lea rdi, [r15 + SST_OBJ]
    call st_assemble
    test eax, eax
    jnz .fail
    mov eax, [r15 + SST_OBJ + OB_SEC_OFF]
    mov dword [r15 + SST_OBJ + rax + OS_FLAGS], SECF_X or SECF_W or SECF_ALLOC
    lea rdi, [r15 + SST_OBJ]
    mov rsi, [r15 + SST_OUT]
    xor edx, edx
    xor ecx, ecx
    call st_link
    cmp eax, TC_E_WX
    jne .fail
    ; 11: the entry must be a label in executable code
    mov r12d, 11
    lea rsi, [st_entry_src]
    mov edx, st_entry_src_len
    lea rdi, [r15 + SST_OBJ]
    call st_assemble
    cmp eax, TC_E_ENTRY
    jne .fail
    ; 12: a macro invoked inside its own expansion
    mov r12d, 12
    lea rsi, [st_recurse_src]
    mov edx, st_recurse_src_len
    lea rdi, [r15 + SST_OBJ]
    call st_assemble
    cmp eax, TC_E_RECURSE
    jne .fail
    xor eax, eax
    jmp .done
.fail:
    mov eax, r12d
    jmp .done
.input:
    mov eax, TC_E_INPUT
    jmp .done
.align:
    mov eax, TC_E_ALIGN
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

public toolchain_self_test

end if
