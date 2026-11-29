; ogg.asm - streaming Ogg demuxer with the Opus and FLAC mappings.
;
; Formats:
;   RFC 3533 (Ogg encapsulation): 27-byte page header ("OggS", version 0,
;     header_type continued/BOS/EOS, granule position, serial, sequence,
;     CRC, segment table), lacing values (a packet ends at the first lacing
;     value < 255) and the page CRC-32: polynomial 0x04C11DB7, MSB first,
;     initial value 0, no final XOR, computed with the CRC field zeroed.
;   RFC 7845 (Ogg Opus): ID header (5.1), comment header (5.2), granule
;     position = 48 kHz sample count at the end of the last completed packet
;     (4), pre-skip (4.2), end trimming on the final page (4.5) and the
;     80 ms seek pre-roll (6).  Packet durations come from the TOC byte and
;     frame count of RFC 6716 3.1-3.2.
;   FLAC Ogg mapping (xiph.org/flac/ogg_mapping.html, also RFC 9639 10.2):
;     0x7F "FLAC" mapping header with the STREAMINFO block, one metadata
;     block per header packet, one FLAC frame per audio packet; frame
;     durations from the frame header block-size code (RFC 9639 9.1.1).
;
; Algorithms:
;   Packets are assembled with the RFC 3533 lacing rule; a packet contained
;   in one page is returned zero-copy from the window, a packet spanning
;   pages is copied into the caller's packet buffer.  Timestamps: when the
;   timeline is unknown (stream start, after a seek or a discontinuity) the
;   first page that completes packets anchors it as granule minus the sum of
;   the durations of the packets completing on that page (the RFC 7845 4 /
;   libopusfile start computation); afterwards each packet start is the
;   running sum, checked against every page granule.  Resynchronization
;   after a damaged page scans for the "OggS" capture pattern and validates
;   CRCs, as libogg's ogg_sync_pageseek does.  Seeking is bisection over
;   byte offsets on page granules (the libopusfile op_pcm_seek_page method
;   without its interpolation) until the interval is <= 128 KiB, then a
;   linear page scan.  Costs: O(page bytes) CRC per page, O(1) per packet,
;   O(log(file/128 KiB)) probes per seek.  No work memory beyond OGG_SIZE
;   state and the caller's packet buffer.

format ELF64
use64

include 'lib/media/demux.inc'
include 'lib/media/ogg.inc'

public ogg_open
public ogg_headers
public ogg_next
public ogg_seek
public ogg_state_bytes

OGG_CRC_POLY    = 0x04C11DB7
OGG_PREROLL     = 3840                  ; 80 ms at 48 kHz (RFC 7845 6)
OGG_SEEK_LINEAR = 131072                ; bisection stops below this span
OGG_SCAN_CHUNK  = 65536                 ; capture scan window request

OGG_HT_CONT     = 1
OGG_HT_BOS      = 2
OGG_HT_EOS      = 4

; seek phases
SK_CHOOSE       = 1
SK_PROBE        = 2
SK_LINEAR       = 3
SK_LINSCAN      = 4

section '.text' executable

dmx_span_proc
dmx_muldiv_proc

; ogg_open(rdi=st, rsi=file_size, rdx=window capacity, rcx=packet buffer,
;          r8=packet buffer bytes) -> eax
ogg_open:
        test    rdi, rdi
        jz      .bad
        cmp     rdx, 65536
        jb      .bad
        test    rcx, rcx
        jz      .bad
        test    r8, r8
        jz      .bad
        mov     r9, rcx
        mov     r10, rdi
        mov     ecx, OGG_SIZE / 8
        xor     eax, eax
        rep     stosq
        mov     [r10 + DMX_FILE_SIZE], rsi
        mov     [r10 + DMX_WIN_CAP], rdx
        mov     [r10 + OGG_PKT_BUF], r9
        mov     [r10 + OGG_PKT_CAP], r8
        xor     eax, eax
        ret
.bad:
        mov     eax, DMX_E_ARGS
        ret

; ogg_crc(rsi=page, ecx=bytes) -> eax CRC with bytes 22..25 taken as zero.
ogg_crc:
        push    rdx
        push    r8
        push    r9
        push    r10
        xor     eax, eax
        xor     edx, edx
        lea     r8, [ogg_crc_table]
.loop:
        cmp     edx, ecx
        jae     .done
        movzx   r9d, byte [rsi + rdx]
        lea     r10d, [rdx - 22]
        cmp     r10d, 4
        jae     .use
        xor     r9d, r9d
.use:
        mov     r10d, eax
        shr     r10d, 24
        xor     r10d, r9d
        shl     eax, 8
        xor     eax, [r8 + r10*4]
        inc     edx
        jmp     .loop
.done:
        pop     r10
        pop     r9
        pop     r8
        pop     rdx
        ret

; ogg_page_at(rbx=st, rsi=offset)
;   -> CF=0: rax = page pointer, ecx = page bytes (CRC verified)
;   -> CF=1: eax = DMX_NEED / DMX_E_TRUNC / DMX_E_CAP, or DMX_E_FORMAT (no
;            capture pattern / version) or DMX_E_CRC (checksum mismatch)
ogg_page_at:
        push    rdx
        push    r8
        push    r9
        mov     edx, 27
        call    dmx_span
        jc      .out
        cmp     dword [rax], 'OggS'
        jne     .bad
        cmp     byte [rax + 4], 0
        jne     .bad
        movzx   ecx, byte [rax + 26]
        lea     edx, [rcx + 27]
        call    dmx_span
        jc      .out
        mov     r8d, edx                        ; header + segment table
.lace:
        test    ecx, ecx
        jz      .summed
        movzx   r9d, byte [rax + 26 + rcx]
        add     r8d, r9d
        dec     ecx
        jmp     .lace
