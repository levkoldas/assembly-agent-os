; av1_itx_ops.inc - assembly-time generators of the AV1 1D transforms.
;
; Shared by lib/media/av1_itx.asm (scalar inverse kernels M_INV, forward
; transposes M_FWD) and lib/media/av1_itx2d.asm (the vector inverse kernels
; M_VEC): the transcription of the spec's step lists (7.13.2) exists once.
; Defines only macros and assembly-time constants (no emitted data).

M_INV = 0                       ; emit the spec's inverse transform
M_FWD = 1                       ; emit its transpose (forward transform)
M_VEC = 2                       ; the inverse transform on 8 lanes (AVX2):
                                ; element k is the 32-byte vector at base +
                                ; 32 k (one transform per i32 lane)

SINPI_1_9 = 1321
SINPI_2_9 = 2482
SINPI_3_9 = 3344
SINPI_4_9 = 3803

; ---------------------------------------------------------------- constants
; Cos128_Lookup (7.13.2.1), assembly-time only.
virtual at 0
cos128_space::
    dw 4096, 4095, 4091, 4085, 4076, 4065, 4052, 4036
    dw 4017, 3996, 3973, 3948, 3920, 3889, 3857, 3822
    dw 3784, 3745, 3703, 3659, 3612, 3564, 3513, 3461
    dw 3406, 3349, 3290, 3229, 3166, 3102, 3035, 2967
    dw 2896, 2824, 2751, 2675, 2598, 2520, 2440, 2359
    dw 2276, 2191, 2106, 2019, 1931, 1842, 1751, 1660
    dw 1567, 1474, 1380, 1285, 1189, 1092, 995, 897
    dw 799, 700, 601, 501, 401, 301, 201, 101, 0
end virtual

; The forward kernels use libaom's 13-bit cospi row (cos_bit 13, the
; largest cos_bit of av1_fwd_cos_bit_col/row; av1/common/av1_txfm.h
; av1_cospi_arr_data_inline[3]): round(8192 * cos(k * pi / 128)).  libaom
; lowers cos_bit for some sizes only to keep 32-bit products in range; the
; products here are 64-bit, so every forward stage keeps 13 bits.
virtual at 0
cospi13_space::
    dw 8192, 8190, 8182, 8170, 8153, 8130, 8103, 8071, 8035, 7993, 7946
    dw 7895, 7839, 7779, 7713, 7643, 7568, 7489, 7405, 7317, 7225, 7128
    dw 7027, 6921, 6811, 6698, 6580, 6458, 6333, 6203, 6070, 5933, 5793
    dw 5649, 5501, 5351, 5197, 5040, 4880, 4717, 4551, 4383, 4212, 4038
    dw 3862, 3683, 3503, 3320, 3135, 2948, 2760, 2570, 2378, 2185, 1990
    dw 1795, 1598, 1401, 1202, 1003, 803, 603, 402, 201, 0
end virtual

; res = cos128(angle) (7.13.2.1) from the quarter-wave table in space
; (cos128_space: the spec's Cos128_Lookup; cospi13_space: 13-bit forward
; constants); sin128(angle) = cos128(angle - 64).
macro cos128_val res, angle, space {
  local a2, v
  a2 = (angle) and 255
  if a2 <= 64
    load v word from space:a2 * 2
    res = v
  else if a2 <= 128
    load v word from space:(128 - a2) * 2
    res = -v
  else if a2 <= 192
    load v word from space:(a2 - 128) * 2
    res = -v
  else
    load v word from space:(256 - a2) * 2
    res = v
  end if
}

; res = brev(numBits, x) (7.13.2.1).  x must not contain '%'.
macro brev_set res, numBits, x {
  res = 0
  repeat numBits
    res = res or ((((x) shr (% - 1)) and 1) shl ((numBits) - %))
  end repeat
}

