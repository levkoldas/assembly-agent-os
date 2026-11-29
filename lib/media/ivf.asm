; ivf.asm - streaming IVF demuxer for AV1 temporal units.
;
; Format: the IVF file layout used by libvpx/libaom and the AV1 test
; vectors (32-byte "DKIF" header: version 0, header length, fourcc, width,
; height, timebase denominator/numerator, frame count; then per frame a
; 12-byte header {u32 size, u64 timestamp} followed by the payload), all
; little-endian.  Payloads are AV1 temporal units in the Low Overhead
; Bitstream Format (AV1 bitstream specification sections 5.2-5.3, 7.5).
; Key-frame detection reads only OBU headers (5.3.1-5.3.2), the first
; byte of a sequence header (5.5.1: seq_profile, still_picture,
; reduced_still_picture_header) and the first bits of each frame header
; (5.9.2: show_existing_frame, frame_type, show_frame); a temporal unit is a
; random access point when it shows a key frame (7.5).
;
; Algorithm: a cursor over frame headers; each call spans the 12-byte header
; and the payload through the caller's window (lib/media/demux.inc) and
; commits the cursor only after a whole frame is delivered.  O(1) per frame
; plus O(OBUs) for key detection; no work memory beyond the IVF_SIZE state.
; Seeking scans frame headers forward (IVF has no index): O(frames before
; the target).

format ELF64
use64

include 'lib/media/demux.inc'
include 'lib/media/ivf.inc'

public ivf_open
public ivf_headers
public ivf_next
public ivf_seek
public ivf_state_bytes

OBU_SEQUENCE_HEADER = 1
OBU_FRAME_HEADER    = 3
OBU_FRAME           = 6

section '.text' executable

dmx_span_proc
dmx_muldiv_proc

; ivf_open(rdi=st, rsi=file_size, rdx=window capacity) -> eax
ivf_open:
        test    rdi, rdi
        jz      .bad
        cmp     rdx, 32
        jb      .bad
        push    rdi
        mov     ecx, IVF_SIZE / 8
        xor     eax, eax
        rep     stosq
        pop     rdi
        mov     [rdi + DMX_FILE_SIZE], rsi
        mov     [rdi + DMX_WIN_CAP], rdx
        xor     eax, eax
        ret
.bad:
        mov     eax, DMX_E_ARGS
        ret

; ivf_headers(rdi=st) -> eax
ivf_headers:
        push    rbx
        mov     rbx, rdi
        xor     esi, esi
        mov     edx, 32
        call    dmx_span
        jc      .ret
        cmp     dword [rax], 'DKIF'
        jne     .format
        cmp     word [rax + 4], 0
        jne     .unsup
        movzx   ecx, word [rax + 6]
        cmp     ecx, 32
        jb      .format
        mov     [rbx + IVF_DATA], rcx
        mov     [rbx + IVF_CURSOR], rcx
        cmp     rcx, [rbx + DMX_FILE_SIZE]
        ja      .trunc
        mov     ecx, [rax + 8]
        mov     [rbx + IVF_FOURCC], ecx
        movzx   ecx, word [rax + 12]
        mov     [rbx + IVF_WIDTH], ecx
        movzx   ecx, word [rax + 14]
        mov     [rbx + IVF_HEIGHT], ecx
        mov     ecx, [rax + 16]
        mov     [rbx + IVF_RATE], ecx
        test    ecx, ecx
        jz      .format
        mov     ecx, [rax + 20]
        mov     [rbx + IVF_SCALE], ecx
        test    ecx, ecx
        jz      .format
        mov     ecx, [rax + 24]
        mov     [rbx + IVF_FRAMES], ecx
        cmp     dword [rbx + IVF_FOURCC], IVF_FOURCC_AV01
        jne     .unsup
        mov     dword [rbx + IVF_FLAGS], IVF_F_HEADERS
        xor     eax, eax
.ret:
        pop     rbx
        ret
.format:
        mov     eax, DMX_E_FORMAT
        pop     rbx
        ret