.summed:
        mov     edx, r8d
        call    dmx_span
        jc      .out
        push    rsi
        mov     rsi, rax
        mov     ecx, r8d
        mov     r9, rax
        call    ogg_crc
        pop     rsi
        cmp     eax, [r9 + 22]
        jne     .crc
        mov     rax, r9
        mov     ecx, r8d
        clc
.out:
        pop     r9
        pop     r8
        pop     rdx
        ret
.bad:
        mov     eax, DMX_E_FORMAT
        stc
        jmp     .out
.crc:
        mov     eax, DMX_E_CRC
        stc
        jmp     .out

; ogg_scan(rbx=st, rdx=limit) -> first "OggS" at an offset in
; [OGG_SCAN, limit) that fits in the file; progress is committed in OGG_SCAN.
;   -> CF=0: rax = offset, or -1 when there is none
;   -> CF=1: eax = DMX_NEED / DMX_E_CAP
ogg_scan:
        push    rcx
        push    rdx
        push    rsi
        push    r8
        push    r9
        mov     r8, rdx
        mov     rax, [rbx + DMX_FILE_SIZE]
        sub     rax, 3
        jb      .none
        cmp     r8, rax
        cmova   r8, rax                         ; last start + 1
.loop:
        mov     rsi, [rbx + OGG_SCAN]
        cmp     rsi, r8
        jae     .none
        mov     rdx, r8
        sub     rdx, rsi
        add     rdx, 3
        cmp     rdx, OGG_SCAN_CHUNK
        jbe     .sized
        mov     edx, OGG_SCAN_CHUNK
.sized:
        call    dmx_span
        jc      .out
        lea     r9, [rdx - 3]                   ; candidate starts
        xor     ecx, ecx
.find:
        cmp     rcx, r9
        jae     .advance
        cmp     dword [rax + rcx], 'OggS'
        je      .found
        inc     rcx
        jmp     .find
.found:
        add     rsi, rcx
        mov     [rbx + OGG_SCAN], rsi
        mov     rax, rsi
        clc
        jmp     .out
.advance:
        add     rsi, r9
        mov     [rbx + OGG_SCAN], rsi
        jmp     .loop
.none:
        mov     rax, -1
        clc
.out:
        pop     r9
        pop     r8
        pop     rsi
        pop     rdx
        pop     rcx
        ret

; ogg_skip_to(rbx=st, rax=page pointer, edx=segment index)
;   Sets OGG_PG_SEG = edx and OGG_PG_BODY to the first byte of that segment.
ogg_skip_to:
        push    rcx
        push    r8
        push    r9
        mov     [rbx + OGG_PG_SEG], edx
        mov     r8d, [rbx + OGG_PG_NSEG]
        add     r8d, 27
        xor     ecx, ecx
.sum:
        cmp     ecx, edx
        jae     .done
        movzx   r9d, byte [rax + 27 + rcx]
        add     r8d, r9d
        inc     ecx
        jmp     .sum
.done:
        mov     [rbx + OGG_PG_BODY], r8d
        pop     r9
        pop     r8
        pop     rcx
        ret

; ogg_pkt_samples(rbx=st, rsi=packet, rdx=bytes)
;   -> CF=0, eax = samples per channel at OGG_RATE
;   -> CF=1, eax = DMX_E_FORMAT
ogg_pkt_samples:
        push    rcx
        push    r8
        test    rdx, rdx
        jz      .bad
        cmp     dword [rbx + OGG_CODEC], OGG_CODEC_FLAC
        je      .flac
        movzx   eax, byte [rsi]                 ; TOC (RFC 6716 3.1)
        mov     ecx, eax
        shr     ecx, 3                          ; config
        and     eax, 3                          ; frame count code
        mov     r8d, 1
        jz      .fsize
        mov     r8d, 2
        cmp     eax, 3
        jne     .fsize
        cmp     rdx, 2
        jb      .bad
        movzx   r8d, byte [rsi + 1]
        and     r8d, 0x3F                       ; M (3.2.5)
        jz      .bad
.fsize:
        cmp     ecx, 12
        jae     .hybrid
        and     ecx, 3
        mov     eax, [opus_silk_frame + rcx*4]
        jmp     .total
.hybrid:
        cmp     ecx, 16
        jae     .celt
        and     ecx, 1
        mov     eax, 480
        shl     eax, cl
        jmp     .total
.celt:
        and     ecx, 3
        mov     eax, 120
        shl     eax, cl
.total:
        imul    eax, r8d
        cmp     eax, 5760                       ; 120 ms (3.4 R5)
        ja      .bad
        clc
        pop     r8
        pop     rcx
        ret
.flac:
        cmp     rdx, 6
        jb      .bad
        cmp     byte [rsi], 0xFF
        jne     .bad
        movzx   eax, byte [rsi + 1]
        and     eax, 0xFE
        cmp     eax, 0xF8
        jne     .bad
        movzx   ecx, byte [rsi + 4]             ; coded number, UTF-8 style
        mov     r8d, 5                          ; offset after a 1-byte number
        test    ecx, 0x80
        jz      .coded
        not     ecx
        and     ecx, 0xFF
        bsr     ecx, ecx                        ; ZF: 0xFF is invalid
        jz      .bad
        neg     ecx
        add     ecx, 7                          ; leading one bits = bytes
        cmp     ecx, 2
        jb      .bad
        lea     r8d, [rcx + 4]
        cmp     rdx, r8
        jb      .bad