; Rotation: x = T[sa]*cos128(angle) - T[sb]*sin128(angle) -> T[da],
;           y = T[sa]*sin128(angle) + T[sb]*cos128(angle) -> T[db],
; both Round2(., bits) with the constants of space (12 bits: the spec's
; cos128; 13 bits: forward cospi), products in 64 bits.
; Clobbers rax, rdx, r8, r9.
macro ROT base, da, db, sa, sb, angle, space, bits {
  local rc, rs
  cos128_val rc, angle, space
  cos128_val rs, (angle) - 64, space
        movsxd  rax, dword [base + (sa) * 4]
        movsxd  rdx, dword [base + (sb) * 4]
        imul    r8, rax, rc
        imul    r9, rdx, rs
        imul    rax, rax, rs
        imul    rdx, rdx, rc
        sub     r8, r9
        add     rax, rdx
        add     r8, 1 shl ((bits) - 1)
        add     rax, 1 shl ((bits) - 1)
        sar     r8, bits
        sar     rax, bits
        mov     dword [base + (da) * 4], r8d
        mov     dword [base + (db) * 4], eax
}

; B(a, b, angle, flip, r) (7.13.2.1).  Inverse: rotate, then exchange when
; flip.  Forward (transpose): exchange when flip, then rotate by -angle
; (13-bit constants).
macro BOP base, mode, a, b, angle, flip {
  if (mode) = M_VEC
    if (flip) = 0
        VROT    base, a, b, a, b, angle
    else
        VROT    base, b, a, a, b, angle
    end if
  else if (mode) = M_INV
    if (flip) = 0
        ROT     base, a, b, a, b, angle, cos128_space, 12
    else
        ROT     base, b, a, a, b, angle, cos128_space, 12
    end if
  else
    if (flip) = 0
        ROT     base, a, b, a, b, -(angle), cospi13_space, 13
    else
        ROT     base, a, b, b, a, -(angle), cospi13_space, 13
    end if
  end if
}

; T[a] = x + y, T[b] = x - y with x = T[a], y = T[b]; clamped to
; [r12d, r13d] (the r-bit range) when clamp.  Clobbers eax, ecx, edx.
macro HAD base, a, b, clamp {
        mov     eax, dword [base + (a) * 4]
        mov     edx, dword [base + (b) * 4]
        lea     ecx, [rax + rdx]
        sub     eax, edx
  if clamp
        cmp     ecx, r12d
        cmovl   ecx, r12d
        cmp     ecx, r13d
        cmovg   ecx, r13d
        cmp     eax, r12d
        cmovl   eax, r12d
        cmp     eax, r13d
        cmovg   eax, r13d
  end if
        mov     dword [base + (a) * 4], ecx
        mov     dword [base + (b) * 4], eax
}

; H(a, b, f, r) (7.13.2.1); H(a, b, 1) is H(b, a, 0).  The Hadamard matrix
; is symmetric, so the forward transpose is the same operation (unclamped:
; the clamp is a decoder conformance range, not part of the forward map).
macro HOP base, mode, a, b, f {
  if (mode) = M_VEC
    if (f) = 0
        VHAD    base, a, b
    else
        VHAD    base, b, a
    end if
  else if (f) = 0
        HAD     base, a, b, ((mode) = M_INV)
  else
        HAD     base, b, a, ((mode) = M_INV)
  end if
}

; Vector forms (M_VEC, 8 lanes).  VROT: the ROT of every lane with i32
; vpmulld products.  Exact for conforming streams: 7.13.2.1 requires every
; value stored in T to fit r <= BitDepth + 8 = 18 signed bits, so |T[a] *
; cos128 +- T[b] * sin128| < 2 * 2^17 * 4096 = 2^31 - the bound dav1d's
; 32-bit inverse transforms rely on (src/itx_1d.c).  The cos128 / sin128
; constants are pre-broadcast vectors (itx_cvec).  Clobbers ymm0-3;
; ymm13 = 2048 (Round2 12 bias).
macro cvec_off res, angle {
  local a2
  a2 = (angle) and 255
  if a2 <= 64
    res = a2 * 32
  else if a2 <= 128
    res = (65 + 128 - a2) * 32
  else if a2 <= 192
    res = (65 + a2 - 128) * 32
  else
    res = (256 - a2) * 32
  end if
}
macro VROT base, da, db, sa, sb, angle {
  local oc, os
  cvec_off oc, angle
  cvec_off os, (angle) - 64
        vmovdqu ymm0, [base + (sa) * 32]
        vmovdqu ymm1, [base + (sb) * 32]
        vpmulld ymm2, ymm0, [itx_cvec + oc]
        vpmulld ymm3, ymm1, [itx_cvec + os]
        vpsubd  ymm2, ymm2, ymm3
        vpmulld ymm0, ymm0, [itx_cvec + os]
        vpmulld ymm1, ymm1, [itx_cvec + oc]
        vpaddd  ymm0, ymm0, ymm1
        vpaddd  ymm2, ymm2, ymm13
        vpaddd  ymm0, ymm0, ymm13
        vpsrad  ymm2, ymm2, 12
        vpsrad  ymm0, ymm0, 12
        vmovdqu [base + (da) * 32], ymm2
        vmovdqu [base + (db) * 32], ymm0
}
; VHAD: T[a] = Clip(x + y), T[b] = Clip(x - y) with the r-bit range in
; ymm14 (low) / ymm15 (high).  Clobbers ymm0-2.
macro VHAD base, a, b {
        vmovdqu ymm0, [base + (a) * 32]
        vmovdqu ymm1, [base + (b) * 32]
        vpaddd  ymm2, ymm0, ymm1
        vpsubd  ymm0, ymm0, ymm1
        vpmaxsd ymm2, ymm2, ymm14
        vpminsd ymm2, ymm2, ymm15
        vpmaxsd ymm0, ymm0, ymm14
        vpminsd ymm0, ymm0, ymm15
        vmovdqu [base + (a) * 32], ymm2
        vmovdqu [base + (b) * 32], ymm0
}

