; wav.asm - streaming RIFF/WAVE PCM demuxer.
;
; Format: Microsoft RIFF (Resource Interchange File Format, "Multimedia
; Programming Interface and Data Specifications 1.0", 1991: chunk = 4-byte
; id, u32 little-endian size, payload, pad byte to even size) with the WAVE
; form's "fmt " chunk (WAVEFORMATEX: wFormatTag, nChannels,
; nSamplesPerSec, nAvgBytesPerSec, nBlockAlign, wBitsPerSample, cbSize) and
; WAVE_FORMAT_EXTENSIBLE (Microsoft "Multiple Channel Audio Data and WAVE
; Files", 2007: wValidBitsPerSample, dwChannelMask, SubFormat GUID
; 0000000x-0000-0010-8000-00AA00389B71).
;
; Algorithm: a chunk walk that spans only the 8-byte chunk headers and the
; fmt payload, skipping every other chunk by its size; the data chunk then
; maps frame i to byte DATA + i * block_align, so packetization and seeking
; are O(1) arithmetic and packets are zero-copy window spans.  No work
; memory beyond the WAV_SIZE state.

format ELF64
use64

include 'lib/media/demux.inc'
include 'lib/media/wav.inc'

public wav_open
public wav_headers
public wav_next
public wav_seek
public wav_state_bytes

WAVE_FORMAT_PCM         = 1
WAVE_FORMAT_IEEE_FLOAT  = 3
WAVE_FORMAT_EXTENSIBLE  = 0xFFFE

section '.text' executable

dmx_span_proc
dmx_muldiv_proc

; wav_open(rdi=st, rsi=file_size, rdx=window capacity, ecx=max frames) -> eax
wav_open:
        test    rdi, rdi
        jz      .bad
        cmp     rdx, 64
        jb      .bad
        test    ecx, ecx
        jz      .bad
        push    rdi
        push    rcx
        mov     ecx, WAV_SIZE / 8
        xor     eax, eax
        rep     stosq
        pop     rcx
        pop     rdi
        mov     [rdi + DMX_FILE_SIZE], rsi
        mov     [rdi + DMX_WIN_CAP], rdx
        mov     [rdi + WAV_MAXF], ecx
        xor     eax, eax
        ret
.bad:
        mov     eax, DMX_E_ARGS
        ret

; wav_headers(rdi=st) -> eax
wav_headers:
        push    rbx
        push    r12
        push    r13
        mov     rbx, rdi
        test    dword [rbx + WAV_FLAGS], WAV_F_HEADERS
        jnz     .args
        test    dword [rbx + WAV_FLAGS], WAV_F_RIFF
        jnz     .walk
        xor     esi, esi
        mov     edx, 12
        call    dmx_span
        jc      .ret
        cmp     dword [rax], 'RIFF'
        jne     .format
        cmp     dword [rax + 8], 'WAVE'
        jne     .format
        mov     qword [rbx + WAV_CHUNK], 12
        or      dword [rbx + WAV_FLAGS], WAV_F_RIFF
.walk:
        mov     rsi, [rbx + WAV_CHUNK]
        cmp     rsi, [rbx + DMX_FILE_SIZE]
        jae     .nodata
        mov     edx, 8
        call    dmx_span
        jc      .ret
        mov     r12d, [rax]                     ; chunk id
        mov     r13d, [rax + 4]                 ; chunk size
        cmp     r12d, 'fmt '
        je      .fmt
        cmp     r12d, 'data'
        je      .data
.skip:
        mov     rax, [rbx + WAV_CHUNK]
        lea     rax, [rax + r13 + 8]
        mov     ecx, r13d
        and     ecx, 1
        add     rax, rcx
        mov     [rbx + WAV_CHUNK], rax
        jmp     .walk
.fmt:
        test    dword [rbx + WAV_FLAGS], WAV_F_FMT
        jnz     .format
        cmp     r13d, 16
        jb      .format
        add     rsi, 8
        mov     rdx, r13
        call    dmx_span
        jc      .ret
        movzx   ecx, word [rax + 2]             ; nChannels
        test    ecx, ecx
        jz      .format
        mov     [rbx + WAV_CHANNELS], ecx
        mov     ecx, [rax + 4]                  ; nSamplesPerSec
        test    ecx, ecx
        jz      .format
        mov     [rbx + WAV_RATE], ecx
        movzx   ecx, word [rax + 12]            ; nBlockAlign
        mov     [rbx + WAV_ALIGN], ecx
        movzx   r8d, word [rax + 14]            ; wBitsPerSample
        mov     [rbx + WAV_VALID_BITS], r8d
        movzx   edx, word [rax]                 ; wFormatTag
        cmp     edx, WAVE_FORMAT_EXTENSIBLE
        jne     .tag
        cmp     r13d, 40
        jb      .format
        cmp     word [rax + 16], 22             ; cbSize
        jb      .format
        movzx   ecx, word [rax + 18]            ; wValidBitsPerSample
        test    ecx, ecx
        jz      .format
        cmp     ecx, r8d
        ja      .format
        mov     [rbx + WAV_VALID_BITS], ecx
        mov     ecx, [rax + 20]
        mov     [rbx + WAV_CH_MASK], ecx
        movzx   edx, word [rax + 24]            ; GUID data1 low word
        cmp     word [rax + 26], 0
        jne     .unsup
        mov     rcx, 0x719B3800AA000080         ; bytes 80 00 00 AA 00 38 9B 71
        cmp     [rax + 32], rcx
        jne     .unsup
        cmp     dword [rax + 28], 0x00100000    ; bytes 00 00 10 00
        jne     .unsup
