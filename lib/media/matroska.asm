; matroska.asm - streaming Matroska/WebM demuxer.
;
; Format: RFC 9559 (Matroska Media Container Format Specification) over
; RFC 8794 (EBML): variable-size integers (4: the length is the count of
; leading zero bits + 1; a size whose value bits are all ones is "unknown"),
; Element IDs kept with their marker bits, the EBML header (DocType
; "matroska"/"webm", 11.2), Segment (unknown size allowed), SeekHead
; (positions relative to the Segment data, 16.1), Info TimestampScale /
; Duration (5.1.2), Tracks / TrackEntry (5.1.4: TrackNumber, TrackType,
; CodecID, CodecPrivate, CodecDelay, SeekPreRoll, DefaultDuration, Video,
; Audio, ContentEncodings), Cluster Timestamp (5.1.3), SimpleBlock and
; BlockGroup/Block/BlockDuration/ReferenceBlock/DiscardPadding with the
; block header of 10.1-10.2 (track vint, signed 16-bit relative timestamp,
; flags) and lacing (10.3-10.5: Xiph, EBML with signed size differences,
; fixed-size), unknown-size elements ended by a non-child (6.2), and Cues
; (CuePoint / CueTime / CueTrackPositions / CueTrack / CueClusterPosition,
; 5.1.5, 20).  Codec mappings: WebM/Matroska AV1 ("V_AV1", av1C
; CodecPrivate), Opus ("A_OPUS", OpusHead CodecPrivate, CodecDelay,
; SeekPreRoll) and FLAC ("A_FLAC", "fLaC" + metadata CodecPrivate) per the
; Matroska codec specifications.
;
; Algorithm: a two-level element cursor (Segment children, Cluster
; children).  Control elements (EBML header, SeekHead, Info, Tracks, each
; CuePoint, BlockGroup) are spanned whole through the caller's window and
; parsed in memory; SimpleBlocks are spanned whole and their frames returned
; zero-copy; every other element is skipped by its size without reading it.
; Progress is committed per element, so a DMX_NEED resumes exactly.  O(1)
; per element plus O(frames) per laced block; seeking reads CuePoints in
; order, O(CuePoints up to the target).  State: MKV_SIZE bytes plus the
; caller's CodecPrivate buffer; no other work memory.

format ELF64
use64

include 'lib/media/demux.inc'
include 'lib/media/matroska.inc'

public mkv_open
public mkv_headers
public mkv_next
public mkv_seek
public mkv_state_bytes

; Element IDs (with marker bits).
ID_EBML                 = 0x1A45DFA3
ID_EBML_READ_VERSION    = 0x42F7
ID_EBML_MAX_ID_LENGTH   = 0x42F2
ID_EBML_MAX_SIZE_LENGTH = 0x42F3
ID_DOCTYPE              = 0x4282
ID_DOCTYPE_READ_VERSION = 0x4285
ID_SEGMENT              = 0x18538067
ID_SEEKHEAD             = 0x114D9B74
ID_SEEK                 = 0x4DBB
ID_SEEK_ID              = 0x53AB
ID_SEEK_POSITION        = 0x53AC
ID_INFO                 = 0x1549A966
ID_TIMESTAMP_SCALE      = 0x2AD7B1
ID_DURATION             = 0x4489
ID_TRACKS               = 0x1654AE6B
ID_TRACK_ENTRY          = 0xAE
ID_TRACK_NUMBER         = 0xD7
ID_TRACK_TYPE           = 0x83
ID_CODEC_ID             = 0x86
ID_CODEC_PRIVATE        = 0x63A2
ID_CODEC_DELAY          = 0x56AA
ID_SEEK_PREROLL         = 0x56BB
ID_DEFAULT_DURATION     = 0x23E383
ID_VIDEO                = 0xE0
ID_PIXEL_WIDTH          = 0xB0
ID_PIXEL_HEIGHT         = 0xBA
ID_AUDIO                = 0xE1
ID_SAMPLING_FREQUENCY   = 0xB5
ID_CHANNELS             = 0x9F
ID_BIT_DEPTH            = 0x6264
ID_CONTENT_ENCODINGS    = 0x6D80
ID_CLUSTER              = 0x1F43B675
ID_TIMESTAMP            = 0xE7
ID_POSITION             = 0xA7
ID_PREV_SIZE            = 0xAB
ID_SIMPLE_BLOCK         = 0xA3
ID_BLOCK_GROUP          = 0xA0
ID_ENCRYPTED_BLOCK      = 0xAF
ID_SILENT_TRACKS        = 0x5854
ID_BLOCK                = 0xA1
ID_BLOCK_DURATION       = 0x9B
ID_REFERENCE_BLOCK      = 0xFB
ID_DISCARD_PADDING      = 0x75A2
ID_CUES                 = 0x1C53BB6B
ID_CUE_POINT            = 0xBB
ID_CUE_TIME             = 0xB3
ID_CUE_TRACK_POSITIONS  = 0xB7
ID_CUE_TRACK            = 0xF7
ID_CUE_CLUSTER_POSITION = 0xF1
ID_VOID                 = 0xEC
ID_CRC32                = 0xBF

MKV_DOCTYPE_READ_MAX    = 4             ; RFC 9559 DocTypeVersion 4

BLOCK_SIMPLE            = 1             ; mkv_block mode: SimpleBlock flags
BLOCK_GROUP_KEY         = 2             ; mkv_block mode: BlockGroup, no ref

section '.text' executable

dmx_span_proc

; ---------------------------------------------------------------- EBML ---

; ebml_id(rsi=p, rdi=end) -> CF=0 eax = ID with marker bits, rsi advanced
;   CF=1 eax = DMX_E_TRUNC (bytes end early) / DMX_E_FORMAT.  Clobbers rcx,
;   rdx.
ebml_id:
        cmp     rsi, rdi
        jae     .short
        movzx   eax, byte [rsi]
        test    eax, eax
        jz      .bad
        bsr     ecx, eax
        neg     ecx
        add     ecx, 8                          ; length
        cmp     ecx, 4
        ja      .bad
        lea     rdx, [rsi + rcx]
        cmp     rdx, rdi
        ja      .short
        xor     eax, eax
.loop:
        shl     eax, 8
        mov     al, [rsi]
        inc     rsi
        cmp     rsi, rdx
        jb      .loop
        clc
        ret
.short:
        mov     eax, DMX_E_TRUNC
        stc
        ret
.bad:
        mov     eax, DMX_E_FORMAT
        stc
        ret