; Steps 2..31 of the inverse DCT process (7.13.2.3) for size 2^n.
macro dct_step k, n, mode, base {
  if (k = 2) & (n = 6)
    repeat 16
      ii = % - 1
      brev_set bv, 4, ii
        BOP     base, mode, 32 + ii, 63 - ii, 63 - 4 * bv, 0
    end repeat
  else if (k = 3) & (n >= 5)
    repeat 8
      ii = % - 1
      brev_set bv, 3, 7 - ii
        BOP     base, mode, 16 + ii, 31 - ii, 6 + (bv shl 3), 0
    end repeat
  else if (k = 4) & (n = 6)
    repeat 16
      ii = % - 1
        HOP     base, mode, 32 + ii * 2, 33 + ii * 2, ii and 1
    end repeat
  else if (k = 5) & (n >= 4)
    repeat 4
      ii = % - 1
      brev_set bv, 2, 3 - ii
        BOP     base, mode, 8 + ii, 15 - ii, 12 + (bv shl 4), 0
    end repeat
  else if (k = 6) & (n >= 5)
    repeat 8
      ii = % - 1
        HOP     base, mode, 16 + 2 * ii, 17 + 2 * ii, ii and 1
    end repeat
  else if (k = 7) & (n = 6)
    repeat 4
      ii = % - 1
      brev_set bv, 2, ii
      repeat 2
        jj = % - 1
        BOP     base, mode, 62 - ii * 4 - jj, 33 + ii * 4 + jj, 60 - 16 * bv + 64 * jj, 1
      end repeat
    end repeat
  else if (k = 8) & (n >= 3)
    repeat 2
      ii = % - 1
        BOP     base, mode, 4 + ii, 7 - ii, 56 - 32 * ii, 0
    end repeat
  else if (k = 9) & (n >= 4)
    repeat 4
      ii = % - 1
        HOP     base, mode, 8 + 2 * ii, 9 + 2 * ii, ii and 1
    end repeat
  else if (k = 10) & (n >= 5)
    repeat 2
      ii = % - 1
      repeat 2
        jj = % - 1
        BOP     base, mode, 30 - 4 * ii - jj, 17 + 4 * ii + jj, 24 + (jj shl 6) + ((1 - ii) shl 5), 1
      end repeat
    end repeat
  else if (k = 11) & (n = 6)
    repeat 8
      ii = % - 1
      repeat 2
        jj = % - 1
        HOP     base, mode, 32 + ii * 4 + jj, 35 + ii * 4 - jj, ii and 1
      end repeat
    end repeat
  else if k = 12
    repeat 2
      ii = % - 1
        BOP     base, mode, 2 * ii, 2 * ii + 1, 32 + 16 * ii, 1 - ii
    end repeat
  else if (k = 13) & (n >= 3)
    repeat 2
      ii = % - 1
        HOP     base, mode, 4 + 2 * ii, 5 + 2 * ii, ii
    end repeat
  else if (k = 14) & (n >= 4)
    repeat 2
      ii = % - 1
        BOP     base, mode, 14 - ii, 9 + ii, 48 + 64 * ii, 1
    end repeat
  else if (k = 15) & (n >= 5)
    repeat 4
      ii = % - 1
      repeat 2
        jj = % - 1
        HOP     base, mode, 16 + 4 * ii + jj, 19 + 4 * ii - jj, ii and 1
      end repeat
    end repeat
  else if (k = 16) & (n = 6)
    repeat 2
      ii = % - 1
      repeat 4
        jj = % - 1
        BOP     base, mode, 61 - ii * 8 - jj, 34 + ii * 8 + jj, 56 - ii * 32 + (jj shr 1) * 64, 1
      end repeat
    end repeat
  else if k = 17
    repeat 2
      ii = % - 1
        HOP     base, mode, ii, 3 - ii, 0
    end repeat
  else if (k = 18) & (n >= 3)
        BOP     base, mode, 6, 5, 32, 1
  else if (k = 19) & (n >= 4)
    repeat 2
      ii = % - 1
      repeat 2
        jj = % - 1
        HOP     base, mode, 8 + 4 * ii + jj, 11 + 4 * ii - jj, ii
      end repeat
    end repeat
  else if (k = 20) & (n >= 5)
    repeat 4
      ii = % - 1
        BOP     base, mode, 29 - ii, 18 + ii, 48 + (ii shr 1) * 64, 1
    end repeat
  else if (k = 21) & (n = 6)
    repeat 4
      ii = % - 1
      repeat 4
        jj = % - 1
        HOP     base, mode, 32 + 8 * ii + jj, 39 + 8 * ii - jj, ii and 1
      end repeat
    end repeat
  else if (k = 22) & (n >= 3)
    repeat 4
      ii = % - 1
        HOP     base, mode, ii, 7 - ii, 0
    end repeat
  else if (k = 23) & (n >= 4)
    repeat 2
      ii = % - 1
        BOP     base, mode, 13 - ii, 10 + ii, 32, 1
    end repeat
  else if (k = 24) & (n >= 5)
    repeat 2
      ii = % - 1
      repeat 4
        jj = % - 1
        HOP     base, mode, 16 + ii * 8 + jj, 23 + ii * 8 - jj, ii
      end repeat
    end repeat
  else if (k = 25) & (n = 6)
    repeat 8
      ii = % - 1
      if ii < 4
        BOP     base, mode, 59 - ii, 36 + ii, 48, 1
      else
        BOP     base, mode, 59 - ii, 36 + ii, 112, 1
      end if
    end repeat
  else if (k = 26) & (n >= 4)
    repeat 8
      ii = % - 1
        HOP     base, mode, ii, 15 - ii, 0
    end repeat
  else if (k = 27) & (n >= 5)
    repeat 4
      ii = % - 1
        BOP     base, mode, 27 - ii, 20 + ii, 32, 1
    end repeat
  else if (k = 28) & (n = 6)
    repeat 8
      ii = % - 1
        HOP     base, mode, 32 + ii, 47 - ii, 0
        HOP     base, mode, 48 + ii, 63 - ii, 1
    end repeat
  else if (k = 29) & (n >= 5)
    repeat 16
      ii = % - 1
        HOP     base, mode, ii, 31 - ii, 0
    end repeat
  else if (k = 30) & (n = 6)
    repeat 8
      ii = % - 1
        BOP     base, mode, 55 - ii, 40 + ii, 32, 1
    end repeat
  else if (k = 31) & (n = 6)
    repeat 32
      ii = % - 1
        HOP     base, mode, ii, 63 - ii, 0
    end repeat
  end if
}

