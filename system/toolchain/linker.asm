; linker.asm - TCOBJ linker, TCDB debug metadata and its lookups.
;
; toolchain_link(TC_LINK_REQ) places the sections of up to TC_MAX_OBJECTS
; objects at an absolute base and resolves their relocations into one
; image.  Placement groups sections by kind - every .text in object order,
; then every .data, then every .bss - each at its own alignment, and starts
; the first writable section on a fresh 4096-byte page when the image has
; executable bytes, so W^X can be enforced per page.  A section that is
; both writable and executable is rejected.
;
; Symbols: each object's symbols become link symbols with absolute
; addresses (section symbols at their section base).  Defined SYM_GLOBAL
; symbols are entered in a caller-owned lib/containers/strmap_u64 table
; (O(1) expected per lookup); a second definition is TC_E_DUP.  An extern
; resolves through that table; an unresolved extern is TC_E_UNDEF only when
; a relocation uses it.  Relocations (RL_ABS64, RL_ABS32S, RL_PC32 and the
; other lib/language/asm_reloc_u64 kinds) are collected over all objects as
; image-offset entries, sorted (heapsort, O(n log n)) and applied by
; asm_reloc_apply, which computes every value exactly at 128 bits, checks
; its field range and rejects overlapping fields before writing anything.
; The entry symbol (at most one object may name one) must be a label inside
; an executable section of the image.
;
; Debug metadata (TCDB, toolchain.inc): sections, symbols (absolute
; addresses, names truncated to DBS_NAME_MAX bytes) and the line table,
; which is a lib/language/source_map table built in place: entries are added
; from the objects' line records and sorted by address, and overlapping
; ranges are TC_E_FORMAT.  toolchain_debug_lookup_addr finds the section
; linearly (at most TC_LINK_SECS records), the line by source_map_find
; (O(log n)) and the nearest symbol at or below the address linearly;
; toolchain_debug_lookup_name compares names linearly.
;
; Complexity: O(total object bytes + R log R) for R relocations; all tables
; are bounded by the TC_LINK_* capacities (TC_E_FULL beyond them).
; Diagnostics carry source_rev 0, line/column 0 and as byte_offset the
; object index (format, layout, entry), the symbol's object-local index
; (duplicate, undefined) or the image offset of a failing relocation field.
; --------------------------------------------------------------------------

format ELF64
use64

include 'toolchain.inc'
include '../../lib/language/asm_reloc_u64.inc'
include '../../lib/language/source_map.inc'
include '../../lib/containers/strmap_u64.inc'

public toolchain_link
public toolchain_debug_lookup_name
public toolchain_debug_lookup_addr

extrn asm_reloc_init
extrn asm_reloc_add
extrn asm_reloc_sort
extrn asm_reloc_apply
extrn source_map_init
extrn source_map_add
extrn source_map_sort
extrn source_map_find
extrn strmap_init
extrn strmap_put
extrn strmap_find
extrn str_nlen
extrn mem_cmp
extrn tc_sink_init
extrn tc_diag_put

; scalars (offsets from TCL_SCALARS); owner: the running request
L_REQ        = 0      ; u64 request
L_COUNT      = 8      ; u32 objects
L_FLAGS      = 12     ; u32
L_BASE       = 16     ; u64
L_IMAGE      = 24     ; u64
L_IMGCAP     = 32     ; u64
L_IMGSIZE    = 40     ; u64
L_NSEC       = 48     ; u32 placed sections
L_NSYM       = 52     ; u32 link symbols
L_FAIL       = 56     ; u32 first error
L_ENTRY      = 60     ; u32 entry link symbol or TC_NO_SYM
L_DBGSIZE    = 64     ; u64
L_OBJSYM     = 80     ; TC_MAX_OBJECTS x u32 first link symbol per object
L_OBJSEC     = 112    ; TC_MAX_OBJECTS x 3 x u32 placed section per object section
L_RELOC      = 224    ; RL_SIZE asm_reloc context
L_GLOBALS    = 272    ; SMAP_SIZE global map
L_SMAP       = 320    ; SM_SIZE source_map context
L_END        = 352
assert L_END <= TCL_SCALAR_BYTES

define L rbp + TCL_SCALARS

; placed section record (TCL_SEC_REC)
PS_OBJ       = 0      ; u64 object pointer
PS_REC       = 8      ; u64 object section record
PS_BASE      = 16     ; u64 absolute address
PS_SIZE      = 24     ; u32 memory size
PS_FLAGS     = 28     ; u32

; link symbol record (TCL_SYM_REC)
LS_NAME      = 0      ; u64 NUL-terminated name in the object string table
LS_REC       = 8      ; u64 object symbol record
LS_LEN       = 16     ; u32 name length
LS_SEC       = 20     ; u32 placed section, or TC_NO_SYM (absolute/extern)
LS_DEF       = 24     ; u32 1 defined, 0 extern
LS_TARGET    = 28     ; u32 resolved link symbol for an extern, TC_NO_SYM if none

section '.text' executable

; edi = code, esi = offset -> diagnostic, first error kept
link_err:
    cmp dword [L + L_FAIL], 0
    jne .put
    mov [L + L_FAIL], edi