; ebml_vint(rsi=p, rdi=end) -> CF=0 rax = value, ecx = length, edx = 1 when
;   every value bit is one (unknown size), rsi advanced
;   CF=1 eax = DMX_E_TRUNC / DMX_E_FORMAT.  Clobbers r8, r9.
ebml_vint:
        cmp     rsi, rdi
        jae     .short
        movzx   eax, byte [rsi]
        test    eax, eax
        jz      .bad                            ; longer than 8 bytes
        bsr     ecx, eax
        mov     r8d, 1
        shl     r8d, cl
        dec     r8d
        and     eax, r8d
        xor     edx, edx
        cmp     eax, r8d
        sete    dl
        neg     ecx
        add     ecx, 8                          ; length
        lea     r8, [rsi + rcx]
        cmp     r8, rdi
        ja      .short
        inc     rsi
.more:
        cmp     rsi, r8
        jae     .done
        shl     rax, 8
        movzx   r9d, byte [rsi]
        or      rax, r9
        cmp     r9d, 0xFF
        je      .ones
        xor     edx, edx
.ones:
        inc     rsi
        jmp     .more
.done:
        clc
        ret
.short:
        mov     eax, DMX_E_TRUNC
        stc
        ret
.bad:
        mov     eax, DMX_E_FORMAT
        stc
        ret

; ebml_child(rsi=p, rdi=end) -> CF=0 eax = ID, rdx = size, rsi = data with
;   data + size <= end; CF=1 eax = DMX_E_FORMAT.  Clobbers rcx, r8, r9.
ebml_child:
        call    ebml_id
        jc      .bad
        push    rax
        call    ebml_vint
        jc      .badpop
        test    edx, edx
        jnz     .badpop                         ; unknown size inside a span
        mov     rdx, rax
        mov     rcx, rdi
        sub     rcx, rsi
        cmp     rdx, rcx
        ja      .badpop
        pop     rax
        clc
        ret
.badpop:
        pop     rax
.bad:
        mov     eax, DMX_E_FORMAT
        stc
        ret

; ebml_uint(rsi=data, rdx=size) -> CF=0 rax (big-endian, 0 for size 0);
;   CF=1 eax = DMX_E_FORMAT for size > 8.  Clobbers rcx.
ebml_uint:
        cmp     rdx, 8
        ja      .bad
        xor     eax, eax
        xor     ecx, ecx
.loop:
        cmp     rcx, rdx
        jae     .done
        shl     rax, 8
        mov     al, [rsi + rcx]
        inc     rcx
        jmp     .loop
.done:
        clc
        ret
.bad:
        mov     eax, DMX_E_FORMAT
        stc
        ret

; ebml_sint(rsi=data, rdx=size) -> as ebml_uint, sign-extended.
ebml_sint:
        call    ebml_uint
        jc      .out
        test    rdx, rdx
        jz      .out
        mov     ecx, 8
        sub     ecx, edx
        shl     ecx, 3
        shl     rax, cl
        sar     rax, cl
        clc
.out:
        ret

; ebml_float(rsi=data, rdx=size 0/4/8) -> CF=0 xmm0 f64; CF=1 E_FORMAT.
ebml_float:
        xorpd   xmm0, xmm0
        test    rdx, rdx
        jz      .ok
        cmp     rdx, 4
        je      .f32
        cmp     rdx, 8
        jne     .bad
        mov     rax, [rsi]
        bswap   rax
        movq    xmm0, rax
        jmp     .ok
.f32:
        mov     eax, [rsi]
        bswap   eax
        movd    xmm0, eax
        cvtss2sd xmm0, xmm0
.ok:
        clc
        ret
.bad:
        mov     eax, DMX_E_FORMAT
        stc
        ret

; mkv_hdr(rbx=st, rsi=file offset) -> CF=0 eax = ID, rdx = size or -1
;   (unknown), ecx = header bytes; CF=1 eax = status (a header cut by the
;   end of the file is DMX_E_TRUNC).  Preserves rsi, rdi.
mkv_hdr:
        push    rsi
        push    rdi
        push    r8
        push    r9
        push    r10
        mov     rdx, [rbx + DMX_FILE_SIZE]
        sub     rdx, rsi
        jbe     .trunc
        cmp     rdx, 12
        jbe     .sized
        mov     edx, 12
.sized:
        call    dmx_span
        jc      .out
        mov     r10, rax                        ; header start
        mov     rsi, rax
        lea     rdi, [rax + rdx]
        call    ebml_id
        jc      .out
        push    rax
        call    ebml_vint
        jc      .popout
        test    edx, edx
        jz      .known
        mov     rax, -1
.known:
        mov     rdx, rax
        pop     rax
        mov     rcx, rsi
        sub     rcx, r10
        clc
        jmp     .out
.popout:
        add     rsp, 8
        stc
        jmp     .out
.trunc:
        mov     eax, DMX_E_TRUNC
        stc
.out:
        pop     r10
        pop     r9
        pop     r8
        pop     rdi
        pop     rsi
        ret

; mkv_string_is(rsi=data, rdx=size, r8=literal, r9=literal length) -> ZF=1
;   when the EBML string (trailing NUL padding ignored) equals the literal.
;   Clobbers rax, rcx.
mkv_string_is:
        mov     rcx, rdx
.trim:
        test    rcx, rcx
        jz      .cmp
        cmp     byte [rsi + rcx - 1], 0
        jne     .cmp
        dec     rcx
        jmp     .trim
.cmp:
        cmp     rcx, r9
        jne     .out
        xor     ecx, ecx
.loop:
        cmp     rcx, r9
        jae     .eq
        mov     al, [rsi + rcx]
        cmp     al, [r8 + rcx]
        jne     .out
        inc     rcx
        jmp     .loop
.eq:
        xor     eax, eax                        ; ZF=1
.out:
        ret

; ------------------------------------------------------------- headers ---

; mkv_parse_ebml(rsi=p, rdi=end) -> CF=1 eax on error
mkv_parse_ebml:
        push    r12
        xor     r12d, r12d                      ; DocType seen
.next:
        cmp     rsi, rdi
        jae     .done
        call    ebml_child
        jc      .out
        cmp     eax, ID_EBML_READ_VERSION
        je      .readver
        cmp     eax, ID_EBML_MAX_ID_LENGTH
        je      .maxid
        cmp     eax, ID_EBML_MAX_SIZE_LENGTH
        je      .maxsize
        cmp     eax, ID_DOCTYPE
        je      .doctype
        cmp     eax, ID_DOCTYPE_READ_VERSION
        je      .docread
.skip:
        add     rsi, rdx
        jmp     .next
.readver:
        call    ebml_uint
        jc      .out
        cmp     rax, 1
        jne     .unsup
        jmp     .skip
.maxid:
        call    ebml_uint
        jc      .out
        cmp     rax, 4
        ja      .unsup
        jmp     .skip