.coded:
        movzx   eax, byte [rsi + 2]
        shr     eax, 4                          ; block size code
        jz      .bad
        cmp     eax, 1
        je      .bs192
        cmp     eax, 6
        jb      .bs576
        je      .bs8
        cmp     eax, 7
        je      .bs16
        lea     ecx, [rax - 8]
        mov     eax, 256
        shl     eax, cl
        jmp     .flacok
.bs192:
        mov     eax, 192
        jmp     .flacok
.bs576:
        lea     ecx, [rax - 2]
        mov     eax, 576
        shl     eax, cl
        jmp     .flacok
.bs8:
        lea     rax, [r8 + 1]
        cmp     rdx, rax
        jb      .bad
        movzx   eax, byte [rsi + r8]
        inc     eax
        jmp     .flacok
.bs16:
        lea     rax, [r8 + 2]
        cmp     rdx, rax
        jb      .bad
        movzx   eax, word [rsi + r8]
        xchg    al, ah
        inc     eax
.flacok:
        clc
        pop     r8
        pop     rcx
        ret
.bad:
        mov     eax, DMX_E_FORMAT
        stc
        pop     r8
        pop     rcx
        ret

; ogg_timing(rbx=st): anchors OGG_RUN on the loaded page when it is not
; valid: RUN = granule - sum(durations of packets completing at or after
; OGG_PG_SEG, the first one including the buffered prefix).
;   -> CF=0 (RUN valid, or no packet completes on this page)
;   -> CF=1, eax = status
ogg_timing:
        test    dword [rbx + OGG_FLAGS], OGG_F_RUN
        jnz     .quick
        push    rcx
        push    rdx
        push    rsi
        push    rdi
        push    r8
        push    r9
        push    r10
        push    r11
        push    r12
        mov     rsi, [rbx + OGG_CURSOR]
        mov     edx, [rbx + OGG_PG_LEN]
        call    dmx_span
        jc      .out
        mov     r8, rax                         ; page
        mov     r9d, [rbx + OGG_PG_SEG]         ; segment
        mov     r10d, [rbx + OGG_PG_BODY]       ; start of current packet
        xor     r11d, r11d                      ; bytes of current packet
        xor     r12d, r12d                      ; packets completed
        xor     edi, edi                        ; sample sum
.seg:
        cmp     r9d, [rbx + OGG_PG_NSEG]
        jae     .summed
        movzx   eax, byte [r8 + 27 + r9]
        inc     r9d
        add     r11d, eax
        cmp     eax, 255
        je      .seg
        ; a packet completes here
        lea     rsi, [r8 + r10]
        mov     edx, r11d
        test    r12d, r12d
        jnz     .measure
        cmp     qword [rbx + OGG_PKT_LEN], 0
        je      .measure
        mov     rsi, [rbx + OGG_PKT_BUF]        ; continued packet prefix
        mov     rdx, [rbx + OGG_PKT_LEN]
        add     rdx, r11
.measure:
        call    ogg_pkt_samples
        jc      .out
        add     rdi, rax
        inc     r12d
        add     r10d, r11d
        xor     r11d, r11d
        jmp     .seg
.summed:
        test    r12d, r12d
        jz      .ok
        mov     rax, [rbx + OGG_PG_GRAN]
        cmp     rax, -1
        je      .format
        sub     rax, rdi
        mov     [rbx + OGG_RUN], rax
        or      dword [rbx + OGG_FLAGS], OGG_F_RUN
.ok:
        clc
.out:
        pop     r12
        pop     r11
        pop     r10
        pop     r9
        pop     r8
        pop     rdi
        pop     rsi
        pop     rdx
        pop     rcx
        ret
.format:
        mov     eax, DMX_E_FORMAT
        stc
        jmp     .out
.quick:
        clc
        ret

; ogg_page_last(rax=page pointer) -> ecx = 1 + index of the last lacing value
; < 255 (0 when no packet completes on the page).  Clobbers rdx, r8.
ogg_page_last:
        movzx   r8d, byte [rax + 26]
        xor     ecx, ecx
        xor     edx, edx
.loop:
        cmp     edx, r8d
        jae     .done
        inc     edx
        cmp     byte [rax + 26 + rdx], 255
        je      .loop
        mov     ecx, edx
        jmp     .loop
.done:
        ret

; ogg_load(rbx=st): loads the next page of the selected stream at
; OGG_CURSOR (skipping other streams, resynchronizing after damage) and
; applies the pending start mode, continuity rules and timing anchor.
;   -> CF=0 page loaded
;   -> CF=1, eax = status; DMX_E_FORMAT for a discontinuity leaves the page
;      loaded so the next call continues
ogg_load:
        push    rcx
        push    rdx
        push    rsi
        push    r8
        push    r9
        push    r10
        push    r11
.again:
        test    dword [rbx + OGG_FLAGS], OGG_F_RESYNC
        jz      .direct
        mov     rdx, [rbx + DMX_FILE_SIZE]
        call    ogg_scan
        jc      .out
        cmp     rax, -1
        je      .resync_end
        mov     rsi, rax
        call    ogg_page_at
        jnc     .resynced
        cmp     eax, DMX_NEED
        je      .err
        cmp     eax, DMX_E_CAP
        je      .err
        lea     rax, [rsi + 1]                  ; not a page: keep scanning
        mov     [rbx + OGG_SCAN], rax
        jmp     .again
.resync_end:
        mov     rax, [rbx + DMX_FILE_SIZE]
        mov     [rbx + OGG_CURSOR], rax
        and     dword [rbx + OGG_FLAGS], not OGG_F_RESYNC
        jmp     .end
.resynced:
        mov     [rbx + OGG_CURSOR], rsi
        and     dword [rbx + OGG_FLAGS], not OGG_F_RESYNC
        jmp     .have