.unsup:
        mov     eax, DMX_E_UNSUP
        pop     rbx
        ret
.trunc:
        mov     eax, DMX_E_TRUNC
        pop     rbx
        ret

; ivf_frame(rbx=st, rsi=frame header offset)
;   -> CF=0: rax = payload pointer, ecx = payload bytes, rdx = TS,
;            r10d = key (0/1); clobbers r8, r9, r11
;   -> CF=1: eax = status
ivf_frame:
        push    r12
        push    r13
        push    r14
        mov     r12, rsi
        mov     edx, 12
        call    dmx_span
        jc      .out
        mov     r13d, [rax]                     ; payload size
        mov     r14, [rax + 4]                  ; timestamp
        lea     rsi, [r12 + 12]
        mov     rdx, r13
        call    dmx_span
        jc      .out
        mov     r12, rax
        mov     rsi, rax
        mov     rdx, r13
        call    ivf_tu_key
        jc      .out
        mov     r10d, eax
        mov     rax, r12
        mov     ecx, r13d
        mov     rdx, r14
        clc
.out:
        pop     r14
        pop     r13
        pop     r12
        ret

; ivf_tu_key(rbx=st, rsi=temporal unit, rdx=bytes)
;   -> CF=0, eax = 1 when it shows a key frame, else 0; updates IVF_F_REDUCED
;   -> CF=1, eax = DMX_E_FORMAT for a malformed OBU layout
ivf_tu_key:
        push    r12
        push    r13
        lea     r11, [rsi + rdx]                ; end
        mov     r10, rsi
        xor     r12d, r12d                      ; key
.obu:
        cmp     r10, r11
        jae     .done
        movzx   eax, byte [r10]
        inc     r10
        test    al, 0x81                        ; forbidden and reserved bits
        jnz     .bad
        mov     ecx, eax
        shr     ecx, 3
        and     ecx, 15                         ; obu_type
        test    al, 4                           ; obu_extension_flag
        jz      .noext
        cmp     r10, r11
        jae     .bad
        inc     r10
.noext:
        mov     r8, r11
        sub     r8, r10                         ; bytes left
        test    al, 2                           ; obu_has_size_field
        jz      .sized
        xor     r8d, r8d                        ; leb128 (4.10.5)
        xor     r9d, r9d                        ; shift
.leb:
        cmp     r10, r11
        jae     .bad
        cmp     r9d, 56
        ja      .bad
        movzx   eax, byte [r10]
        inc     r10
        mov     r13d, eax
        and     eax, 0x7F
        push    rcx
        mov     ecx, r9d
        shl     rax, cl
        pop     rcx
        or      r8, rax
        add     r9d, 7
        test    r13d, 0x80
        jnz     .leb
        mov     rax, r11
        sub     rax, r10
        cmp     r8, rax
        ja      .bad
.sized:
        cmp     ecx, OBU_SEQUENCE_HEADER
        je      .seq
        cmp     ecx, OBU_FRAME_HEADER
        je      .frame
        cmp     ecx, OBU_FRAME
        je      .frame
        jmp     .next
.seq:
        test    r8, r8
        jz      .bad
        and     dword [rbx + IVF_FLAGS], not IVF_F_REDUCED
        test    byte [r10], 0x08                ; reduced_still_picture_header
        jz      .next
        or      dword [rbx + IVF_FLAGS], IVF_F_REDUCED
        jmp     .next
.frame:
        test    r8, r8
        jz      .bad
        test    dword [rbx + IVF_FLAGS], IVF_F_REDUCED
        jnz     .key
        movzx   eax, byte [r10]
        and     eax, 0xF0                       ; show_existing, type, show
        cmp     eax, 0x10                       ; 0, KEY_FRAME (0), 1
        jne     .next
.key:
        mov     r12d, 1
.next:
        add     r10, r8
        jmp     .obu
.done:
        mov     eax, r12d
        pop     r13
        pop     r12
        clc
        ret
.bad:
        mov     eax, DMX_E_FORMAT
        pop     r13
        pop     r12
        stc
        ret

