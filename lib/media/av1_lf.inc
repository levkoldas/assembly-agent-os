; av1_lf.inc - AV1 sample filtering kernel ABI (spec section 7.14.6).
;
; Pure caller-owned kernel.  It applies the mask decision and the narrow or
; wide filter to one edge of one plane.  Edge traversal, filter-size
; selection (7.14.3) and adaptive strength (7.14.4/7.14.5) are also owned
; here as pure helpers; MI side information and edge traversal belong to the
; calling decoder.
;
; Samples are little-endian u16 at every bit depth; an 8-bit plane stores
; 0..255 in u16 slots.  The plane pointer passed in LF_PLANE_BASE addresses
; sample (0,0) of the visible plane.  The kernel reads only the samples its
; filter can reach: q0-2..q0+1 for filter size 4, q0-3..q0+2 (chroma) or
; q0-4..q0+3 (luma) for size 8 and q0-7..q0+6 for size 16.  Edges chosen by
; the filter size process (7.14.3) therefore never read outside the two
; transform blocks; callers filtering other positions must provide those
; samples (AV1_LF_HALO bounds the reach).
;
;   av1_lf_filter_edge(record) -> eax 0 applied/skipped, 1 invalid argument
;       rdi = &av1_lf_edge
;
; The edge record describes the q0 sample location: (x, y) is the sample on
; the far side of the boundary and (dx, dy) is the unit vector pointing from
; the p side to the q side.  Exactly one of dx/dy is 1.  The record is
; caller-owned and is not retained.
;
; av1_lf_edge layout (56 bytes):
LF_PLANE_BASE  = 0    ; u64 visible-plane base pointer
LF_STRIDE      = 8    ; u32 stride in samples
LF_X           = 12   ; u32 x of q0 in plane samples
LF_Y           = 16   ; u32 y of q0 in plane samples
LF_DX          = 20   ; i32 0 or 1
LF_DY          = 24   ; i32 0 or 1
LF_PLANE       = 28   ; u32 0 luma, 1 U, 2 V
LF_BITDEPTH    = 32   ; u32 8 or 10
LF_FILTER_SIZE = 36   ; u32 4, 8 or 16
LF_LIMIT       = 40   ; i32 filter limit
LF_BLIMIT      = 44   ; i32 blimit
LF_THRESH      = 48   ; i32 high-edge-variance threshold
LF_SIZE        = 56

AV1_LF_HALO    = 8

; --- Edge runs (av1_lf_run4 / av1_lf_run4_avx2, see av1_lf.asm) ---
;
; av1_lf_run4(record) -> eax 0 applied/skipped, 1 invalid argument
;   rdi = &av1_lf_run
; Up to four consecutive MI-sized edge segments of one pass (16 lines),
; each with its own filter size and strength.  Segments k >= LFR_COUNT must
; have LFR_FSIZE[k] = 0.
LFR_BASE       = 0    ; u64 &q0 of line 0
LFR_STRIDE     = 8    ; u32 stride in samples
LFR_VERT       = 12   ; u32 1 vertical edges (segment k at rows 4k..4k+3),
                      ;     0 horizontal (segment k at columns 4k..4k+3)
LFR_PLANE      = 16   ; u32 0 luma, 1 U, 2 V
LFR_BITDEPTH   = 20   ; u32 8 or 10
LFR_COUNT      = 24   ; u32 1..4 segments
LFR_FSIZE      = 28   ; u8[4] 0 (not filtered), 4, 8 or 16
LFR_LIMIT      = 32   ; u8[4] limit (7.14.4)
LFR_BLIMIT     = 36   ; u8[4] blimit
LFR_THRESH     = 40   ; u8[4] thresh
LFR_SIZE       = 48
AV1_LF_MAX_LEVEL = 63