.maxsize:
        call    ebml_uint
        jc      .out
        cmp     rax, 8
        ja      .unsup
        jmp     .skip
.docread:
        call    ebml_uint
        jc      .out
        cmp     rax, MKV_DOCTYPE_READ_MAX
        ja      .unsup
        jmp     .skip
.doctype:
        lea     r8, [str_matroska]
        mov     r9d, 8
        call    mkv_string_is
        je      .known
        lea     r8, [str_webm]
        mov     r9d, 4
        call    mkv_string_is
        jne     .unsup
.known:
        mov     r12d, 1
        jmp     .skip
.done:
        test    r12d, r12d
        jz      .format
        clc
.out:
        pop     r12
        ret
.unsup:
        mov     eax, DMX_E_UNSUP
        stc
        jmp     .out
.format:
        mov     eax, DMX_E_FORMAT
        stc
        jmp     .out

; mkv_parse_seekhead(rsi=p, rdi=end) -> CF=1 eax on error; sets MKV_CUES.
mkv_parse_seekhead:
        push    r12
        push    r13
        push    r14
        push    r15
.next:
        cmp     rsi, rdi
        jae     .done
        call    ebml_child
        jc      .out
        cmp     eax, ID_SEEK
        jne     .skip
        lea     r15, [rsi + rdx]                ; Seek end
        mov     r14, rdi
        mov     rdi, r15
        xor     r12d, r12d                      ; SeekID
        mov     r13, -1                         ; SeekPosition
.entry:
        cmp     rsi, rdi
        jae     .entry_done
        call    ebml_child
        jc      .out
        cmp     eax, ID_SEEK_ID
        je      .sid
        cmp     eax, ID_SEEK_POSITION
        jne     .eskip
        call    ebml_uint
        jc      .out
        mov     r13, rax
        jmp     .eskip
.sid:
        call    ebml_uint
        jc      .out
        mov     r12, rax
.eskip:
        add     rsi, rdx
        jmp     .entry
.entry_done:
        mov     rdi, r14
        cmp     r12, ID_CUES
        jne     .next
        cmp     r13, -1
        je      .next
        mov     rax, [rbx + MKV_SEG_DATA]
        add     rax, r13
        jc      .format
        mov     [rbx + MKV_CUES], rax
        jmp     .next
.skip:
        add     rsi, rdx
        jmp     .next
.done:
        clc
.out:
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        ret
.format:
        mov     eax, DMX_E_FORMAT
        stc
        jmp     .out

; mkv_parse_info(rsi=p, rdi=end) -> CF=1 eax on error; MKV_SCALE/DURATION.
mkv_parse_info:
        push    r12
        xor     r12d, r12d                      ; Duration seen
        xorpd   xmm1, xmm1
.next:
        cmp     rsi, rdi
        jae     .done
        call    ebml_child
        jc      .out
        cmp     eax, ID_TIMESTAMP_SCALE
        je      .scale
        cmp     eax, ID_DURATION
        je      .duration
.skip:
        add     rsi, rdx
        jmp     .next
.scale:
        call    ebml_uint
        jc      .out
        test    rax, rax
        jz      .format
        bt      rax, 63
        jc      .format
        mov     [rbx + MKV_SCALE], rax
        jmp     .skip
.duration:
        call    ebml_float
        jc      .out
        movapd  xmm1, xmm0
        mov     r12d, 1
        jmp     .skip
.done:
        test    r12d, r12d
        jz      .ok
        cvtsi2sd xmm0, qword [rbx + MKV_SCALE]
        mulsd   xmm1, xmm0
        cvttsd2si rax, xmm1                     ; out of range: 2^63 = NONE
        mov     [rbx + MKV_DURATION], rax
.ok:
        clc
.out:
        pop     r12
        ret
.format:
        mov     eax, DMX_E_FORMAT
        stc
        jmp     .out

; mkv_parse_tracks(rsi=p, rdi=end) -> CF=1 eax on error; fills MKV_TRACKS.
mkv_parse_tracks:
        push    r12
        push    r13
        mov     dword [rbx + MKV_NTRACKS], 0
        mov     qword [rbx + MKV_PRIV_LEN], 0
.next:
        cmp     rsi, rdi
        jae     .done
        call    ebml_child
        jc      .out
        cmp     eax, ID_TRACK_ENTRY
        jne     .skip
        mov     eax, [rbx + MKV_NTRACKS]
        cmp     eax, MKV_MAX_TRACKS
        jae     .cap
        imul    eax, MKV_TRK_SIZE
        lea     r12, [rbx + MKV_TRACKS + rax]
        push    rdi
        push    rdx
        push    rsi
        mov     rdi, r12
        mov     ecx, MKV_TRK_SIZE / 8
        xor     eax, eax
        rep     stosq
        pop     rsi
        pop     rdx
        pop     rdi
        mov     dword [r12 + MKV_TRK_CHANNELS], 1
        mov     rax, 0x40BF400000000000         ; 8000.0
        mov     [r12 + MKV_TRK_RATE], rax
        mov     r13, rdi
        lea     rdi, [rsi + rdx]
        push    rdi
        call    mkv_parse_entry
        pop     rsi                             ; entry end
        mov     rdi, r13
        jc      .out
        inc     dword [rbx + MKV_NTRACKS]
        jmp     .next
.skip:
        add     rsi, rdx
        jmp     .next
.done:
        cmp     dword [rbx + MKV_NTRACKS], 0
        je      .format
        clc
.out:
        pop     r13
        pop     r12
        ret
.cap:
        mov     eax, DMX_E_CAP
        stc
        jmp     .out
.format:
        mov     eax, DMX_E_FORMAT
        stc
        jmp     .out

; mkv_parse_entry(rsi=p, rdi=end, r12=track record) -> CF=1 eax on error
mkv_parse_entry:
        push    r13
.next:
        cmp     rsi, rdi
        jae     .done
        call    ebml_child
        jc      .out
        cmp     eax, ID_TRACK_NUMBER
        je      .number
        cmp     eax, ID_TRACK_TYPE
        je      .type
        cmp     eax, ID_CODEC_ID
        je      .codec
        cmp     eax, ID_CODEC_PRIVATE
        je      .private
        cmp     eax, ID_CODEC_DELAY
        je      .delay
        cmp     eax, ID_SEEK_PREROLL
        je      .preroll
        cmp     eax, ID_DEFAULT_DURATION
        je      .defdur
        cmp     eax, ID_VIDEO
        je      .video
        cmp     eax, ID_AUDIO
        je      .audio
        cmp     eax, ID_CONTENT_ENCODINGS
        je      .encoded
.skip:
        add     rsi, rdx
        jmp     .next