.put:
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    mov r9d, TC_NO_SITE
    jmp tc_diag_put

; eax = link symbol -> rax = record
lsym:
    mov eax, eax
    shl rax, 5
    lea rax, [rbp + TCL_SYMS + rax]
    ret

; eax = placed section -> rax = record
psec:
    mov eax, eax
    shl rax, 5
    lea rax, [rbp + TCL_SECS + rax]
    ret

; rdi = object, rsi = size -> eax 0 or TC_E_FORMAT / TC_E_WX / TC_E_ALIGN
check_object:
    test rdi, rdi
    jz .bad
    cmp rsi, OB_HDR
    jb .bad
    mov rax, TC_OBJ_MAGIC
    cmp [rdi + OB_MAGIC], rax
    jne .bad
    cmp dword [rdi + OB_SECTIONS], 3
    jne .bad
    mov eax, [rdi + OB_SIZE]
    cmp rax, rsi
    ja .bad
    ; every table must lie inside the object
    mov eax, [rdi + OB_SEC_OFF]
    add rax, 3 * OS_SIZE
    cmp rax, rsi
    ja .bad
    mov eax, [rdi + OB_SYMBOLS]
    cmp eax, 3
    jb .bad
    imul rax, rax, OY_REC
    mov ecx, [rdi + OB_SYM_OFF]
    add rax, rcx
    cmp rax, rsi
    ja .bad
    mov eax, [rdi + OB_RELOCS]
    imul rax, rax, OR_REC
    mov ecx, [rdi + OB_REL_OFF]
    add rax, rcx
    cmp rax, rsi
    ja .bad
    mov eax, [rdi + OB_LINES]
    imul rax, rax, OL_REC
    mov ecx, [rdi + OB_LINE_OFF]
    add rax, rcx
    cmp rax, rsi
    ja .bad
    mov eax, [rdi + OB_STR_SIZE]
    test eax, eax
    jz .bad
    mov ecx, [rdi + OB_STR_OFF]
    add rax, rcx
    cmp rax, rsi
    ja .bad
    dec rax
    cmp byte [rdi + rax], 0         ; the string table ends with NUL
    jne .bad
    mov eax, [rdi + OB_ENTRY]
    cmp eax, TC_NO_SYM
    je .sections
    cmp eax, [rdi + OB_SYMBOLS]
    jae .bad
.sections:
    mov eax, [rdi + OB_SEC_OFF]
    lea r8, [rdi + rax]
    xor ecx, ecx
.sec:
    mov eax, [r8 + OS_DATA_OFF]
    mov edx, [r8 + OS_DATA_SIZE]
    add rax, rdx
    cmp rax, rsi
    ja .bad
    mov eax, [r8 + OS_MEM_SIZE]
    cmp eax, [r8 + OS_DATA_SIZE]
    jb .bad
    mov eax, [r8 + OS_ALIGN]
    test eax, eax
    jz .align
    cmp eax, TC_SECTION_ALIGN_MAX
    ja .align
    lea edx, [rax - 1]
    test eax, edx
    jnz .align
    mov eax, [r8 + OS_FLAGS]
    and eax, SECF_X or SECF_W
    cmp eax, SECF_X or SECF_W
    je .wx
    add r8, OS_SIZE
    inc ecx
    cmp ecx, 3
    jb .sec
    xor eax, eax
    ret
.bad:
    mov eax, TC_E_FORMAT
    ret
.wx:
    mov eax, TC_E_WX
    ret
.align:
    mov eax, TC_E_ALIGN
    ret

; Place every section, grouped by kind. -> eax 0 or error
place_sections:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r13, [L + L_BASE]           ; cursor (absolute)
    xor r14d, r14d                  ; kind: 0 text, 1 data, 2 bss
    xor r15d, r15d                  ; executable bytes placed
.kind:
    xor r12d, r12d
.obj:
    cmp r12d, [L + L_COUNT]
    jae .next_kind
    mov rax, [L + L_REQ]
    mov rax, [rax + TC_LINK_REQ_OBJECTS]
    mov rbx, [rax + r12 * 8]
    mov eax, [rbx + OB_SEC_OFF]
    lea rsi, [rbx + rax]
    mov eax, r14d
    shl eax, 5
    add rsi, rax                    ; section record
    mov eax, [L + L_NSEC]
    cmp eax, TC_LINK_SECS
    jae .full
    ; an empty section occupies no address range and moves nothing
    cmp dword [rsi + OS_MEM_SIZE], 0
    je .place
    ; the first nonempty writable section after code starts a fresh page
    cmp r14d, 1
    jb .align
    test r15d, r15d
    jz .align
    xor r15d, r15d
    add r13, 4095
    jc .range
    and r13, -4096
.align:
    mov ecx, [rsi + OS_ALIGN]
    dec rcx
    add r13, rcx
    jc .range
    not rcx
    and r13, rcx
