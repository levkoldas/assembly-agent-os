; av1_tables.asm - AV1 block/transform conversion tables (spec section 9.3).
;
; Single emitting owner of the read-only conversion tables shared by the AV1
; decoder and encoder modules.  Values are transcribed from the AV1 Bitstream
; & Decoding Process Specification v1.0.0 with errata, section 9.3
; "Conversion tables" (the Split_Tx_Size entry after TX_32X32 is TX_32X32 as
; in libaom's sub_tx_size_map; the published table omits a comma there).
; Enumerations follow lib/media/av1_dec.inc (BLOCK_* 0..21, TX_* 0..18).
; Every table is u8 unless stated; no writable state.

format ELF64

public av1_mi_width_log2
public av1_mi_height_log2
public av1_num_4x4_w
public av1_num_4x4_h
public av1_size_group
public av1_max_tx_size_rect
public av1_partition_subsize
public av1_split_tx_size
public av1_mode_to_txfm
public av1_palette_color_context
public av1_palette_color_hash_mult
public av1_tx_size_sqr
public av1_tx_size_sqr_up
public av1_tx_width
public av1_tx_height
public av1_tx_width_log2
public av1_tx_height_log2
public av1_wedge_bits
public av1_adjusted_tx_size
public av1_subsampled_size

section '.rodata' align 16

; Mi_Width_Log2[BLOCK_SIZES]
av1_mi_width_log2:
    db 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4, 4, 5, 5, 0, 2, 1, 3, 2, 4
; Mi_Height_Log2[BLOCK_SIZES]
av1_mi_height_log2:
    db 0, 1, 0, 1, 2, 1, 2, 3, 2, 3, 4, 3, 4, 5, 4, 5, 2, 0, 3, 1, 4, 2
; Num_4x4_Blocks_Wide[BLOCK_SIZES]
av1_num_4x4_w:
    db 1, 1, 2, 2, 2, 4, 4, 4, 8, 8, 8, 16, 16, 16, 32, 32, 1, 4, 2, 8, 4, 16
; Num_4x4_Blocks_High[BLOCK_SIZES]
av1_num_4x4_h:
    db 1, 2, 1, 2, 4, 2, 4, 8, 4, 8, 16, 8, 16, 32, 16, 32, 4, 1, 8, 2, 16, 4
; Size_Group[BLOCK_SIZES]
av1_size_group:
    db 0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 3, 3, 3, 3, 0, 0, 1, 1, 2, 2
; Max_Tx_Size_Rect[BLOCK_SIZES]
av1_max_tx_size_rect:
    db 0, 5, 6, 1, 7, 8, 2, 9, 10, 3, 11, 12, 4, 4, 4, 4, 13, 14, 15, 16, 17, 18
; Partition_Subsize[10][BLOCK_SIZES]; 22 = BLOCK_INVALID
av1_partition_subsize:
    db  0, 22, 22,  3, 22, 22,  6, 22, 22,  9, 22, 22, 12, 22, 22, 15, 22, 22, 22, 22, 22, 22
    db 22, 22, 22,  2, 22, 22,  5, 22, 22,  8, 22, 22, 11, 22, 22, 14, 22, 22, 22, 22, 22, 22
    db 22, 22, 22,  1, 22, 22,  4, 22, 22,  7, 22, 22, 10, 22, 22, 13, 22, 22, 22, 22, 22, 22
    db 22, 22, 22,  0, 22, 22,  3, 22, 22,  6, 22, 22,  9, 22, 22, 12, 22, 22, 22, 22, 22, 22
    db 22, 22, 22,  2, 22, 22,  5, 22, 22,  8, 22, 22, 11, 22, 22, 14, 22, 22, 22, 22, 22, 22
    db 22, 22, 22,  2, 22, 22,  5, 22, 22,  8, 22, 22, 11, 22, 22, 14, 22, 22, 22, 22, 22, 22
    db 22, 22, 22,  1, 22, 22,  4, 22, 22,  7, 22, 22, 10, 22, 22, 13, 22, 22, 22, 22, 22, 22
    db 22, 22, 22,  1, 22, 22,  4, 22, 22,  7, 22, 22, 10, 22, 22, 13, 22, 22, 22, 22, 22, 22
    db 22, 22, 22, 22, 22, 22, 17, 22, 22, 19, 22, 22, 21, 22, 22, 22, 22, 22, 22, 22, 22, 22
    db 22, 22, 22, 22, 22, 22, 16, 22, 22, 18, 22, 22, 20, 22, 22, 22, 22, 22, 22, 22, 22, 22
; Split_Tx_Size[TX_SIZES_ALL]
av1_split_tx_size:
    db 0, 0, 1, 2, 3, 0, 0, 1, 1, 2, 2, 3, 3, 5, 6, 7, 8, 9, 10
; Mode_To_Txfm[UV_INTRA_MODES_CFL_ALLOWED]
av1_mode_to_txfm:
    db 0, 1, 2, 0, 3, 1, 2, 2, 1, 3, 1, 2, 3, 0
; Palette_Color_Context[PALETTE_MAX_COLOR_CONTEXT_HASH + 1] (signed)
av1_palette_color_context:
    db -1, -1, 0, -1, -1, 4, 3, 2, 1
; Palette_Color_Hash_Multipliers[PALETTE_NUM_NEIGHBORS]
av1_palette_color_hash_mult:
    db 1, 2, 2
; Tx_Size_Sqr[TX_SIZES_ALL]
av1_tx_size_sqr:
    db 0, 1, 2, 3, 4, 0, 0, 1, 1, 2, 2, 3, 3, 0, 0, 1, 1, 2, 2
; Tx_Size_Sqr_Up[TX_SIZES_ALL]
av1_tx_size_sqr_up:
    db 0, 1, 2, 3, 4, 1, 1, 2, 2, 3, 3, 4, 4, 2, 2, 3, 3, 4, 4
; Tx_Width[TX_SIZES_ALL]
av1_tx_width:
    db 4, 8, 16, 32, 64, 4, 8, 8, 16, 16, 32, 32, 64, 4, 16, 8, 32, 16, 64
; Tx_Height[TX_SIZES_ALL]
av1_tx_height:
    db 4, 8, 16, 32, 64, 8, 4, 16, 8, 32, 16, 64, 32, 16, 4, 32, 8, 64, 16
; Tx_Width_Log2[TX_SIZES_ALL]
av1_tx_width_log2:
    db 2, 3, 4, 5, 6, 2, 3, 3, 4, 4, 5, 5, 6, 2, 4, 3, 5, 4, 6
; Tx_Height_Log2[TX_SIZES_ALL]
av1_tx_height_log2:
    db 2, 3, 4, 5, 6, 3, 2, 4, 3, 5, 4, 6, 5, 4, 2, 5, 3, 6, 4
; Wedge_Bits[BLOCK_SIZES]
av1_wedge_bits:
    db 0, 0, 0, 4, 4, 4, 4, 4, 4, 4, 0, 0, 0, 0, 0, 0, 0, 0, 4, 4, 0, 0
; Adjusted_Tx_Size[TX_SIZES_ALL]
av1_adjusted_tx_size:
    db 0, 1, 2, 3, 3, 5, 6, 7, 8, 9, 10, 3, 3, 13, 14, 15, 16, 9, 10
; Subsampled_Size[BLOCK_SIZES][2][2] (spec 5.11.38 get_plane_residual_size),
; index bsize*4 + subX*2 + subY; 22 = BLOCK_INVALID
av1_subsampled_size:
    db  0,  0,  0,  0,   1,  0, 22,  0,   2, 22,  0,  0,   3,  2,  1,  0
    db  4,  3, 22,  1,   5, 22,  3,  2,   6,  5,  4,  3,   7,  6, 22,  4
    db  8, 22,  6,  5,   9,  8,  7,  6,  10,  9, 22,  7,  11, 22,  9,  8
    db 12, 11, 10,  9,  13, 12, 22, 10,  14, 22, 12, 11,  15, 14, 13, 12
    db 16,  1, 22,  1,  17, 22,  2,  2,  18,  4, 22, 16,  19, 22,  5, 17
    db 20,  7, 22, 18,  21, 22,  8, 19