.number:
        call    ebml_uint
        jc      .out
        test    rax, rax
        jz      .format
        mov     rcx, rax
        shr     rcx, 32
        jnz     .format
        mov     [r12 + MKV_TRK_NUMBER], eax
        jmp     .skip
.type:
        call    ebml_uint
        jc      .out
        cmp     rax, 254
        ja      .format
        mov     [r12 + MKV_TRK_TYPE], eax
        jmp     .skip
.codec:
        xor     r13d, r13d
        lea     r8, [str_v_av1]
        mov     r9d, 5
        mov     r13d, MKV_CODEC_AV1
        call    mkv_string_is
        je      .codec_set
        lea     r8, [str_a_opus]
        mov     r9d, 6
        mov     r13d, MKV_CODEC_OPUS
        call    mkv_string_is
        je      .codec_set
        lea     r8, [str_a_flac]
        mov     r9d, 6
        mov     r13d, MKV_CODEC_FLAC
        call    mkv_string_is
        je      .codec_set
        mov     r13d, MKV_CODEC_OTHER
.codec_set:
        mov     [r12 + MKV_TRK_CODEC], r13d
        jmp     .skip
.private:
        mov     rax, [rbx + MKV_PRIV_LEN]
        add     rax, rdx
        cmp     rax, [rbx + MKV_PRIV_CAP]
        ja      .cap
        push    rdi
        push    rsi
        mov     rdi, [rbx + MKV_PRIV_BUF]
        add     rdi, [rbx + MKV_PRIV_LEN]
        mov     [r12 + MKV_TRK_PRIV], rdi
        mov     [r12 + MKV_TRK_PRIV_LEN], edx
        mov     rcx, rdx
        rep     movsb
        mov     [rbx + MKV_PRIV_LEN], rax
        pop     rsi
        pop     rdi
        jmp     .skip
.delay:
        call    ebml_uint
        jc      .out
        bt      rax, 63
        jc      .format
        mov     [r12 + MKV_TRK_DELAY], rax
        jmp     .skip
.preroll:
        call    ebml_uint
        jc      .out
        mov     [r12 + MKV_TRK_PREROLL], rax
        jmp     .skip
.defdur:
        call    ebml_uint
        jc      .out
        bt      rax, 63
        jc      .format
        mov     [r12 + MKV_TRK_DEFDUR], rax
        jmp     .skip
.encoded:
        or      dword [r12 + MKV_TRK_FLAGS], MKV_TRK_F_ENCODED
        jmp     .skip
.video:
        push    rdi
        push    rsi
        push    rdx
        lea     rdi, [rsi + rdx]
.vnext:
        cmp     rsi, rdi
        jae     .sub_done
        call    ebml_child
        jc      .sub_err
        cmp     eax, ID_PIXEL_WIDTH
        je      .width
        cmp     eax, ID_PIXEL_HEIGHT
        je      .height
.vskip:
        add     rsi, rdx
        jmp     .vnext
.width:
        call    ebml_uint
        jc      .sub_err
        mov     [r12 + MKV_TRK_WIDTH], eax
        jmp     .vskip
.height:
        call    ebml_uint
        jc      .sub_err
        mov     [r12 + MKV_TRK_HEIGHT], eax
        jmp     .vskip
.audio:
        push    rdi
        push    rsi
        push    rdx
        lea     rdi, [rsi + rdx]
.anext:
        cmp     rsi, rdi
        jae     .sub_done
        call    ebml_child
        jc      .sub_err
        cmp     eax, ID_SAMPLING_FREQUENCY
        je      .rate
        cmp     eax, ID_CHANNELS
        je      .channels
        cmp     eax, ID_BIT_DEPTH
        je      .depth
.askip:
        add     rsi, rdx
        jmp     .anext
.rate:
        call    ebml_float
        jc      .sub_err
        movsd   [r12 + MKV_TRK_RATE], xmm0
        jmp     .askip
.channels:
        call    ebml_uint
        jc      .sub_err
        test    rax, rax
        jz      .sub_format
        mov     [r12 + MKV_TRK_CHANNELS], eax
        jmp     .askip
.depth:
        call    ebml_uint
        jc      .sub_err
        mov     [r12 + MKV_TRK_BITDEPTH], eax
        jmp     .askip
.sub_done:
        pop     rdx
        pop     rsi
        pop     rdi
        jmp     .skip
.sub_format:
        mov     eax, DMX_E_FORMAT
.sub_err:
        add     rsp, 24
        stc
        jmp     .out
.done:
        cmp     dword [r12 + MKV_TRK_NUMBER], 0
        je      .format
        test    dword [r12 + MKV_TRK_FLAGS], MKV_TRK_F_ENCODED
        jz      .ok
        mov     dword [r12 + MKV_TRK_CODEC], MKV_CODEC_OTHER
.ok:
        clc
.out:
        pop     r13
        ret
.cap:
        mov     eax, DMX_E_CAP
        stc
        jmp     .out
.format:
        mov     eax, DMX_E_FORMAT
        stc
        jmp     .out

; mkv_open(rdi=st, rsi=file_size, rdx=window capacity, rcx=CodecPrivate
;          buffer, r8=its bytes) -> eax
mkv_open:
        test    rdi, rdi
        jz      .bad
        cmp     rdx, 64
        jb      .bad
        test    r8, r8
        jz      .nobuf
        test    rcx, rcx
        jz      .bad
.nobuf:
        mov     r9, rcx
        mov     r10, rdi
        mov     ecx, MKV_SIZE / 8
        xor     eax, eax
        rep     stosq
        mov     [r10 + DMX_FILE_SIZE], rsi
        mov     [r10 + DMX_WIN_CAP], rdx
        mov     [r10 + MKV_PRIV_BUF], r9
        mov     [r10 + MKV_PRIV_CAP], r8
        mov     qword [r10 + MKV_SCALE], 1000000
        mov     rax, DMX_PTS_NONE
        mov     [r10 + MKV_DURATION], rax
        xor     eax, eax
        ret
.bad:
        mov     eax, DMX_E_ARGS
        ret

; mkv_headers(rdi=st) -> eax
mkv_headers:
        push    rbx
        push    r12
        push    r13
        push    r14
        mov     rbx, rdi
        test    dword [rbx + MKV_FLAGS], MKV_F_HEADERS
        jnz     .args
        test    dword [rbx + MKV_FLAGS], MKV_F_EBML
        jnz     .segment
        xor     esi, esi
        call    mkv_hdr
        jc      .ret
        cmp     eax, ID_EBML
        jne     .format
        cmp     rdx, -1
        je      .format
        mov     r13, rcx
        mov     r14, rdx
        mov     rsi, rcx
        call    dmx_span
        jc      .ret
        mov     rsi, rax
        lea     rdi, [rax + r14]
        call    mkv_parse_ebml
        jc      .ret
        lea     rax, [r13 + r14]
        mov     [rbx + MKV_CURSOR], rax
        or      dword [rbx + MKV_FLAGS], MKV_F_EBML
