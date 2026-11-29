; debugger_bp.asm - breakpoint table and symbol lookup of the native debugger
; (contract: debugger.inc).  Pure: no allocation, no locks, no ring-0
; instruction; it touches only the caller's table, the caller's image bytes
; and the immutable TCDB metadata, so the host test links it directly.
;
; The table is a sorted array of DBG_BP_MAX 16-byte entries searched by
; binary search (Knuth, TAOCP vol. 3, 6.2.1, Algorithm B): O(log n) per
; lookup, which runs at every #BP stop and step-over; insert and remove
; shift the tail, O(n) with n <= 64 entries inside 1 KiB.  A hash table
; would give O(1) expected lookup but needs tombstones or rehashing for a
; set this small and loses the ordered listing; a linear scan is O(n) per
; stop.
;
; Symbolization delegates to toolchain_debug_lookup_addr / _name (one owner
; of the TCDB representation); their cost is linear in the image's symbol
; and line tables.

format ELF64
use64

include 'debugger.inc'
include 'toolchain.inc'
include '../../lib/base/str_u8.inc'

public dbg_bp_init
public dbg_bp_find
public dbg_bp_insert
public dbg_bp_remove
public dbg_bp_arm
public dbg_bp_clear_all
public dbg_symbolize
public dbg_resolve

extrn toolchain_debug_lookup_addr
extrn toolchain_debug_lookup_name
extrn str_nlen

section '.text' executable

; rdi = table, rsi = base, rdx = writable alias, rcx = bytes
dbg_bp_init:
    mov [rdi + DBT_BASE], rsi
    mov [rdi + DBT_WRITE], rdx
    mov [rdi + DBT_LEN], rcx
    mov dword [rdi + DBT_COUNT], 0
    ret

; rdi = table, rsi = address -> eax lower-bound index, edx 1 when the entry
; at that index has exactly this address.  Clobbers rcx, r8.
bp_search:
    xor eax, eax
    mov ecx, [rdi + DBT_COUNT]
.loop:
    cmp eax, ecx
    jae .done
    lea edx, [rax + rcx]
    shr edx, 1
    mov r8d, edx
    shl r8, 4
    cmp [rdi + DBT_ENT + r8 + DBE_ADDR], rsi
    jae .upper
    lea eax, [rdx + 1]
    jmp .loop
.upper:
    mov ecx, edx
    jmp .loop
.done:
    xor edx, edx
    cmp eax, [rdi + DBT_COUNT]
    jae .out
    mov r8d, eax
    shl r8, 4
    cmp [rdi + DBT_ENT + r8 + DBE_ADDR], rsi
    jne .out
    mov edx, 1
.out:
    ret

; rdi = table, rsi = address -> rax entry or 0
dbg_bp_find:
    call bp_search
    test edx, edx
    jz .none
    shl rax, 4
    lea rax, [rdi + DBT_ENT + rax]
    ret
.none:
    xor eax, eax
    ret

; rdi = table, rsi = address -> eax status
dbg_bp_insert:
    mov rax, rsi
    sub rax, [rdi + DBT_BASE]
    cmp rax, [rdi + DBT_LEN]
    jae .addr
    call bp_search
    test edx, edx
    jnz .exists
    mov ecx, [rdi + DBT_COUNT]
    cmp ecx, DBG_BP_MAX
    jae .full
    ; open slot eax: move entries [eax, count) up by one, from the top
.shift:
    cmp ecx, eax
    jbe .place
    mov r8d, ecx
    shl r8, 4
    mov r9, [rdi + DBT_ENT + r8 - DBE_SIZE]
    mov r10, [rdi + DBT_ENT + r8 - DBE_SIZE + 8]
    mov [rdi + DBT_ENT + r8], r9
    mov [rdi + DBT_ENT + r8 + 8], r10
    dec ecx
    jmp .shift
.place:
    mov r8d, eax
    shl r8, 4
    lea r8, [rdi + DBT_ENT + r8]
    mov [r8 + DBE_ADDR], rsi
    mov qword [r8 + 8], 0
    mov r9, rsi
    sub r9, [rdi + DBT_BASE]
    add r9, [rdi + DBT_WRITE]
    mov al, [r9]
    mov [r8 + DBE_ORIG], al
    mov byte [r9], DBG_INT3
    mov byte [r8 + DBE_FLAGS], DBE_INSERTED
    inc dword [rdi + DBT_COUNT]
    xor eax, eax
    ret
