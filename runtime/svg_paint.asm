; svg_paint.asm - replays an SVG render tree (lib/graphics/svg.asm) as
; render scene commands.
;
; Placement: the compiler is a pure library (lib/graphics); this walker is
; the only SVG code that calls the renderer (runtime/render.asm paint_*), so
; it lives in runtime/ beside it.  tools/layer_audit.c allows runtime ->
; runtime and runtime -> library edges; a library calling the renderer
; would be an upward edge, and apps/ placement would hide a reusable
; renderer client from other runtime users.  It keeps no state of its own.
;
; svg_paint(rdi=tree, rsi=f32[6] tree space -> device, or 0) -> eax 0, or 1
; when render_overflow is set after the replay (the frame fails
; explicitly; see runtime/render.asm).  For every command:
;   FILL / STROKE  M = transform * command transform (transform2d_mul_f32);
;                  a gradient paint gets GR_INV = (M * SVG_GRAD_XFORM)^-1
;                  written into its record (a singular map draws nothing);
;                  paint_fill / paint_stroke with the tree's PSEG path, the
;                  STK copy with its dash array address;
;   PUSH_CLIP      each entry's SVG_CLIPX_DEV = transform * local, CE_PATH /
;                  CE_XFORM pointed at the entry's PATHREC / DEV;
;                  paint_push_clip(entries, count);
;   POP_CLIP, PUSH_LAYER (opacity), POP_LAYER map one to one.
; The tree is borrowed until render_execute returns and written by the
; call (gradient inverses, clip entry pointers): one replay of a tree per
; frame at a time.  Cost: one 2x3 product per command (and an inverse per
; gradient); everything else is the renderer's.

format ELF64
use64

include 'graphics.inc'
include 'lib/graphics/transform2d_f32.inc'
include 'lib/text/paragraph.inc'
include 'lib/graphics/svg.inc'

extrn paint_fill
extrn paint_stroke
extrn paint_push_clip
extrn paint_pop_clip
extrn paint_push_layer
extrn paint_pop_layer
extrn render_overflow
extrn transform2d_mul_f32
extrn transform2d_invert_f32

public svg_paint

section '.text' executable

SP2_XFORM = 0                           ; qword caller transform or 0
SP2_M     = 8                           ; f32[6] command transform
SP2_GM    = 32                          ; f32[6] gradient space -> device
SP2_PATH  = 56                          ; PATHREC
SP2_BS    = 72                          ; BS paint
SP2_STK   = 104                         ; STK copy
SP2_FRAME = SP2_STK + STK_SIZE + 8

svg_paint:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, SP2_FRAME
    mov rbx, rdi                    ; tree
    mov [rsp + SP2_XFORM], rsi
    mov r12d, [rbx + SVG_TREE_CMDS]
    add r12, rbx                    ; command
    mov r13d, [rbx + SVG_TREE_NCMDS]
.cmd:
    test r13d, r13d
    jz .done
    mov eax, [r12 + SVG_CMD_KIND]
    cmp eax, SVG_FILL
    je .draw
    cmp eax, SVG_STROKE
    je .draw
    cmp eax, SVG_PUSH_CLIP
    je .push_clip
    cmp eax, SVG_POP_CLIP
    je .pop_clip
    cmp eax, SVG_PUSH_LAYER
    je .push_layer
    cmp eax, SVG_POP_LAYER
    jne .next
    call paint_pop_layer
    jmp .next
.pop_clip:
    call paint_pop_clip
    jmp .next
.push_layer:
    mov edi, [r12 + SVG_CMD_ARG]
    call paint_push_layer
    jmp .next
.push_clip:
    mov r14d, [r12 + SVG_CMD_ARG]
    mov ebp, [r12 + SVG_CMD_SEGS]
    add rbp, rbx                    ; CE array
    mov r8d, [r12 + SVG_CMD_NSEGS]
    add r8, rbx                     ; SVG_CLIPX array
    xor ecx, ecx