.segment:
        test    dword [rbx + MKV_FLAGS], MKV_F_SEGMENT
        jnz     .top
        mov     rsi, [rbx + MKV_CURSOR]
        call    mkv_hdr
        jc      .ret
        cmp     eax, ID_VOID
        jne     .isseg
        cmp     rdx, -1
        je      .format
        add     rsi, rcx
        add     rsi, rdx
        mov     [rbx + MKV_CURSOR], rsi
        jmp     .segment
.isseg:
        cmp     eax, ID_SEGMENT
        jne     .format
        add     rsi, rcx
        mov     [rbx + MKV_SEG_DATA], rsi
        mov     [rbx + MKV_CURSOR], rsi
        mov     rax, [rbx + DMX_FILE_SIZE]
        cmp     rdx, -1
        je      .segend
        lea     rax, [rsi + rdx]
.segend:
        mov     [rbx + MKV_SEG_END], rax
        or      dword [rbx + MKV_FLAGS], MKV_F_SEGMENT
.top:
        mov     rsi, [rbx + MKV_CURSOR]
        cmp     rsi, [rbx + MKV_SEG_END]
        jae     .nocluster
        call    mkv_hdr
        jc      .ret
        cmp     eax, ID_CLUSTER
        je      .cluster
        cmp     rdx, -1
        je      .format
        lea     r13, [rsi + rcx]                ; data
        mov     r14, rdx                        ; size
        cmp     eax, ID_CUES
        je      .cues
        mov     r12d, eax
        cmp     eax, ID_SEEKHEAD
        je      .parse
        cmp     eax, ID_INFO
        je      .parse
        cmp     eax, ID_TRACKS
        jne     .advance
        test    dword [rbx + MKV_FLAGS], MKV_F_TRACKS
        jnz     .format
.parse:
        mov     rsi, r13
        mov     rdx, r14
        call    dmx_span
        jc      .ret
        mov     rsi, rax
        lea     rdi, [rax + r14]
        cmp     r12d, ID_SEEKHEAD
        je      .seekhead
        cmp     r12d, ID_INFO
        je      .info
        call    mkv_parse_tracks
        jc      .ret
        or      dword [rbx + MKV_FLAGS], MKV_F_TRACKS
        jmp     .advance
.seekhead:
        call    mkv_parse_seekhead
        jc      .ret
        jmp     .advance
.info:
        call    mkv_parse_info
        jc      .ret
        jmp     .advance
.cues:
        mov     rax, [rbx + MKV_CURSOR]
        mov     [rbx + MKV_CUES], rax
.advance:
        lea     rsi, [r13 + r14]
        call    mkv_check_end
        jc      .ret
        mov     [rbx + MKV_CURSOR], rsi
        jmp     .top
.cluster:
.nocluster:
        test    dword [rbx + MKV_FLAGS], MKV_F_TRACKS
        jz      .format
        mov     rax, [rbx + MKV_CURSOR]
        mov     [rbx + MKV_FIRST_CLUSTER], rax
        or      dword [rbx + MKV_FLAGS], MKV_F_HEADERS
        xor     eax, eax
.ret:
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
.format:
        mov     eax, DMX_E_FORMAT
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
        jmp     .ret

; --------------------------------------------------------------- blocks ---

; mkv_block(rbx=st, rsi=block data, rdx=bytes, rcx=file offset of the
;           data, r8d=BLOCK_SIMPLE or BLOCK_GROUP_KEY or 0)
;   Parses the block header and lacing into MKV_LACE_* / MKV_BLK_*.
;   -> CF=1 eax = DMX_E_FORMAT
mkv_block:
        push    rdi
        push    r10
        push    r11
        push    r12
        push    r13
        push    r14
        push    r15
        lea     rdi, [rsi + rdx]
        mov     r10, rcx                        ; file offset of rsi
        mov     r11, rsi
        mov     r15d, r8d
        call    ebml_vint                       ; track number
        jc      .bad
        test    edx, edx
        jnz     .bad
        xor     ecx, ecx                        ; track lookup
.find:
        cmp     ecx, [rbx + MKV_NTRACKS]
        jae     .bad
        mov     edx, ecx
        imul    edx, MKV_TRK_SIZE
        mov     edx, [rbx + MKV_TRACKS + rdx + MKV_TRK_NUMBER]
        cmp     rdx, rax
        je      .found
        inc     ecx
        jmp     .find
.found:
        mov     [rbx + MKV_BLK_TRACK], ecx
        lea     rax, [rsi + 3]
        cmp     rax, rdi
        ja      .bad
        movzx   eax, word [rsi]
        xchg    al, ah
        movsx   rax, ax
        add     rax, [rbx + MKV_CLUSTER_TS]
        jo      .bad
        mov     [rbx + MKV_BLK_TS], rax
        imul    rax, [rbx + MKV_SCALE]
        jo      .bad
        mov     [rbx + MKV_BLK_PTS], rax
        movzx   r12d, byte [rsi + 2]            ; flags
        add     rsi, 3
        xor     eax, eax
        test    r15d, BLOCK_SIMPLE
        jz      .group
        test    r12d, 0x80
        jz      .disc
        or      eax, DMX_PKT_F_KEY
.disc:
        test    r12d, 0x01
        jz      .flagged
        or      eax, DMX_PKT_F_DISCARDABLE
        jmp     .flagged
.group:
        test    r15d, BLOCK_GROUP_KEY
        jz      .flagged
        mov     eax, DMX_PKT_F_KEY
.flagged:
        mov     [rbx + MKV_BLK_FLAGS], eax
        shr     r12d, 1
        and     r12d, 3                         ; lacing
        jnz     .laced
        mov     dword [rbx + MKV_LACE_N], 1
        mov     rax, rdi
        sub     rax, rsi
        mov     [rbx + MKV_LACE_SIZES], eax
        jmp     .placed
.laced:
        cmp     rsi, rdi
        jae     .bad
        movzx   r13d, byte [rsi]                ; frames - 1
        inc     rsi
        inc     r13d
        mov     [rbx + MKV_LACE_N], r13d
        xor     r14d, r14d                      ; bytes of explicit sizes
        cmp     r12d, 2
        je      .fixed
        cmp     r12d, 1
        je      .xiph
        ; EBML lacing: first size unsigned, then signed differences
        cmp     r13d, 1
        je      .last
        call    ebml_vint
        jc      .bad
        test    edx, edx
        jnz     .bad
        mov     [rbx + MKV_LACE_SIZES], eax
        mov     r14, rax
        mov     r15, rax                        ; previous size
        mov     r12d, 1