.place:
    call psec
    mov [rax + PS_OBJ], rbx
    mov [rax + PS_REC], rsi
    mov [rax + PS_BASE], r13
    mov ecx, [rsi + OS_MEM_SIZE]
    mov [rax + PS_SIZE], ecx
    mov edx, [rsi + OS_FLAGS]
    mov [rax + PS_FLAGS], edx
    test edx, SECF_X
    jz .not_x
    test ecx, ecx
    jz .not_x
    mov r15d, 1
.not_x:
    imul edx, r12d, 3
    add edx, r14d
    mov eax, [L + L_NSEC]
    mov [L + L_OBJSEC + rdx * 4], eax
    inc dword [L + L_NSEC]
    add r13, rcx
    jc .range
    mov rax, r13
    sub rax, [L + L_BASE]
    cmp rax, [L + L_IMGCAP]
    ja .full
    inc r12d
    jmp .obj
.next_kind:
    inc r14d
    cmp r14d, 3
    jb .kind
    mov rax, r13
    sub rax, [L + L_BASE]
    mov [L + L_IMGSIZE], rax
    xor eax, eax
    jmp .out
.range:
    mov edi, TC_E_RANGE
    mov esi, r12d
    call link_err
    mov eax, TC_E_RANGE
    jmp .out
.full:
    mov edi, TC_E_FULL
    mov esi, r12d
    call link_err
    mov eax, TC_E_FULL
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Build link symbols and their addresses; enter globals. -> eax 0 or error
build_symbols:
    push rbx
    push r12
    push r13
    push r14
    push r15
    lea rdi, [L + L_GLOBALS]
    lea rsi, [rbp + TCL_GB]
    mov edx, TC_LINK_GLOBAL_BUCKETS
    lea rcx, [rbp + TCL_GE]
    mov r8d, TC_LINK_SYM_MAX
    call strmap_init
    xor r12d, r12d                  ; object
.obj:
    cmp r12d, [L + L_COUNT]
    jae .done
    mov rax, [L + L_REQ]
    mov rax, [rax + TC_LINK_REQ_OBJECTS]
    mov rbx, [rax + r12 * 8]
    mov eax, [L + L_NSYM]
    mov [L + L_OBJSYM + r12 * 4], eax
    xor r13d, r13d                  ; object symbol
.sym:
    cmp r13d, [rbx + OB_SYMBOLS]
    jae .next_obj
    mov eax, [L + L_NSYM]
    cmp eax, TC_LINK_SYM_MAX
    jae .full
    call lsym
    mov r14, rax
    imul eax, r13d, OY_REC
    add eax, [rbx + OB_SYM_OFF]
    lea r15, [rbx + rax]            ; object symbol record
    mov [r14 + LS_REC], r15
    mov dword [r14 + LS_TARGET], TC_NO_SYM
    ; name: offset inside the string table, NUL-terminated there
    mov eax, [r15 + OY_NAME]
    mov ecx, [rbx + OB_STR_SIZE]
    cmp eax, ecx
    jae .format
    sub ecx, eax
    mov edx, [rbx + OB_STR_OFF]
    add eax, edx
    lea rdi, [rbx + rax]
    mov esi, ecx
    call str_nlen
    cmp eax, esi
    jae .format
    mov [r14 + LS_NAME], rdi
    mov [r14 + LS_LEN], eax
    ; address
    mov eax, [r15 + OY_SEC]
    cmp eax, 3
    jb .in_section
    cmp eax, TC_SEC_ABS
    je .absolute
    cmp eax, TC_SEC_UNDEF
    jne .format
    test dword [r15 + OY_FLAGS], SYM_EXTERN
    jz .format
    mov dword [r14 + LS_SEC], TC_NO_SYM
    mov dword [r14 + LS_DEF], 0
    mov eax, [L + L_NSYM]
    mov qword [rbp + TCL_ADDRS + rax * 8], 0
    jmp .next_sym
.absolute:
    mov dword [r14 + LS_SEC], TC_NO_SYM
    mov dword [r14 + LS_DEF], 1
    mov rdx, [r15 + OY_VALUE]
    jmp .store_addr
.in_section:
    imul edx, r12d, 3
    add edx, eax
    mov eax, [L + L_OBJSEC + rdx * 4]
    mov [r14 + LS_SEC], eax
    mov dword [r14 + LS_DEF], 1
    call psec
    mov rdx, [r15 + OY_VALUE]
    mov ecx, [rax + PS_SIZE]
    cmp rdx, rcx
    ja .format                      ; a label may sit at the section end
    add rdx, [rax + PS_BASE]
.store_addr:
    mov eax, [L + L_NSYM]
    mov [rbp + TCL_ADDRS + rax * 8], rdx
    ; export a defined global
    test dword [r15 + OY_FLAGS], SYM_GLOBAL
    jz .next_sym
    lea rdi, [L + L_GLOBALS]
    mov rsi, [r14 + LS_NAME]
    mov edx, [r14 + LS_LEN]
    call strmap_find
    cmp rax, -1
    jne .dup
    lea rdi, [L + L_GLOBALS]
    mov rsi, [r14 + LS_NAME]
    mov edx, [r14 + LS_LEN]
    mov ecx, [L + L_NSYM]
    xor r8d, r8d
    call strmap_put
    test eax, eax
    jnz .full
