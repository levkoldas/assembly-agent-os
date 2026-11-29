; Host probe: run the PNG codec self-test against the shared checksum objects.
format ELF64
use64
extrn codec_self_test
section '.text' executable
public _start
_start:
    cld
    call codec_self_test
    mov [result], eax
    mov eax, 1
    mov edi, 1
    lea rsi, [result]
    mov edx, 4
    syscall
    mov eax, 60
    mov edi, [result]
    syscall
section '.bss' writeable align 16
result: rd 1
