; matroska.inc - streaming Matroska/WebM demuxer (lib/media/matroska.asm).
;
; Shared window/packet contract: lib/media/demux.inc.
;
;   mkv_open(rdi=MKV*, rsi=file_size, rdx=window capacity >= 64,
;            rcx=CodecPrivate buffer, r8=its bytes) -> eax DMX_OK | E_ARGS
;       mkv_headers copies every track's CodecPrivate (av1C, OpusHead,
;       "fLaC"+metadata) into the caller's buffer; a buffer that is too small
;       is DMX_E_CAP.  rcx may be 0 when r8 is 0.
;   mkv_headers(rdi=MKV*) -> eax DMX_OK | DMX_NEED | DMX_E_*
;       Validates the EBML header (EBMLReadVersion 1, IDs <= 4 bytes, sizes
;       <= 8 bytes, DocType "matroska" or "webm", DocTypeReadVersion <= 4),
;       enters the first Segment and reads SeekHead (Cues position), Info
;       (TimestampScale, Duration) and Tracks up to the first Cluster.  A
;       Segment without Tracks before its first Cluster is DMX_E_FORMAT;
;       more than MKV_MAX_TRACKS tracks is DMX_E_CAP.
;   mkv_next(rdi=MKV*, rsi=DMX_PKT*) -> eax DMX_OK | NEED | END | DMX_E_*
;       One frame per call from SimpleBlock and BlockGroup/Block elements,
;       laces (Xiph, EBML, fixed) split into frames.  TRACK = TrackNumber.
;       TS = block timestamp (Cluster Timestamp + relative timestamp) in
;       TimestampScale ticks; PTS = TS * TimestampScale - CodecDelay (RFC
;       9559 5.1.4.1.20: the delay is subtracted from every frame timestamp)
;       for the first frame of a block, and for frame i > 0
;       PTS(0) + i * DefaultDuration (or
;       i * BlockDuration / frames when there is no DefaultDuration, else
;       DMX_PTS_NONE).  DUR = DefaultDuration, else BlockDuration / frames,
;       else 0; DiscardPadding is subtracted from the last frame.  KEY =
;       SimpleBlock keyframe flag, or BlockGroup without ReferenceBlock;
;       DISCARDABLE = SimpleBlock discardable flag.  Clusters and the
;       Segment may have unknown sizes (RFC 9559 6.2: an unknown-size
;       Cluster ends at the first element that is not one of its children).
;       A block for an undeclared track is DMX_E_FORMAT after it has been
;       skipped (the next call continues).  A second Segment ends the stream.
;   mkv_seek(rdi=MKV*, rsi=target_ns, edx=TrackNumber or 0) -> eax
;       DMX_OK | DMX_NEED | DMX_E_*.  Walks the Cues CuePoints in order and
;       positions at the Cluster of the last CuePoint with CueTime <=
;       target that has a CueTrackPositions for the track (0 selects the
;       first video track, else the first track); before the first such
;       CuePoint, at the first Cluster.  MKV_SEEK_TIME receives the chosen
;       CueTime in ns (0 for the first Cluster).  Packets are then delivered
;       from the start of that Cluster.  No Cues is DMX_E_UNSUP.  Repeat with
;       the same arguments while it returns DMX_NEED.  O(CuePoints <= target).
;
; State (caller owned, MKV_SIZE bytes, 8-byte aligned).
; The exported u32 mkv_state_bytes holds MKV_SIZE for C callers.
MKV_FLAGS       = DMX_HDR_SIZE + 0      ; u32 MKV_F_*
MKV_NTRACKS     = DMX_HDR_SIZE + 4      ; u32 entries in MKV_TRACKS
MKV_CURSOR      = DMX_HDR_SIZE + 8      ; u64 next element offset
MKV_SEG_DATA    = DMX_HDR_SIZE + 16     ; u64 Segment data start (positions base)
MKV_SEG_END     = DMX_HDR_SIZE + 24     ; u64 Segment end (file size if unknown)
MKV_SCALE       = DMX_HDR_SIZE + 32     ; u64 TimestampScale, ns per tick
MKV_DURATION    = DMX_HDR_SIZE + 40     ; i64 Duration in ns, DMX_PTS_NONE unknown
MKV_CUES        = DMX_HDR_SIZE + 48     ; u64 Cues element offset, 0 none
MKV_FIRST_CLUSTER = DMX_HDR_SIZE + 56   ; u64 first Cluster offset
MKV_CLUSTER_END = DMX_HDR_SIZE + 64     ; u64 Cluster end, -1 unknown size
MKV_CLUSTER_TS  = DMX_HDR_SIZE + 72     ; i64 Cluster Timestamp, ticks
MKV_PRIV_BUF    = DMX_HDR_SIZE + 80     ; u64 caller CodecPrivate buffer
MKV_PRIV_CAP    = DMX_HDR_SIZE + 88     ; u64 its bytes
MKV_PRIV_LEN    = DMX_HDR_SIZE + 96     ; u64 bytes used
MKV_LACE_N      = DMX_HDR_SIZE + 104    ; u32 frames in the current block
MKV_LACE_I      = DMX_HDR_SIZE + 108    ; u32 next frame to deliver
MKV_LACE_POS    = DMX_HDR_SIZE + 112    ; u64 file offset of that frame
MKV_BLK_TS      = DMX_HDR_SIZE + 120    ; i64 block timestamp, ticks
MKV_BLK_PTS     = DMX_HDR_SIZE + 128    ; i64 first frame PTS, ns
MKV_BLK_DUR     = DMX_HDR_SIZE + 136    ; i64 BlockDuration in ns, 0 none
MKV_BLK_DISCARD = DMX_HDR_SIZE + 144    ; i64 DiscardPadding in ns, 0 none
MKV_BLK_TRACK   = DMX_HDR_SIZE + 152    ; u32 track table index
MKV_BLK_FLAGS   = DMX_HDR_SIZE + 156    ; u32 DMX_PKT_F_* of the block
MKV_SEEK_POS    = DMX_HDR_SIZE + 160    ; u64 CuePoint scan position
MKV_SEEK_END    = DMX_HDR_SIZE + 168    ; u64 Cues data end
MKV_SEEK_BEST   = DMX_HDR_SIZE + 176    ; u64 chosen Cluster offset
MKV_SEEK_TIME   = DMX_HDR_SIZE + 184    ; i64 chosen CueTime in ns
MKV_SEEK_TARGET = DMX_HDR_SIZE + 192    ; i64 target in ticks
MKV_SEEK_TRACK  = DMX_HDR_SIZE + 200    ; u32 TrackNumber the cues must name
MKV_LACE_SIZES  = DMX_HDR_SIZE + 208    ; u32[256] frame sizes of the block
MKV_TRACKS      = DMX_HDR_SIZE + 1232   ; MKV_MAX_TRACKS * MKV_TRK_SIZE
MKV_MAX_TRACKS  = 16
MKV_SIZE        = MKV_TRACKS + MKV_MAX_TRACKS * 80