.ebml_loop:
        lea     eax, [r12 + 1]
        cmp     eax, r13d
        jae     .last
        call    ebml_vint
        jc      .bad
        ; difference = value - (2^(7*len - 1) - 1)
        imul    ecx, ecx, 7
        dec     ecx
        mov     edx, 1
        shl     rdx, cl
        dec     rdx
        sub     rax, rdx
        add     rax, r15
        js      .bad
        mov     rdx, rax
        shr     rdx, 32
        jnz     .bad
        mov     [rbx + MKV_LACE_SIZES + r12*4], eax
        mov     r15, rax
        add     r14, rax
        inc     r12d
        jmp     .ebml_loop
.xiph:
        xor     r12d, r12d                      ; frame index
.xiph_frame:
        lea     eax, [r12 + 1]
        cmp     eax, r13d
        jae     .last
        xor     ecx, ecx
.xiph_byte:
        cmp     rsi, rdi
        jae     .bad
        movzx   eax, byte [rsi]
        inc     rsi
        add     ecx, eax
        cmp     eax, 255
        je      .xiph_byte
        mov     [rbx + MKV_LACE_SIZES + r12*4], ecx
        add     r14, rcx
        inc     r12d
        jmp     .xiph_frame
.last:
        mov     rax, rdi
        sub     rax, rsi
        sub     rax, r14
        jb      .bad
        lea     ecx, [r13 - 1]
        mov     [rbx + MKV_LACE_SIZES + rcx*4], eax
        jmp     .placed
.fixed:
        mov     rax, rdi
        sub     rax, rsi
        xor     edx, edx
        div     r13
        test    rdx, rdx
        jnz     .bad
        xor     ecx, ecx
.fixed_fill:
        mov     [rbx + MKV_LACE_SIZES + rcx*4], eax
        inc     ecx
        cmp     ecx, r13d
        jb      .fixed_fill
.placed:
        mov     dword [rbx + MKV_LACE_I], 0
        mov     rax, rsi
        sub     rax, r11
        add     rax, r10
        mov     [rbx + MKV_LACE_POS], rax
        clc
.out:
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     r11
        pop     r10
        pop     rdi
        ret
.bad:
        mov     dword [rbx + MKV_LACE_N], 0
        mov     dword [rbx + MKV_LACE_I], 0
        mov     eax, DMX_E_FORMAT
        stc
        jmp     .out

; mkv_emit(rbx=st, r12=pkt) -> eax status; delivers frame MKV_LACE_I.
mkv_emit:
        push    r13
        push    r14
        push    r15
        mov     ecx, [rbx + MKV_LACE_I]
        mov     edx, [rbx + MKV_LACE_SIZES + rcx*4]
        mov     rsi, [rbx + MKV_LACE_POS]
        call    dmx_span
        jc      .out
        mov     [r12 + DMX_PKT_DATA], rax
        mov     [r12 + DMX_PKT_SIZE], edx
        mov     eax, [rbx + MKV_BLK_TRACK]
        imul    eax, MKV_TRK_SIZE
        lea     r13, [rbx + MKV_TRACKS + rax]
        mov     eax, [r13 + MKV_TRK_NUMBER]
        mov     [r12 + DMX_PKT_TRACK], eax
        mov     eax, [rbx + MKV_BLK_FLAGS]
        mov     [r12 + DMX_PKT_FLAGS], eax
        mov     rax, [rbx + MKV_BLK_TS]
        mov     [r12 + DMX_PKT_TS], rax
        mov     r14, [r13 + MKV_TRK_DEFDUR]     ; per-frame duration
        test    r14, r14
        jnz     .dur
        mov     rax, [rbx + MKV_BLK_DUR]
        xor     edx, edx
        mov     r8d, [rbx + MKV_LACE_N]
        div     r8
        mov     r14, rax
.dur:
        mov     r15, [rbx + MKV_BLK_PTS]
        sub     r15, [r13 + MKV_TRK_DELAY]      ; RFC 9559 5.1.4.1.20
        jo      .format
        mov     ecx, [rbx + MKV_LACE_I]
        test    ecx, ecx
        jz      .pts
        mov     rax, DMX_PTS_NONE
        test    r14, r14
        jz      .pts_none
        mov     rax, r14
        imul    rax, rcx
        jo      .format
        add     r15, rax
        jo      .format
        jmp     .pts
.pts_none:
        mov     r15, rax
.pts:
        mov     [r12 + DMX_PKT_PTS], r15
        inc     ecx
        cmp     ecx, [rbx + MKV_LACE_N]
        jne     .setdur
        mov     rax, [rbx + MKV_BLK_DISCARD]
        test    rax, rax
        jle     .setdur
        test    r14, r14
        jz      .setdur
        sub     r14, rax
        jns     .setdur
        xor     r14d, r14d
.setdur:
        mov     [r12 + DMX_PKT_DUR], r14
        mov     ecx, [rbx + MKV_LACE_I]
        mov     edx, [rbx + MKV_LACE_SIZES + rcx*4]
        add     [rbx + MKV_LACE_POS], rdx
        inc     dword [rbx + MKV_LACE_I]
        xor     eax, eax
.out:
        pop     r15
        pop     r14
        pop     r13
        ret
.format:
        mov     eax, DMX_E_FORMAT
        jmp     .out

; mkv_check_end(rbx=st, rsi=end offset of an element that is skipped)
;   -> CF=1, eax = DMX_E_TRUNC past the file, DMX_E_FORMAT past the Segment
mkv_check_end:
        cmp     rsi, [rbx + DMX_FILE_SIZE]
        ja      .trunc
        cmp     rsi, [rbx + MKV_SEG_END]
        ja      .format
        clc
        ret
.trunc:
        mov     eax, DMX_E_TRUNC
        stc
        ret
.format:
        mov     eax, DMX_E_FORMAT
        stc
        ret

; mkv_cluster_child(eax=ID) -> ZF=1 when the ID may appear in a Cluster.
mkv_cluster_child:
        cmp     eax, ID_TIMESTAMP
        je      .out
        cmp     eax, ID_SIMPLE_BLOCK
        je      .out
        cmp     eax, ID_BLOCK_GROUP
        je      .out
        cmp     eax, ID_POSITION
        je      .out
        cmp     eax, ID_PREV_SIZE
        je      .out
        cmp     eax, ID_ENCRYPTED_BLOCK
        je      .out
        cmp     eax, ID_SILENT_TRACKS
        je      .out
        cmp     eax, ID_VOID
        je      .out
        cmp     eax, ID_CRC32