.next_sym:
    inc dword [L + L_NSYM]
    inc r13d
    jmp .sym
.dup:
    mov edi, TC_E_DUP
    mov esi, r13d
    call link_err
    jmp .next_sym
.next_obj:
    inc r12d
    jmp .obj
.done:
    ; resolve externs through the global map
    xor r12d, r12d
.resolve:
    cmp r12d, [L + L_NSYM]
    jae .resolved
    mov eax, r12d
    call lsym
    mov r14, rax
    cmp dword [r14 + LS_DEF], 0
    jne .resolve_next
    lea rdi, [L + L_GLOBALS]
    mov rsi, [r14 + LS_NAME]
    mov edx, [r14 + LS_LEN]
    call strmap_find
    cmp rax, -1
    je .resolve_next
    shl rax, 5
    add rax, [L + L_GLOBALS + SMAP_ENTRIES]
    mov eax, [rax + SMAP_ENTRY_VALUE]
    mov [r14 + LS_TARGET], eax
    mov rax, [rbp + TCL_ADDRS + rax * 8]
    mov [rbp + TCL_ADDRS + r12 * 8], rax
.resolve_next:
    inc r12d
    jmp .resolve
.resolved:
    mov eax, [L + L_FAIL]
    jmp .out
.format:
    mov edi, TC_E_FORMAT
    mov esi, r12d
    call link_err
    mov eax, TC_E_FORMAT
    jmp .out
.full:
    mov edi, TC_E_FULL
    mov esi, r12d
    call link_err
    mov eax, TC_E_FULL
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Validate and resolve the entry symbol. -> eax 0 or error
check_entry:
    push rbx
    push r12
    mov dword [L + L_ENTRY], TC_NO_SYM
    xor r12d, r12d
.obj:
    cmp r12d, [L + L_COUNT]
    jae .done
    mov rax, [L + L_REQ]
    mov rax, [rax + TC_LINK_REQ_OBJECTS]
    mov rbx, [rax + r12 * 8]
    mov eax, [rbx + OB_ENTRY]
    cmp eax, TC_NO_SYM
    je .next
    cmp dword [L + L_ENTRY], TC_NO_SYM
    jne .bad                        ; two objects name an entry
    add eax, [L + L_OBJSYM + r12 * 4]
    mov ebx, eax
    call lsym
    cmp dword [rax + LS_DEF], 0
    je .bad
    mov eax, [rax + LS_SEC]
    cmp eax, TC_NO_SYM
    je .bad
    call psec
    test dword [rax + PS_FLAGS], SECF_X
    jz .bad
    mov rcx, [rbp + TCL_ADDRS + rbx * 8]
    mov rdx, [rax + PS_BASE]
    cmp rcx, rdx
    jb .bad
    mov eax, [rax + PS_SIZE]
    add rdx, rax
    cmp rcx, rdx
    jae .bad
    mov [L + L_ENTRY], ebx
.next:
    inc r12d
    jmp .obj
.done:
    cmp dword [L + L_ENTRY], TC_NO_SYM
    jne .ok
    test dword [L + L_FLAGS], TC_LINK_F_ENTRY
    jnz .bad_noobj
.ok:
    xor eax, eax
    jmp .out
.bad_noobj:
    xor r12d, r12d
.bad:
    mov edi, TC_E_ENTRY
    mov esi, r12d
    call link_err
    mov eax, TC_E_ENTRY
.out:
    pop r12
    pop rbx
    ret

; Copy section bytes into the image in address order; zero gaps and .bss.
materialize:
    push rbx
    push r12
    mov rdi, [L + L_IMAGE]
    xor r12d, r12d
.sec:
    cmp r12d, [L + L_NSEC]
    jae .tail
    mov eax, r12d
    call psec
    mov rbx, rax
    mov rcx, [rbx + PS_BASE]
    sub rcx, [L + L_BASE]
    add rcx, [L + L_IMAGE]
    sub rcx, rdi
    xor eax, eax
    rep stosb                       ; gap before this section
    mov rdx, [rbx + PS_REC]
    mov rsi, [rbx + PS_OBJ]
    mov eax, [rdx + OS_DATA_OFF]
    add rsi, rax
    mov ecx, [rdx + OS_DATA_SIZE]
    rep movsb
    mov ecx, [rdx + OS_MEM_SIZE]
    sub ecx, [rdx + OS_DATA_SIZE]
    xor eax, eax
    rep stosb
    inc r12d
    jmp .sec
.tail:
    pop r12
    pop rbx
    ret

; RL_E* -> TC code
reloc_status:
    cmp eax, RL_ERANGE
    je .range
    cmp eax, RL_EOVERFLOW
    je .range
    cmp eax, RL_EFULL
    je .full
    mov eax, TC_E_FORMAT
    ret
.range:
    mov eax, TC_E_RANGE
    ret
.full:
    mov eax, TC_E_FULL
    ret

; Collect, sort and apply every relocation. -> eax 0 or error
apply_relocs:
    push rbx
    push r12
    push r13
    push r14
    push r15
    lea rdi, [L + L_RELOC]
    lea rsi, [rbp + TCL_RELOCS]
    mov edx, TC_LINK_RELOC_MAX
    call asm_reloc_init
    xor r12d, r12d                  ; object