.direct:
        mov     rsi, [rbx + OGG_CURSOR]
        cmp     rsi, [rbx + DMX_FILE_SIZE]
        jae     .end
        call    ogg_page_at
        jnc     .have
        cmp     eax, DMX_E_CRC
        je      .damaged
        cmp     eax, DMX_E_FORMAT
        jne     .err
.damaged:
        lea     rdx, [rsi + 1]
        mov     [rbx + OGG_SCAN], rdx
        mov     qword [rbx + OGG_PKT_LEN], 0
        and     dword [rbx + OGG_FLAGS], not OGG_F_RUN
        or      dword [rbx + OGG_FLAGS], OGG_F_RESYNC or OGG_F_SEQANY
        jmp     .err
.have:                                          ; rax page, ecx bytes, rsi offset
        mov     edx, [rax + 14]
        cmp     edx, [rbx + OGG_SERIAL]
        je      .ours
        add     rsi, rcx
        mov     [rbx + OGG_CURSOR], rsi
        jmp     .again
.ours:
        xor     r11d, r11d                      ; discontinuity
        mov     edx, [rax + 18]
        test    dword [rbx + OGG_FLAGS], OGG_F_SEQANY
        jnz     .seqok
        cmp     edx, [rbx + OGG_SEQ]
        je      .seqok
        mov     r11d, 1
.seqok:
        inc     edx
        mov     [rbx + OGG_SEQ], edx
        and     dword [rbx + OGG_FLAGS], not OGG_F_SEQANY
        mov     [rbx + OGG_PG_LEN], ecx
        movzx   edx, byte [rax + 5]
        mov     [rbx + OGG_PG_TYPE], edx
        mov     rdx, [rax + 6]
        mov     [rbx + OGG_PG_GRAN], rdx
        movzx   r10d, byte [rax + 26]
        mov     [rbx + OGG_PG_NSEG], r10d
        call    ogg_page_last
        mov     [rbx + OGG_PG_LAST], ecx
        mov     r9d, ecx
        lea     edx, [r10 + 27]
        mov     [rbx + OGG_PG_BODY], edx
        mov     dword [rbx + OGG_PG_SEG], 0
        or      dword [rbx + OGG_FLAGS], OGG_F_PAGE
        test    dword [rbx + OGG_FLAGS], OGG_F_START
        jz      .nostart
        and     dword [rbx + OGG_FLAGS], not OGG_F_START
        mov     edx, [rbx + OGG_START_SEG]
        call    ogg_skip_to
        jmp     .timing
.nostart:
        test    dword [rbx + OGG_FLAGS], OGG_F_RESUME
        jz      .normal
        and     dword [rbx + OGG_FLAGS], not OGG_F_RESUME
        mov     edx, r9d
        call    ogg_skip_to
        mov     rdx, [rbx + OGG_PG_GRAN]
        mov     [rbx + OGG_RUN], rdx
        or      dword [rbx + OGG_FLAGS], OGG_F_RUN
        jmp     .timing
.normal:
        test    r11d, r11d
        jz      .cont
        mov     qword [rbx + OGG_PKT_LEN], 0
        and     dword [rbx + OGG_FLAGS], not OGG_F_RUN
.cont:
        test    dword [rbx + OGG_PG_TYPE], OGG_HT_CONT
        jz      .fresh
        cmp     qword [rbx + OGG_PKT_LEN], 0
        jne     .timing
        xor     edx, edx                        ; drop the orphan continuation
.drop:
        cmp     edx, r10d
        jae     .dropped
        inc     edx
        cmp     byte [rax + 26 + rdx], 255
        je      .drop
.dropped:
        call    ogg_skip_to
        jmp     .timing
.fresh:
        cmp     qword [rbx + OGG_PKT_LEN], 0
        je      .timing
        mov     qword [rbx + OGG_PKT_LEN], 0    ; continuation missing
        and     dword [rbx + OGG_FLAGS], not OGG_F_RUN
        mov     r11d, 1
.timing:
        test    dword [rbx + OGG_FLAGS], OGG_F_HEADERS
        jz      .loaded
        call    ogg_timing
        jc      .out
.loaded:
        test    r11d, r11d
        jnz     .disc
        clc
        jmp     .out
.disc:
        mov     eax, DMX_E_FORMAT
        jmp     .err
.end:
        mov     eax, DMX_END
.err:
        stc
.out:
        pop     r11
        pop     r10
        pop     r9
        pop     r8
        pop     rsi
        pop     rdx
        pop     rcx
        ret

; ogg_packet(rbx=st): next complete packet of the selected stream.
;   -> CF=0: rax = data, rcx = bytes, edx = 1 when it is the last packet
;            completed on its page (whose granule then ends it), else 0
;   -> CF=1: eax = status
ogg_packet:
        push    rsi
        push    rdi
        push    r8
        push    r9
        push    r10
        push    r11
.loop:
        test    dword [rbx + OGG_FLAGS], OGG_F_PAGE
        jnz     .have
        test    dword [rbx + OGG_FLAGS], OGG_F_EOS
        jnz     .end
        call    ogg_load
        jc      .out
.have:
        mov     rsi, [rbx + OGG_CURSOR]
        mov     edx, [rbx + OGG_PG_LEN]
        call    dmx_span
        jc      .out
        mov     r8, rax                         ; page
        mov     ecx, [rbx + OGG_PG_SEG]
        cmp     ecx, [rbx + OGG_PG_NSEG]
        jae     .pagedone
        mov     r9d, [rbx + OGG_PG_BODY]        ; packet bytes start
        xor     r10d, r10d                      ; bytes
        xor     r11d, r11d                      ; complete
.gather:
        cmp     ecx, [rbx + OGG_PG_NSEG]
        jae     .gathered
        movzx   eax, byte [r8 + 27 + rcx]
        inc     ecx
        add     r10d, eax
        cmp     eax, 255
        je      .gather
        mov     r11d, 1