; ivf_next(rdi=st, rsi=pkt) -> eax
ivf_next:
        push    rbx
        push    r12
        push    r13
        mov     rbx, rdi
        mov     r12, rsi
        mov     eax, [rbx + IVF_FLAGS]
        and     eax, IVF_F_HEADERS or IVF_F_SEEKING
        cmp     eax, IVF_F_HEADERS
        jne     .args
        mov     rsi, [rbx + IVF_CURSOR]
        cmp     rsi, [rbx + DMX_FILE_SIZE]
        jae     .end
        push    rsi
        call    ivf_frame
        pop     rsi
        jc      .ret
        add     rsi, 12
        add     rsi, rcx
        mov     r13, rsi                        ; next header
        mov     [r12 + DMX_PKT_DATA], rax
        mov     [r12 + DMX_PKT_SIZE], ecx
        mov     dword [r12 + DMX_PKT_TRACK], 1
        mov     [r12 + DMX_PKT_TS], rdx
        mov     [r12 + DMX_PKT_FLAGS], r10d
        mov     qword [r12 + DMX_PKT_DUR], 0
        mov     rax, rdx
        call    ivf_ts_ns
        jc      .format
        mov     [r12 + DMX_PKT_PTS], rax
        mov     [rbx + IVF_CURSOR], r13
        xor     eax, eax
.ret:
        pop     r13
        pop     r12
        pop     rbx
        ret
.end:
        mov     eax, DMX_END
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
        jmp     .ret
.format:
        mov     eax, DMX_E_FORMAT
        jmp     .ret

; ivf_ts_ns(rbx=st, rax=TS) -> CF=0 rax = ns, CF=1 overflow
ivf_ts_ns:
        mov     ecx, [rbx + IVF_SCALE]
        imul    rcx, rcx, 1000000000
        mov     r8d, [rbx + IVF_RATE]
        jmp     dmx_muldiv

; ivf_seek(rdi=st, rsi=target_ns) -> eax
ivf_seek:
        push    rbx
        push    r12
        mov     rbx, rdi
        mov     r12, rsi
        test    dword [rbx + IVF_FLAGS], IVF_F_HEADERS
        jz      .args
        test    dword [rbx + IVF_FLAGS], IVF_F_SEEKING
        jnz     .scan
        mov     rax, [rbx + IVF_DATA]
        mov     [rbx + IVF_SEEK_POS], rax
        mov     [rbx + IVF_SEEK_BEST], rax
        or      dword [rbx + IVF_FLAGS], IVF_F_SEEKING
.scan:
        mov     rsi, [rbx + IVF_SEEK_POS]
        cmp     rsi, [rbx + DMX_FILE_SIZE]
        jae     .done
        push    rsi
        call    ivf_frame
        pop     rsi
        jc      .fail
        add     rsi, 12
        add     rsi, rcx
        push    rsi
        push    r10
        mov     rax, rdx
        call    ivf_ts_ns
        pop     r10
        pop     rsi
        jc      .format
        cmp     rax, r12
        jg      .done
        test    r10d, r10d
        jz      .advance
        mov     rax, [rbx + IVF_SEEK_POS]
        mov     [rbx + IVF_SEEK_BEST], rax
.advance:
        mov     [rbx + IVF_SEEK_POS], rsi
        jmp     .scan
.done:
        mov     rax, [rbx + IVF_SEEK_BEST]
        mov     [rbx + IVF_CURSOR], rax
        and     dword [rbx + IVF_FLAGS], not IVF_F_SEEKING
        xor     eax, eax
.ret:
        pop     r12
        pop     rbx
        ret
.fail:
        cmp     eax, DMX_NEED
        je      .ret
        and     dword [rbx + IVF_FLAGS], not IVF_F_SEEKING
        jmp     .ret
.format:
        and     dword [rbx + IVF_FLAGS], not IVF_F_SEEKING
        mov     eax, DMX_E_FORMAT
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
        jmp     .ret

section '.rodata' align 4
ivf_state_bytes:
        dd      IVF_SIZE                ; state bytes, for C callers
