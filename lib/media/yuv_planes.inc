; yuv_planes.inc - checked u8/u16 YUV420 plane geometry and BGRX presentation.
;
; A layout is caller-owned metadata; pixels stay in caller-owned buffers.
; Strides are padded to a 64-byte boundary and include a symmetric halo on
; every edge.  The record is valid for both 8-bit (bytes=1) and 10-bit stored
; as little-endian u16 (bytes=2), and for monochrome (no chroma allocation).
;
;   yuv420_layout(width, height, bytes_per_component, halo, flags, out)
;       rdi=width, rsi=height, edx=bytes, ecx=halo, r8d=flags, r9=out
;       -> eax 0 success, 1 invalid geometry/overflow
;
;   yuv420u16_to_bgrx(dst, dst_stride, y, y_stride, u, v, c_stride, width,
;                     height, bit_depth, matrix, range, simd, y0, y1)
;       rdi=dst, rsi=dst_stride, rdx=y, rcx=y_stride, r8=u, r9=v,
;       [rsp+8]=c_stride u64, [rsp+16]=width u32, [rsp+24]=height u32,
;       [rsp+32]=bit_depth u32 (8 or 10), [rsp+40]=matrix u32,
;       [rsp+48]=range u32 (YUV_RANGE_*), [rsp+56]=simd u32 (YUV_SIMD_*),
;       [rsp+64]=y0 u32, [rsp+72]=y1 u32 (0 <= y0 < y1 <= height)
;       -> eax 0 success, YUV_E_ARGS, YUV_E_MATRIX
;       Writes output rows [y0, y1) only; every pointer and stride still
;       describes the whole frame.  A row's bytes depend only on the frame
;       and the row (its chroma rows are clamped at the frame's edges, not
;       the band's), so bands that partition [0, height) produce the
;       whole-frame result byte for byte and may run concurrently.
;       Converts planar 4:2:0 little-endian u16 samples (the AV1/AV2 decoder
;       output, samples < 2^bit_depth) to 32-bit BGRX pixels: bytes B, G, R,
;       X = 255 (opaque, so the surface is also valid premultiplied BGRA).
;       1 <= width, height <= 8192; odd sizes are allowed and the chroma
;       planes hold ceil(width/2) x ceil(height/2) samples.  Strides are in
;       bytes: dst_stride >= 4*width, y_stride >= 2*width,
;       c_stride >= 2*ceil(width/2).  u = 0 selects monochrome (v and
;       c_stride ignored): Cb = Cr = neutral.  Nothing outside the
;       width x height pixels of dst is written.
;
;       matrix is the H.273 / AV1 matrix_coefficients code:
;         1 BT.709 (Kr 0.2126, Kb 0.0722)
;         5, 6 BT.601 (BT.470BG / SMPTE 170M: Kr 0.299, Kb 0.114)
;         9 BT.2020 non-constant luminance (Kr 0.2627, Kb 0.0593)
;         2 unspecified: BT.709 when height >= 720, else BT.601
;       any other code (identity, FCC, SMPTE 240M, YCgCo, BT.2020 constant
;       luminance, ICtCp, ...) returns YUV_E_MATRIX without writing.
;       range is the AV1 color_range / AV2 ci_full_range_flag:
;         limited (0): Y' = (Y - 16*2^(B-8)) / (219*2^(B-8)),
;                      C' = (C - 2^(B-1)) / (224*2^(B-8))
;         full    (1): Y' = Y / (2^B - 1), C' = (C - 2^(B-1)) / (2^B - 1)
;       (H.273 VideoFullRangeFlag quantisation with B = bit_depth), then
;         R = Y' + 2(1-Kr) Cr'
;         G = Y' - 2Kb(1-Kb)/Kg Cb' - 2Kr(1-Kr)/Kg Cr'   (Kg = 1-Kr-Kb)
;         B = Y' + 2(1-Kb) Cb'
;       and each channel is 255*X rounded, saturated to 0..255.  The values
;       are presented as-is (no transfer-function or primaries conversion).
;
;       Chroma siting: "left" (H.273 chroma location type 0, AV1
;       CSP_VERTICAL / CSP_UNKNOWN default, MPEG-2/H.264 default): chroma
;       sample (i, j) sits at luma column 2j and halfway between luma rows
;       2i and 2i+1.  Bilinear upsampling at that siting, with edge samples
;       replicated (indices clamped into the chroma plane):
;         vertical:   row 2k uses 3/4*C[k] + 1/4*C[k-1],
;                     row 2k+1 uses 3/4*C[k] + 1/4*C[k+1]
;         horizontal: column 2j uses V[j], column 2j+1 uses (V[j]+V[j+1])/2
;       giving an exact upsampled chroma S/8 with integer S < 2^16.
;
;       Integer kernel (s = 14): with Yd = Y - yo, D = S_cb - 8*2^(B-1),
;       E = S_cr - 8*2^(B-1) (all |.| < 2^15),
;         cy  = round(2^s*255/ys),       F = 2^s*255 / (8*cs),
;         crv = round(F*2(1-Kr)),        cbu = round(F*2(1-Kb)),
;         cgu = round(F*2Kb(1-Kb)/Kg),   cgv = round(F*2Kr(1-Kr)/Kg)
;       (ys, cs = the luma/chroma excursions above), every coefficient
;       < 2^15, and
;         R = (cy Yd + crv E + 2^(s-1)) >> s
;         G = (cy Yd - cgu D - cgv E + 2^(s-1)) >> s
;         B = (cy Yd + cbu D + 2^(s-1)) >> s
;       (arithmetic shift), saturated to 0..255.  This is exactly the
;       PMADDWD form (Yd, D) . (cy, c1) + (E, 1) . (c2, 2^(s-1)) evaluated by
;       the SIMD kernels, so the SSE2 and AVX2 bodies and the scalar edge
;       columns produce identical bytes.  Coefficient rounding adds at most
;       0.5 * (|Yd| + |D| + |E|) / 2^s <= 0.5 * (1023 + 2*4096) / 16384
;       < 0.29 LSB to the exact value before the final rounding, so every
;       channel is within 1 LSB of the correctly rounded exact result.
;
;       simd selects the kernel once per call: YUV_SIMD_SSE2 (8 pixels per
;       step) or YUV_SIMD_AVX2 (16 pixels per step; the caller passes it
;       only when AVX2 and the OS-enabled YMM state are present, i.e. the
;       platform cpu_caps CAP_AVX2).  Columns that do not fill a vector step
;       use the scalar form of the same kernel.
;
;       References: ITU-T H.273 clause 8 (MatrixCoefficients Table 4 with
;       its Kr/Kb equations, VideoFullRangeFlag quantisation,
;       Chroma420SampleLocType); ITU-R BT.601-7, BT.709-6, BT.2020-2; AV1
;       bitstream specification section 6.4.2 (color_config semantics:
;       matrix_coefficients, color_range, chroma_sample_position).
;
; Layout record (YPL_SIZE bytes):
YPL_W        = 0    ; u32 coded width
YPL_H        = 4    ; u32 coded height
YPL_STRIDE   = 8    ; u32 luma stride including halo
YPL_CW       = 12   ; u32 chroma width (ceil(w/2))
YPL_CH       = 16   ; u32 chroma height (ceil(h/2))
YPL_CSTRIDE  = 20   ; u32 chroma stride including halo
YPL_BYTES    = 24   ; u32 bytes per component (1 or 2)
YPL_HALO     = 28   ; u32 halo samples
YPL_FLAGS    = 32   ; u32 bit0 monochrome, bit1 limited range
YPL_LUMA     = 40   ; u64 bytes for the luma allocation
YPL_CHROMA   = 48   ; u64 bytes for one chroma allocation (0 mono)
YPL_TOTAL    = 56   ; u64 luma + 2*chroma
YPL_SIZE     = 64

YPL_F_MONO   = 1
YPL_F_LIMITED = 2

; yuv420u16_to_bgrx results and arguments.
YUV_E_ARGS          = 1     ; invalid pointer, geometry, depth, range or simd
YUV_E_MATRIX        = 2     ; matrix_coefficients code not supported

YUV_MC_BT709        = 1
YUV_MC_UNSPECIFIED  = 2
YUV_MC_BT470BG      = 5
YUV_MC_BT601        = 6
YUV_MC_BT2020_NCL   = 9

YUV_RANGE_LIMITED   = 0
YUV_RANGE_FULL      = 1

YUV_SIMD_SSE2       = 0
YUV_SIMD_AVX2       = 1