.obj:
    cmp r12d, [L + L_COUNT]
    jae .apply
    mov rax, [L + L_REQ]
    mov rax, [rax + TC_LINK_REQ_OBJECTS]
    mov rbx, [rax + r12 * 8]
    xor r13d, r13d
.rel:
    cmp r13d, [rbx + OB_RELOCS]
    jae .next_obj
    imul eax, r13d, OR_REC
    add eax, [rbx + OB_REL_OFF]
    lea r14, [rbx + rax]
    mov eax, [r14 + OR_SEC]
    cmp eax, 3
    jae .format
    imul edx, r12d, 3
    add edx, eax
    mov eax, [L + L_OBJSEC + rdx * 4]
    call psec
    mov r15, rax
    ; the field lies inside the section's initialised bytes
    mov eax, [r14 + OR_KIND]
    cmp eax, RL_ABS32S
    ja .format
    lea rcx, [rel_width]
    movzx ecx, byte [rcx + rax]
    mov eax, [r14 + OR_OFF]
    add rax, rcx
    mov rdx, [r15 + PS_REC]
    mov edx, [rdx + OS_DATA_SIZE]
    cmp rax, rdx
    ja .format
    ; symbol: object-local index -> link symbol (an extern -> its target)
    mov eax, [r14 + OR_SYM]
    cmp eax, [rbx + OB_SYMBOLS]
    jae .format
    add eax, [L + L_OBJSYM + r12 * 4]
    mov ecx, eax
    call lsym
    cmp dword [rax + LS_DEF], 0
    jne .have_sym
    mov ecx, [rax + LS_TARGET]
    cmp ecx, TC_NO_SYM
    je .undef
.have_sym:
    mov rsi, [r15 + PS_BASE]
    sub rsi, [L + L_BASE]
    mov eax, [r14 + OR_OFF]
    add rsi, rax                    ; image offset of the field
    mov edx, ecx
    mov ecx, [r14 + OR_KIND]
    mov r8, [r14 + OR_ADDEND]
    lea rdi, [L + L_RELOC]
    call asm_reloc_add
    test eax, eax
    jnz .reloc_err
.next_rel:
    inc r13d
    jmp .rel
.undef:
    mov edi, TC_E_UNDEF
    mov esi, [r14 + OR_SYM]
    call link_err
    jmp .next_rel
.next_obj:
    inc r12d
    jmp .obj
.apply:
    cmp dword [L + L_FAIL], 0
    jne .failed
    lea rdi, [L + L_RELOC]
    call asm_reloc_sort
    test eax, eax
    jnz .reloc_err
    lea rdi, [L + L_RELOC]
    mov rsi, [L + L_IMAGE]
    mov rdx, [L + L_IMGSIZE]
    lea rcx, [rbp + TCL_ADDRS]
    mov r8d, [L + L_NSYM]
    mov r9, [L + L_BASE]
    call asm_reloc_apply
    test eax, eax
    jnz .apply_err
    xor eax, eax
    jmp .out
.apply_err:
    call reloc_status
    mov edi, eax
    mov rax, [L + L_RELOC + RL_FAILED]
    imul rax, rax, RL_ENTRY_SIZE
    mov esi, [rbp + TCL_RELOCS + rax + RL_OFFSET]
    call link_err
    jmp .failed
.reloc_err:
    call reloc_status
    mov edi, eax
    mov esi, r12d
    call link_err
    jmp .failed
.format:
    mov edi, TC_E_FORMAT
    mov esi, r12d
    call link_err
.failed:
    mov eax, [L + L_FAIL]
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Emit the TCDB store. -> eax 0 or error
emit_debug:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    ; sizes: header, sections, symbols without section symbols, lines
    xor r13d, r13d                  ; debug symbols
    xor r12d, r12d
.count:
    cmp r12d, [L + L_NSYM]
    jae .counted
    mov eax, r12d
    call lsym
    cmp dword [rax + LS_DEF], 0
    je .count_next
    mov rax, [rax + LS_REC]
    test dword [rax + OY_FLAGS], SYM_SECTION
    jnz .count_next
    inc r13d
.count_next:
    inc r12d
    jmp .count
.counted:
    xor r14d, r14d                  ; lines
    xor r12d, r12d
.count_lines:
    cmp r12d, [L + L_COUNT]
    jae .sized
    mov rax, [L + L_REQ]
    mov rax, [rax + TC_LINK_REQ_OBJECTS]
    mov rax, [rax + r12 * 8]
    add r14d, [rax + OB_LINES]
    inc r12d
    jmp .count_lines
