; hex_simd.asm - SSE2 hexadecimal conversion for full blocks.
;
; Encoding expands eight bytes to sixteen lowercase characters. Decoding
; validates all sixteen ASCII characters as 0-9/a-f/A-F before converting.

format ELF64
use64

include 'hex_simd.inc'

public hex_encode_8_simd
public hex_decode_16_simd

section '.text' executable

hex_encode_8_simd:
    movq xmm0, [rdi]
    movdqa xmm1, xmm0
    psrlw xmm0, 4
    pand xmm0, [nibble_mask]
    pand xmm1, [nibble_mask]
    punpcklbw xmm0, xmm1
    movdqa xmm2, xmm0
    pcmpgtb xmm2, [nine_bytes]
    pand xmm2, [alpha_adjust]
    paddb xmm0, [ascii_zero]
    paddb xmm0, xmm2
    movdqu [rsi], xmm0
    xor eax, eax
    ret

hex_decode_16_simd:
    movdqu xmm0, [rdi]
    pmovmskb eax, xmm0
    test eax, eax
    jnz .bad
    ; Digit mask: '0' <= c <= '9'
    movdqa xmm1, xmm0
    pcmpgtb xmm1, [slash_byte]
    movdqa xmm2, [colon_byte]
    pcmpgtb xmm2, xmm0
    pand xmm1, xmm2
    ; Lower mask: 'a' <= c <= 'f'
    movdqa xmm3, xmm0
    pcmpgtb xmm3, [backtick_byte]
    movdqa xmm4, [g_byte]
    pcmpgtb xmm4, xmm0
    pand xmm3, xmm4
    ; Upper mask: 'A' <= c <= 'F'
    movdqa xmm5, xmm0
    pcmpgtb xmm5, [at_byte]
    movdqa xmm6, [G_byte]
    pcmpgtb xmm6, xmm0
    pand xmm5, xmm6
    por xmm1, xmm3
    por xmm1, xmm5
    pcmpeqb xmm1, [all_ff]
    pmovmskb eax, xmm1
    cmp eax, 0xFFFF
    jne .bad

    movdqa xmm7, xmm0
    psubb xmm7, [ascii_zero]        ; digits become 0..9
    ; Lowercase: subtract 0x27; uppercase: subtract 0x07.
    movdqa xmm2, xmm3
    pand xmm2, [adj_lower]
    movdqa xmm4, xmm5
    pand xmm4, [adj_upper]
    por xmm2, xmm4
    psubb xmm7, xmm2

    movdqa xmm2, xmm7
    psllw xmm2, 4
    movdqa xmm3, xmm7
    psrlw xmm3, 8
    por xmm2, xmm3
    pand xmm2, [low_byte_mask]
    packuswb xmm2, xmm2
    movq [rsi], xmm2
    xor eax, eax
    ret
.bad:
    mov eax, HEX_SIMD_EMALFORMED
    ret

section '.rodata' align 16
nibble_mask:   times 16 db 0x0F
nine_bytes:    times 16 db 9
alpha_adjust:  times 16 db 0x27
ascii_zero:    times 16 db '0'
slash_byte:    times 16 db '/'
colon_byte:    times 16 db ':'
backtick_byte: times 16 db '`'
g_byte:        times 16 db 'g'
at_byte:       times 16 db '@'
G_byte:        times 16 db 'G'
all_ff:        times 16 db 0xFF
adj_lower:     times 16 db 0x27
adj_upper:     times 16 db 0x07
low_byte_mask: times 8 dw 0x00FF