.gathered:
        test    r11d, r11d
        jz      .append
        cmp     qword [rbx + OGG_PKT_LEN], 0
        jne     .append
        mov     [rbx + OGG_PG_SEG], ecx         ; zero-copy packet
        lea     eax, [r9 + r10]
        mov     [rbx + OGG_PG_BODY], eax
        lea     rax, [r8 + r9]
        mov     edx, ecx
        mov     ecx, r10d
        jmp     .islast
.append:
        mov     rdi, [rbx + OGG_PKT_LEN]
        add     rdi, r10
        cmp     rdi, [rbx + OGG_PKT_CAP]
        ja      .cap
        mov     edx, ecx                        ; new segment index
        lea     rsi, [r8 + r9]
        mov     rdi, [rbx + OGG_PKT_BUF]
        add     rdi, [rbx + OGG_PKT_LEN]
        mov     ecx, r10d
        rep     movsb
        add     [rbx + OGG_PKT_LEN], r10
        mov     [rbx + OGG_PG_SEG], edx
        lea     eax, [r9 + r10]
        mov     [rbx + OGG_PG_BODY], eax
        test    r11d, r11d
        jz      .loop
        mov     rax, [rbx + OGG_PKT_BUF]
        mov     rcx, [rbx + OGG_PKT_LEN]
        mov     qword [rbx + OGG_PKT_LEN], 0
.islast:
        cmp     edx, [rbx + OGG_PG_LAST]
        sete    dl
        movzx   edx, dl
        clc
        jmp     .out
.pagedone:
        and     dword [rbx + OGG_FLAGS], not OGG_F_PAGE
        mov     eax, [rbx + OGG_PG_LEN]
        add     [rbx + OGG_CURSOR], rax
        test    dword [rbx + OGG_PG_TYPE], OGG_HT_EOS
        jz      .loop
        or      dword [rbx + OGG_FLAGS], OGG_F_EOS
        jmp     .loop
.end:
        mov     eax, DMX_END
        stc
        jmp     .out
.cap:
        mov     eax, DMX_E_CAP
        stc
.out:
        pop     r11
        pop     r10
        pop     r9
        pop     r8
        pop     rdi
        pop     rsi
        ret

; ogg_opus_head(rbx=st, rsi=packet, edx=bytes >= 19) -> CF=1 eax on error
ogg_opus_head:
        push    rcx
        push    rdi
        push    r8
        push    r9
        movzx   eax, byte [rsi + 8]             ; version: major nibble 0
        test    eax, 0xF0
        jnz     .unsup
        movzx   ecx, byte [rsi + 9]             ; output channel count
        test    ecx, ecx
        jz      .bad
        mov     [rbx + OGG_CHANNELS], ecx
        movzx   eax, word [rsi + 10]
        mov     [rbx + OGG_PRESKIP], eax
        mov     eax, [rsi + 12]
        mov     [rbx + OGG_INPUT_RATE], eax
        movsx   eax, word [rsi + 16]
        mov     [rbx + OGG_GAIN], eax
        movzx   eax, byte [rsi + 18]
        mov     [rbx + OGG_FAMILY], eax
        test    eax, eax
        jnz     .table
        cmp     ecx, 2
        ja      .bad
        mov     dword [rbx + OGG_STREAMS], 1
        lea     eax, [rcx - 1]
        mov     [rbx + OGG_COUPLED], eax
        mov     word [rbx + OGG_MAP], 0x0100
        jmp     .ok
.table:
        cmp     eax, 1
        jne     .anyfam
        cmp     ecx, 8
        ja      .bad
.anyfam:
        lea     eax, [rcx + 21]
        cmp     edx, eax
        jb      .bad
        movzx   r8d, byte [rsi + 19]            ; N
        test    r8d, r8d
        jz      .bad
        movzx   r9d, byte [rsi + 20]            ; M
        cmp     r9d, r8d
        ja      .bad
        mov     [rbx + OGG_STREAMS], r8d
        mov     [rbx + OGG_COUPLED], r9d
        add     r8d, r9d                        ; decoded channels N + M
        cmp     r8d, 255
        ja      .bad
        xor     edi, edi
.map:
        movzx   eax, byte [rsi + 21 + rdi]
        cmp     eax, 255
        je      .mapok
        cmp     eax, r8d
        jae     .bad
.mapok:
        mov     [rbx + OGG_MAP + rdi], al
        inc     edi
        cmp     edi, ecx
        jb      .map
.ok:
        mov     dword [rbx + OGG_CODEC], OGG_CODEC_OPUS
        mov     dword [rbx + OGG_RATE], 48000
        clc
.out:
        pop     r9
        pop     r8
        pop     rdi
        pop     rcx
        ret
.bad:
        mov     eax, DMX_E_FORMAT
        stc
        jmp     .out
.unsup:
        mov     eax, DMX_E_UNSUP
        stc
        jmp     .out

; ogg_flac_head(rbx=st, rsi=packet, edx=bytes >= 51) -> CF=1 eax on error
ogg_flac_head:
        push    rcx
        push    rdx
        push    rdi
        push    rsi
        cmp     byte [rsi + 5], 1               ; mapping major version
        jne     .unsup
        cmp     dword [rsi + 9], 'fLaC'
        jne     .bad
        movzx   eax, byte [rsi + 13]
        and     eax, 0x7F
        jnz     .bad                            ; STREAMINFO must be first
        cmp     byte [rsi + 14], 0
        jne     .bad
        cmp     word [rsi + 15], 0x2200         ; length 34, big-endian
        jne     .bad
        test    byte [rsi + 13], 0x80
        jz      .more
        or      dword [rbx + OGG_FLAGS], OGG_F_FLAC_LAST
