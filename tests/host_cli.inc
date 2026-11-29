; host_cli.inc - run guest objects that mask interrupts in a host process.
;
; Guest locks bracket their critical sections with pushfq/cli ... popfq.
; At CPL 3 `cli` and `sti` raise #GP (SIGSEGV); popfq silently keeps IF. A
; single-threaded host probe has no interrupts to mask, so the SIGSEGV
; handler installed by host_cli_install steps over exactly those two
; one-byte opcodes and terminates the probe (exit 98) on any other fault.
;
;   call host_cli_install   ; once, before calling guest code

HC_SIGSEGV      = 11
HC_SA_SIGINFO   = 4
HC_SA_RESTORER  = 0x04000000
HC_UC_RIP       = 40 + 16 * 8        ; ucontext_t.uc_mcontext.gregs[REG_RIP]

host_cli_install:
    mov eax, 13                      ; rt_sigaction
    mov edi, HC_SIGSEGV
    lea rsi, [hc_action]
    xor edx, edx
    mov r10d, 8
    syscall
    test rax, rax
    jnz hc_fatal
    ret

hc_handler:                          ; rdi signal, rsi siginfo, rdx ucontext
    mov rax, [rdx + HC_UC_RIP]
    mov cl, [rax]
    cmp cl, 0xFA                     ; cli
    je .step
    cmp cl, 0xFB                     ; sti
    jne hc_fatal
.step:
    inc qword [rdx + HC_UC_RIP]
    ret

hc_restorer:
    mov eax, 15                      ; rt_sigreturn
    syscall

hc_fatal:
    mov eax, 60
    mov edi, 98
    syscall

align 8
hc_action:
    dq hc_handler
    dq HC_SA_SIGINFO or HC_SA_RESTORER
    dq hc_restorer
    dq 0                             ; sa_mask
