; Independent Aho-Corasick tests.
format ELF64
use64
include '../lib/text/ac_u8.inc'
extrn ac_u8_build
extrn ac_u8_scan

section '.text' executable
public _start
_start:
    cld
    lea rax, [rec]
    lea rcx, [pat_ptrs]
    mov [rax + AC_PAT_PTRS], rcx
    lea rcx, [pat_lens]
    mov [rax + AC_PAT_LENS], rcx
    mov qword [rax + AC_PAT_COUNT], 4
    lea rcx, [text_ushers]
    mov [rax + AC_TEXT], rcx
    mov qword [rax + AC_TEXT_LEN], 6
    mov qword [rax + AC_NODE_CAP], 16
    mov qword [rax + AC_EDGE_CAP], 16
    lea rcx, [goto_head]
    mov [rax + AC_GOTO], rcx
    lea rcx, [edge_sym]
    mov [rax + AC_ESYM], rcx
    lea rcx, [edge_child]
    mov [rax + AC_ECHILD], rcx
    lea rcx, [edge_next]
    mov [rax + AC_ENEXT], rcx
    lea rcx, [fail_link]
    mov [rax + AC_FAIL], rcx
    lea rcx, [out_head]
    mov [rax + AC_OUTHEAD], rcx
    lea rcx, [out_next]
    mov [rax + AC_OUTNEXT], rcx
    lea rcx, [bfs_queue]
    mov [rax + AC_QUEUE], rcx
    lea rcx, [matches]
    mov [rax + AC_MATCHES], rcx
    mov qword [rax + AC_MATCH_CAP], 8

    lea rdi, [rec]
    call ac_u8_build
    test eax, eax
    jnz fail1
    lea rdi, [rec]
    call ac_u8_scan
    test eax, eax
    jnz fail1
    cmp qword [rec + AC_MATCH_COUNT], 3
    jne fail1

    ; Verify the three expected (pattern id, end position) records.
    xor r12d, r12d
    xor r13d, r13d
    xor r14d, r14d
.record:
    cmp r12d, 3
    jae .record_done
    mov eax, [matches + r12*8]
    mov ecx, [matches + r12*8 + 4]
    cmp eax, 0
    jne .check1
    cmp ecx, 3
    jne fail1
    inc r14d
    jmp .record_next
.check1:
    cmp eax, 1
    jne .check3
    cmp ecx, 3
    jne fail1
    inc r14d
    jmp .record_next
.check3:
    cmp eax, 3
    jne fail1
    cmp ecx, 5
    jne fail1
    inc r13d
.record_next:
    inc r12d
    jmp .record
.record_done:
    cmp r13d, 1
    jne fail1
    cmp r14d, 2
    jne fail1

    ; No matches.
    lea rax, [rec]
    lea rcx, [text_none]
    mov [rax + AC_TEXT], rcx
    mov qword [rax + AC_TEXT_LEN], 5
    lea rdi, [rec]
    call ac_u8_scan
    test eax, eax
    jnz fail2
    cmp qword [rec + AC_MATCH_COUNT], 0
    jne fail2

    ; Output capacity is explicit.
    lea rax, [rec]
    lea rcx, [text_ushers]
    mov [rax + AC_TEXT], rcx
    mov qword [rax + AC_TEXT_LEN], 6
    mov qword [rax + AC_MATCH_CAP], 1
    lea rdi, [rec]
    call ac_u8_scan
    cmp eax, AC_EFULL
    jne fail3
    cmp qword [rec + AC_MATCH_COUNT], 1
    jne fail3

    ; Trie capacity exhaustion is reported.
    lea rax, [rec]
    mov qword [rax + AC_MATCH_CAP], 8
    mov qword [rax + AC_NODE_CAP], 2
    lea rdi, [rec]
    call ac_u8_build
    cmp eax, AC_EFULL
    jne fail4

    ; Empty pattern is invalid.
    lea rax, [rec]
    mov qword [rax + AC_NODE_CAP], 16
    lea rcx, [empty_pat_lens]
    mov [rax + AC_PAT_LENS], rcx
    lea rdi, [rec]
    call ac_u8_build
    cmp eax, AC_EINVAL
    jne fail5
    ; NULL record is invalid.
    xor edi, edi
    call ac_u8_build
    cmp eax, AC_EINVAL
    jne fail5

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
    jmp fail
fail5:
    mov eax, 5
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
pat_he:    db 'he'
pat_she:   db 'she'
pat_his:   db 'his'
pat_hers:  db 'hers'
pat_ptrs:  dq pat_he, pat_she, pat_his, pat_hers
pat_lens:  dd 2,3,3,4
empty_pat_lens: dd 0,3,3,4
text_ushers: db 'ushers'
text_none:   db 'xyzzy'

section '.bss' writeable align 64
rec:  rb AC_SIZE
goto_head:  rd 16
edge_sym:   rb 16
edge_child: rd 16
edge_next:  rd 16
fail_link:  rd 16
out_head:   rd 16
out_next:   rd 4
bfs_queue:  rd 16
matches:    rq 8