.out:
        ret

; mkv_next(rdi=st, rsi=pkt) -> eax
mkv_next:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        mov     rbx, rdi
        mov     r12, rsi
        mov     eax, [rbx + MKV_FLAGS]
        and     eax, MKV_F_HEADERS or MKV_F_SEEKING
        cmp     eax, MKV_F_HEADERS
        jne     .args
.loop:
        mov     eax, [rbx + MKV_LACE_I]
        cmp     eax, [rbx + MKV_LACE_N]
        jb      .emit
        test    dword [rbx + MKV_FLAGS], MKV_F_END
        jnz     .end
        mov     rsi, [rbx + MKV_CURSOR]
        test    dword [rbx + MKV_FLAGS], MKV_F_CLUSTER
        jz      .top
        mov     rax, [rbx + MKV_CLUSTER_END]
        cmp     rax, -1
        jne     .bounded
        mov     rax, [rbx + MKV_SEG_END]
.bounded:
        cmp     rsi, rax
        jb      .child
        and     dword [rbx + MKV_FLAGS], not MKV_F_CLUSTER
        jmp     .loop
.child:
        call    mkv_hdr
        jc      .ret
        cmp     qword [rbx + MKV_CLUSTER_END], -1
        jne     .inside
        call    mkv_cluster_child
        je      .inside
        and     dword [rbx + MKV_FLAGS], not MKV_F_CLUSTER
        jmp     .loop
.inside:
        cmp     rdx, -1
        je      .format
        mov     r8d, eax                        ; ID
        lea     r13, [rsi + rcx]                ; data offset
        mov     r14, rdx                        ; size
        lea     r15, [r13 + r14]                ; element end
        cmp     qword [rbx + MKV_CLUSTER_END], -1
        je      .dispatch
        cmp     r15, [rbx + MKV_CLUSTER_END]
        ja      .format
.dispatch:
        cmp     r8d, ID_TIMESTAMP
        je      .timestamp
        cmp     r8d, ID_SIMPLE_BLOCK
        je      .simple
        cmp     r8d, ID_BLOCK_GROUP
        je      .group
        mov     rsi, r15
        call    mkv_check_end
        jc      .ret
        mov     [rbx + MKV_CURSOR], r15
        jmp     .loop
.timestamp:
        mov     rsi, r13
        mov     rdx, r14
        call    dmx_span
        jc      .ret
        mov     rsi, rax
        call    ebml_uint
        jc      .ret
        bt      rax, 63
        jc      .format
        mov     [rbx + MKV_CLUSTER_TS], rax
        mov     [rbx + MKV_CURSOR], r15
        jmp     .loop
.simple:
        mov     rsi, r13
        mov     rdx, r14
        call    dmx_span
        jc      .ret
        mov     [rbx + MKV_CURSOR], r15
        mov     qword [rbx + MKV_BLK_DUR], 0
        mov     qword [rbx + MKV_BLK_DISCARD], 0
        mov     rsi, rax
        mov     rdx, r14
        mov     rcx, r13
        mov     r8d, BLOCK_SIMPLE
        call    mkv_block
        jc      .ret
        jmp     .loop
.group:
        mov     rsi, r13
        mov     rdx, r14
        call    dmx_span
        jc      .ret
        mov     [rbx + MKV_CURSOR], r15
        mov     r15, rax                        ; group bytes
        lea     rdi, [rax + r14]
        mov     rsi, rax
        xor     r10d, r10d                      ; Block data
        xor     r11d, r11d                      ; Block bytes
        xor     r14d, r14d                      ; ReferenceBlock seen
        mov     qword [rbx + MKV_BLK_DUR], 0
        mov     qword [rbx + MKV_BLK_DISCARD], 0
.gnext:
        cmp     rsi, rdi
        jae     .gdone
        call    ebml_child
        jc      .ret
        cmp     eax, ID_BLOCK
        je      .gblock
        cmp     eax, ID_BLOCK_DURATION
        je      .gdur
        cmp     eax, ID_REFERENCE_BLOCK
        je      .gref
        cmp     eax, ID_DISCARD_PADDING
        je      .gpad
.gskip:
        add     rsi, rdx
        jmp     .gnext
.gblock:
        test    r10, r10
        jnz     .format
        mov     r10, rsi
        mov     r11, rdx
        jmp     .gskip
.gdur:
        call    ebml_uint
        jc      .ret
        bt      rax, 63
        jc      .format
        imul    rax, [rbx + MKV_SCALE]
        jo      .format
        mov     [rbx + MKV_BLK_DUR], rax
        jmp     .gskip
.gref:
        mov     r14d, 1
        jmp     .gskip
.gpad:
        call    ebml_sint
        jc      .ret
        mov     [rbx + MKV_BLK_DISCARD], rax
        jmp     .gskip
.gdone:
        test    r10, r10
        jz      .format
        mov     rcx, r10
        sub     rcx, r15
        add     rcx, r13                        ; file offset of Block data
        mov     rsi, r10
        mov     rdx, r11
        xor     r8d, r8d
        test    r14d, r14d
        jnz     .gcall
        mov     r8d, BLOCK_GROUP_KEY
.gcall:
        call    mkv_block
        jc      .ret
        jmp     .loop
.emit:
        call    mkv_emit
        jmp     .ret
.top:
        cmp     rsi, [rbx + MKV_SEG_END]
        jae     .stream_end
        call    mkv_hdr
        jc      .ret
        cmp     eax, ID_CLUSTER
        je      .enter
        cmp     eax, ID_EBML
        je      .stream_end                     ; a following Segment
        cmp     rdx, -1
        je      .format
        add     rsi, rcx
        add     rsi, rdx
        call    mkv_check_end
        jc      .ret
        mov     [rbx + MKV_CURSOR], rsi
        jmp     .loop
.enter:
        add     rsi, rcx
        mov     [rbx + MKV_CURSOR], rsi
        cmp     rdx, -1
        je      .unknown
        add     rdx, rsi
.unknown:
        mov     [rbx + MKV_CLUSTER_END], rdx
        mov     qword [rbx + MKV_CLUSTER_TS], 0
        or      dword [rbx + MKV_FLAGS], MKV_F_CLUSTER
        jmp     .loop
.stream_end:
        or      dword [rbx + MKV_FLAGS], MKV_F_END
.end:
        mov     eax, DMX_END
.ret:
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
.format:
        mov     eax, DMX_E_FORMAT
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
        jmp     .ret

; ----------------------------------------------------------------- cues ---