.addr:
    mov eax, DBG_E_ADDR
    ret
.exists:
    mov eax, DBG_E_EXISTS
    ret
.full:
    mov eax, DBG_E_FULL
    ret

; rdi = table, rsi = address -> eax status
dbg_bp_remove:
    call bp_search
    test edx, edx
    jz .nobp
    mov r8d, eax
    shl r8, 4
    lea rsi, [rdi + DBT_ENT + r8]
    push rax
    xor edx, edx
    call dbg_bp_arm
    pop rax
    mov ecx, [rdi + DBT_COUNT]
    dec ecx
    mov [rdi + DBT_COUNT], ecx
.shift:
    cmp eax, ecx
    jae .done
    mov r8d, eax
    shl r8, 4
    mov r9, [rdi + DBT_ENT + r8 + DBE_SIZE]
    mov r10, [rdi + DBT_ENT + r8 + DBE_SIZE + 8]
    mov [rdi + DBT_ENT + r8], r9
    mov [rdi + DBT_ENT + r8 + 8], r10
    inc eax
    jmp .shift
.done:
    xor eax, eax
    ret
.nobp:
    mov eax, DBG_E_NOBP
    ret

; rdi = table, rsi = entry, edx = 1 write INT3, 0 restore the original byte.
; Clobbers rax, rcx.
dbg_bp_arm:
    mov rcx, [rsi + DBE_ADDR]
    sub rcx, [rdi + DBT_BASE]
    add rcx, [rdi + DBT_WRITE]
    test edx, edx
    jz .restore
    mov byte [rcx], DBG_INT3
    or byte [rsi + DBE_FLAGS], DBE_INSERTED
    ret
.restore:
    test byte [rsi + DBE_FLAGS], DBE_INSERTED
    jz .done
    mov al, [rsi + DBE_ORIG]
    mov [rcx], al
    and byte [rsi + DBE_FLAGS], not DBE_INSERTED
.done:
    ret

; rdi = table
dbg_bp_clear_all:
    push rbx
    xor ebx, ebx
.loop:
    cmp ebx, [rdi + DBT_COUNT]
    jae .done
    mov esi, ebx
    shl rsi, 4
    lea rsi, [rdi + DBT_ENT + rsi]
    xor edx, edx
    call dbg_bp_arm
    inc ebx
    jmp .loop
.done:
    mov dword [rdi + DBT_COUNT], 0
    pop rbx
    ret

; rdi = TCDB, rsi = address, rdx = DBY record -> eax 1 symbol found / 0
dbg_symbolize:
    push rbx
    push r12
    push r13
    sub rsp, TC_DBL_SIZE + 8        ; out record, 16-byte aligned calls
    mov r12, rsi
    mov r13, rdx
    mov qword [r13 + DBY_NAME], 0
    mov qword [r13 + DBY_LEN], 0
    mov qword [r13 + DBY_OFFSET], 0
    mov dword [r13 + DBY_LINE], 0
    mov rdx, rsp
    call toolchain_debug_lookup_addr
    mov rax, [rsp + TC_DBL_LINE]
    test rax, rax
    jz .sym
    mov eax, [rax + DBL_LINE]       ; TCDB line record (source_map entry)
    mov [r13 + DBY_LINE], eax
.sym:
    mov rbx, [rsp + TC_DBL_SYM]
    xor eax, eax
    test rbx, rbx
    jz .out
    lea rdi, [rbx + DBS_NAME]
    mov [r13 + DBY_NAME], rdi
    mov esi, 32
    call str_nlen
    mov [r13 + DBY_LEN], rax
    mov rax, r12
    sub rax, [rbx + DBS_ADDR]
    mov [r13 + DBY_OFFSET], rax
    mov eax, 1
.out:
    add rsp, TC_DBL_SIZE + 8
    pop r13
    pop r12
    pop rbx
    ret

; rdi = TCDB, rsi = name, rdx = length -> eax status, rdx = address
dbg_resolve:
    sub rsp, 8
    call toolchain_debug_lookup_name
    add rsp, 8
    test rax, rax
    jz .none
    mov rdx, [rax + DBS_ADDR]
    xor eax, eax
    ret
.none:
    xor edx, edx
    mov eax, DBG_E_NOSYM
    ret