.more:
        add     rsi, 17
        lea     rdi, [rbx + OGG_STREAMINFO]
        mov     ecx, 34
        push    rsi
        rep     movsb
        pop     rsi
        movzx   eax, byte [rsi + 10]            ; sample rate: 20 bits
        shl     eax, 12
        movzx   ecx, byte [rsi + 11]
        shl     ecx, 4
        or      eax, ecx
        movzx   ecx, byte [rsi + 12]
        shr     ecx, 4
        or      eax, ecx
        jz      .bad
        mov     [rbx + OGG_RATE], eax
        mov     [rbx + OGG_INPUT_RATE], eax
        movzx   eax, byte [rsi + 12]            ; channels - 1: 3 bits
        shr     eax, 1
        and     eax, 7
        inc     eax
        mov     [rbx + OGG_CHANNELS], eax
        movzx   eax, byte [rsi + 12]            ; bits per sample - 1: 5 bits
        and     eax, 1
        shl     eax, 4
        movzx   ecx, byte [rsi + 13]
        shr     ecx, 4
        or      eax, ecx
        inc     eax
        mov     [rbx + OGG_BPS], eax
        movzx   eax, byte [rsi + 13]            ; total samples: 36 bits
        and     eax, 15
        shl     rax, 32
        mov     ecx, [rsi + 14]
        bswap   ecx
        or      rax, rcx
        mov     [rbx + OGG_TOTAL], rax
        mov     dword [rbx + OGG_CODEC], OGG_CODEC_FLAC
        clc
.out:
        pop     rsi
        pop     rdi
        pop     rdx
        pop     rcx
        ret
.bad:
        mov     eax, DMX_E_FORMAT
        stc
        jmp     .out
.unsup:
        mov     eax, DMX_E_UNSUP
        stc
        jmp     .out

; ogg_headers(rdi=st) -> eax
ogg_headers:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        mov     rbx, rdi
        test    dword [rbx + OGG_FLAGS], OGG_F_HEADERS
        jnz     .args
        test    dword [rbx + OGG_FLAGS], OGG_F_SELECTED
        jnz     .packets
.bos:
        mov     rsi, [rbx + OGG_CURSOR]
        cmp     rsi, [rbx + DMX_FILE_SIZE]
        jae     .unsup
        call    ogg_page_at
        jc      .ret
        mov     [rbx + OGG_PG_LEN], ecx
        test    byte [rax + 5], OGG_HT_BOS
        jz      .unsup                          ; all BOS pages come first
        movzx   r12d, byte [rax + 26]
        test    r12d, r12d
        jz      .skip
        movzx   r13d, byte [rax + 27]           ; ID header length
        cmp     r13d, 255
        je      .skip
        mov     r15, rax
        lea     r14, [rax + 27 + r12]
        cmp     r13d, 19
        jb      .tryflac
        mov     rdx, 'OpusHead'
        cmp     [r14], rdx
        jne     .tryflac
        mov     rsi, r14
        mov     edx, r13d
        call    ogg_opus_head
        jc      .ret
        jmp     .select
.tryflac:
        cmp     r13d, 51
        jb      .skip
        cmp     byte [r14], 0x7F
        jne     .skip
        cmp     dword [r14 + 1], 'FLAC'
        jne     .skip
        mov     rsi, r14
        mov     edx, r13d
        call    ogg_flac_head
        jc      .ret
.select:
        mov     eax, [r15 + 14]
        mov     [rbx + OGG_SERIAL], eax
        mov     eax, [r15 + 18]
        inc     eax
        mov     [rbx + OGG_SEQ], eax
        movzx   eax, byte [r15 + 5]
        mov     [rbx + OGG_PG_TYPE], eax
        mov     rax, [r15 + 6]
        mov     [rbx + OGG_PG_GRAN], rax
        mov     [rbx + OGG_PG_NSEG], r12d
        mov     dword [rbx + OGG_PG_SEG], 1
        lea     eax, [r12 + r13 + 27]
        mov     [rbx + OGG_PG_BODY], eax
        mov     rax, r15
        call    ogg_page_last
        mov     [rbx + OGG_PG_LAST], ecx
        mov     dword [rbx + OGG_HDR_COUNT], 1
        or      dword [rbx + OGG_FLAGS], OGG_F_SELECTED or OGG_F_PAGE
        jmp     .packets
.skip:
        mov     eax, [rbx + OGG_PG_LEN]
        add     [rbx + OGG_CURSOR], rax
        jmp     .bos
.packets:
        cmp     dword [rbx + OGG_CODEC], OGG_CODEC_FLAC
        je      .flacdone
        cmp     dword [rbx + OGG_HDR_COUNT], 2
        jae     .finish
        jmp     .next
.flacdone:
        test    dword [rbx + OGG_FLAGS], OGG_F_FLAC_LAST
        jnz     .finish
.next:
        call    ogg_packet
        jc      .pkterr
        cmp     dword [rbx + OGG_CODEC], OGG_CODEC_FLAC
        je      .flacblock
        cmp     rcx, 16                         ; magic + vendor length + count
        jb      .format
        mov     rdx, 'OpusTags'
        cmp     [rax], rdx
        jne     .format
        inc     dword [rbx + OGG_HDR_COUNT]
        jmp     .packets
.flacblock:
        cmp     rcx, 4
        jb      .format
        movzx   edx, byte [rax]
        and     edx, 0x7F
        cmp     edx, 127
        je      .format
        test    edx, edx
        jz      .format                         ; second STREAMINFO
        mov     edx, [rax]
        bswap   edx
        and     edx, 0xFFFFFF
        add     rdx, 4
        cmp     rdx, rcx
        jne     .format
        inc     dword [rbx + OGG_HDR_COUNT]
        test    byte [rax], 0x80
        jz      .packets
        or      dword [rbx + OGG_FLAGS], OGG_F_FLAC_LAST
        jmp     .packets