.sized:
    mov eax, [L + L_NSEC]
    imul eax, DS_REC
    add eax, DB_HDR
    mov [rsp], eax                  ; symbol table offset
    imul ecx, r13d, DBS_REC
    add eax, ecx
    mov [rsp + 4], eax              ; line table offset
    mov ecx, r14d
    shl rcx, 5
    add rax, rcx
    mov [rsp + 8], rax              ; total
    mov rbx, [L + L_REQ]
    cmp rax, [rbx + TC_LINK_REQ_DEBUG_CAP]
    ja .full
    mov rbx, [rbx + TC_LINK_REQ_DEBUG]
    mov rdi, rbx
    xor eax, eax
    mov ecx, DB_HDR / 8
    rep stosq
    mov dword [rbx + DB_MAGIC], TC_DB_MAGIC
    mov [rbx + DB_SYMS], r13d
    mov [rbx + DB_LINES], r14d
    mov eax, [L + L_NSEC]
    mov [rbx + DB_SECS], eax
    mov rax, [L + L_BASE]
    mov [rbx + DB_BASE], rax
    mov rax, [L + L_IMGSIZE]
    mov [rbx + DB_SIZE], rax
    ; sections
    lea rdi, [rbx + DB_HDR]
    xor r12d, r12d
.sec:
    cmp r12d, [L + L_NSEC]
    jae .syms
    mov eax, r12d
    call psec
    mov rdx, [rax + PS_REC]
    mov rcx, [rdx + OS_NAME]
    mov [rdi + DS_NAME], rcx
    mov rcx, [rax + PS_BASE]
    mov [rdi + DS_BASE], rcx
    mov ecx, [rax + PS_SIZE]
    mov [rdi + DS_SIZE], rcx
    mov ecx, [rax + PS_FLAGS]
    mov [rdi + DS_FLAGS], ecx
    mov ecx, [rdx + OS_ALIGN]
    mov [rdi + DS_ALIGN], ecx
    add rdi, DS_REC
    inc r12d
    jmp .sec
.syms:
    xor r12d, r12d
.sym:
    cmp r12d, [L + L_NSYM]
    jae .lines
    mov eax, r12d
    call lsym
    mov r15, rax
    cmp dword [r15 + LS_DEF], 0
    je .sym_next
    mov rdx, [r15 + LS_REC]
    test dword [rdx + OY_FLAGS], SYM_SECTION
    jnz .sym_next
    push rdi
    xor eax, eax
    mov ecx, DBS_REC / 8
    rep stosq
    pop rdi
    push rdi
    mov rsi, [r15 + LS_NAME]
    mov ecx, [r15 + LS_LEN]
    cmp ecx, DBS_NAME_MAX
    jbe .name
    mov ecx, DBS_NAME_MAX
.name:
    rep movsb
    pop rdi
    mov rdx, [r15 + LS_REC]
    mov eax, [r15 + LS_SEC]
    mov [rdi + DBS_SEC], eax
    mov eax, [rdx + OY_FLAGS]
    mov [rdi + DBS_FLAGS], eax
    mov rax, [rbp + TCL_ADDRS + r12 * 8]
    mov [rdi + DBS_ADDR], rax
    mov rax, [rdx + OY_VALUE]
    mov [rdi + DBS_OFFSET], rax
    mov eax, [rdx + OY_SIZE]
    mov [rdi + DBS_SIZE], eax
    mov eax, [rdx + OY_LINE]
    mov [rdi + DBS_LINE], eax
    add rdi, DBS_REC
.sym_next:
    inc r12d
    jmp .sym
.lines:
    ; the line table is a source_map built in place
    lea rdi, [L + L_SMAP]
    mov esi, [rsp + 4]
    add rsi, rbx
    mov edx, r14d
    test edx, edx
    jnz .cap
    mov edx, 1
.cap:
    call source_map_init
    xor r12d, r12d                  ; object
.line_obj:
    cmp r12d, [L + L_COUNT]
    jae .line_sort
    mov rax, [L + L_REQ]
    mov rax, [rax + TC_LINK_REQ_OBJECTS]
    mov r13, [rax + r12 * 8]
    xor r14d, r14d
.line:
    cmp r14d, [r13 + OB_LINES]
    jae .line_obj_next
    imul eax, r14d, OL_REC
    add eax, [r13 + OB_LINE_OFF]
    lea r15, [r13 + rax]
    mov eax, [r15 + OL_SEC]
    cmp eax, 3
    jae .format
    imul edx, r12d, 3
    add edx, eax
    mov eax, [L + L_OBJSEC + rdx * 4]
    call psec
    mov ecx, [r15 + OL_OFF]
    mov edx, [r15 + OL_SIZE]
    add rcx, rdx
    mov edx, [rax + PS_SIZE]
    cmp rcx, rdx
    ja .format
    mov rsi, [rax + PS_BASE]
    mov eax, [r15 + OL_OFF]
    add rsi, rax
    mov edx, [r15 + OL_SIZE]
    mov ecx, [r15 + OL_SRC]
    mov r8d, [r15 + OL_LINE]
    mov r9d, [r15 + OL_COL]
    lea rdi, [L + L_SMAP]
    call source_map_add
    test eax, eax
    jnz .format
    inc r14d
    jmp .line
.line_obj_next:
    inc r12d
    jmp .line_obj
.line_sort:
    lea rdi, [L + L_SMAP]
    call source_map_sort
    test eax, eax
    jnz .format
    mov rax, [rsp + 8]
    mov [L + L_DBGSIZE], rax
    xor eax, eax
    jmp .out
