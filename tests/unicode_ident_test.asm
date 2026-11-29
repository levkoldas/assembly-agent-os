; Independent identifier-property tests.
format ELF64
use64
extrn unicode_xid_start
extrn unicode_xid_continue
extrn unicode_default_ignorable

section '.text' executable
public _start
_start:
    mov edi, 0x41
    call unicode_xid_start
    cmp eax, 1
    jne fail1
    mov edi, 0x30
    call unicode_xid_start
    test eax, eax
    jnz fail2
    mov edi, 0x30
    call unicode_xid_continue
    cmp eax, 1
    jne fail2
    mov edi, 0x5F
    call unicode_xid_start
    test eax, eax
    jnz fail3
    mov edi, 0x5F
    call unicode_xid_continue
    cmp eax, 1
    jne fail3
    mov edi, 0x301
    call unicode_xid_start
    test eax, eax
    jnz fail4
    mov edi, 0x301
    call unicode_xid_continue
    cmp eax, 1
    jne fail4
    mov edi, 0x200D
    call unicode_xid_continue
    cmp eax, 1
    jne fail5
    mov edi, 0x200D
    call unicode_default_ignorable
    cmp eax, 1
    jne fail5
    mov edi, 0x1F600
    call unicode_xid_start
    test eax, eax
    jnz fail6
    mov edi, 0x1F600
    call unicode_default_ignorable
    test eax, eax
    jnz fail6

    xor edi, edi
    mov eax, 60
    syscall

fail1: mov eax, 1
       jmp fail
fail2: mov eax, 2
       jmp fail
fail3: mov eax, 3
       jmp fail
fail4: mov eax, 4
       jmp fail
fail5: mov eax, 5
       jmp fail
fail6: mov eax, 6
fail:
    mov edi, eax
    mov eax, 60
    syscall