; All butterfly steps of the DCT: spec order for M_INV, reversed for M_FWD.
; Within one step the butterflies touch disjoint index pairs.
macro dct_ops n, mode, base {
  repeat 30
    if (mode) <> M_FWD
      kk = % + 1
    else
      kk = 32 - %
    end if
        dct_step kk, n, mode, base
  end repeat
}

; rbx[i] = rsi[brev(n, i)]: the inverse DCT array permutation (7.13.2.2);
; brev is an involution, so it is also its own transpose.
macro dct_perm n {
  repeat 1 shl n
    pi = % - 1
    brev_set pb, n, pi
        mov     eax, dword [rsi + pb * 4]
        mov     dword [rbx + pi * 4], eax
  end repeat
}

; ADST input permutation index (7.13.2.4) for length n0.
macro adst_in_idx res, i, n0 {
  if (i) and 1
    res = (i) - 1
  else
    res = (n0) - (i) - 1
  end if
}

; ADST output permutation index (7.13.2.5) for size 2^n.
macro adst_out_idx res, i, n {
  local a, b, c, d
  a = ((i) shr 3) and 1
  b = (((i) shr 2) and 1) xor (((i) shr 3) and 1)
  c = (((i) shr 1) and 1) xor (((i) shr 2) and 1)
  d = ((i) and 1) xor (((i) shr 1) and 1)
  res = ((d shl 3) or (c shl 2) or (b shl 1) or a) shr (4 - (n))
}