.finish:
        mov     rax, [rbx + OGG_CURSOR]
        mov     ecx, [rbx + OGG_PG_SEG]
        cmp     ecx, [rbx + OGG_PG_NSEG]
        jb      .mid
        mov     edx, [rbx + OGG_PG_LEN]
        add     rax, rdx
        xor     ecx, ecx
.mid:
        mov     [rbx + OGG_DATA_PAGE], rax
        mov     [rbx + OGG_DATA_SEG], ecx
        or      dword [rbx + OGG_FLAGS], OGG_F_HEADERS
        call    ogg_timing
        jc      .ret
        xor     eax, eax
.ret:
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
.pkterr:
        cmp     eax, DMX_END
        jne     .ret
.format:
        mov     eax, DMX_E_FORMAT
        jmp     .ret
.unsup:
        mov     eax, DMX_E_UNSUP
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
        jmp     .ret

; ogg_next(rdi=st, rsi=pkt) -> eax
ogg_next:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        mov     rbx, rdi
        mov     r12, rsi
        mov     eax, [rbx + OGG_FLAGS]
        and     eax, OGG_F_HEADERS or OGG_F_SEEKING
        cmp     eax, OGG_F_HEADERS
        jne     .args
        call    ogg_packet
        jc      .ret
        mov     r13, rax
        mov     r14, rcx
        mov     r15d, edx
        mov     rsi, rax
        mov     rdx, rcx
        call    ogg_pkt_samples
        jc      .ret
        mov     r8d, eax                        ; samples
        mov     [r12 + DMX_PKT_DATA], r13
        mov     [r12 + DMX_PKT_SIZE], r14d
        mov     dword [r12 + DMX_PKT_TRACK], 1
        mov     dword [r12 + DMX_PKT_FLAGS], DMX_PKT_F_KEY
        test    dword [rbx + OGG_FLAGS], OGG_F_RUN
        jz      .untimed
        mov     r13, [rbx + OGG_RUN]            ; start granule
        lea     r14, [r13 + r8]                 ; end granule
        test    r15d, r15d
        jz      .commit
        mov     rax, [rbx + OGG_PG_GRAN]
        cmp     r14, rax
        je      .commit
        jl      .mismatch
        test    dword [rbx + OGG_PG_TYPE], OGG_HT_EOS
        jz      .mismatch
        cmp     rax, r13
        jl      .mismatch
        mov     r14, rax                        ; end trimming (RFC 7845 4.5)
.commit:
        mov     [rbx + OGG_RUN], r14
        cmp     dword [rbx + OGG_CODEC], OGG_CODEC_OPUS
        jne     .ts
        mov     eax, [rbx + OGG_PRESKIP]
        sub     r13, rax
        sub     r14, rax
.ts:
        mov     [r12 + DMX_PKT_TS], r13
        mov     rax, r13
        mov     ecx, 1000000000
        mov     r8d, [rbx + OGG_RATE]
        call    dmx_muldiv
        jc      .format
        mov     r13, rax
        mov     [r12 + DMX_PKT_PTS], rax
        mov     rax, r14
        mov     ecx, 1000000000
        mov     r8d, [rbx + OGG_RATE]
        call    dmx_muldiv
        jc      .format
        sub     rax, r13
        mov     [r12 + DMX_PKT_DUR], rax
        xor     eax, eax
.ret:
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
.untimed:
        mov     rax, DMX_PTS_NONE
        mov     [r12 + DMX_PKT_TS], rax
        mov     [r12 + DMX_PKT_PTS], rax
        mov     eax, r8d
        mov     ecx, 1000000000
        mov     r8d, [rbx + OGG_RATE]
        call    dmx_muldiv
        mov     [r12 + DMX_PKT_DUR], rax
        xor     eax, eax
        jmp     .ret
.mismatch:
        mov     [rbx + OGG_RUN], rax            ; re-anchor on the granule
.format:
        mov     eax, DMX_E_FORMAT
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
        jmp     .ret

; ogg_seek(rdi=st, rsi=target_ns) -> eax
ogg_seek:
        push    rbx
        push    r12
        mov     rbx, rdi
        test    dword [rbx + OGG_FLAGS], OGG_F_HEADERS
        jz      .args
        test    dword [rbx + OGG_FLAGS], OGG_F_SEEKING
        jnz     .phase
        mov     rax, rsi
        mov     ecx, [rbx + OGG_RATE]
        mov     r8d, 1000000000
        call    dmx_muldiv
        jnc     .gran
        mov     rax, 1 shl 62                   ; beyond any stream
        test    rsi, rsi
        jns     .gran
        neg     rax
.gran:
        cmp     dword [rbx + OGG_CODEC], OGG_CODEC_OPUS
        jne     .target
        mov     ecx, [rbx + OGG_PRESKIP]
        add     rax, rcx
        sub     rax, OGG_PREROLL
.target:
        mov     [rbx + OGG_SK_TARGET], rax
        mov     rax, [rbx + OGG_DATA_PAGE]
        mov     [rbx + OGG_SK_LO], rax
        mov     rax, [rbx + DMX_FILE_SIZE]
        mov     [rbx + OGG_SK_HI], rax
        mov     qword [rbx + OGG_SK_BEST], -1
        mov     dword [rbx + OGG_SK_PHASE], SK_CHOOSE
        or      dword [rbx + OGG_FLAGS], OGG_F_SEEKING