.entry:
    cmp ecx, r14d
    jae .entries_done
    push rcx
    push r8
    imul r9, rcx, CE_SIZE
    add r9, rbp
    imul r10, rcx, SVG_CLIPX_BYTES
    add r10, r8
    mov eax, [r10 + SVG_CLIPX_SEGS]
    add rax, rbx
    mov [r10 + SVG_CLIPX_PATH + PATHREC_SEGS], rax
    lea rax, [r10 + SVG_CLIPX_PATH]
    mov [r9 + CE_PATH], rax
    lea rax, [r10 + SVG_CLIPX_DEV]
    mov [r9 + CE_XFORM], rax
    ; DEV = caller transform * local
    lea rdi, [r10 + SVG_CLIPX_DEV]
    lea rdx, [r10 + SVG_CLIPX_LOCAL]
    mov rsi, [rsp + 16 + SP2_XFORM]
    call .compose
    pop r8
    pop rcx
    inc ecx
    jmp .entry
.entries_done:
    mov rdi, rbp
    mov esi, r14d
    call paint_push_clip
    jmp .next
.draw:
    lea rdi, [rsp + SP2_M]
    mov rsi, [rsp + SP2_XFORM]
    lea rdx, [r12 + SVG_CMD_XFORM]
    call .compose
    mov eax, [r12 + SVG_CMD_SEGS]
    add rax, rbx
    mov [rsp + SP2_PATH + PATHREC_SEGS], rax
    mov eax, [r12 + SVG_CMD_NSEGS]
    mov [rsp + SP2_PATH + PATHREC_COUNT], eax
    mov dword [rsp + SP2_PATH + PATHREC_COUNT + 4], 0
    mov eax, [r12 + SVG_CMD_PAINT]
    mov [rsp + SP2_BS + BS_KIND], eax
    mov ecx, [r12 + SVG_CMD_COLOR]
    mov [rsp + SP2_BS + BS_COLOR], ecx
    xor ecx, ecx
    mov [rsp + SP2_BS + BS_DATA], rcx
    mov [rsp + SP2_BS + BS_X], rcx
    mov [rsp + SP2_BS + BS_COVER], rcx
    cmp eax, BLEND_SRC_SOLID
    je .painted
    ; gradient: GR_INV = (M * gradient transform)^-1
    mov ebp, [r12 + SVG_CMD_GRAD]
    add rbp, rbx
    mov [rsp + SP2_BS + BS_DATA], rbp
    lea rdi, [rsp + SP2_GM]
    lea rsi, [rsp + SP2_M]
    lea rdx, [rbp + SVG_GRAD_XFORM]
    call transform2d_mul_f32
    lea rdi, [rbp + GR_INV]
    lea rsi, [rsp + SP2_GM]
    call transform2d_invert_f32
    test eax, eax
    jnz .next                       ; singular: nothing visible
.painted:
    cmp dword [r12 + SVG_CMD_KIND], SVG_STROKE
    je .stroke
    lea rdi, [rsp + SP2_PATH]
    lea rsi, [rsp + SP2_M]
    mov edx, [r12 + SVG_CMD_ARG]
    lea rcx, [rsp + SP2_BS]
    call paint_fill
    jmp .next
.stroke:
    mov esi, [r12 + SVG_CMD_STROKE]
    add rsi, rbx
    lea rdi, [rsp + SP2_STK]
    mov ecx, STK_SIZE
    rep movsb
    mov rax, [rsp + SP2_STK + STK_DASH]
    test rax, rax
    jz .solid
    add rax, rbx
.solid:
    cmp dword [rsp + SP2_STK + STK_DASH_COUNT], 0
    jne .dashed
    xor eax, eax
.dashed:
    mov [rsp + SP2_STK + STK_DASH], rax
    lea rdi, [rsp + SP2_PATH]
    lea rsi, [rsp + SP2_M]
    lea rdx, [rsp + SP2_STK]
    lea rcx, [rsp + SP2_BS]
    call paint_stroke
.next:
    add r12, SVG_CMD_BYTES
    dec r13d
    jmp .cmd
.done:
    xor eax, eax
    cmp dword [render_overflow], 0
    setne al
    add rsp, SP2_FRAME
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = out f32[6], rsi = caller transform or 0, rdx = f32[6] -> out =
; rsi * rdx (a copy of rdx without a caller transform).
.compose:
    test rsi, rsi
    jz .copy
    jmp transform2d_mul_f32
.copy:
    movdqu xmm0, [rdx]
    movdqu [rdi], xmm0
    mov rax, [rdx + 16]
    mov [rdi + 16], rax
    ret