; Steps 2..6 of the inverse ADST8 process (7.13.2.7).
macro adst8_step k, mode, base {
  if k = 2
    repeat 4
      ii = % - 1
        BOP     base, mode, 2 * ii, 2 * ii + 1, 60 - 16 * ii, 1
    end repeat
  else if k = 3
    repeat 4
      ii = % - 1
        HOP     base, mode, ii, 4 + ii, 0
    end repeat
  else if k = 4
    repeat 2
      ii = % - 1
        BOP     base, mode, 4 + 3 * ii, 5 + ii, 48 - 32 * ii, 1
    end repeat
  else if k = 5
    repeat 2
      ii = % - 1
      repeat 2
        jj = % - 1
        HOP     base, mode, 4 * jj + ii, 2 + 4 * jj + ii, 0
      end repeat
    end repeat
  else if k = 6
    repeat 2
      ii = % - 1
        BOP     base, mode, 2 + 4 * ii, 3 + 4 * ii, 32, 1
    end repeat
  end if
}

; Steps 2..8 of the inverse ADST16 process (7.13.2.8).
macro adst16_step k, mode, base {
  if k = 2
    repeat 8
      ii = % - 1
        BOP     base, mode, 2 * ii, 2 * ii + 1, 62 - 8 * ii, 1
    end repeat
  else if k = 3
    repeat 8
      ii = % - 1
        HOP     base, mode, ii, 8 + ii, 0
    end repeat
  else if k = 4
    repeat 2
      ii = % - 1
        BOP     base, mode, 8 + 2 * ii, 9 + 2 * ii, 56 - 32 * ii, 1
        BOP     base, mode, 13 + 2 * ii, 12 + 2 * ii, 8 + 32 * ii, 1
    end repeat
  else if k = 5
    repeat 4
      ii = % - 1
      repeat 2
        jj = % - 1
        HOP     base, mode, 8 * jj + ii, 4 + 8 * jj + ii, 0
      end repeat
    end repeat
  else if k = 6
    repeat 2
      ii = % - 1
      repeat 2
        jj = % - 1
        BOP     base, mode, 4 + 8 * jj + 3 * ii, 5 + 8 * jj + ii, 48 - 32 * ii, 1
      end repeat
    end repeat
  else if k = 7
    repeat 2
      ii = % - 1
      repeat 4
        jj = % - 1
        HOP     base, mode, 4 * jj + ii, 2 + 4 * jj + ii, 0
      end repeat
    end repeat
  else if k = 8
    repeat 4
      ii = % - 1
        BOP     base, mode, 2 + 4 * ii, 3 + 4 * ii, 32, 1
    end repeat
  end if
}

macro adst_ops n, mode, base {
  if n = 3
    repeat 5
      if (mode) <> M_FWD
        kk = % + 1
      else
        kk = 7 - %
      end if
        adst8_step kk, mode, base
    end repeat
  else
    repeat 7
      if (mode) <> M_FWD
        kk = % + 1
      else
        kk = 9 - %
      end if
        adst16_step kk, mode, base
    end repeat
  end if
}

; Copy cnt dwords [src] -> [dst] (cnt a multiple of 4).  Clobbers xmm0.
macro copy_dw dst, src, cnt {
  repeat (cnt) / 4
        movdqu  xmm0, [src + (% - 1) * 16]
        movdqu  [dst + (% - 1) * 16], xmm0
  end repeat
}