.tag:
        cmp     edx, WAVE_FORMAT_PCM
        je      .pcm
        cmp     edx, WAVE_FORMAT_IEEE_FLOAT
        jne     .unsup
        cmp     r8d, 32
        jne     .unsup
        mov     edx, WAV_FMT_F32
        jmp     .fmtok
.pcm:
        mov     edx, WAV_FMT_S16
        cmp     r8d, 16
        je      .fmtok
        mov     edx, WAV_FMT_S24
        cmp     r8d, 24
        jne     .unsup
.fmtok:
        mov     [rbx + WAV_FORMAT], edx
        shr     r8d, 3
        imul    r8d, [rbx + WAV_CHANNELS]
        cmp     r8d, [rbx + WAV_ALIGN]
        jne     .format
        or      dword [rbx + WAV_FLAGS], WAV_F_FMT
        mov     rsi, [rbx + WAV_CHUNK]
        jmp     .skip
.data:
        test    dword [rbx + WAV_FLAGS], WAV_F_FMT
        jz      .format
        add     rsi, 8
        mov     [rbx + WAV_DATA], rsi
        mov     rax, rsi
        add     rax, r13
        cmp     rax, [rbx + DMX_FILE_SIZE]
        ja      .trunc
        mov     rax, r13
        xor     edx, edx
        mov     ecx, [rbx + WAV_ALIGN]
        div     rcx
        mov     [rbx + WAV_FRAMES], rax
        imul    rax, rcx
        mov     [rbx + WAV_DATA_LEN], rax
        mov     qword [rbx + WAV_CURSOR], 0
        or      dword [rbx + WAV_FLAGS], WAV_F_HEADERS
        xor     eax, eax
.ret:
        pop     r13
        pop     r12
        pop     rbx
        ret
.nodata:
        ja      .trunc                          ; previous chunk overran
        jmp     .format
.format:
        mov     eax, DMX_E_FORMAT
        jmp     .ret
.unsup:
        mov     eax, DMX_E_UNSUP
        jmp     .ret
.trunc:
        mov     eax, DMX_E_TRUNC
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
        jmp     .ret

; wav_next(rdi=st, rsi=pkt) -> eax
wav_next:
        push    rbx
        push    r12
        push    r13
        push    r14
        mov     rbx, rdi
        mov     r12, rsi
        test    dword [rbx + WAV_FLAGS], WAV_F_HEADERS
        jz      .args
        mov     r13, [rbx + WAV_FRAMES]
        sub     r13, [rbx + WAV_CURSOR]         ; frames left
        jz      .end
        mov     eax, [rbx + WAV_MAXF]
        cmp     r13, rax
        cmova   r13, rax
        mov     ecx, [rbx + WAV_ALIGN]
        mov     rax, [rbx + DMX_WIN_CAP]
        xor     edx, edx
        div     rcx                             ; frames per full window
        test    rax, rax
        jz      .cap
        cmp     r13, rax
        cmova   r13, rax
        mov     rsi, [rbx + WAV_CURSOR]
        imul    rsi, rcx
        add     rsi, [rbx + WAV_DATA]
        mov     rdx, r13
        imul    rdx, rcx
        call    dmx_span
        jc      .ret
        mov     [r12 + DMX_PKT_DATA], rax
        mov     rax, r13
        imul    eax, [rbx + WAV_ALIGN]
        mov     [r12 + DMX_PKT_SIZE], eax
        mov     dword [r12 + DMX_PKT_TRACK], 1
        mov     dword [r12 + DMX_PKT_FLAGS], DMX_PKT_F_KEY
        mov     rax, [rbx + WAV_CURSOR]
        mov     [r12 + DMX_PKT_TS], rax
        call    wav_frame_ns
        mov     r14, rax
        mov     [r12 + DMX_PKT_PTS], rax
        mov     rax, [rbx + WAV_CURSOR]
        add     rax, r13
        mov     [rbx + WAV_CURSOR], rax
        call    wav_frame_ns
        sub     rax, r14
        mov     [r12 + DMX_PKT_DUR], rax
        xor     eax, eax
.ret:
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
.end:
        mov     eax, DMX_END
        jmp     .ret
.cap:
        mov     eax, DMX_E_CAP
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
        jmp     .ret

; wav_frame_ns(rbx=st, rax=frame index < 2^63) -> rax = floor(frame*1e9/rate)
; Frame counts are below 2^32 (RIFF sizes are u32), so this cannot overflow.
wav_frame_ns:
        mov     ecx, 1000000000
        mov     r8d, [rbx + WAV_RATE]
        jmp     dmx_muldiv

; wav_seek(rdi=st, rsi=target_ns) -> eax
wav_seek:
        push    rbx
        mov     rbx, rdi
        test    dword [rbx + WAV_FLAGS], WAV_F_HEADERS
        jz      .args
        xor     eax, eax
        test    rsi, rsi
        js      .set
        mov     rax, rsi
        mov     ecx, [rbx + WAV_RATE]
        mov     r8d, 1000000000
        call    dmx_muldiv
        jc      .clamp
        cmp     rax, [rbx + WAV_FRAMES]
        jbe     .set
.clamp:
        mov     rax, [rbx + WAV_FRAMES]
.set:
        mov     [rbx + WAV_CURSOR], rax
        xor     eax, eax
        pop     rbx
        ret
.args:
        mov     eax, DMX_E_ARGS
        pop     rbx
        ret

section '.rodata' align 4
wav_state_bytes:
        dd      WAV_SIZE                ; state bytes, for C callers