MKV_F_EBML      = 0x01                  ; EBML header validated
MKV_F_SEGMENT   = 0x02                  ; inside the Segment
MKV_F_TRACKS    = 0x04                  ; Tracks parsed
MKV_F_HEADERS   = 0x08                  ; positioned at the first Cluster
MKV_F_CLUSTER   = 0x10                  ; cursor inside a Cluster
MKV_F_SEEKING   = 0x20                  ; mkv_seek in progress
MKV_F_END       = 0x40                  ; stream ended

; Track record (MKV_TRK_SIZE bytes) at MKV_TRACKS + i * MKV_TRK_SIZE.
MKV_TRK_NUMBER  = 0                     ; u32 TrackNumber
MKV_TRK_TYPE    = 4                     ; u32 TrackType (1 video, 2 audio)
MKV_TRK_CODEC   = 8                     ; u32 MKV_CODEC_*
MKV_TRK_FLAGS   = 12                    ; u32 MKV_TRK_F_*
MKV_TRK_DEFDUR  = 16                    ; u64 DefaultDuration ns, 0 none
MKV_TRK_DELAY   = 24                    ; u64 CodecDelay ns
MKV_TRK_PREROLL = 32                    ; u64 SeekPreRoll ns
MKV_TRK_PRIV    = 40                    ; u64 CodecPrivate copy, 0 none
MKV_TRK_PRIV_LEN = 48                   ; u32 its bytes
MKV_TRK_WIDTH   = 52                    ; u32 PixelWidth
MKV_TRK_HEIGHT  = 56                    ; u32 PixelHeight
MKV_TRK_CHANNELS = 60                   ; u32 Channels (default 1)
MKV_TRK_RATE    = 64                    ; f64 SamplingFrequency (default 8000)
MKV_TRK_BITDEPTH = 72                   ; u32 BitDepth, 0 absent
MKV_TRK_SIZE    = 80

MKV_TRK_F_ENCODED = 1                   ; ContentEncodings present: payloads
                                        ; are delivered as stored and the
                                        ; codec is MKV_CODEC_OTHER

MKV_CODEC_OTHER = 0
MKV_CODEC_AV1   = 1                     ; "V_AV1"
MKV_CODEC_OPUS  = 2                     ; "A_OPUS"
MKV_CODEC_FLAC  = 3                     ; "A_FLAC"
