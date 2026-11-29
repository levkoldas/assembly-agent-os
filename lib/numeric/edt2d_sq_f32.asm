; edt2d_sq_f32.asm - separable 2D squared-distance transform.
;
; Pure library; caller-owned grid, output and scratch.

format ELF64
use64

include 'edt2d_sq_f32.inc'

extrn edt1d_sq_f32
public edt2d_work_size
public edt2d_sq_f32

section '.text' executable

; edt2d_work_size(rdi=width, rsi=height) -> rax bytes or 0
edt2d_work_size:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .bad
 mov rax, 0xFFFFFFFF
 cmp rdi, rax
 ja .bad
 cmp rsi, rax
 ja .bad
 mov r8, rdi
 imul r8, rsi
 jc .bad
 shl r8, 2
 jc .bad
 mov r9, rdi
 cmp r9, rsi
 cmovb r9, rsi
 shl r9, 4
 jc .bad
 add r8, r9
 jc .bad
 add r8, 4
 jc .bad
 mov rax, r8
 ret
.bad:
 xor eax, eax
 ret

; edt2d_sq_f32(rdi=grid, rsi=width, rdx=height, rcx=out, r8=work)
edt2d_sq_f32:
 test rdi, rdi
 jz .bad
 test rcx, rcx
 jz .bad
 test r8, r8
 jz .bad
 test rsi, rsi
 jz .bad
 test rdx, rdx
 jz .bad
 mov rax, 0xFFFFFFFF
 cmp rsi, rax
 ja .bad
 cmp rdx, rax
 ja .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 56
 mov r12, rdi
 mov r13, rcx
 mov r14, rsi
 mov r15, rdx
 mov rbx, r8                    ; temporary plane
 mov rbp, r14
 cmp rbp, r15
 cmovb rbp, r15                 ; maximum dimension
 mov rax, r14
 imul rax, r15
 jc .bad_pop
 shl rax, 2
 jc .bad_pop
 mov [rsp], rbx
 mov rcx, rbx
 add rcx, rax
 jc .bad_pop
 mov [rsp + 8], rcx             ; gathered line input
 mov rdx, rbp
 shl rdx, 2
 add rcx, rdx
 jc .bad_pop
 mov [rsp + 16], rcx            ; transformed line output
 add rcx, rdx
 jc .bad_pop
 mov [rsp + 24], rcx            ; u32 envelope vertices
 add rcx, rdx
 jc .bad_pop
 mov [rsp + 32], rcx            ; f32 intersections
 mov qword [rsp + 40], 0
.row:
 mov rax, [rsp + 40]
 cmp rax, r15
 jae .columns
 mov rcx, rax
 imul rcx, r14
 lea rdi, [r12 + rcx*4]
 mov rdx, [rsp]
 lea rdx, [rdx + rcx*4]
 mov rsi, r14
 mov rcx, [rsp + 24]
 mov r8, [rsp + 32]
 call edt1d_sq_f32
 test eax, eax
 jnz .bad_pop
 inc qword [rsp + 40]
 jmp .row
.columns:
 mov qword [rsp + 40], 0
.column:
 mov rax, [rsp + 40]
 cmp rax, r14
 jae .ok_pop
 ; Gather the column into a contiguous f32 line.
 mov r9, [rsp]
 lea r9, [r9 + rax*4]
 mov r10, [rsp + 8]
 mov r11, r14
 shl r11, 2
 xor r8d, r8d
.gather:
 cmp r8, r15
 jae .transpose
 movss xmm0, [r9]
 movss [r10 + r8*4], xmm0
 add r9, r11
 inc r8
 jmp .gather
.transpose:
 mov rdi, [rsp + 8]
 mov rsi, r15
 mov rdx, [rsp + 16]
 mov rcx, [rsp + 24]
 mov r8, [rsp + 32]
 call edt1d_sq_f32
 test eax, eax
 jnz .bad_pop
 ; Scatter the transformed column into the output plane.
 mov rax, [rsp + 40]
 mov r9, r13
 lea r9, [r9 + rax*4]
 mov r10, [rsp + 16]
 mov r11, r14
 shl r11, 2
 xor r8d, r8d
.scatter:
 cmp r8, r15
 jae .next_column
 movss xmm0, [r10 + r8*4]
 movss [r9], xmm0
 add r9, r11
 inc r8
 jmp .scatter
.next_column:
 inc qword [rsp + 40]
 jmp .column
.ok_pop:
 xor eax, eax
 jmp .pop
.bad_pop:
 mov eax, 1
.pop:
 add rsp, 56
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, 1
 ret