.format:
    mov edi, TC_E_FORMAT
    mov esi, r12d
    call link_err
    mov eax, TC_E_FORMAT
    jmp .out
.full:
    mov edi, TC_E_FULL
    xor esi, esi
    call link_err
    mov eax, TC_E_FULL
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; toolchain_link(rdi = TC_LINK_REQ) -> eax TC_OK or the first error
toolchain_link:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    test rbx, rbx
    jz .noreq
    mov rbp, [rbx + TC_LINK_REQ_WS]
    test rbp, rbp
    jz .input
    cmp qword [rbx + TC_LINK_REQ_WS_CAP], TC_WORKSPACE_SIZE
    jb .input
    test rbp, TOOLCHAIN_WORKSPACE_ALIGN - 1
    jnz .align
    cmp qword [rbx + TC_LINK_REQ_OBJECTS], 0
    je .input
    cmp qword [rbx + TC_LINK_REQ_SIZES], 0
    je .input
    mov eax, [rbx + TC_LINK_REQ_COUNT]
    test eax, eax
    jz .input
    cmp eax, TC_MAX_OBJECTS
    ja .input
    test dword [rbx + TC_LINK_REQ_FLAGS], not TC_LINK_F_ENTRY
    jnz .input
    cmp qword [rbx + TC_LINK_REQ_IMAGE], 0
    je .input
    mov [L + L_REQ], rbx
    mov [L + L_COUNT], eax
    mov eax, [rbx + TC_LINK_REQ_FLAGS]
    mov [L + L_FLAGS], eax
    mov rax, [rbx + TC_LINK_REQ_BASE]
    mov [L + L_BASE], rax
    mov rax, [rbx + TC_LINK_REQ_IMAGE]
    mov [L + L_IMAGE], rax
    mov rax, [rbx + TC_LINK_REQ_IMAGE_CAP]
    mov [L + L_IMGCAP], rax
    xor eax, eax
    mov [L + L_IMGSIZE], rax
    mov [L + L_DBGSIZE], rax
    mov [L + L_NSEC], eax
    mov [L + L_NSYM], eax
    mov [L + L_FAIL], eax
    mov dword [L + L_ENTRY], TC_NO_SYM
    mov rdi, [rbx + TC_LINK_REQ_DIAG]
    mov rsi, [rbx + TC_LINK_REQ_DIAG_CAP]
    test rdi, rdi
    jnz .diag_cap
    xor esi, esi
.diag_cap:
    mov rax, 0xFFFFFFFF
    cmp rsi, rax
    jbe .sink
    mov rsi, rax
.sink:
    xor edx, edx
    call tc_sink_init
    ; validate every object first
    xor r12d, r12d
.check:
    cmp r12d, [L + L_COUNT]
    jae .checked
    mov rax, [rbx + TC_LINK_REQ_OBJECTS]
    mov rdi, [rax + r12 * 8]
    mov rax, [rbx + TC_LINK_REQ_SIZES]
    mov rsi, [rax + r12 * 8]
    call check_object
    test eax, eax
    jz .check_next
    mov edi, eax
    mov esi, r12d
    call link_err
.check_next:
    inc r12d
    jmp .check
.checked:
    mov eax, [L + L_FAIL]
    test eax, eax
    jnz .failed
    call place_sections
    test eax, eax
    jnz .failed
    call build_symbols
    test eax, eax
    jnz .failed
    call check_entry
    test eax, eax
    jnz .failed
    call materialize
    call apply_relocs
    test eax, eax
    jnz .failed
    cmp qword [rbx + TC_LINK_REQ_DEBUG], 0
    je .success
    call emit_debug
    test eax, eax
    jnz .failed
.success:
    xor r12d, r12d
    jmp .outputs
.failed:
    mov r12d, [L + L_FAIL]
    test r12d, r12d
    jnz .clear
    mov r12d, eax
.clear:
    ; placement metadata does not describe a usable artifact on failure
    xor eax, eax
    mov [L + L_IMGSIZE], rax
    mov [L + L_DBGSIZE], rax
    mov dword [L + L_ENTRY], TC_NO_SYM
.outputs:
    mov rcx, [rbx + TC_LINK_REQ_OUT_IMAGE]
    test rcx, rcx
    jz .no_img
    mov rax, [L + L_IMGSIZE]
    mov [rcx], rax
.no_img:
    mov rcx, [rbx + TC_LINK_REQ_OUT_DIAGS]
    test rcx, rcx
    jz .no_diag
    mov eax, [rbp + TC_WS_SINK + TCS_COUNT]
    mov [rcx], rax
.no_diag:
    mov rcx, [rbx + TC_LINK_REQ_OUT_DEBUG]
    test rcx, rcx
    jz .no_dbg
    mov rax, [L + L_DBGSIZE]
    mov [rcx], rax
.no_dbg:
    mov rcx, [rbx + TC_LINK_REQ_OUT_ENTRY]
    test rcx, rcx
    jz .done
    mov qword [rcx], 0
    mov eax, [L + L_ENTRY]
    cmp eax, TC_NO_SYM
    je .done
    mov rax, [rbp + TCL_ADDRS + rax * 8]
    mov [rcx], rax
