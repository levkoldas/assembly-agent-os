; av2_boot_checks.asm - BOOT_DIAGNOSTICS check of the AV2 decoder.
;
; Linked only into the diagnostic image (system/kernel.asm runs it after the
; AV1 video_self_test) and into tests/av2_self_test on the host.  It decodes
; the committed conformance stream intra_64x64_10b.obu (AV2 Annex B, 64x64
; 10-bit 4:2:0, three frames) through the public decoder API exactly as the
; media commands do (av2_probe, av2_dec_work_size / av2_dec_init, one OBU
; per av2_dec_decode call, the end-of-bitstream flush, av2_dec_frame) and
; requires every output frame's MD5 to equal the AVM v1.0.0 reference list
; (assets/spec/av2-conformance/intra_64x64_10b.obu.md5: Y, U, V rows of
; little-endian u16 samples, the avmdec --rawvideo layout).  The caller owns
; the workspace (av2_self_test_workspace_bytes, 64-byte aligned); nothing is
; retained.

format ELF64
use64

include 'lib/media/av2_dec.inc'
include 'lib/crypto/md5.inc'

public av2_self_test
public av2_self_test_workspace_bytes

extrn av2_probe
extrn av2_dec_work_size
extrn av2_dec_init
extrn av2_dec_decode
extrn av2_dec_frame
extrn md5_init
extrn md5_update
extrn md5_final

; workspace: scratch records, then the decoder work area at AST_WORK
AST_MD5         = 0                     ; MD5 context (MD5_CTX_SIZE)
AST_DIGEST      = 96
AST_FRAME       = 128                   ; AV2_FRAME
AST_PROBE       = 208                   ; AV2_PROBE
AST_WORK        = 256
AST_DIM         = 64                    ; intra_64x64_10b
assert AST_MD5 + MD5_CTX_SIZE <= AST_DIGEST
assert AST_FRAME + AV2_FRAME_SIZE <= AST_PROBE
assert AST_PROBE + AV2_PROBE_SIZE <= AST_WORK

section '.rodata' align 64
ast_obu:
        file    'assets/spec/av2-conformance/intra_64x64_10b.obu'
ast_obu_bytes = $ - ast_obu
align 4
ast_md5:                                ; dd count, count x 16-byte MD5
        dd      3
        db      0xbb, 0xcf, 0x48, 0xb9, 0xf6, 0x32, 0x6a, 0x30, 0x9b, 0xc3, 0x91, 0x0d, 0x08, 0xe3, 0x53, 0xf0
        db      0x44, 0x47, 0x0b, 0x52, 0xc2, 0xef, 0xba, 0xf1, 0x08, 0x00, 0x79, 0x52, 0x05, 0x19, 0x41, 0x91
        db      0x5c, 0x0c, 0xa6, 0x61, 0x0f, 0xa8, 0x4d, 0x70, 0x94, 0xc0, 0xa4, 0xb9, 0x67, 0xa6, 0x2b, 0x0e

section '.text' executable

; av2_self_test_workspace_bytes() -> rax: AST_WORK plus the decoder work
; area for the embedded stream's maximum frame size.
av2_self_test_workspace_bytes:
        sub     rsp, 8
        mov     edi, AST_DIM
        mov     esi, AST_DIM
        call    av2_dec_work_size
        add     rax, AST_WORK
        add     rsp, 8
        ret

; av2_self_test(rdi = workspace, 64-byte aligned) -> eax 0, or the failing
; step: 1 workspace alignment, probe report or decoder setup; 2 OBU framing
; or av2_dec_decode; 3 av2_dec_frame or an output outside 10-bit 4:2:0;
; 4 MD5 mismatch; 5 output frame count differs from the list.
av2_self_test:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     rbx, rdi
        test    edi, 63
        jnz     .e1
        lea     rdi, [ast_obu]
        mov     esi, ast_obu_bytes
        lea     rdx, [rbx + AST_PROBE]
        call    av2_probe
        test    eax, eax
        jnz     .e1
        cmp     dword [rbx + AST_PROBE + AV2_PROBE.max_width], AST_DIM
        jne     .e1
        cmp     dword [rbx + AST_PROBE + AV2_PROBE.max_height], AST_DIM
        jne     .e1
        cmp     dword [rbx + AST_PROBE + AV2_PROBE.bit_depth], 10
        jne     .e1
        cmp     dword [rbx + AST_PROBE + AV2_PROBE.monochrome], 0
        jne     .e1
        mov     edi, AST_DIM
        mov     esi, AST_DIM
        call    av2_dec_work_size
        test    rax, rax
        jz      .e1
        lea     rdi, [rbx + AST_WORK]
        mov     rsi, rax
        mov     edx, AST_DIM
        mov     ecx, AST_DIM
        call    av2_dec_init
        test    eax, eax
        jnz     .e1
        lea     rbp, [rbx + AST_WORK]   ; decoder context
        lea     r12, [ast_obu]          ; next OBU
        xor     r13d, r13d              ; frames checked
        xor     r14d, r14d              ; 1 once flushed
