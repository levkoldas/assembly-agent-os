; SSE2 structural JSON scanner tests.
format ELF64
use64
include '../lib/language/json_scan.inc'
extrn json_scan_block

section '.text' executable
public _start
_start:
    cld
    ; Object structure outside strings.
    lea rdi, [block_object]
    lea rsi, [state]
    lea rdx, [scan_out]
    call json_scan_block
    test eax, eax
    jnz fail1
    mov eax, 0x28A
    cmp word [scan_out + JSO_QUOTE_MASK], ax
    jne fail1
    mov eax, 0x1451
    cmp word [scan_out + JSO_STRUCT_MASK], ax
    jne fail1
    cmp dword [scan_out + JSO_IN_STRING_AFTER], 0
    jne fail1
    cmp dword [scan_out + JSO_BACKSLASH_PARITY], 0
    jne fail1

    ; Escaped quote is not a delimiter.
    lea rax, [state]
    mov qword [rax], 0
    lea rdi, [block_escaped]
    lea rsi, [state]
    lea rdx, [scan_out]
    call json_scan_block
    test eax, eax
    jnz fail2
    mov eax, 0x21
    cmp word [scan_out + JSO_QUOTE_MASK], ax
    jne fail2
    cmp word [scan_out + JSO_STRUCT_MASK], 0
    jne fail2
    cmp dword [scan_out + JSO_IN_STRING_AFTER], 0
    jne fail2

    ; Structural bytes inside a string are suppressed.
    lea rax, [state]
    mov qword [rax], 0
    lea rdi, [block_in_string]
    lea rsi, [state]
    lea rdx, [scan_out]
    call json_scan_block
    test eax, eax
    jnz fail3
    mov eax, 0x81
    cmp word [scan_out + JSO_QUOTE_MASK], ax
    jne fail3
    cmp word [scan_out + JSO_STRUCT_MASK], 0
    jne fail3
    cmp dword [scan_out + JSO_IN_STRING_AFTER], 0
    jne fail3

    ; A quote continuing an odd trailing backslash run is escaped.
    lea rax, [state]
    mov qword [rax], 0
    lea rdi, [block_backslash]
    lea rsi, [state]
    lea rdx, [scan_out]
    call json_scan_block
    test eax, eax
    jnz fail4
    cmp dword [scan_out + JSO_BACKSLASH_PARITY], 1
    jne fail4
    lea rdi, [block_quote]
    lea rsi, [state]
    lea rdx, [scan_out]
    call json_scan_block
    test eax, eax
    jnz fail4
    cmp word [scan_out + JSO_QUOTE_MASK], 0
    jne fail4
    cmp dword [scan_out + JSO_IN_STRING_AFTER], 0
    jne fail4

    mov eax, 60
    xor edi, edi
    syscall

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
    jmp fail
fail3:
    mov eax, 3
    jmp fail
fail4:
    mov eax, 4
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
block_object: db '{', '"', 'a', '"', ':', '1', ',', '"', 'b', '"', ':', '2', '}', ' ', ' ', ' '
block_escaped: db '"', 'a', 0x5C, '"', 'b', '"', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' '
block_in_string: db '"', '{', '}', '[', ']', ':', ',', '"', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' '
block_backslash: times 15 db ' '
    db 0x5C
block_quote: db '"', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' '

section '.bss' writeable align 64
state: rq 1
scan_out:   rb JSO_SIZE