.done:
    mov eax, r12d
    jmp .out
.noreq:
    mov eax, TC_E_INPUT
    jmp .out
.input:
    mov eax, TC_E_INPUT
    jmp .out
.align:
    mov eax, TC_E_ALIGN
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ======================================================================
; debug lookups (pure reads of a TCDB store; no workspace)
; ======================================================================

; rdi = TCDB -> rax = symbol table, rdx = line table (0 when not TCDB)
db_tables:
    xor eax, eax
    test rdi, rdi
    jz .out
    cmp dword [rdi + DB_MAGIC], TC_DB_MAGIC
    jne .out
    mov eax, [rdi + DB_SECS]
    imul rax, rax, DS_REC
    lea rax, [rdi + DB_HDR + rax]
    mov edx, [rdi + DB_SYMS]
    imul rdx, rdx, DBS_REC
    add rdx, rax
.out:
    ret

; rdi = TCDB, rsi = name, rdx = length -> rax = symbol record or 0.
; Names longer than DBS_NAME_MAX match on their stored prefix.
toolchain_debug_lookup_name:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    call db_tables
    test rax, rax
    jz .none
    mov r15, rax
    cmp r14, DBS_NAME_MAX
    jbe .len_ok
    mov r14d, DBS_NAME_MAX
.len_ok:
    xor ebx, ebx
.loop:
    cmp ebx, [r12 + DB_SYMS]
    jae .none
    imul rdi, rbx, DBS_REC
    add rdi, r15
    mov esi, DBS_NAME_MAX + 1
    call str_nlen
    cmp rax, r14
    jne .next
    mov rsi, r13
    mov rdx, r14
    call mem_cmp
    test eax, eax
    jz .found
.next:
    inc ebx
    jmp .loop
.found:
    mov rax, rdi
    jmp .out
.none:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = TCDB, rsi = address, rdx = out record (TC_DBL_*) -> eax 1 when any
; of symbol (nearest at or below), line or section matched
toolchain_debug_lookup_addr:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, SM_SIZE + 16
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    xor eax, eax
    test r14, r14
    jz .out
    mov [r14 + TC_DBL_SYM], rax
    mov [r14 + TC_DBL_LINE], rax
    mov [r14 + TC_DBL_SEC], rax
    call db_tables
    test rax, rax
    jz .none
    mov r15, rax                    ; symbols
    mov rbx, rdx                    ; lines
    ; section
    xor ecx, ecx
.sec:
    cmp ecx, [r12 + DB_SECS]
    jae .line
    imul rax, rcx, DS_REC
    lea rax, [r12 + DB_HDR + rax]
    mov rdx, [rax + DS_BASE]
    cmp r13, rdx
    jb .sec_next
    add rdx, [rax + DS_SIZE]
    cmp r13, rdx
    jae .sec_next
    mov [r14 + TC_DBL_SEC], rax
    jmp .line
.sec_next:
    inc ecx
    jmp .sec
.line:
    ; the line table is a sorted source_map: binary search
    mov ecx, [r12 + DB_LINES]
    test ecx, ecx
    jz .symbol
    mov [rsp + SM_ENTRIES], rbx
    mov [rsp + SM_COUNT], rcx
    mov [rsp + SM_CAPACITY], rcx
    mov qword [rsp + SM_SORTED], 1
    mov rdi, rsp
    mov rsi, r13
    lea rdx, [rsp + SM_SIZE]
    call source_map_find
    test eax, eax
    jnz .symbol
    mov rax, [rsp + SM_SIZE]
    shl rax, 5
    add rax, rbx
    mov [r14 + TC_DBL_LINE], rax
.symbol:
    ; nearest symbol at or below the address; a sized symbol that covers
    ; the address ends the search
    xor ecx, ecx
    xor r8d, r8d                    ; best record
    xor r9d, r9d                    ; best address
.sym:
    cmp ecx, [r12 + DB_SYMS]
    jae .sym_done
    imul rax, rcx, DBS_REC
    add rax, r15
    mov rdx, [rax + DBS_ADDR]
    cmp rdx, r13
    ja .sym_next
    test r8, r8
    jz .take
    cmp rdx, r9
    jb .sym_next
.take:
    mov r8, rax
    mov r9, rdx
    mov r10d, [rax + DBS_SIZE]
    test r10d, r10d
    jz .sym_next
    add rdx, r10
    cmp r13, rdx
    jb .sym_done
.sym_next:
    inc ecx
    jmp .sym
.sym_done:
    mov [r14 + TC_DBL_SYM], r8
    xor eax, eax
    mov rcx, [r14 + TC_DBL_SYM]
    or rcx, [r14 + TC_DBL_LINE]
    or rcx, [r14 + TC_DBL_SEC]
    jz .out
    mov eax, 1
    jmp .out
.none:
    xor eax, eax
.out:
    add rsp, SM_SIZE + 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

section '.rodata'
; field width per asm_reloc_u64 kind (RL_ABS8 .. RL_ABS32S)
rel_width db 1, 2, 4, 8, 4, 8, 4