.phase:
        mov     eax, [rbx + OGG_SK_PHASE]
        cmp     eax, SK_PROBE
        je      .probe
        cmp     eax, SK_LINEAR
        je      .linear
        cmp     eax, SK_LINSCAN
        je      .linscan
.choose:
        mov     rax, [rbx + OGG_SK_HI]
        sub     rax, [rbx + OGG_SK_LO]
        cmp     rax, OGG_SEEK_LINEAR
        ja      .bisect
        mov     rax, [rbx + OGG_SK_LO]
        mov     [rbx + OGG_SK_POS], rax
        mov     dword [rbx + OGG_SK_PHASE], SK_LINEAR
        jmp     .linear
.bisect:
        shr     rax, 1
        add     rax, [rbx + OGG_SK_LO]
        mov     [rbx + OGG_SK_MID], rax
        mov     [rbx + OGG_SCAN], rax
        mov     dword [rbx + OGG_SK_PHASE], SK_PROBE
.probe:
        mov     rdx, [rbx + OGG_SK_HI]
        call    ogg_scan
        jc      .stop
        cmp     rax, -1
        je      .probe_none
        mov     rsi, rax
        call    ogg_page_at
        jnc     .probe_page
        cmp     eax, DMX_NEED
        je      .stop
        cmp     eax, DMX_E_CAP
        je      .stop
        lea     rax, [rsi + 1]
        mov     [rbx + OGG_SCAN], rax
        jmp     .probe
.probe_page:
        mov     edx, [rax + 14]
        cmp     edx, [rbx + OGG_SERIAL]
        jne     .probe_skip
        mov     rdx, [rax + 6]
        cmp     rdx, -1
        je      .probe_skip
        mov     dword [rbx + OGG_SK_PHASE], SK_CHOOSE
        cmp     rdx, [rbx + OGG_SK_TARGET]
        jg      .probe_none
        mov     [rbx + OGG_SK_LO], rsi
        mov     [rbx + OGG_SK_BEST], rsi
        jmp     .choose
.probe_skip:
        add     rsi, rcx
        mov     [rbx + OGG_SCAN], rsi
        jmp     .probe
.probe_none:
        mov     rax, [rbx + OGG_SK_MID]
        mov     [rbx + OGG_SK_HI], rax
        mov     dword [rbx + OGG_SK_PHASE], SK_CHOOSE
        jmp     .choose
.linear:
        mov     rsi, [rbx + OGG_SK_POS]
        cmp     rsi, [rbx + OGG_SK_HI]
        jae     .finish
        call    ogg_page_at
        jnc     .lin_page
        cmp     eax, DMX_NEED
        je      .stop
        cmp     eax, DMX_E_CAP
        je      .stop
        cmp     eax, DMX_E_TRUNC
        je      .finish
        lea     rax, [rsi + 1]                  ; damaged page: rescan
        mov     [rbx + OGG_SCAN], rax
        mov     dword [rbx + OGG_SK_PHASE], SK_LINSCAN
        jmp     .linscan
.lin_page:
        mov     edx, [rax + 14]
        cmp     edx, [rbx + OGG_SERIAL]
        jne     .lin_next
        mov     rdx, [rax + 6]
        cmp     rdx, -1
        je      .lin_next
        cmp     rdx, [rbx + OGG_SK_TARGET]
        jg      .finish
        mov     [rbx + OGG_SK_BEST], rsi
.lin_next:
        add     rsi, rcx
        mov     [rbx + OGG_SK_POS], rsi
        jmp     .linear
.linscan:
        mov     rdx, [rbx + OGG_SK_HI]
        call    ogg_scan
        jc      .stop
        cmp     rax, -1
        je      .finish
        mov     [rbx + OGG_SK_POS], rax
        mov     dword [rbx + OGG_SK_PHASE], SK_LINEAR
        jmp     .linear
.finish:
        mov     eax, [rbx + OGG_FLAGS]
        and     eax, not (OGG_F_PAGE or OGG_F_RUN or OGG_F_RESYNC or OGG_F_EOS or OGG_F_RESUME or OGG_F_START or OGG_F_SEEKING)
        or      eax, OGG_F_SEQANY
        mov     qword [rbx + OGG_PKT_LEN], 0
        mov     dword [rbx + OGG_SK_PHASE], 0
        mov     rdx, [rbx + OGG_SK_BEST]
        cmp     rdx, -1
        je      .restart
        or      eax, OGG_F_RESUME
        mov     [rbx + OGG_CURSOR], rdx
        jmp     .placed
.restart:
        or      eax, OGG_F_START
        mov     rdx, [rbx + OGG_DATA_PAGE]
        mov     [rbx + OGG_CURSOR], rdx
        mov     edx, [rbx + OGG_DATA_SEG]
        mov     [rbx + OGG_START_SEG], edx
.placed:
        mov     [rbx + OGG_FLAGS], eax
        xor     eax, eax
.ret:
        pop     r12
        pop     rbx
        ret
.stop:
        cmp     eax, DMX_NEED
        je      .ret
        and     dword [rbx + OGG_FLAGS], not OGG_F_SEEKING
        mov     dword [rbx + OGG_SK_PHASE], 0
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
        jmp     .ret

section '.rodata' align 16
ogg_state_bytes:
        dd      OGG_SIZE                ; state bytes, for C callers
opus_silk_frame:
        dd      480, 960, 1920, 2880            ; SILK-only 10/20/40/60 ms

ogg_crc_table:
repeat 256
    val = (% - 1) shl 24
    repeat 8
        if val and 0x80000000
            val = ((val shl 1) xor OGG_CRC_POLY) and 0xFFFFFFFF
        else
            val = (val shl 1) and 0xFFFFFFFF
        end if
    end repeat
    dd val
end repeat
