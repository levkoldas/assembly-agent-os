; demux.inc - streaming container demuxer contract shared by lib/media/ivf.asm,
; matroska.asm, ogg.asm and wav.asm.
;
; Every demuxer is a pure library over a caller-owned state record that
; begins with the DMX header below.  The demuxer never performs I/O: it reads
; file bytes only through the caller's window and, when the bytes it needs are
; not there, returns DMX_NEED with the exact file range it requires.
;
; Window protocol
;   The caller sets DMX_WIN_PTR/LEN/OFF to describe file bytes
;   [WIN_OFF, WIN_OFF + WIN_LEN) held at WIN_PTR.  The window may be replaced
;   only between calls.  On DMX_NEED the caller loads a window that covers
;   [NEED_OFF, NEED_OFF + NEED_LEN) (best: start at NEED_OFF and fill up to
;   WIN_CAP bytes or end of file) and repeats the same call.  The demuxer
;   guarantees NEED_OFF + NEED_LEN <= FILE_SIZE (otherwise it returns
;   DMX_E_TRUNC) and NEED_LEN <= WIN_CAP (otherwise DMX_E_CAP).  All parse
;   progress is committed in the state at element/page/frame boundaries, so a
;   repeated call resumes exactly where the previous one stopped.
;
; Packets are borrowed: DMX_PKT_DATA points into the window (or, for Ogg
; packets spanning pages, into the caller's packet buffer) and stays valid
; until the next call on the same state or the next window change.
;
; Status codes (EAX) of every *_headers / *_next / *_seek entry point.
DMX_OK          = 0     ; operation complete (packet delivered for *_next)
DMX_NEED        = 1     ; load [NEED_OFF, NEED_OFF+NEED_LEN) and call again
DMX_END         = 2     ; end of the stream: no further packets
DMX_E_ARGS      = 3     ; invalid argument or call order
DMX_E_FORMAT    = 4     ; malformed container structure
DMX_E_TRUNC     = 5     ; a structure extends beyond FILE_SIZE
DMX_E_UNSUP     = 6     ; valid but outside the implemented profile
DMX_E_CRC       = 7     ; Ogg page CRC mismatch (page skipped, resynced)
DMX_E_CAP       = 8     ; a required span exceeds WIN_CAP or a caller buffer

; DMX header: the first DMX_HDR_SIZE bytes of every demuxer state.
DMX_WIN_PTR     = 0     ; u64 caller: window bytes
DMX_WIN_LEN     = 8     ; u64 caller: valid bytes at WIN_PTR
DMX_WIN_OFF     = 16    ; u64 caller: file offset of WIN_PTR[0]
DMX_WIN_CAP     = 24    ; u64 set by *_open: largest window the caller loads
DMX_FILE_SIZE   = 32    ; u64 set by *_open: total file bytes
DMX_NEED_OFF    = 40    ; u64 demuxer: first byte required (on DMX_NEED)
DMX_NEED_LEN    = 48    ; u64 demuxer: bytes required from NEED_OFF
DMX_HDR_SIZE    = 64

; Packet record filled by *_next (DMX_PKT_SIZEOF bytes, caller owned).
DMX_PKT_DATA    = 0     ; u64 borrowed payload pointer
DMX_PKT_SIZE    = 8     ; u32 payload bytes
DMX_PKT_TRACK   = 12    ; u32 Matroska TrackNumber; 1 for IVF, Ogg and WAV
DMX_PKT_PTS     = 16    ; i64 presentation time in ns, DMX_PTS_NONE unknown
DMX_PKT_DUR     = 24    ; i64 presentable duration in ns, 0 unknown
DMX_PKT_TS      = 32    ; i64 container-native timestamp (see each module)
DMX_PKT_FLAGS   = 40    ; u32 DMX_PKT_F_*
DMX_PKT_SIZEOF  = 48

DMX_PKT_F_KEY         = 1   ; decoding can start at this packet
DMX_PKT_F_DISCARDABLE = 2   ; Matroska SimpleBlock discardable flag

DMX_PTS_NONE    = 0x8000000000000000

; dmx_span_proc: emits the module-local `dmx_span` routine.
;   dmx_span(rbx=state, rsi=file offset, rdx=length)
;     -> CF=0, rax = pointer to file byte `offset` inside the window
;     -> CF=1, eax = DMX_NEED (NEED_OFF/LEN set), DMX_E_TRUNC or DMX_E_CAP
;   Preserves every register except RAX and flags.
macro dmx_span_proc {
dmx_span:
        push    rcx
        mov     rax, rsi
        add     rax, rdx
        jc      .trunc
        cmp     rax, [rbx + DMX_FILE_SIZE]
        ja      .trunc
        mov     rcx, rsi
        sub     rcx, [rbx + DMX_WIN_OFF]
        jb      .miss
        mov     rax, rcx
        add     rax, rdx
        cmp     rax, [rbx + DMX_WIN_LEN]
        ja      .miss
        mov     rax, [rbx + DMX_WIN_PTR]
        add     rax, rcx
        pop     rcx
        clc
        ret
.miss:
        cmp     rdx, [rbx + DMX_WIN_CAP]
        ja      .cap
        mov     [rbx + DMX_NEED_OFF], rsi
        mov     [rbx + DMX_NEED_LEN], rdx
        mov     eax, DMX_NEED
        pop     rcx
        stc
        ret
.cap:
        mov     eax, DMX_E_CAP
        pop     rcx
        stc
        ret
.trunc:
        mov     eax, DMX_E_TRUNC
        pop     rcx
        stc
        ret
}

; dmx_muldiv_proc: emits the module-local `dmx_muldiv` routine.
;   dmx_muldiv(rax=a signed, rcx=b unsigned, r8=c unsigned != 0)
;     -> CF=0, rax = floor(a * b / c) (exact 128-bit intermediate)
;     -> CF=1 when the result does not fit in a signed 64-bit value
;   Clobbers RDX and R9.
macro dmx_muldiv_proc {
dmx_muldiv:
        mov     r9, rax
        test    rax, rax
        jns     .pos
        neg     rax
.pos:
        mul     rcx                     ; |a| * b in rdx:rax
        cmp     rdx, r8
        jae     .ovf
        div     r8                      ; quotient rax, remainder rdx
        test    r9, r9
        js      .neg
        bt      rax, 63
        jc      .ovf
        clc
        ret
.neg:
        test    rdx, rdx
        jz      .exact
        add     rax, 1                  ; floor: one lower when inexact
        jc      .ovf
.exact:
        mov     rdx, 0x8000000000000000
        cmp     rax, rdx
        ja      .ovf
        neg     rax
        clc
        ret
.ovf:
        stc
        ret
}