.obu:
        lea     rdx, [ast_obu + ast_obu_bytes]
        cmp     r12, rdx
        jae     .flush
        sub     rdx, r12                ; bytes available
        xor     eax, eax                ; Annex B obu_length (leb128)
        xor     ecx, ecx
        xor     r8d, r8d
.leb:
        cmp     r8, rdx
        jae     .e2
        movzx   r9d, byte [r12 + r8]
        inc     r8
        mov     r10d, r9d
        and     r10d, 0x7f
        shl     r10, cl
        or      rax, r10
        test    r9d, 0x80
        jz      .leb_done
        add     ecx, 7
        cmp     ecx, 56
        jb      .leb
        jmp     .e2
.leb_done:
        sub     rdx, r8
        cmp     rax, rdx
        ja      .e2
        lea     rdx, [rax + r8]
        mov     rsi, r12
        add     r12, rdx
        mov     rdi, rbp
        call    av2_dec_decode
        test    eax, eax
        jnz     .e2
.frame:
        mov     rdi, rbp
        lea     rsi, [rbx + AST_FRAME]
        call    av2_dec_frame
        cmp     eax, AV2_ENOFRAME
        je      .drained
        test    eax, eax
        jnz     .e3
        cmp     r13d, [ast_md5]
        jae     .e5
        mov     rdi, rbx
        call    ast_frame_md5
        test    eax, eax
        jnz     .e3
        mov     eax, r13d
        shl     eax, 4
        lea     rsi, [ast_md5 + 4 + rax]
        lea     rdi, [rbx + AST_DIGEST]
        mov     ecx, MD5_DIGEST_SIZE
        repe    cmpsb
        jne     .e4
        inc     r13d
        jmp     .frame
.drained:
        test    r14d, r14d
        jz      .obu
        xor     eax, eax
        cmp     r13d, [ast_md5]
        je      .ret
        jmp     .e5
.flush:
        mov     r14d, 1
        mov     rdi, rbp
        xor     esi, esi
        xor     edx, edx
        call    av2_dec_decode
        test    eax, eax
        jnz     .e2
        jmp     .frame
.e1:
        mov     eax, 1
        jmp     .ret
.e2:
        mov     eax, 2
        jmp     .ret
.e3:
        mov     eax, 3
        jmp     .ret
.e4:
        mov     eax, 4
        jmp     .ret
.e5:
        mov     eax, 5
.ret:
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ast_frame_md5(rdi = workspace) -> eax 0 with the MD5 of the AV2_FRAME at
; AST_FRAME (10-bit 4:2:0: Y, U, V rows of u16 samples as stored, i.e.
; little-endian) at AST_DIGEST; 1 for any other format.
ast_frame_md5:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     rbx, rdi
        cmp     dword [rbx + AST_FRAME + AV2_FRAME.bit_depth], 10
        jne     .bad
        cmp     dword [rbx + AST_FRAME + AV2_FRAME.num_planes], 3
        jne     .bad
        lea     rdi, [rbx + AST_MD5]
        call    md5_init
        xor     r12d, r12d              ; plane
.plane:
        mov     r13, [rbx + AST_FRAME + AV2_FRAME.y + r12 * 8]
        mov     r15d, [rbx + AST_FRAME + AV2_FRAME.width]
        mov     r14d, [rbx + AST_FRAME + AV2_FRAME.height]
        mov     ebp, [rbx + AST_FRAME + AV2_FRAME.stride_y]
        test    r12d, r12d
        jz      .rows
        mov     ecx, [rbx + AST_FRAME + AV2_FRAME.subsampling_x]
        add     r15d, ecx
        shr     r15d, cl
        mov     ecx, [rbx + AST_FRAME + AV2_FRAME.subsampling_y]
        add     r14d, ecx
        shr     r14d, cl
        mov     ebp, [rbx + AST_FRAME + AV2_FRAME.stride_uv]
.rows:
        add     r15d, r15d              ; row bytes
.row:
        lea     rdi, [rbx + AST_MD5]
        mov     rsi, r13
        mov     edx, r15d
        call    md5_update
        add     r13, rbp
        dec     r14d
        jnz     .row
        inc     r12d
        cmp     r12d, 3
        jb      .plane
        lea     rdi, [rbx + AST_MD5]
        lea     rsi, [rbx + AST_DIGEST]
        call    md5_final
        xor     eax, eax
        jmp     .ret
.bad:
        mov     eax, 1
.ret:
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