; --- Filter size and adaptive strength (sections 7.14.3-7.14.5) ---
;
; av1_lf_filter_size(edi=txSz, esi=prevTxSz, edx=pass, ecx=plane) -> eax
;   Returns 4, 8 or 16, or 0 for an invalid argument.
;
; av1_lf_strength(record) -> eax 0 success, 1 invalid argument
;   Computes the adaptive level and the derived limit/blimit/thresh for one
;   edge.  All delta and segmentation tables are caller-owned.
;
; av1_lf_strength record (144 bytes):
LFS_SEGMENT    = 0    ; u32 0..7
LFS_REF        = 4    ; u32 0 intra, 1..7 inter
LFS_MODE       = 8    ; u32 AV1 YMode 0..25
LFS_DELTA_LF   = 12   ; i32
LFS_PLANE      = 16   ; u32 0..2
LFS_PASS       = 20   ; u32 0 vertical, 1 horizontal
LFS_LEVEL0     = 24   ; i32 loop_filter_level[0..3]
LFS_LEVEL1     = 28
LFS_LEVEL2     = 32
LFS_LEVEL3     = 36
LFS_SHARP      = 40   ; u32 0..7
LFS_DELTA_EN   = 44   ; u32
LFS_REF_DELTA0 = 48   ; i32 ref deltas [0..7] at 48..79
LFS_MODE_DELTA0 = 80  ; i32 mode deltas [0..1]
LFS_MODE_DELTA1 = 84
LFS_SEG_EN     = 88   ; u32
LFS_FEAT_EN    = 96   ; u64 -> u32 feat_en[8][8], index segment*8+feature
LFS_FEAT_VAL   = 104  ; u64 -> i32 feat_val[8][8]
LFS_OUT_LVL    = 112  ; u64 -> u32
LFS_OUT_LIMIT  = 120  ; u64 -> u32
LFS_OUT_BLIMIT = 128  ; u64 -> u32
LFS_OUT_THRESH = 136  ; u64 -> u32
LFS_VAL_LVL    = 144  ; u32 filled by av1_lf_strength
LFS_VAL_LIMIT  = 148
LFS_VAL_BLIMIT = 152
LFS_VAL_THRESH = 156
LFS_SIZE       = 160

LF_SEG_ALT_LF_Y_V = 1
LF_NEARESTMV      = 14
LF_GLOBALMV       = 16
LF_GLOBAL_GLOBALMV = 24

LF_TX_SIZES_ALL = 19
; Tx_Width[TX_SIZES_ALL] and Tx_Height[TX_SIZES_ALL].
LF_TX_WIDTH:
    db 4, 8, 16, 32, 64, 4, 8, 8, 16, 16, 32, 32, 64, 4, 16, 8, 32, 16, 64
LF_TX_HEIGHT:
    db 4, 8, 16, 32, 64, 8, 4, 16, 8, 32, 16, 64, 32, 16, 4, 32, 8, 64, 16


; --- Edge traversal (sections 7.14.1-7.14.2) ---
; Applies one pass over one plane.  The caller supplies the per-MI side arrays;
; widths and transform sizes are powers of two.
;
; av1_lf_plane(record) -> eax 0 success, 1 invalid argument
LFP_BASE       = 0    ; u64 plane base
LFP_STRIDE     = 8    ; u32 stride in samples
LFP_BITDEPTH   = 12   ; u32 8 or 10
LFP_SUBX       = 16   ; u32 current-plane subsampling (0 for luma)
LFP_SUBY       = 20
LFP_MICOLS     = 24   ; u32 luma MI columns
LFP_MIROWS     = 28
LFP_FRAME_W    = 32   ; u32 luma coded width
LFP_FRAME_H    = 36
LFP_PASS       = 40   ; u32 0 vertical, 1 horizontal
LFP_PLANE      = 44   ; u32 0..2
LFP_LEVELS     = 48   ; i32[4]
LFP_SHARP      = 64   ; u32
LFP_DELTA_EN   = 68   ; u32
LFP_REF_DELTAS = 72   ; u64 -> i32[8]
LFP_MODE_DELTAS = 80  ; u64 -> i32[2]
LFP_SEG_EN     = 88   ; u32
LFP_FEAT_EN    = 96   ; u64 -> u32[8][8]
LFP_FEAT_VAL   = 104  ; u64 -> i32[8][8]
LFP_BLK_W      = 112  ; u64 -> u16 per plane-adjusted MI cell
LFP_BLK_H      = 120  ; u64
LFP_PW         = 128  ; u32 plane grid width  (MiCols >> subX)
LFP_PH         = 132  ; u32 plane grid height (MiRows >> subY)
LFP_SKIPS      = 136  ; u64 -> u8 per luma 4x4
LFP_REFS       = 144  ; u64 -> u8 RefFrames[r][c][0]
LFP_MODES      = 152  ; u64 -> u8 YModes[r][c]
LFP_SEGS       = 160  ; u64 -> u8 SegmentIds[r][c]
LFP_DLF        = 168  ; u64 -> i8 DeltaLFs[r][c][4]
LFP_TXSZ       = 176  ; u64 -> u8 per plane-adjusted MI cell
LFP_TXSTRIDE   = 184  ; u32
LFP_DLF_MULTI  = 188  ; u32
LFP_ERR        = 192  ; u32 diagnostic code on failure
LFP_SIZE       = 196