; mkv_parse_cuepoint(rsi=p, rdi=end) -> CF=0 rax = CueTime (ticks), rdx =
;   CueClusterPosition of the first CueTrackPositions naming MKV_SEEK_TRACK
;   or -1; CF=1 eax = DMX_E_FORMAT.
mkv_parse_cuepoint:
        push    r12
        push    r13
        push    r14
        push    r15
        mov     r12, -1                         ; CueTime
        mov     r13, -1                         ; matching position
.next:
        cmp     rsi, rdi
        jae     .done
        call    ebml_child
        jc      .out
        cmp     eax, ID_CUE_TIME
        je      .time
        cmp     eax, ID_CUE_TRACK_POSITIONS
        je      .positions
.skip:
        add     rsi, rdx
        jmp     .next
.time:
        call    ebml_uint
        jc      .out
        bt      rax, 63
        jc      .format
        mov     r12, rax
        jmp     .skip
.positions:
        push    rdi
        push    rsi
        push    rdx
        lea     rdi, [rsi + rdx]
        xor     r14d, r14d                      ; CueTrack
        mov     r15, -1                         ; CueClusterPosition
.pnext:
        cmp     rsi, rdi
        jae     .pdone
        call    ebml_child
        jc      .perr
        cmp     eax, ID_CUE_TRACK
        je      .ptrack
        cmp     eax, ID_CUE_CLUSTER_POSITION
        je      .ppos
.pskip:
        add     rsi, rdx
        jmp     .pnext
.ptrack:
        call    ebml_uint
        jc      .perr
        mov     r14, rax
        jmp     .pskip
.ppos:
        call    ebml_uint
        jc      .perr
        mov     r15, rax
        jmp     .pskip
.pdone:
        pop     rdx
        pop     rsi
        pop     rdi
        cmp     r13, -1
        jne     .skip
        mov     eax, [rbx + MKV_SEEK_TRACK]
        cmp     r14, rax
        jne     .skip
        mov     r13, r15
        jmp     .skip
.perr:
        add     rsp, 24
        stc
        jmp     .out
.done:
        cmp     r12, -1
        je      .format
        mov     rax, r12
        mov     rdx, r13
        clc
.out:
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        ret
.format:
        mov     eax, DMX_E_FORMAT
        stc
        jmp     .out

; mkv_seek(rdi=st, rsi=target_ns, edx=TrackNumber or 0) -> eax
mkv_seek:
        push    rbx
        push    r12
        push    r13
        push    r14
        mov     rbx, rdi
        test    dword [rbx + MKV_FLAGS], MKV_F_HEADERS
        jz      .args
        test    dword [rbx + MKV_FLAGS], MKV_F_SEEKING
        jnz     .scan
        cmp     qword [rbx + MKV_CUES], 0
        je      .unsup
        test    edx, edx
        jnz     .track
        mov     edx, [rbx + MKV_TRACKS + MKV_TRK_NUMBER]
        xor     ecx, ecx
.vfind:
        cmp     ecx, [rbx + MKV_NTRACKS]
        jae     .track
        mov     eax, ecx
        imul    eax, MKV_TRK_SIZE
        cmp     dword [rbx + MKV_TRACKS + rax + MKV_TRK_TYPE], 1
        je      .vfound
        inc     ecx
        jmp     .vfind
.vfound:
        mov     edx, [rbx + MKV_TRACKS + rax + MKV_TRK_NUMBER]
.track:
        mov     r12d, edx
        mov     rax, rsi                        ; floor(target / scale)
        cqo
        idiv    qword [rbx + MKV_SCALE]
        test    rdx, rdx
        jns     .ticks
        dec     rax
.ticks:
        mov     r13, rax
        mov     rsi, [rbx + MKV_CUES]
        call    mkv_hdr
        jc      .ret
        cmp     eax, ID_CUES
        jne     .format
        cmp     rdx, -1
        je      .format
        add     rsi, rcx
        mov     [rbx + MKV_SEEK_POS], rsi
        add     rsi, rdx
        mov     [rbx + MKV_SEEK_END], rsi
        mov     [rbx + MKV_SEEK_TARGET], r13
        mov     [rbx + MKV_SEEK_TRACK], r12d
        mov     rax, [rbx + MKV_FIRST_CLUSTER]
        mov     [rbx + MKV_SEEK_BEST], rax
        mov     qword [rbx + MKV_SEEK_TIME], 0
        or      dword [rbx + MKV_FLAGS], MKV_F_SEEKING
.scan:
        mov     rsi, [rbx + MKV_SEEK_POS]
        cmp     rsi, [rbx + MKV_SEEK_END]
        jae     .done
        call    mkv_hdr
        jc      .stop
        cmp     rdx, -1
        je      .stop_format
        lea     r13, [rsi + rcx]
        mov     r14, rdx
        cmp     eax, ID_CUE_POINT
        jne     .advance
        mov     rsi, r13
        mov     rdx, r14
        call    dmx_span
        jc      .stop
        mov     rsi, rax
        lea     rdi, [rax + r14]
        call    mkv_parse_cuepoint
        jc      .stop
        cmp     rax, [rbx + MKV_SEEK_TARGET]
        jg      .done
        cmp     rdx, -1
        je      .advance
        add     rdx, [rbx + MKV_SEG_DATA]
        jc      .stop_format
        mov     [rbx + MKV_SEEK_BEST], rdx
        imul    rax, [rbx + MKV_SCALE]
        jo      .stop_format
        mov     [rbx + MKV_SEEK_TIME], rax
.advance:
        lea     rax, [r13 + r14]
        mov     [rbx + MKV_SEEK_POS], rax
        jmp     .scan
.done:
        mov     rax, [rbx + MKV_SEEK_BEST]
        mov     [rbx + MKV_CURSOR], rax
        and     dword [rbx + MKV_FLAGS], not (MKV_F_CLUSTER or MKV_F_END or MKV_F_SEEKING)
        mov     dword [rbx + MKV_LACE_N], 0
        mov     dword [rbx + MKV_LACE_I], 0
        xor     eax, eax
.ret:
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
.stop_format:
        mov     eax, DMX_E_FORMAT
.stop:
        cmp     eax, DMX_NEED
        je      .ret
        and     dword [rbx + MKV_FLAGS], not MKV_F_SEEKING
        jmp     .ret
.format:
        mov     eax, DMX_E_FORMAT
        jmp     .ret
.unsup:
        mov     eax, DMX_E_UNSUP
        jmp     .ret
.args:
        mov     eax, DMX_E_ARGS
        jmp     .ret

section '.rodata' align 8
mkv_state_bytes:
        dd      MKV_SIZE                ; state bytes, for C callers
        dd      0
str_matroska    db 'matroska'
str_webm        db 'webm'
str_v_av1       db 'V_AV1'
str_a_opus      db 'A_OPUS'
str_a_flac      db 'A_FLAC'
