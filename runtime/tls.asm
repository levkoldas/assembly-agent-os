; tls.asm - first-party TLS 1.3 client (RFC 8446 record and handshake
; protocol) for the ring-0 kernel.
;
; No allocator, no sockets and no callbacks.  All state lives in a
; caller-owned tls_ctx (runtime/tls.inc).  Symmetric primitives come from
; lib/crypto (SHA-256, HMAC/HKDF, ChaCha20-Poly1305, AES-128-GCM, constant-time
; helpers); AES-GCM traffic keys are expanded once per key installation into
; TC_CLIENT_GCM / TC_SERVER_GCM.  The curve arithmetic (X25519, P-256 key
; generation/ECDH/ECDSA, Ed25519 verification) and RSA verification are owned
; by lib/crypto/asym.asm.
; Randomness comes from rng_bytes (drivers/rng) and the certificate-validity
; clock from rtc_wall_ns (drivers/rtc); either being unavailable fails the
; handshake, with no bypass.
;
; ---------------------------------------------------------------- API ---
;
;   int  tls_ctx_init(tls_ctx *ctx);
;   int  tls_connect(tls_ctx *ctx);
;   int  tls_write(tls_ctx *ctx, const void *buf, unsigned long len); RDX=taken
;   int  tls_read(tls_ctx *ctx, void *buf, unsigned long len);        RDX=read
;   int  tls_close(tls_ctx *ctx);
;   int  tls_io_done(tls_ctx *ctx, unsigned long moved);
;   int  tls_self_test(void);                       (BOOT_DIAGNOSTICS only)
;
; Every call returns 0, TLS_NEED_IO or a TLS_E_* code in EAX (tls.inc).
; ---------------------------------------------------------- I/O contract ---
;
; Transport I/O follows a record-request pattern instead of callbacks: when
; a call needs the network it publishes one span in the context
; (TC_IO_OP = TLS_IO_SEND or TLS_IO_RECV, TC_IO_PTR, TC_IO_LEN) and returns
; TLS_NEED_IO.  The caller (system/web_tls.asm over TCP) sends from or
; receives into that span, reports the count with tls_io_done (receive count
; 0 = end of stream) and repeats the original call with the same arguments.
; Exactly one request is outstanding; any other call made before tls_io_done
; fails with TLS_E_STATE.  Output records are sealed into a bounded queue in
; the context and are always flushed before more input is requested.  Input
; is requested one record piece at a time (header, then body), so no bytes
; past the current record are ever consumed.
;
; ------------------------------------------------------------- tls_ctx ---
;
; After tls_ctx_init and before tls_connect the caller sets:
;   TC_SNI_PTR/TC_SNI_LEN        server name (required)
;   TC_ALPN_PTR/TC_ALPN_LEN      ALPN protocol (optional)
;   TC_ANCHOR_PTR/TC_ANCHOR_LEN  DER trust anchor selected by the caller's
;                                trust lookup (required); the server chain
;                                must end in a byte-identical certificate.
; The remaining bytes are private protocol state (handshake reassembly,
; record buffer, output queue, key material).  A context belongs to one
; connection and one caller thread; it has no lock because it is never
; shared.  tls_close wipes the secrets.
;
; Protocol properties:
;   - TLS 1.3 only.  Cipher suites: TLS_CHACHA20_POLY1305_SHA256 (0x1303) and
;     TLS_AES_128_GCM_SHA256 (0x1301), selected from the client offer.
;   - X25519 and secp256r1 key shares; one bounded HelloRetryRequest retry.
;   - Ed25519, ecdsa_secp256r1_sha256 and rsa_pss_rsae_sha256 CertificateVerify
;     signatures; Ed25519, ECDSA-P256 and RSA PKCS#1/PSS chain signatures.
;   - Certificate chain parsing (up to 8 certificates), issuer/subject
;     linkage, CA basicConstraints for issuers, SAN dNSName/CN hostname match,
;     wall-clock validity, and the caller-supplied trust anchor.
;   - Record sequence numbers never repeat: a sequence value of 2^64-1 is
;     rejected before use.  Reassembly, the output queue and certificate
;     chains are bounded.
;   - Post-handshake: NewSessionTicket is parsed and discarded (no
;     resumption), KeyUpdate is honoured up to TLS_MAX_KEY_UPDATES, all other
;     handshake messages are rejected.  Renegotiation and plaintext
;     application data are fatal errors.
;
; Every function preserves RBX, RBP and R12-R15.

format ELF64
use64

include 'runtime/tls.inc'

section '.text' executable

; ------------------------------------------------------------- exports ---

public tls_ctx_init
if defined BOOT_DIAGNOSTICS
public tls_self_test
end if
public tls_close
public tls_read
public tls_write
public tls_connect
public tls_io_done

; ------------------------------------------------------------- externs ---

extrn crypto_sha256_init
extrn cpu_caps
extrn crypto_sha256_update
extrn crypto_sha256_final
extrn crypto_sha256
extrn crypto_sha512_init
extrn crypto_sha512_update
extrn crypto_sha512_final
extrn crypto_hmac_sha256
extrn crypto_hkdf_extract_sha256
extrn crypto_hkdf_expand_sha256
extrn crypto_chacha20_poly1305_seal
extrn crypto_chacha20_poly1305_open
extrn crypto_aes_gcm_init
extrn crypto_aes_gcm_seal
extrn crypto_aes_gcm_open
extrn crypto_ct_memcmp
extrn crypto_ct_zero
extrn rsa_pkcs1_v15_verify
extrn rsa_pss_sha256_verify
extrn x25519_scalarmult
extrn p256_ecdh
extrn p256_ecdsa_verify
extrn ed25519_verify
extrn x25519_keypair
extrn p256_keypair
extrn rng_bytes
extrn rtc_wall_ns

; ------------------------------------------------------------ constants ---

; Error codes, TLS_NEED_IO and TLS_IO_* are in tls.inc.

; Record layer limits (RFC 8446 5.1 / 5.2).
TLS_REC_PLAIN_MAX = 16384
TLS_REC_CIPHER_MAX= 16384 + 1 + 16
TLS_TAG_LEN       = 16
TLS_HEADER_LEN    = 5
TLS_HS_MAX        = 16384           ; bounded handshake assembly buffer
TLS_MAX_CERTS     = 8
TLS_MAX_KEY_UPDATES = 1024
TLS_MAX_HRR       = 1
TLS_OUT_MAX       = TC_OUT_MAX      ; output queue: two full protected records

; Record content types.
TLS_CT_CCS        = 20
TLS_CT_ALERT      = 21
TLS_CT_HANDSHAKE  = 22
TLS_CT_APPDATA    = 23

; Handshake types.
TLS_HS_CLIENT_HELLO    = 1
TLS_HS_SERVER_HELLO    = 2
TLS_HS_NEW_SESSION     = 4
TLS_HS_ENCRYPTED_EXT   = 8
TLS_HS_CERTIFICATE     = 11
TLS_HS_CERT_REQ        = 13
TLS_HS_CERT_VERIFY     = 15
TLS_HS_FINISHED        = 20
TLS_HS_KEY_UPDATE      = 24

; Cipher suites.
TLS_SUITE_AES128_GCM   = 0x1301
TLS_SUITE_CHACHA20     = 0x1303

; Named groups.
TLS_GROUP_X25519       = 0x001d
TLS_GROUP_P256         = 0x0017

; Signature schemes.
TLS_SIG_ECDSA_P256     = 0x0403
TLS_SIG_ED25519        = 0x0807
TLS_SIG_RSA_PSS        = 0x0804

; Internal cipher identifiers.
TLS_CIPHER_NONE        = 0
TLS_CIPHER_CHACHA      = 1
TLS_CIPHER_AES128      = 2

; Context flags.
TLS_F_ENC_WRITE   = 1
TLS_F_ENC_READ    = 2
TLS_F_HS_DONE     = 4
TLS_F_CLOSE_SENT  = 8
TLS_F_CLOSE_RECV  = 16
TLS_F_CERT_REQ    = 32
TLS_F_NO_TRANSCRIPT = 64
TLS_F_KEYS_READY  = 128
TLS_F_EOF         = 256         ; the transport reported end of stream

; Handshake order states.
TLS_HST_SH         = 1
TLS_HST_EE         = 2
TLS_HST_CERT       = 3
TLS_HST_CV         = 4
TLS_HST_FINISHED   = 5
TLS_HST_DONE       = 6
TLS_HST_FAILED     = 7

; DER certificate-info block.
CI_TBS          = 0
CI_TBSLEN       = 8
CI_SIGALG       = 16
CI_SIGPTR       = 24
CI_SIGLEN       = 32
CI_ISSUER       = 40
CI_ISSUERLEN    = 48
CI_SUBJECT      = 56
CI_SUBJECTLEN   = 64
CI_NB           = 72
CI_NA           = 80
CI_PUBTYPE      = 88
CI_PUB          = 96        ; pointer to the DER key (Ed25519/P-256)
CI_PUBLEN       = 104
CI_RSA_N        = 112       ; pointer to DER modulus
CI_RSA_NLEN     = 120
CI_RSA_E        = 128       ; pointer to DER exponent
CI_RSA_ELEN     = 136
CI_CA           = 144
CI_SANPTR       = 152
CI_SANLEN       = 160
CI_HASSAN       = 168
CI_CRITBAD      = 172
CI_SIZE         = 176

; Signature algorithm identifiers.
SIGALG_ED25519  = 1
SIGALG_ECDSA256 = 2
SIGALG_RSA_PSS  = 3
SIGALG_RSA_PKCS1= 4

; Public key identifiers.
PUBTYPE_ED25519 = 1
PUBTYPE_P256    = 2
PUBTYPE_RSA     = 3

; ------------------------------------------------------------- ctx init ---

; tls_ctx_init - zero and initialise a TLS context.
; in:  RDI = context (TC_SIZE bytes)
; out: EAX = 0, or TLS_E_ARGS on NULL
tls_ctx_init:
    test rdi, rdi
    jz .err
    push rdi
    mov rcx, TC_SIZE / 8
    xor eax, eax
    rep stosq
    pop rdi
    mov dword [rdi + TC_MAGIC], TLS_CTX_MAGIC
    mov dword [rdi + TC_VERSION], TLS_CTX_VERSION
    xor eax, eax
    ret
.err:
    mov eax, TLS_E_ARGS
    ret

; ------------------------------------------------------- byte utilities ---

; tls_load_u24 - read a 24-bit big-endian length.
; in: RDI = pointer; out: EAX = value
tls_load_u24:
    movzx eax, byte [rdi]
    shl eax, 16
    movzx ecx, byte [rdi + 1]
    shl ecx, 8
    or eax, ecx
    movzx ecx, byte [rdi + 2]
    or eax, ecx
    ret

; tls_store_u24 - write a 24-bit big-endian length.
; in: RDI = pointer, ESI = value (low 24 bits)
tls_store_u24:
    mov eax, esi
    shr eax, 16
    mov [rdi], al
    mov eax, esi
    shr eax, 8
    mov [rdi + 1], al
    mov eax, esi
    mov [rdi + 2], al
    ret

; tls_load_u16 - read a 16-bit big-endian value.
; in: RDI = pointer; out: EAX
tls_load_u16:
    movzx eax, byte [rdi]
    shl eax, 8
    movzx ecx, byte [rdi + 1]
    or eax, ecx
    ret

; tls_store_u16 - write a 16-bit big-endian value.
; in: RDI = pointer, ESI = value
tls_store_u16:
    mov eax, esi
    shr eax, 8
    mov [rdi], al
    mov [rdi + 1], sil
    ret

; ------------------------------------------------------------------ DER ---

; tls_der_next - parse one DER TLV.
; in:  RDI = pointer, RSI = end
; out: RAX = value pointer (0 on error), RDX = value length,
;      RCX = pointer to the next TLV, R8 = tag
; clobbers: RAX, RCX, RDX, R8-R11
tls_der_next:
    mov r10, rdi
    cmp rdi, rsi
    jae .err
    mov r8b, [rdi]
    cmp rdi, rsi
    jae .err
    lea rcx, [rdi + 1]
    cmp rcx, rsi
    jae .err
    movzx eax, byte [rdi + 1]
    lea rcx, [rdi + 2]
    cmp eax, 0x80
    jb .short
    je .err
    mov r9d, eax
    and r9d, 0x7f
    cmp r9d, 4
    ja .err
    xor eax, eax
    xor r10d, r10d
.lenloop:
    cmp r10d, r9d
    jae .lenok
    cmp rcx, rsi
    jae .err
    shl eax, 8
    movzx r11d, byte [rcx]
    or eax, r11d
    inc rcx
    inc r10d
    jmp .lenloop
.lenok:
.short:
    mov edx, eax
    mov r10, rsi
    sub r10, rcx
    jc .err
    cmp rdx, r10
    ja .err
    mov rax, rcx
    add rcx, rdx
    ret
.err:
    xor eax, eax
    ret

; ------------------------------------------------ certificates and time ---

; tls_two_digits - parse two ASCII digits.
; in: RDI = pointer; out: EAX = 0..99, or -1
tls_two_digits:
    movzx eax, byte [rdi]
    sub eax, '0'
    cmp eax, 9
    ja .bad
    imul eax, eax, 10
    movzx ecx, byte [rdi + 1]
    sub ecx, '0'
    cmp ecx, 9
    ja .bad
    add eax, ecx
    ret
.bad:
    mov eax, -1
    ret

; tls_time_to_epoch - convert a DER UTCTime/GeneralizedTime to Unix seconds.
; in:  RDI = value bytes, RSI = length, RDX = tag (0x17 or 0x18)
; out: RAX = seconds since 1970, or -1
tls_time_to_epoch:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    cmp r12d, 0x17
    je .utc
    cmp r12d, 0x18
    jne .bad
    cmp rbp, 15
    jne .bad
    mov rdi, rbx
    call tls_two_digits
    cmp eax, 0
    jb .bad
    mov r13d, eax
    imul r13d, r13d, 100
    lea rdi, [rbx + 2]
    call tls_two_digits
    cmp eax, 0
    jb .bad
    add r13d, eax
    add rbx, 4
    jmp .date
.utc:
    cmp rbp, 13
    jne .bad
    mov rdi, rbx
    call tls_two_digits
    cmp eax, 0
    jb .bad
    mov r13d, eax
    cmp r13d, 50
    jae .utc_19
    add r13d, 2000
    jmp .utc_done
.utc_19:
    add r13d, 1900
.utc_done:
    add rbx, 2
.date:
    cmp byte [rbx + 10], 'Z'
    jne .bad
    mov rdi, rbx
    call tls_two_digits
    cmp eax, 0
    jb .bad
    mov r14d, eax                 ; month
    lea rdi, [rbx + 2]
    call tls_two_digits
    cmp eax, 0
    jb .bad
    mov r15d, eax                 ; day
    lea rdi, [rbx + 4]
    call tls_two_digits
    cmp eax, 0
    jb .bad
    mov [rsp], eax                ; hour
    lea rdi, [rbx + 6]
    call tls_two_digits
    cmp eax, 0
    jb .bad
    mov [rsp + 4], eax            ; minute
    lea rdi, [rbx + 8]
    call tls_two_digits
    cmp eax, 0
    jb .bad
    mov [rsp + 8], eax            ; second
    cmp r14d, 1
    jb .bad
    cmp r14d, 12
    ja .bad
    cmp r15d, 1
    jb .bad
    cmp dword [rsp], 23
    ja .bad
    cmp dword [rsp + 4], 59
    ja .bad
    cmp dword [rsp + 8], 59
    ja .bad
    mov eax, 31
    cmp r14d, 2
    je .feb
    cmp r14d, 4
    je .thirty
    cmp r14d, 6
    je .thirty
    cmp r14d, 9
    je .thirty
    cmp r14d, 11
    je .thirty
    jmp .day_ok
.thirty:
    mov eax, 30
    jmp .day_ok
.feb:
    mov eax, 28
    mov ecx, r13d
    and ecx, 3
    jnz .day_ok
    mov eax, r13d
    xor edx, edx
    mov ecx, 100
    div ecx
    test edx, edx
    jnz .feb_leap
    mov eax, r13d
    xor edx, edx
    mov ecx, 400
    div ecx
    test edx, edx
    jnz .day_ok
.feb_leap:
    mov eax, 29
.day_ok:
    cmp r15d, eax
    ja .bad
    ; days_from_civil (Howard Hinnant)
    mov r8d, r13d
    cmp r14d, 2
    jg .m_gt2
    dec r8d
.m_gt2:
    mov eax, r8d
    cdq
    mov ecx, 400
    idiv ecx
    mov r10d, eax
    imul ecx, eax, 400
    mov eax, r8d
    sub eax, ecx
    mov r11d, eax
    mov eax, r14d
    cmp r14d, 2
    jg .m1
    add eax, 9
    jmp .m2
.m1:
    sub eax, 3
.m2:
    imul eax, eax, 153
    add eax, 2
    xor edx, edx
    mov ecx, 5
    div ecx
    add eax, r15d
    dec eax
    mov ecx, r11d
    imul ecx, ecx, 365
    add ecx, eax
    mov eax, r11d
    xor edx, edx
    mov esi, 4
    div esi
    add ecx, eax
    mov eax, r11d
    xor edx, edx
    mov esi, 100
    div esi
    sub ecx, eax
    imul eax, r10d, 146097
    add eax, ecx
    sub eax, 719468
    movsxd rax, eax
    imul rax, rax, 86400
    mov ecx, [rsp]
    imul ecx, ecx, 3600
    add rax, rcx
    mov ecx, [rsp + 4]
    imul ecx, ecx, 60
    add rax, rcx
    mov ecx, [rsp + 8]
    add rax, rcx
    jmp .done
.bad:
    mov rax, -1
.done:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_der_eq - compare two byte strings.
; in: RDI = a, RSI = alen, RDX = b, RCX = blen
; out: EAX = 0 equal, 1 different
tls_der_eq:
    cmp rsi, rcx
    jne .no
    test rsi, rsi
    jz .yes
    mov r8, rdx
    mov rdx, rsi
    mov rsi, r8
    call crypto_ct_memcmp
    ret
.yes:
    xor eax, eax
    ret
.no:
    mov eax, 1
    ret

; tls_memcasecmp - ASCII case-insensitive comparison.
; in: RDI = a, RSI = b, RDX = len; out: EAX = 0 equal, 1 different
tls_memcasecmp:
    xor ecx, ecx
.loop:
    cmp rcx, rdx
    jae .yes
    movzx eax, byte [rdi + rcx]
    movzx r8d, byte [rsi + rcx]
    cmp eax, 'A'
    jb .a_done
    cmp eax, 'Z'
    ja .a_done
    add eax, 32
.a_done:
    cmp r8d, 'A'
    jb .b_done
    cmp r8d, 'Z'
    ja .b_done
    add r8d, 32
.b_done:
    cmp eax, r8d
    jne .no
    inc rcx
    jmp .loop
.yes:
    xor eax, eax
    ret
.no:
    mov eax, 1
    ret

; tls_host_match1 - match a hostname against one certificate name.
; in: RDI = host, RSI = hostlen, RDX = name, RCX = namelen
; out: EAX = 0 match, 1 no match
tls_host_match1:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    test rbp, rbp
    jz .no
    test r13, r13
    jz .no
    cmp byte [r12], '*'
    jne .exact
    cmp r13, 3
    jb .no
    cmp byte [r12 + 1], '.'
    jne .no
    mov ecx, 2
.wscan:
    cmp rcx, r13
    jae .ws_ok
    cmp byte [r12 + rcx], '*'
    je .no
    inc rcx
    jmp .wscan
.ws_ok:
    xor r14d, r14d
.finddot:
    cmp r14, rbp
    jae .no
    cmp byte [rbx + r14], '.'
    je .gotdot
    inc r14
    jmp .finddot
.gotdot:
    test r14, r14
    jz .no
    mov rax, rbp
    sub rax, r14
    mov rcx, r13
    dec rcx
    cmp rax, rcx
    jne .no
    lea rdi, [rbx + r14]
    lea rsi, [r12 + 1]
    mov rdx, rcx
    call tls_memcasecmp
    jmp .done
.exact:
    cmp rbp, r13
    jne .no
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call tls_memcasecmp
    jmp .done
.no:
    mov eax, 1
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

HM_HOST      = 0
HM_HOSTLEN   = 8
HM_CI        = 16
HM_P         = 24
HM_END       = 32
HM_Q         = 40
HM_QEND      = 48
HM_NEXT      = 56
HM_TMP       = 64
HM_TMP2      = 72
HM_FRAME     = 88

; tls_hostname_match - match the caller hostname against the leaf certificate.
; in: RDI = certificate info, RSI = host, RDX = hostlen
; out: EAX = 0 match, 1 no match
tls_hostname_match:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, HM_FRAME
    mov [rsp + HM_HOST], rsi
    mov [rsp + HM_HOSTLEN], rdx
    mov [rsp + HM_CI], rdi
    test rdx, rdx
    jz .no
    cmp dword [rdi + CI_HASSAN], 0
    je .cn
    ; SAN: extension value contains SEQUENCE OF GeneralName
    mov rax, [rdi + CI_SANPTR]
    mov rcx, [rdi + CI_SANLEN]
    mov rdi, rax
    lea rsi, [rax + rcx]
    call tls_der_next
    test rax, rax
    jz .no
    cmp r8b, 0x30
    jne .no
    mov [rsp + HM_P], rax
    lea rcx, [rax + rdx]
    mov [rsp + HM_END], rcx
.san_loop:
    mov rax, [rsp + HM_P]
    cmp rax, [rsp + HM_END]
    jae .no
    mov rdi, rax
    mov rsi, [rsp + HM_END]
    call tls_der_next
    test rax, rax
    jz .no
    mov [rsp + HM_NEXT], rcx
    cmp r8b, 0x82
    jne .san_cont
    mov rdi, [rsp + HM_HOST]
    mov rsi, [rsp + HM_HOSTLEN]
    mov rcx, rdx
    mov rdx, rax
    call tls_host_match1
    test eax, eax
    jz .match
.san_cont:
    mov rax, [rsp + HM_NEXT]
    mov [rsp + HM_P], rax
    jmp .san_loop
.cn:
    ; CN in subject Name: SEQUENCE of SET of SEQUENCE { OID, value }
    mov rax, [rsp + HM_CI]
    mov rdi, [rax + CI_SUBJECT]
    mov rsi, [rax + CI_SUBJECTLEN]
    add rsi, rdi
    call tls_der_next
    test rax, rax
    jz .no
    cmp r8b, 0x30
    jne .no
    mov [rsp + HM_P], rax
    lea rcx, [rax + rdx]
    mov [rsp + HM_END], rcx
.set_loop:
    mov rax, [rsp + HM_P]
    cmp rax, [rsp + HM_END]
    jae .no
    mov rdi, rax
    mov rsi, [rsp + HM_END]
    call tls_der_next
    test rax, rax
    jz .no
    mov [rsp + HM_NEXT], rcx
    cmp r8b, 0x31
    jne .set_cont
    mov [rsp + HM_Q], rax
    lea rcx, [rax + rdx]
    mov [rsp + HM_QEND], rcx
.attr_loop:
    mov rax, [rsp + HM_Q]
    cmp rax, [rsp + HM_QEND]
    jae .set_cont
    mov rdi, rax
    mov rsi, [rsp + HM_QEND]
    call tls_der_next
    test rax, rax
    jz .no
    mov [rsp + HM_TMP], rcx
    cmp r8b, 0x30
    jne .attr_cont
    mov [rsp + HM_TMP2], rdx
    add [rsp + HM_TMP2], rax
    ; OID
    mov rdi, rax
    mov rsi, [rsp + HM_TMP2]
    call tls_der_next
    test rax, rax
    jz .no
    cmp r8b, 0x06
    jne .attr_cont
    cmp rdx, 3
    jne .attr_cont
    cmp byte [rax], 0x55
    jne .attr_cont
    cmp byte [rax + 1], 0x04
    jne .attr_cont
    cmp byte [rax + 2], 0x03
    jne .attr_cont
    ; value (string tag)
    mov rdi, rcx
    mov rsi, [rsp + HM_TMP2]
    call tls_der_next
    test rax, rax
    jz .no
    cmp r8b, 0x0c
    je .cn_value
    cmp r8b, 0x13
    je .cn_value
    cmp r8b, 0x16
    je .cn_value
    cmp r8b, 0x14
    jne .attr_cont
.cn_value:
    mov rdi, [rsp + HM_HOST]
    mov rsi, [rsp + HM_HOSTLEN]
    mov rcx, rdx
    mov rdx, rax
    call tls_host_match1
    test eax, eax
    jz .match
.attr_cont:
    mov rax, [rsp + HM_TMP]
    mov [rsp + HM_Q], rax
    jmp .attr_loop
.set_cont:
    mov rax, [rsp + HM_NEXT]
    mov [rsp + HM_P], rax
    jmp .set_loop
.match:
    xor eax, eax
    jmp .done
.no:
    mov eax, 1
.done:
    add rsp, HM_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Certificate-info slots.
CP_DER       = 0
CP_END       = 8
CP_CI        = 16
CP_CUR       = 24
CP_TBSS      = 32
CP_TBSLEN    = 40
CP_TBSVAL    = 48
CP_TBSEND    = 56
CP_SIGVAL    = 64
CP_SIGLEN    = 72
CP_ISS       = 80
CP_ISSLEN    = 88
CP_SUB       = 96
CP_SUBLEN    = 104
CP_VAL       = 112
CP_VALEND    = 120
CP_SPKI      = 128
CP_SPKIEND   = 136
CP_TMP       = 144
CP_TMP2      = 152
CP_NEXT      = 160
CP_CRIT      = 168
CP_FRAME     = 232

; tls_cert_parse - parse a DER X.509 certificate into a certificate-info block.
; in:  RDI = certificate DER, RSI = length, RDX = info block (CI_SIZE bytes)
; out: EAX = 0 ok, 1 malformed/unsupported
tls_cert_parse:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, CP_FRAME
    test rdi, rdi
    jz .bad0
    test rsi, rsi
    jz .bad0
    test rdx, rdx
    jz .bad0
    mov [rsp + CP_DER], rdi
    lea rax, [rdi + rsi]
    mov [rsp + CP_END], rax
    mov [rsp + CP_CI], rdx
    mov rbx, rdx
    mov rdi, rbx
    mov esi, CI_SIZE
    mov rcx, rsi
    xor eax, eax
    rep stosb
    ; certificate SEQUENCE
    mov rdi, [rsp + CP_DER]
    mov rsi, [rsp + CP_END]
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    cmp rcx, [rsp + CP_END]
    jne .bad
    mov r12, rax
    mov rbp, rax
    add rbp, rdx
    ; tbsCertificate
    mov rdi, r12
    mov rsi, rbp
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    mov [rsp + CP_TBSS], r12
    mov r14, rax
    mov [rsp + CP_TBSVAL], rax
    lea rax, [rax + rdx]
    mov [rsp + CP_TBSEND], rax
    mov r15, rax
    mov rax, rcx
    sub rax, r12
    mov [rsp + CP_TBSLEN], rax
    mov r13, rcx
    ; signatureAlgorithm
    mov rdi, r13
    mov rsi, rbp
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    mov r13, rcx
    lea rsi, [rax + rdx]
    mov rdi, rax
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x06
    jne .bad
    cmp rdx, 3
    jne .alg_ec
    cmp byte [rax], 0x2b
    jne .alg_ec
    cmp byte [rax + 1], 0x65
    jne .alg_ec
    cmp byte [rax + 2], 0x70
    jne .alg_ec
    mov dword [rbx + CI_SIGALG], SIGALG_ED25519
    jmp .alg_done
.alg_ec:
    cmp rdx, 8
    jne .alg_rsa
    mov rdi, rax
    lea rsi, [oid_ecdsa_sha256]
    mov edx, 8
    call crypto_ct_memcmp
    test eax, eax
    jnz .bad
    mov dword [rbx + CI_SIGALG], SIGALG_ECDSA256
    jmp .alg_done
.alg_rsa:
    cmp rdx, 9
    jne .bad
    push rax
    mov rdi, rax
    lea rsi, [oid_rsa_sha256]
    mov edx, 9
    call crypto_ct_memcmp
    pop rdi
    test eax, eax
    jz .alg_rsa_pkcs
    lea rsi, [oid_rsa_pss]
    mov edx, 9
    call crypto_ct_memcmp
    test eax, eax
    jnz .bad
    mov dword [rbx + CI_SIGALG], SIGALG_RSA_PSS
    jmp .alg_done
.alg_rsa_pkcs:
    mov dword [rbx + CI_SIGALG], SIGALG_RSA_PKCS1
.alg_done:
    ; signatureValue BIT STRING
    mov rdi, r13
    mov rsi, rbp
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x03
    jne .bad
    cmp rdx, 1
    jbe .bad
    cmp byte [rax], 0
    jne .bad
    inc rax
    dec rdx
    mov [rsp + CP_SIGVAL], rax
    mov [rsp + CP_SIGLEN], rdx
    cmp rcx, rbp
    jne .bad
    ; optional version [0]
    cmp byte [r14], 0xa0
    jne .no_version
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    mov r14, rcx
.no_version:
    ; serialNumber
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x02
    jne .bad
    mov r14, rcx
    ; signature AlgorithmIdentifier
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    mov r14, rcx
    ; issuer
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    mov [rsp + CP_ISS], r14
    mov rax, rcx
    sub rax, r14
    mov [rsp + CP_ISSLEN], rax
    mov r14, rcx
    ; validity
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    mov [rsp + CP_VAL], rax
    lea rcx, [rax + rdx]
    mov [rsp + CP_VALEND], rcx
    ; notBefore
    mov rdi, rax
    mov rsi, rcx
    call tls_der_next
    test rax, rax
    jz .bad
    mov r13, rcx
    cmp r8b, 0x17
    je .nb_tag_ok
    cmp r8b, 0x18
    jne .bad
.nb_tag_ok:
    mov rdi, rax
    mov rsi, rdx
    movzx edx, r8b
    call tls_time_to_epoch
    cmp rax, -1
    je .bad
    mov [rbx + CI_NB], rax
    ; notAfter
    mov rdi, r13
    mov rsi, [rsp + CP_VALEND]
    call tls_der_next
    test rax, rax
    jz .bad
    mov r13, rcx
    cmp r8b, 0x17
    je .na_tag_ok
    cmp r8b, 0x18
    jne .bad
.na_tag_ok:
    mov rdi, rax
    mov rsi, rdx
    movzx edx, r8b
    call tls_time_to_epoch
    cmp rax, -1
    je .bad
    mov [rbx + CI_NA], rax
    cmp r13, [rsp + CP_VALEND]
    jne .bad
    mov r14, [rsp + CP_VALEND]
    ; subject
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    mov [rsp + CP_SUB], r14
    mov rax, rcx
    sub rax, r14
    mov [rsp + CP_SUBLEN], rax
    mov r14, rcx
    ; subjectPublicKeyInfo
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    mov [rsp + CP_SPKI], rax
    lea rcx, [rax + rdx]
    mov [rsp + CP_SPKIEND], rcx
    mov rdi, rax
    mov rsi, rcx
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    mov [rsp + CP_NEXT], rcx
    mov [rsp + CP_TMP2], rdx
    add [rsp + CP_TMP2], rax
    mov rdi, rax
    mov rsi, [rsp + CP_TMP2]
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x06
    jne .bad
    ; Ed25519 OID
    cmp rdx, 3
    jne .spki_ec
    cmp byte [rax], 0x2b
    jne .spki_ec
    cmp byte [rax + 1], 0x65
    jne .spki_ec
    cmp byte [rax + 2], 0x70
    jne .spki_ec
    mov dword [rbx + CI_PUBTYPE], PUBTYPE_ED25519
    jmp .spki_key
.spki_ec:
    cmp rdx, 7
    jne .spki_rsa
    mov rdi, rax
    lea rsi, [oid_ec_pub]
    mov edx, 7
    call crypto_ct_memcmp
    test eax, eax
    jnz .bad
    ; curve OID prime256v1
    mov rdi, [rsp + CP_TMP2]
    sub rdi, 0
    ; current pointer after algorithm OID is in RCX; but crypto_ct_memcmp
    ; clobbered it, so re-parse from the algorithm value.
    ; (CP_TMP2 holds the algorithm value end; the OID TLV was at the start.)
    ; prime256v1 is the final TLV: parse backwards is not possible; instead
    ; the algorithm value's last 10 bytes are 06 08 2a 86 48 ce 3d 03 01 07.
    mov rax, [rsp + CP_TMP2]
    sub rax, 10
    cmp byte [rax], 0x06
    jne .bad
    cmp byte [rax + 1], 0x08
    jne .bad
    lea rdi, [rax + 2]
    lea rsi, [oid_prime256]
    mov edx, 8
    call crypto_ct_memcmp
    test eax, eax
    jnz .bad
    mov dword [rbx + CI_PUBTYPE], PUBTYPE_P256
    jmp .spki_key
.spki_rsa:
    cmp rdx, 9
    jne .bad
    mov rdi, rax
    lea rsi, [oid_rsa_enc]
    mov edx, 9
    call crypto_ct_memcmp
    test eax, eax
    jnz .bad
    mov dword [rbx + CI_PUBTYPE], PUBTYPE_RSA
.spki_key:
    mov rdi, [rsp + CP_NEXT]
    mov rsi, [rsp + CP_SPKIEND]
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x03
    jne .bad
    cmp rdx, 1
    jbe .bad
    cmp byte [rax], 0
    jne .bad
    inc rax
    dec rdx
    mov [rsp + CP_NEXT], rcx
    cmp dword [rbx + CI_PUBTYPE], PUBTYPE_ED25519
    jne .key_p256
    cmp rdx, 32
    jne .bad
    mov [rbx + CI_PUB], rax
    mov qword [rbx + CI_PUBLEN], 32
    jmp .key_done
.key_p256:
    cmp dword [rbx + CI_PUBTYPE], PUBTYPE_RSA
    je .key_rsa
    cmp rdx, 65
    jne .bad
    cmp byte [rax], 4
    jne .bad
    mov [rbx + CI_PUB], rax
    mov qword [rbx + CI_PUBLEN], 65
    jmp .key_done
.key_rsa:
    ; RSAPublicKey ::= SEQUENCE { modulus INTEGER, exponent INTEGER }
    mov rdi, rax
    lea rsi, [rax + rdx]
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    mov [rsp + 176], rcx
    mov rdi, rax
    mov rsi, rcx
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x02
    jne .bad
    mov rdi, rax
.skip_n:
    test rdx, rdx
    jz .bad
    cmp byte [rdi], 0
    jne .n_sig
    inc rdi
    dec rdx
    jmp .skip_n
.n_sig:
    cmp rdx, 512
    ja .bad
    mov [rbx + CI_RSA_N], rdi
    mov [rbx + CI_RSA_NLEN], rdx
    mov rdi, rcx
    mov rsi, [rsp + 176]
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x02
    jne .bad
    mov rdi, rax
.skip_e:
    test rdx, rdx
    jz .bad
    cmp byte [rdi], 0
    jne .e_sig
    inc rdi
    dec rdx
    jmp .skip_e
.e_sig:
    cmp rdx, 8
    ja .bad
    mov [rbx + CI_RSA_E], rdi
    mov [rbx + CI_RSA_ELEN], rdx
    mov qword [rbx + CI_PUBLEN], 0
.key_done:
    ; extensions
    mov r14, [rsp + CP_NEXT]
    cmp r14, r15
    jae .fields
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0xa3
    jne .bad
    mov r12, rax
    lea r13, [rax + rdx]
    mov rdi, r12
    mov rsi, r13
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    cmp rcx, r13
    jne .bad
    mov r12, rax
    lea r13, [rax + rdx]
.ext_loop:
    cmp r12, r13
    jae .fields
    mov rdi, r12
    mov rsi, r13
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    mov [rsp + CP_NEXT], rcx
    mov r14, rax
    lea r15, [rax + rdx]
    ; extension OID
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x06
    jne .bad
    mov [rsp + CP_TMP], rax
    mov [rsp + CP_TMP2], rdx
    mov r14, rcx
    mov dword [rsp + CP_CRIT], 0
    cmp r14, r15
    jae .bad
    cmp byte [r14], 0x01
    jne .no_crit
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x01
    jne .bad
    cmp byte [rax], 0
    je .crit_false
    mov dword [rsp + CP_CRIT], 1
.crit_false:
    mov r14, rcx
.no_crit:
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x04
    jne .bad
    mov r14, rax
    lea r15, [rax + rdx]
    ; basicConstraints
    cmp qword [rsp + CP_TMP2], 3
    jne .ext_san
    mov rdi, [rsp + CP_TMP]
    lea rsi, [oid_bc]
    mov edx, 3
    call crypto_ct_memcmp
    test eax, eax
    jnz .ext_san
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    mov r14, rax
    lea r15, [rax + rdx]
    cmp r14, r15
    jae .ext_next
    cmp byte [r14], 0x01
    jne .ext_next
    mov rdi, r14
    mov rsi, r15
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x01
    jne .bad
    cmp byte [rax], 0
    je .ext_next
    mov dword [rbx + CI_CA], 1
    jmp .ext_next
.ext_san:
    cmp qword [rsp + CP_TMP2], 3
    jne .ext_unknown
    mov rdi, [rsp + CP_TMP]
    lea rsi, [oid_san]
    mov edx, 3
    call crypto_ct_memcmp
    test eax, eax
    jnz .ext_unknown
    mov [rbx + CI_SANPTR], r14
    mov rax, r15
    sub rax, r14
    mov [rbx + CI_SANLEN], rax
    mov dword [rbx + CI_HASSAN], 1
    jmp .ext_next
.ext_unknown:
    ; keyUsage is recognised but not enforced; any other critical extension
    ; makes the certificate unusable.
    cmp qword [rsp + CP_TMP2], 3
    jne .ext_critcheck
    mov rdi, [rsp + CP_TMP]
    lea rsi, [oid_keyusage]
    mov edx, 3
    call crypto_ct_memcmp
    test eax, eax
    jz .ext_next
.ext_critcheck:
    cmp dword [rsp + CP_CRIT], 0
    je .ext_next
    mov dword [rbx + CI_CRITBAD], 1
.ext_next:
    mov r12, [rsp + CP_NEXT]
    jmp .ext_loop
.fields:
    mov rax, [rsp + CP_TBSS]
    mov [rbx + CI_TBS], rax
    mov rax, [rsp + CP_TBSLEN]
    mov [rbx + CI_TBSLEN], rax
    mov rax, [rsp + CP_SIGVAL]
    mov [rbx + CI_SIGPTR], rax
    mov rax, [rsp + CP_SIGLEN]
    mov [rbx + CI_SIGLEN], rax
    mov rax, [rsp + CP_ISS]
    mov [rbx + CI_ISSUER], rax
    mov rax, [rsp + CP_ISSLEN]
    mov [rbx + CI_ISSUERLEN], rax
    mov rax, [rsp + CP_SUB]
    mov [rbx + CI_SUBJECT], rax
    mov rax, [rsp + CP_SUBLEN]
    mov [rbx + CI_SUBJECTLEN], rax
    xor eax, eax
    jmp .done
.bad:
    mov eax, 1
.done:
    add rsp, CP_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad0:
    mov eax, 1
    ret

; tls_verify_sig - verify one certificate-style signature.
; in:  RDI = signature algorithm (SIGALG_*), RSI = public key type,
;      RDX = public key (32-byte Ed25519, or 65-byte 0x04||X||Y P-256),
;      RCX = message, R8 = message length, R9 = signature,
;      R10 = signature length
; out: EAX = 0 valid, 1 invalid
; The curve arithmetic is owned by lib/crypto/asym.asm (ed25519_verify,
; p256_ecdsa_verify); this routine maps the TLS/X.509 encodings onto it.
tls_verify_sig:
    cmp rdi, SIGALG_ED25519
    jne .try_ecdsa
    cmp rsi, PUBTYPE_ED25519
    jne .bad
    ; RFC 8410 3 / RFC 8032 5.1.7: the signature is exactly R || S
    cmp r10, 64
    jne .bad
    mov rdi, rdx
    mov rsi, rcx
    mov rdx, r8
    mov rcx, r9
    jmp ed25519_verify
.try_ecdsa:
    cmp rdi, SIGALG_ECDSA256
    jne .bad
    cmp rsi, PUBTYPE_P256
    jne .bad
    mov rdi, rdx
    mov rsi, rcx
    mov rdx, r8
    mov rcx, r9
    mov r8, r10
    jmp tls_ecdsa_verify
.bad:
    mov eax, 1
    ret

; tls_ecdsa_verify - ECDSA-P256-SHA256 over a message with a DER signature.
; in:  RDI = 65-byte uncompressed public key (0x04 || X || Y), RSI = message,
;      RDX = message length, RCX = DER signature, R8 = signature length
; out: EAX = 0 valid, 1 invalid
; Ecdsa-Sig-Value ::= SEQUENCE { r INTEGER, s INTEGER } (RFC 5480 2.2.3,
; RFC 8446 4.2.3) is decoded into the fixed big-endian r || s form.  The
; [1, n-1] range checks of r and s and the curve-membership check of the key
; belong to p256_ecdsa_verify.  O(message length) for the digest plus one
; verification.
tls_ecdsa_verify:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, 96                 ; [0,32) SHA-256 digest, [32,96) r || s
    mov rbx, rdi
    mov r12, rcx
    mov r13, r8
    cmp byte [rbx], 4
    jne .bad
    mov rdi, rsi
    mov rsi, rdx
    mov rdx, rsp
    mov ecx, [cpu_caps]
    call crypto_sha256
    test eax, eax
    jnz .bad
    ; outer SEQUENCE spanning the whole signature
    mov rdi, r12
    lea rsi, [r12 + r13]
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x30
    jne .bad
    lea r14, [r12 + r13]
    cmp rcx, r14
    jne .bad
    ; r
    mov rdi, rax
    mov rsi, r14
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x02
    jne .bad
    mov rbp, rcx
    lea rdi, [rsp + 32]
    mov rsi, rax
    call tls_der_int32
    test eax, eax
    jnz .bad
    ; s, which must end the SEQUENCE
    mov rdi, rbp
    mov rsi, r14
    call tls_der_next
    test rax, rax
    jz .bad
    cmp r8b, 0x02
    jne .bad
    cmp rcx, r14
    jne .bad
    lea rdi, [rsp + 64]
    mov rsi, rax
    call tls_der_int32
    test eax, eax
    jnz .bad
    lea rdi, [rbx + 1]
    mov rsi, rsp
    lea rdx, [rsp + 32]
    call p256_ecdsa_verify
    jmp .done
.bad:
    mov eax, 1
.done:
    add rsp, 96
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_der_int32 - decode a non-negative, minimally encoded DER INTEGER
; (X.690 8.3.2) of at most 32 significant bytes into a 32-byte big-endian
; field.
; in:  RDI = 32-byte output, RSI = value, RDX = value length
; out: EAX = 0, or 1 when negative, non-minimal or wider than 32 bytes
tls_der_int32:
    test rdx, rdx
    jz .bad
    test byte [rsi], 0x80
    jnz .bad
    cmp byte [rsi], 0
    jne .wide
    cmp rdx, 1
    je .wide
    test byte [rsi + 1], 0x80
    jz .bad
    inc rsi
    dec rdx
.wide:
    cmp rdx, 32
    ja .bad
    mov rcx, 32
    sub rcx, rdx
    xor eax, eax
    rep stosb
    mov rcx, rdx
    rep movsb
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; tls_cert_verify_now - verify a server CertificateVerify signature.
; in:  RDI = context, RSI = signature scheme, RDX = signature,
;      RCX = signature length, R8 = transcript hash
; out: EAX = 0 valid, 1 invalid
tls_cert_verify_now:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 168
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    ; scheme must match the leaf key type
    cmp ebp, SIGALG_ED25519
    jne .check_ec
    cmp dword [rbx + TC_LEAF_PUBTYPE], PUBTYPE_ED25519
    jne .bad
    jmp .scheme_ok
.check_ec:
    cmp ebp, SIGALG_ECDSA256
    jne .check_rsa
    cmp dword [rbx + TC_LEAF_PUBTYPE], PUBTYPE_P256
    jne .bad
    jmp .scheme_ok
.check_rsa:
    cmp ebp, SIGALG_RSA_PSS
    jne .bad
    cmp dword [rbx + TC_LEAF_PUBTYPE], PUBTYPE_RSA
    jne .bad
.scheme_ok:
    mov rdi, rsp
    mov esi, 64
    mov al, 0x20
    mov rcx, 64
.fill_space:
    mov [rdi + rcx - 1], al
    dec rcx
    jnz .fill_space
    lea rdi, [rsp + 64]
    lea rsi, [cv_label]
    mov edx, 33
    mov rcx, rdx
    rep movsb
    mov byte [rsp + 97], 0
    lea rdi, [rsp + 98]
    mov rsi, r14
    mov edx, 32
    mov rcx, rdx
    rep movsb
    cmp dword [rbx + TC_LEAF_PUBTYPE], PUBTYPE_RSA
    je .verify_rsa
    mov rdi, rbp
    mov rsi, [rbx + TC_LEAF_PUBTYPE]
    lea rdx, [rbx + TC_LEAF_PUB]
    mov rcx, rsp
    mov r8d, 130
    mov r9, r12
    mov r10, r13
    call tls_verify_sig
    jmp .done
.verify_rsa:
    lea rdi, [rbx + TC_RSA_N]
    mov rsi, [rbx + TC_RSA_NLEN]
    lea rdx, [rbx + TC_RSA_E]
    mov rcx, [rbx + TC_RSA_ELEN]
    mov r8, rsp
    mov r9d, 130
    sub rsp, 24
    mov [rsp], r12
    mov [rsp + 8], r13
    call rsa_pss_sha256_verify
    add rsp, 24
    jmp .done
.bad:
    mov eax, 1
.done:
    add rsp, 168
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_verify_chain - validate a peer certificate chain.
; in:  RDI = context, RSI = array of DER pointers, RDX = array of lengths,
;      RCX = count (1..TLS_MAX_CERTS), R8 = hostname, R9 = hostname length,
;      R10 = wall-clock time in seconds since the Unix epoch (0 = unknown)
; out: EAX = 0 valid, 1 invalid
; The last certificate must be byte-identical to the caller's trust anchor
; (TC_ANCHOR_PTR/TC_ANCHOR_LEN).  An unknown wall clock fails validation.
; Frame: TLS_MAX_CERTS parsed CI records, then the wall clock, the loop index
; and the RSA link's signature algorithm.
CV_TIME         = TLS_MAX_CERTS * CI_SIZE
CV_IDX          = CV_TIME + 8
CV_ALG          = CV_TIME + 16
CV_FRAME        = (CV_ALG + 8 + 15) and not 15
tls_verify_chain:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, CV_FRAME
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    mov r15, r9
    mov [rsp + CV_TIME], r10
    test r10, r10
    jz .bad
    test r13, r13
    jz .bad
    cmp r13, TLS_MAX_CERTS
    ja .bad
    ; parse every certificate
    mov qword [rsp + CV_IDX], 0
.parse_loop:
    mov rax, [rsp + CV_IDX]
    cmp rax, r13
    jae .parsed
    imul rdx, rax, CI_SIZE
    add rdx, rsp
    mov rsi, [r12 + rax*8]
    mov rdi, [rbp + rax*8]
    call tls_cert_parse
    test eax, eax
    jnz .bad
    inc qword [rsp + CV_IDX]
    jmp .parse_loop
.parsed:
    ; validity and structural checks.  P-256 keys are validated on use:
    ; p256_ecdsa_verify rejects off-curve keys, and the anchor's own key is
    ; never used (the anchor is matched byte for byte).
    mov qword [rsp + CV_IDX], 0
.check_loop:
    mov rax, [rsp + CV_IDX]
    cmp rax, r13
    jae .chain_links
    imul rdi, rax, CI_SIZE
    add rdi, rsp
    mov rcx, [rsp + CV_TIME]
    cmp rcx, [rdi + CI_NB]
    jb .bad
    cmp rcx, [rdi + CI_NA]
    ja .bad
    cmp dword [rdi + CI_CRITBAD], 0
    jne .bad
    inc qword [rsp + CV_IDX]
    jmp .check_loop
.chain_links:
    ; leaf hostname
    mov rdi, rsp
    mov rsi, r14
    mov rdx, r15
    call tls_hostname_match
    test eax, eax
    jnz .bad
    ; issuer/subject linkage and signatures
    mov qword [rsp + CV_IDX], 0
.link_loop:
    mov rax, [rsp + CV_IDX]
    lea rcx, [r13 - 1]
    cmp rax, rcx
    jae .trust
    imul rdi, rax, CI_SIZE
    add rdi, rsp
    lea rsi, [rdi + CI_SIZE]
    ; issuer == next subject
    mov rdx, [rdi + CI_SIZE + CI_SUBJECT]
    mov rcx, [rdi + CI_SIZE + CI_SUBJECTLEN]
    mov rsi, [rdi + CI_ISSUERLEN]
    mov rdi, [rdi + CI_ISSUER]
    call tls_der_eq
    test eax, eax
    jnz .bad
    ; issuer must be a CA
    mov rax, [rsp + CV_IDX]
    imul rdi, rax, CI_SIZE
    add rdi, rsp
    cmp dword [rdi + CI_SIZE + CI_CA], 0
    je .bad
    ; verify signature
    mov rax, [rsp + CV_IDX]
    imul rsi, rax, CI_SIZE
    add rsi, rsp
    mov rdi, [rsi + CI_SIGALG]
    mov rdx, [rsi + CI_SIZE + CI_PUB]
    mov rcx, [rsi + CI_TBS]
    mov r8, [rsi + CI_TBSLEN]
    mov r9, [rsi + CI_SIGPTR]
    mov r10, [rsi + CI_SIGLEN]
    mov r11, [rsi + CI_SIZE + CI_PUBTYPE]
    cmp r11, PUBTYPE_RSA
    je .link_rsa
    mov rsi, r11
    call tls_verify_sig
    test eax, eax
    jnz .bad
    jmp .link_next
.link_rsa:
    mov rax, [rsi + CI_SIGALG]
    mov [rsp + CV_ALG], rax
    mov r8, [rsi + CI_TBS]
    mov r9, [rsi + CI_TBSLEN]
    mov r11, [rsi + CI_SIGPTR]
    mov r10, [rsi + CI_SIGLEN]
    add rsi, CI_SIZE
    mov rdi, [rsi + CI_RSA_N]
    mov rdx, [rsi + CI_RSA_E]
    mov rcx, [rsi + CI_RSA_ELEN]
    mov rsi, [rsi + CI_RSA_NLEN]
    sub rsp, 24
    mov [rsp], r11
    mov [rsp + 8], r10
    mov rax, [rsp + 24 + CV_ALG]
    cmp rax, SIGALG_RSA_PSS
    je .link_rsa_pss
    call rsa_pkcs1_v15_verify
    jmp .link_rsa_done
.link_rsa_pss:
    call rsa_pss_sha256_verify
.link_rsa_done:
    add rsp, 24
    test eax, eax
    jnz .bad
.link_next:
    inc qword [rsp + CV_IDX]
    jmp .link_loop
.trust:
    ; the chain must end in the caller-selected trust anchor
    mov rcx, r13
    dec rcx
    mov rdx, [r12 + rcx*8]
    test rdx, rdx
    jz .bad
    cmp rdx, [rbx + TC_ANCHOR_LEN]
    jne .bad
    mov rdi, [rbp + rcx*8]
    mov rsi, [rbx + TC_ANCHOR_PTR]
    call crypto_ct_memcmp
    test eax, eax
    jnz .bad
    xor eax, eax
    jmp .done
.bad:
    mov eax, 1
.done:
    add rsp, CV_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
cv_label:
    db 'TLS 1.3, server CertificateVerify'
oid_ed25519:
    db 0x2b, 0x65, 0x70
oid_ec_pub:
    db 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01
oid_prime256:
    db 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07
oid_ecdsa_sha256:
    db 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02
oid_rsa_enc:
    db 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01
oid_rsa_sha256:
    db 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b
oid_rsa_pss:
    db 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0a
oid_bc:
    db 0x55, 0x1d, 0x13
oid_san:
    db 0x55, 0x1d, 0x11
oid_keyusage:
    db 0x55, 0x1d, 0x0f

section '.text' executable
; ================================================== TLS protocol layer ===

; ---------------------------------------------------------- I/O requests ---
;
; The library never calls a transport.  Records to send are sealed into the
; context output queue (TC_OUT_BUF); received bytes are requested one record
; piece at a time (the 5-byte header into TC_IN_HDR, then the body into
; TC_REC_BUF), so the caller never reads past a record boundary and no
; second input buffer is needed.  A public call that cannot progress returns
; TLS_NEED_IO after tls_io_request has published exactly one span in
; TC_IO_OP / TC_IO_PTR / TC_IO_LEN.  The caller moves bytes for that span,
; reports the count with tls_io_done and repeats the call.  Queued output is
; always requested before more input, which preserves flight order.

; tls_io_request - publish the next I/O span.
; in: RDI = ctx; out: EAX = TLS_NEED_IO
tls_io_request:
    mov eax, [rdi + TC_OUT_OFF]
    mov ecx, [rdi + TC_OUT_LEN]
    cmp eax, ecx
    jae .recv
    sub ecx, eax
    lea rdx, [rdi + TC_OUT_BUF + rax]
    mov [rdi + TC_IO_PTR], rdx
    mov [rdi + TC_IO_LEN], ecx
    mov dword [rdi + TC_IO_OP], TLS_IO_SEND
    mov eax, TLS_NEED_IO
    ret
.recv:
    mov eax, [rdi + TC_IN_LEN]
    cmp eax, TLS_HEADER_LEN
    jae .body
    lea rdx, [rdi + TC_IN_HDR + rax]
    mov ecx, TLS_HEADER_LEN
    sub ecx, eax
    jmp .publish
.body:
    ; the header has been validated by tls_recv_record
    movzx ecx, byte [rdi + TC_IN_HDR + 3]
    shl ecx, 8
    movzx edx, byte [rdi + TC_IN_HDR + 4]
    or ecx, edx
    sub eax, TLS_HEADER_LEN
    sub ecx, eax
    lea rdx, [rdi + TC_REC_BUF + rax]
.publish:
    mov [rdi + TC_IO_PTR], rdx
    mov [rdi + TC_IO_LEN], ecx
    mov dword [rdi + TC_IO_OP], TLS_IO_RECV
    mov eax, TLS_NEED_IO
    ret

; tls_io_done - report the bytes moved for the published I/O span.
; in:  RDI = ctx, RSI = byte count, at most TC_IO_LEN.  A receive count of 0
;      reports end of stream; a send count must be at least 1 (a transport
;      that cannot send abandons the connection instead).
; out: EAX = 0, or TLS_E_ARGS without an outstanding request or for an
;      out-of-range count
tls_io_done:
    test rdi, rdi
    jz .args
    cmp dword [rdi + TC_MAGIC], TLS_CTX_MAGIC
    jne .args
    mov ecx, [rdi + TC_IO_LEN]
    cmp rsi, rcx
    ja .args
    mov eax, [rdi + TC_IO_OP]
    cmp eax, TLS_IO_SEND
    je .sent
    cmp eax, TLS_IO_RECV
    jne .args
    test rsi, rsi
    jnz .received
    or dword [rdi + TC_FLAGS], TLS_F_EOF
    jmp .clear
.received:
    add [rdi + TC_IN_LEN], esi
    jmp .clear
.sent:
    test rsi, rsi
    jz .args
    mov eax, [rdi + TC_OUT_OFF]
    add eax, esi
    cmp eax, [rdi + TC_OUT_LEN]
    jb .partial
    xor eax, eax
    mov [rdi + TC_OUT_LEN], eax
.partial:
    mov [rdi + TC_OUT_OFF], eax
.clear:
    mov dword [rdi + TC_IO_OP], 0
    xor eax, eax
    ret
.args:
    mov eax, TLS_E_ARGS
    ret

; ---------------------------------------------------------- record layer ---

; tls_nonce - build the per-record nonce (iv XOR sequence).
; in: RDI = ctx, ESI = 1 for write / 0 for read, RDX = 12-byte output
tls_nonce:
    test esi, esi
    jz .read
    lea rax, [rdi + TC_CLIENT_IV]
    mov r8, [rdi + TC_SEQ_SEND]
    jmp .have
.read:
    lea rax, [rdi + TC_SERVER_IV]
    mov r8, [rdi + TC_SEQ_RECV]
.have:
    mov r9, [rax]
    mov [rdx], r9
    mov r9d, [rax + 8]
    mov [rdx + 8], r9d
    bswap r8
    xor [rdx + 4], r8
    ret


; tls_aead - seal or open one record body with the installed traffic key.
; in:  RDI = ctx, ESI = 1 seal (client write key) / 0 open (server read key),
;      RDX = source, RCX = length at the source (excluding the tag),
;      R8 = destination, R9 = AEAD_EXTRA (seal: AEAD_EXTRA_PRESENT | inner
;      content type; open: 0), R10 = 5-byte AAD (the record header)
; out: EAX = 0, 1 invalid, 2 authentication failure
; Seal writes the ciphertext of source || inner type and then the tag to the
; destination; open reads the tag after the source.  The nonce is built in
; this frame, so the source may be any context scratch (TC_TMP, TC_TMP2).
tls_aead:
    push rbx
    push rbp
    sub rsp, 24
    mov rbx, rdi
    mov ebp, esi
    lea rax, [rbx + TC_AEAD]
    mov [rax + AEAD_SRC], rdx
    mov [rax + AEAD_LEN], rcx
    mov [rax + AEAD_DST], r8
    mov [rax + AEAD_EXTRA], r9
    mov r11d, [cpu_caps]
    mov [rax + AEAD_CAPS], r11d     ; ChaCha20's eight-block kernel
    mov [rax + AEAD_AAD], r10
    mov qword [rax + AEAD_AAD_LEN], TLS_HEADER_LEN
    mov [rax + AEAD_NONCE], rsp
    mov qword [rax + AEAD_NONCE_LEN], 12
    mov rdi, rbx
    mov esi, ebp
    mov rdx, rsp
    call tls_nonce
    lea rdi, [rbx + TC_AEAD]
    mov eax, [rbx + TC_CIPHER]
    cmp eax, TLS_CIPHER_CHACHA
    je .chacha
    cmp eax, TLS_CIPHER_AES128
    je .aes
    mov eax, 1
    jmp .done
.chacha:
    lea rcx, [rbx + TC_SERVER_KEY]
    lea rdx, [rbx + TC_CLIENT_KEY]
    test ebp, ebp
    cmovnz rcx, rdx
    mov [rdi + AEAD_KEY], rcx
    test ebp, ebp
    jz .chacha_open
    call crypto_chacha20_poly1305_seal
    jmp .done
.chacha_open:
    call crypto_chacha20_poly1305_open
    jmp .done
.aes:
    lea rcx, [rbx + TC_SERVER_GCM]
    lea rdx, [rbx + TC_CLIENT_GCM]
    test ebp, ebp
    cmovnz rcx, rdx
    mov [rdi + AEAD_KEY], rcx
    test ebp, ebp
    jz .aes_open
    call crypto_aes_gcm_seal
    jmp .done
.aes_open:
    call crypto_aes_gcm_open
.done:
    add rsp, 24
    pop rbp
    pop rbx
    ret

; tls_gcm_key - expand one direction's AES-128-GCM traffic key into its
; context (TC_CLIENT_GCM / TC_SERVER_GCM) once per key installation; no-op
; for ChaCha20-Poly1305, whose 32-byte key is used directly.
; in:  RDI = ctx, ESI = 0 client/write, 1 server/read
; out: EAX = 0 or 1
tls_gcm_key:
    cmp dword [rdi + TC_CIPHER], TLS_CIPHER_AES128
    jne .none
    lea rax, [rdi + TC_CLIENT_KEY]
    lea rdx, [rdi + TC_CLIENT_GCM]
    test esi, esi
    jz .go
    lea rax, [rdi + TC_SERVER_KEY]
    lea rdx, [rdi + TC_SERVER_GCM]
.go:
    mov rdi, rax
    mov esi, 128
    jmp crypto_aes_gcm_init
.none:
    xor eax, eax
    ret

; tls_send_record - queue one content type, fragmenting at the record limit.
; in:  RDI = ctx, ESI = content type, RDX = data, RCX = length
; out: EAX = 0 or a TLS_E_* code (TLS_E_OVERFLOW when TC_OUT_BUF is full)
; Protected records are sealed straight from the caller's data into the
; queue: the AEAD reads the payload and appends the inner content type
; itself (AEAD_EXTRA), so the plaintext is never staged.
tls_send_record:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov ebp, esi
    mov r12, rdx
    mov r13, rcx
    test dword [rbx + TC_FLAGS], TLS_F_CLOSE_SENT
    jnz .state
.loop:
    test r13, r13
    jz .ok
    mov r14, r13
    cmp r14, TLS_REC_PLAIN_MAX
    jbe .chunk
    mov r14, TLS_REC_PLAIN_MAX
.chunk:
    mov r15d, [rbx + TC_OUT_LEN]
    test dword [rbx + TC_FLAGS], TLS_F_ENC_WRITE
    jz .plain
    ; sequence must not wrap
    mov rax, [rbx + TC_SEQ_SEND]
    cmp rax, -1
    je .overflow
    lea rax, [r15 + r14 + TLS_HEADER_LEN + 1 + TLS_TAG_LEN]
    cmp rax, TLS_OUT_MAX
    ja .overflow
    lea r15, [rbx + TC_OUT_BUF + r15]
    ; outer header: application_data, length chunk + type + tag
    mov byte [r15], TLS_CT_APPDATA
    mov byte [r15 + 1], 3
    mov byte [r15 + 2], 3
    lea rdi, [r15 + 3]
    lea esi, [r14 + 1 + TLS_TAG_LEN]
    call tls_store_u16
    mov rdi, rbx
    mov esi, 1
    mov rdx, r12
    mov rcx, r14
    lea r8, [r15 + TLS_HEADER_LEN]
    movzx r9d, bpl
    or r9d, AEAD_EXTRA_PRESENT
    mov r10, r15
    call tls_aead
    test eax, eax
    jnz .crypto
    inc qword [rbx + TC_SEQ_SEND]
    lea eax, [r14 + TLS_HEADER_LEN + 1 + TLS_TAG_LEN]
    add [rbx + TC_OUT_LEN], eax
    jmp .advance
.plain:
    cmp ebp, TLS_CT_APPDATA
    je .state
    lea rax, [r15 + r14 + TLS_HEADER_LEN]
    cmp rax, TLS_OUT_MAX
    ja .overflow
    lea r15, [rbx + TC_OUT_BUF + r15]
    mov [r15], bpl
    mov byte [r15 + 1], 3
    mov byte [r15 + 2], 3
    lea rdi, [r15 + 3]
    mov esi, r14d
    call tls_store_u16
    lea rdi, [r15 + TLS_HEADER_LEN]
    mov rsi, r12
    mov rdx, r14
    mov rcx, rdx
    rep movsb
    lea eax, [r14 + TLS_HEADER_LEN]
    add [rbx + TC_OUT_LEN], eax
.advance:
    add r12, r14
    sub r13, r14
    jmp .loop
.ok:
    xor eax, eax
    jmp .done
.state:
    mov eax, TLS_E_STATE
    jmp .done
.overflow:
    mov eax, TLS_E_OVERFLOW
    jmp .done
.crypto:
    mov eax, TLS_E_CRYPTO
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_recv_record - assemble, validate and open one record.
; in:  RDI = ctx
; out: RAX = payload pointer (in TC_REC_BUF), RDX = payload length,
;      ECX = content type; or RAX = 0 and EDX = TLS_NEED_IO (the next record
;      piece is needed, see tls_io_request) or a TLS_E_* code.
; The header is validated as soon as its five bytes are present, so a
; malformed, over-long or sequence-exhausted record fails before its body
; is requested.
tls_recv_record:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    cmp dword [rbx + TC_IN_LEN], TLS_HEADER_LEN
    jb .need
    movzx ebp, byte [rbx + TC_IN_HDR]
    cmp byte [rbx + TC_IN_HDR + 1], 3
    jne .record
    cmp byte [rbx + TC_IN_HDR + 2], 3
    jne .record
    lea rdi, [rbx + TC_IN_HDR + 3]
    call tls_load_u16
    mov r12d, eax
    cmp r12d, 1
    jb .record
    cmp r12d, TLS_REC_CIPHER_MAX
    ja .record
    test dword [rbx + TC_FLAGS], TLS_F_ENC_READ
    jz .plain_hdr
    cmp ebp, TLS_CT_CCS
    jne .enc_hdr
    test dword [rbx + TC_FLAGS], TLS_F_HS_DONE
    jnz .record
    cmp r12d, 1
    jne .record
    jmp .have_hdr
.enc_hdr:
    cmp ebp, TLS_CT_APPDATA
    jne .record
    cmp r12d, 17
    jb .record
    mov rax, [rbx + TC_SEQ_RECV]
    cmp rax, -1
    je .overflow
    jmp .have_hdr
.plain_hdr:
    cmp ebp, TLS_CT_APPDATA
    je .record
    cmp ebp, TLS_CT_CCS
    je .plain_len
    cmp ebp, TLS_CT_ALERT
    je .plain_len
    cmp ebp, TLS_CT_HANDSHAKE
    jne .record
.plain_len:
    cmp r12d, TLS_REC_PLAIN_MAX
    ja .record
.have_hdr:
    mov eax, [rbx + TC_IN_LEN]
    sub eax, TLS_HEADER_LEN
    cmp eax, r12d
    jb .need
    ; complete: the next call starts a new record
    mov dword [rbx + TC_IN_LEN], 0
    test dword [rbx + TC_FLAGS], TLS_F_ENC_READ
    jz .plain
    cmp ebp, TLS_CT_CCS
    jne .enc_app
    cmp byte [rbx + TC_REC_BUF], 1
    jne .record
    lea rax, [rbx + TC_REC_BUF]
    xor edx, edx
    mov ecx, TLS_CT_CCS
    jmp .done
.enc_app:
    mov r13, r12
    sub r13, TLS_TAG_LEN
    mov rdi, rbx
    xor esi, esi
    lea rdx, [rbx + TC_REC_BUF]
    mov rcx, r13
    mov r8, rdx
    xor r9d, r9d
    lea r10, [rbx + TC_IN_HDR]
    call tls_aead
    test eax, eax
    jz .decrypted
    jmp .crypto
.decrypted:
    ; strip zero padding (RFC 8446 5.4): the content type is the last
    ; non-zero byte
.unpad:
    test r13, r13
    jz .record
    movzx ecx, byte [rbx + TC_REC_BUF + r13 - 1]
    dec r13
    test ecx, ecx
    jz .unpad
    cmp ecx, TLS_CT_CCS
    je .record
    cmp ecx, TLS_CT_ALERT
    je .inner_ok
    cmp ecx, TLS_CT_HANDSHAKE
    je .inner_ok
    cmp ecx, TLS_CT_APPDATA
    jne .record
    test dword [rbx + TC_FLAGS], TLS_F_HS_DONE
    jz .record
.inner_ok:
    inc qword [rbx + TC_SEQ_RECV]
    lea rax, [rbx + TC_REC_BUF]
    mov rdx, r13
    jmp .done
.plain:
    lea rax, [rbx + TC_REC_BUF]
    mov rdx, r12
    mov ecx, ebp
    jmp .done
.need:
    test dword [rbx + TC_FLAGS], TLS_F_EOF
    jnz .eof
    xor eax, eax
    mov edx, TLS_NEED_IO
    jmp .done
.eof:
    xor eax, eax
    mov edx, TLS_E_IO
    jmp .done
.record:
    xor eax, eax
    mov edx, TLS_E_RECORD
    jmp .done
.crypto:
    xor eax, eax
    mov edx, TLS_E_CRYPTO
    jmp .done
.overflow:
    xor eax, eax
    mov edx, TLS_E_OVERFLOW
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ------------------------------------------------------ handshake bytes ---

; tls_hs_compact - move unread handshake bytes to the front.  tls_hs_fill
; calls it only when the tail lacks room for the next record.
tls_hs_compact:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, [rbx + TC_HS_OFF]
    mov r13d, [rbx + TC_HS_LEN]
    sub r13d, r12d
    test r13d, r13d
    jz .reset
    lea rdi, [rbx + TC_HS_BUF]
    lea rsi, [rbx + TC_HS_BUF]
    add rsi, r12
    mov edx, r13d
    mov rcx, rdx
    rep movsb
    mov [rbx + TC_HS_LEN], r13d
    mov dword [rbx + TC_HS_OFF], 0
    jmp .done
.reset:
    mov dword [rbx + TC_HS_LEN], 0
    mov dword [rbx + TC_HS_OFF], 0
.done:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret

; tls_hs_fill - append one handshake record.
; in: RDI = ctx; out: EAX = 0 or error
tls_hs_fill:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
.loop:
    mov rdi, rbx
    call tls_recv_record
    test rax, rax
    jz .recv_err
    mov r12, rax
    mov r13d, edx
    mov ebp, ecx
    cmp ebp, TLS_CT_HANDSHAKE
    je .append
    cmp ebp, TLS_CT_ALERT
    jne .not_alert
    cmp r13d, 2
    jne .hs_err
    mov eax, TLS_E_HANDSHAKE
    jmp .done
.not_alert:
    cmp ebp, TLS_CT_CCS
    je .loop
    mov eax, TLS_E_HANDSHAKE
    jmp .done
.append:
    ; compact only when the tail cannot take this record
    mov eax, [rbx + TC_HS_LEN]
    add eax, r13d
    cmp eax, TLS_HS_MAX
    jbe .copy
    mov rdi, rbx
    call tls_hs_compact
    mov eax, [rbx + TC_HS_LEN]
    add eax, r13d
    cmp eax, TLS_HS_MAX
    ja .overflow
.copy:
    lea rdi, [rbx + TC_HS_BUF]
    mov eax, [rbx + TC_HS_LEN]
    add rdi, rax
    mov rsi, r12
    mov edx, r13d
    mov rcx, rdx
    rep movsb
    add dword [rbx + TC_HS_LEN], r13d
    xor eax, eax
    jmp .done
.overflow:
    mov eax, TLS_E_OVERFLOW
    jmp .done
.recv_err:
    mov eax, edx
    jmp .done
.hs_err:
    mov eax, TLS_E_HANDSHAKE
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_hs_read - obtain the next complete handshake message.
; out: EAX = 0; TC_MSG_TYPE/LEN/PTR describe the message.
tls_hs_read:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
.loop:
    mov r12d, [rbx + TC_HS_LEN]
    sub r12d, [rbx + TC_HS_OFF]
    cmp r12d, 4
    jb .fill
    lea r13, [rbx + TC_HS_BUF]
    mov eax, [rbx + TC_HS_OFF]
    add r13, rax
    movzx ebp, byte [r13]
    lea rdi, [r13 + 1]
    call tls_load_u24
    mov r14d, eax
    cmp r14d, TLS_HS_MAX - 4
    ja .overflow
    mov r12d, [rbx + TC_HS_LEN]
    sub r12d, [rbx + TC_HS_OFF]
    lea eax, [r14 + 4]
    cmp r12d, eax
    jb .fill
    mov [rbx + TC_MSG_TYPE], ebp
    mov [rbx + TC_MSG_LEN], r14d
    lea rax, [r13 + 4]
    mov [rbx + TC_MSG_PTR], rax
    xor eax, eax
    jmp .done
.fill:
    mov rdi, rbx
    call tls_hs_fill
    test eax, eax
    jnz .done
    jmp .loop
.overflow:
    mov eax, TLS_E_OVERFLOW
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_hs_advance - consume the current handshake message.
tls_hs_advance:
    push rbx
    mov rbx, rdi
    mov eax, [rbx + TC_MSG_LEN]
    add eax, 4
    add [rbx + TC_HS_OFF], eax
    mov eax, [rbx + TC_HS_OFF]
    cmp eax, [rbx + TC_HS_LEN]
    jb .done
    mov dword [rbx + TC_HS_OFF], 0
    mov dword [rbx + TC_HS_LEN], 0
.done:
    xor eax, eax
    pop rbx
    ret

; tls_transcript_update - absorb handshake bytes into the transcript.
; in: RDI = ctx, RSI = data, RDX = length
tls_transcript_update:
    add rdi, TC_SHA
    jmp crypto_sha256_update

; tls_transcript_hash - finalise a copy of the transcript.
; in: RDI = ctx, RSI = 32-byte output; out: EAX = 0 or 1
tls_transcript_hash:
    push rbx
    push r12
    push r13
    sub rsp, 120
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rsp]
    lea rsi, [rbx + TC_SHA]
    mov edx, 112
    mov rcx, rdx
    rep movsb
    lea rdi, [rsp]
    mov rsi, r12
    call crypto_sha256_final
    add rsp, 120
    pop r13
    pop r12
    pop rbx
    ret

; -------------------------------------------------------- key schedule ---

; tls_expand_label - HKDF-Expand-Label.
; in:  RDI = secret (32), RSI = label, RDX = label length, RCX = context,
;      R8 = context length, R9 = output, R10 = output length
; out: EAX = 0 or 1
tls_expand_label:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 344
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    mov r15, r9
    mov [rsp + 320], r10
    cmp r12, 200
    ja .bad
    cmp r14, 64
    ja .bad
    cmp r10, 64
    ja .bad
    ; HkdfLabel
    mov byte [rsp + 0], 0
    mov byte [rsp + 1], r10b
    lea rax, [r12 + 6]
    mov [rsp + 2], al
    lea rdi, [rsp + 3]
    lea rsi, [tls13_prefix]
    mov edx, 6
    mov rcx, rdx
    rep movsb
    lea rdi, [rsp + 9]
    mov rsi, rbp
    mov rdx, r12
    mov rcx, rdx
    rep movsb
    lea rdi, [rsp + 9]
    add rdi, r12
    mov [rdi], r14b
    inc rdi
    mov rsi, r13
    mov rdx, r14
    mov rcx, rdx
    rep movsb
    lea rdx, [r12 + 10]
    add rdx, r14                 ; info length
    mov rcx, rdx
    mov rdx, rsp                 ; info
    mov rdi, rbx
    mov esi, 32
    mov r8, r15
    mov r9, [rsp + 320]
    call crypto_hkdf_expand_sha256
    jmp .done
.bad:
    mov eax, 1
.done:
    add rsp, 344
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_derive_secret - Derive-Secret with the current transcript hash.
; in: RDI = out, RSI = secret, RDX = label, RCX = label length, R8 = th
tls_derive_secret:
    mov r9, rdi
    mov rdi, rsi
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, r8
    mov r8d, 32
    mov r10d, 32
    jmp tls_expand_label

; tls_key_schedule - derive early/handshake/master and handshake traffic.
; in: RDI = ctx, RSI = transcript hash (32)
tls_key_schedule:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 168
    mov rbx, rdi
    mov rbp, rsi
    lea rdi, [rsp + 0]
    mov esi, 32
    mov rcx, rsi
    xor eax, eax
    rep stosb
    ; early = HKDF-Extract(0, 0)
    lea rdi, [rsp + 0]
    mov esi, 32
    lea rdx, [rsp + 0]
    mov ecx, 32
    lea r8, [rbx + TC_EARLY]
    call crypto_hkdf_extract_sha256
    test eax, eax
    jnz .bad
    ; derived = Derive-Secret(early, "derived", empty_hash)
    lea rdi, [rsp + 32]
    lea rsi, [rbx + TC_EARLY]
    lea rdx, [lbl_derived]
    mov ecx, 7
    lea r8, [empty_hash]
    call tls_derive_secret
    test eax, eax
    jnz .bad
    ; handshake = HKDF-Extract(derived, ECDHE)
    lea rdi, [rsp + 32]
    mov esi, 32
    lea rdx, [rbx + TC_ECDHE]
    mov ecx, 32
    lea r8, [rbx + TC_HANDSHAKE]
    call crypto_hkdf_extract_sha256
    test eax, eax
    jnz .bad
    ; c hs traffic / s hs traffic
    lea rdi, [rbx + TC_CHS_SECRET]
    lea rsi, [rbx + TC_HANDSHAKE]
    lea rdx, [lbl_chs]
    mov ecx, 12
    mov r8, rbp
    call tls_derive_secret
    test eax, eax
    jnz .bad
    lea rdi, [rbx + TC_SHS_SECRET]
    lea rsi, [rbx + TC_HANDSHAKE]
    lea rdx, [lbl_shs]
    mov ecx, 12
    mov r8, rbp
    call tls_derive_secret
    test eax, eax
    jnz .bad
    ; master = HKDF-Extract(Derive-Secret(handshake, "derived"), 0)
    lea rdi, [rsp + 64]
    lea rsi, [rbx + TC_HANDSHAKE]
    lea rdx, [lbl_derived]
    mov ecx, 7
    lea r8, [empty_hash]
    call tls_derive_secret
    test eax, eax
    jnz .bad
    lea rdi, [rsp + 64]
    mov esi, 32
    lea rdx, [rsp + 0]
    mov ecx, 32
    lea r8, [rbx + TC_MASTER]
    call crypto_hkdf_extract_sha256
    jmp .done
.bad:
    mov eax, 1
.done:
    add rsp, 168
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_derive_app - derive client/server application traffic secrets.
; in: RDI = ctx, RSI = transcript hash through server Finished
tls_derive_app:
    push rbx
    push rbp
    sub rsp, 8
    mov rbx, rdi
    mov rbp, rsi
    lea rdi, [rbx + TC_CAS_SECRET]
    lea rsi, [rbx + TC_MASTER]
    lea rdx, [lbl_cas]
    mov ecx, 12
    mov r8, rbp
    call tls_derive_secret
    test eax, eax
    jnz .done
    lea rdi, [rbx + TC_SAS_SECRET]
    lea rsi, [rbx + TC_MASTER]
    lea rdx, [lbl_sas]
    mov ecx, 12
    mov r8, rbp
    call tls_derive_secret
.done:
    add rsp, 8
    pop rbp
    pop rbx
    ret

; tls_install_hs_keys - install handshake traffic keys and finished keys.
; in: RDI = ctx; out: EAX = 0 or 1
tls_install_hs_keys:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12d, 16
    cmp dword [rbx + TC_CIPHER], TLS_CIPHER_CHACHA
    jne .len_ok
    mov r12d, 32
.len_ok:
    lea rdi, [rbx + TC_CHS_SECRET]
    lea rsi, [lbl_key]
    mov edx, 3
    xor ecx, ecx
    xor r8d, r8d
    lea r9, [rbx + TC_CLIENT_KEY]
    mov r10, r12
    call tls_expand_label
    test eax, eax
    jnz .bad
    lea rdi, [rbx + TC_CHS_SECRET]
    lea rsi, [lbl_iv]
    mov edx, 2
    xor ecx, ecx
    xor r8d, r8d
    lea r9, [rbx + TC_CLIENT_IV]
    mov r10d, 12
    call tls_expand_label
    test eax, eax
    jnz .bad
    lea rdi, [rbx + TC_SHS_SECRET]
    lea rsi, [lbl_key]
    mov edx, 3
    xor ecx, ecx
    xor r8d, r8d
    lea r9, [rbx + TC_SERVER_KEY]
    mov r10, r12
    call tls_expand_label
    test eax, eax
    jnz .bad
    lea rdi, [rbx + TC_SHS_SECRET]
    lea rsi, [lbl_iv]
    mov edx, 2
    xor ecx, ecx
    xor r8d, r8d
    lea r9, [rbx + TC_SERVER_IV]
    mov r10d, 12
    call tls_expand_label
    test eax, eax
    jnz .bad
    mov rdi, rbx
    xor esi, esi
    call tls_gcm_key
    test eax, eax
    jnz .bad
    mov rdi, rbx
    mov esi, 1
    call tls_gcm_key
    test eax, eax
    jnz .bad
    ; finished keys
    lea rdi, [rbx + TC_CHS_SECRET]
    lea rsi, [lbl_finished]
    mov edx, 8
    xor ecx, ecx
    xor r8d, r8d
    lea r9, [rbx + TC_FIN_C]
    mov r10d, 32
    call tls_expand_label
    test eax, eax
    jnz .bad
    lea rdi, [rbx + TC_SHS_SECRET]
    lea rsi, [lbl_finished]
    mov edx, 8
    xor ecx, ecx
    xor r8d, r8d
    lea r9, [rbx + TC_FIN_S]
    mov r10d, 32
    call tls_expand_label
    test eax, eax
    jnz .bad
    or dword [rbx + TC_FLAGS], TLS_F_ENC_WRITE + TLS_F_ENC_READ
    mov qword [rbx + TC_SEQ_SEND], 0
    mov qword [rbx + TC_SEQ_RECV], 0
    jmp .done
.bad:
    mov eax, 1
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_install_dir - install one application-direction key.
; in: RDI = ctx, ESI = 0 client/write, 1 server/read
tls_install_dir:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov ebp, esi
    mov r12d, 16
    cmp dword [rbx + TC_CIPHER], TLS_CIPHER_CHACHA
    jne .len_ok
    mov r12d, 32
.len_ok:
    test ebp, ebp
    jz .client
    lea r13, [rbx + TC_SAS_SECRET]
    lea r14, [rbx + TC_SERVER_KEY]
    lea r15, [rbx + TC_SERVER_IV]
    jmp .go
.client:
    lea r13, [rbx + TC_CAS_SECRET]
    lea r14, [rbx + TC_CLIENT_KEY]
    lea r15, [rbx + TC_CLIENT_IV]
.go:
    mov rdi, r13
    lea rsi, [lbl_key]
    mov edx, 3
    xor ecx, ecx
    xor r8d, r8d
    mov r9, r14
    mov r10, r12
    call tls_expand_label
    test eax, eax
    jnz .bad
    mov rdi, r13
    lea rsi, [lbl_iv]
    mov edx, 2
    xor ecx, ecx
    xor r8d, r8d
    mov r9, r15
    mov r10d, 12
    call tls_expand_label
    test eax, eax
    jnz .bad
    mov rdi, rbx
    mov esi, ebp
    call tls_gcm_key
    test eax, eax
    jnz .bad
    test ebp, ebp
    jz .client_seq
    mov qword [rbx + TC_SEQ_RECV], 0
    or dword [rbx + TC_FLAGS], TLS_F_ENC_READ
    jmp .ok
.client_seq:
    mov qword [rbx + TC_SEQ_SEND], 0
    or dword [rbx + TC_FLAGS], TLS_F_ENC_WRITE
.ok:
    xor eax, eax
    jmp .done
.bad:
    mov eax, 1
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_finished - HMAC(finished_key, transcript_hash).
; in: RDI = key, RSI = transcript hash, RDX = output 32; out: EAX
tls_finished:
    mov r8, rdx
    mov rcx, 32
    mov rdx, rsi
    mov esi, 32
    jmp crypto_hmac_sha256

; tls_check_finished - verify received verify_data against a key.
; in: RDI = ctx, RSI = key, RDX = received 32; out: EAX = 0 ok,1 fail
tls_check_finished:
    push rbx
    push rbp
    push r12
    sub rsp, 40
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    lea rsi, [rsp]
    call tls_transcript_hash
    test eax, eax
    jnz .bad
    mov rdi, rbp
    lea rsi, [rsp]
    lea rdx, [rsp + 32]
    ; need a second temp: use 40 bytes only for hash; use ctx scratch
    lea rdx, [rbx + TC_TMP]
    call tls_finished
    test eax, eax
    jnz .bad
    lea rdi, [rbx + TC_TMP]
    mov rsi, r12
    mov edx, 32
    call crypto_ct_memcmp
    jmp .done
.bad:
    mov eax, 1
.done:
    add rsp, 40
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
tls13_prefix:
    db 'tls13 '
lbl_derived:
    db 'derived'
lbl_chs:
    db 'c hs traffic'
lbl_shs:
    db 's hs traffic'
lbl_cas:
    db 'c ap traffic'
lbl_sas:
    db 's ap traffic'
lbl_key:
    db 'key'
lbl_iv:
    db 'iv'
lbl_finished:
    db 'finished'
lbl_traffic:
    db 'traffic upd'
empty_hash:
    db 0xe3,0xb0,0xc4,0x42,0x98,0xfc,0x1c,0x14,0x9a,0xfb,0xf4,0xc8,0x99,0x6f,0xb9,0x24
    db 0x27,0xae,0x41,0xe4,0x64,0x9b,0x93,0x4c,0xa4,0x95,0x99,0x1b,0x78,0x52,0xb8,0x55
hrr_random:
    db 0xcf,0x21,0xad,0x74,0xe5,0x9a,0x61,0x11,0xbe,0x1d,0x8c,0x02,0x1e,0x65,0xb8,0x91
    db 0xc2,0xa2,0x11,0x16,0x7a,0xbb,0x8c,0x5e,0x07,0x9e,0x09,0xe2,0xc8,0xa8,0x33,0x9c



section '.text' executable
; ------------------------------------------------------ handshake setup ---

; tls_gen_x25519 - generate the X25519 ephemeral key pair (RFC 7748 6.1).
; in: RDI = ctx; out: EAX = 0, or 1 when no entropy is available
tls_gen_x25519:
    push rbx
    mov rbx, rdi
    lea rdi, [rbx + TC_X_PRIV]
    mov esi, 32
    call rng_bytes
    test eax, eax
    jnz .bad
    lea rdi, [rbx + TC_X_PRIV]
    lea rsi, [rbx + TC_X_PUB]
    call x25519_keypair
    test eax, eax
    jnz .bad
    pop rbx
    ret
.bad:
    mov eax, 1
    pop rbx
    ret

; tls_gen_p256 - generate the P-256 ephemeral key pair (0x04 || X || Y).
; The scalar is drawn by rejection sampling (FIPS 186-5 A.2.2): a 32-byte
; draw outside [1, n-1] (probability below 2^-32) is redrawn, at most four
; draws in total.
; in: RDI = ctx; out: EAX = 0, or 1 on entropy failure
tls_gen_p256:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12d, 4
.loop:
    lea rdi, [rbx + TC_P_PRIV]
    mov esi, 32
    call rng_bytes
    test eax, eax
    jnz .bad
    mov byte [rbx + TC_P_PUB], 4
    lea rdi, [rbx + TC_P_PRIV]
    lea rsi, [rbx + TC_P_PUB + 1]
    call p256_keypair
    test eax, eax
    jz .done
    dec r12d
    jnz .loop
.bad:
    mov eax, 1
.done:
    add rsp, 8
    pop r12
    pop rbx
    ret

; tls_build_ch - build, transcribe and send a ClientHello.
; in: RDI = ctx, ESI = 0 for the initial hello or the retry group
; out: EAX = 0 or error
tls_build_ch:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov ebp, esi
    lea r14, [rbx + TC_REC_BUF]
    mov byte [r14 + 0], TLS_HS_CLIENT_HELLO
    mov byte [r14 + 1], 0
    mov byte [r14 + 2], 0
    mov byte [r14 + 3], 0
    mov byte [r14 + 4], 3
    mov byte [r14 + 5], 3
    lea rdi, [r14 + 6]
    mov esi, 32
    call rng_bytes
    test eax, eax
    jnz .bad
    mov r13d, 38
    mov byte [r14 + r13], 0
    inc r13
    lea rdi, [r14 + r13]
    mov esi, 4
    call tls_store_u16
    add r13, 2
    lea rdi, [r14 + r13]
    mov esi, TLS_SUITE_CHACHA20
    call tls_store_u16
    add r13, 2
    lea rdi, [r14 + r13]
    mov esi, TLS_SUITE_AES128_GCM
    call tls_store_u16
    add r13, 2
    mov byte [r14 + r13], 1
    mov byte [r14 + r13 + 1], 0
    add r13, 2
    mov [rsp + 0], r13               ; extensions length position
    add r13, 2
    mov [rsp + 8], r13               ; extension start
    ; server_name
    mov rax, [rbx + TC_SNI_LEN]
    test rax, rax
    jz .no_sni
    cmp rax, 4096                  ; bounded by TC_REC_BUF capacity
    ja .bad
    lea rdi, [r14 + r13]
    mov esi, 0x0000
    call tls_store_u16
    add r13, 2
    mov rax, [rbx + TC_SNI_LEN]
    add rax, 5
    lea rdi, [r14 + r13]
    mov rsi, rax
    call tls_store_u16
    add r13, 2
    mov rax, [rbx + TC_SNI_LEN]
    add rax, 3
    lea rdi, [r14 + r13]
    mov rsi, rax
    call tls_store_u16
    add r13, 2
    mov byte [r14 + r13], 0
    inc r13
    mov rax, [rbx + TC_SNI_LEN]
    lea rdi, [r14 + r13]
    mov rsi, rax
    call tls_store_u16
    add r13, 2
    lea rdi, [r14 + r13]
    mov rsi, [rbx + TC_SNI_PTR]
    mov rdx, [rbx + TC_SNI_LEN]
    mov rcx, rdx
    rep movsb
    add r13, [rbx + TC_SNI_LEN]
.no_sni:
    ; supported_groups
    lea rdi, [r14 + r13]
    mov esi, 0x000a
    call tls_store_u16
    lea rdi, [r14 + r13 + 2]
    mov esi, 6
    call tls_store_u16
    lea rdi, [r14 + r13 + 4]
    mov esi, 4
    call tls_store_u16
    lea rdi, [r14 + r13 + 6]
    mov esi, TLS_GROUP_X25519
    call tls_store_u16
    lea rdi, [r14 + r13 + 8]
    mov esi, TLS_GROUP_P256
    call tls_store_u16
    add r13, 10
    ; signature_algorithms
    lea rdi, [r14 + r13]
    mov esi, 0x000d
    call tls_store_u16
    lea rdi, [r14 + r13 + 2]
    mov esi, 8
    call tls_store_u16
    lea rdi, [r14 + r13 + 4]
    mov esi, 6
    call tls_store_u16
    lea rdi, [r14 + r13 + 6]
    mov esi, TLS_SIG_ED25519
    call tls_store_u16
    lea rdi, [r14 + r13 + 8]
    mov esi, TLS_SIG_ECDSA_P256
    call tls_store_u16
    lea rdi, [r14 + r13 + 10]
    mov esi, TLS_SIG_RSA_PSS
    call tls_store_u16
    add r13, 12
    ; supported_versions
    lea rdi, [r14 + r13]
    mov esi, 0x002b
    call tls_store_u16
    lea rdi, [r14 + r13 + 2]
    mov esi, 3
    call tls_store_u16
    mov byte [r14 + r13 + 4], 2
    mov byte [r14 + r13 + 5], 3
    mov byte [r14 + r13 + 6], 4
    add r13, 7
    ; key_share
    lea rdi, [r14 + r13]
    mov esi, 0x0033
    call tls_store_u16
    add r13, 2
    mov [rsp + 16], r13              ; key_share extension length field
    add r13, 2
    mov [rsp + 24], r13              ; client_shares length field
    add r13, 2
    test ebp, ebp
    jnz .one_share
    lea rdi, [r14 + r13]
    mov esi, TLS_GROUP_X25519
    call tls_store_u16
    lea rdi, [r14 + r13 + 2]
    mov esi, 32
    call tls_store_u16
    lea rdi, [r14 + r13 + 4]
    lea rsi, [rbx + TC_X_PUB]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    add r13, 36
    lea rdi, [r14 + r13]
    mov esi, TLS_GROUP_P256
    call tls_store_u16
    lea rdi, [r14 + r13 + 2]
    mov esi, 65
    call tls_store_u16
    lea rdi, [r14 + r13 + 4]
    lea rsi, [rbx + TC_P_PUB]
    mov edx, 65
    mov rcx, rdx
    rep movsb
    add r13, 69
    jmp .shares_done
.one_share:
    lea rdi, [r14 + r13]
    mov esi, ebp
    call tls_store_u16
    add r13, 2
    cmp ebp, TLS_GROUP_X25519
    jne .retry_p256
    lea rdi, [r14 + r13]
    mov esi, 32
    call tls_store_u16
    add r13, 2
    lea rdi, [r14 + r13]
    lea rsi, [rbx + TC_X_PUB]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    add r13, 32
    jmp .shares_done
.retry_p256:
    lea rdi, [r14 + r13]
    mov esi, 65
    call tls_store_u16
    add r13, 2
    lea rdi, [r14 + r13]
    lea rsi, [rbx + TC_P_PUB]
    mov edx, 65
    mov rcx, rdx
    rep movsb
    add r13, 65
.shares_done:
    ; client_shares length
    mov rax, r13
    sub rax, [rsp + 24]
    sub rax, 2
    lea rdi, [r14]
    add rdi, [rsp + 24]
    mov rsi, rax
    call tls_store_u16
    ; key_share extension length
    mov rax, r13
    sub rax, [rsp + 16]
    sub rax, 2
    lea rdi, [r14]
    add rdi, [rsp + 16]
    mov rsi, rax
    call tls_store_u16
    ; ALPN
    mov rax, [rbx + TC_ALPN_LEN]
    test rax, rax
    jz .no_alpn
    cmp rax, 255
    ja .bad
    lea rdi, [r14 + r13]
    mov esi, 0x0010
    call tls_store_u16
    add r13, 2
    mov rax, [rbx + TC_ALPN_LEN]
    add rax, 3
    lea rdi, [r14 + r13]
    mov rsi, rax
    call tls_store_u16
    add r13, 2
    mov rax, [rbx + TC_ALPN_LEN]
    add rax, 1
    lea rdi, [r14 + r13]
    mov rsi, rax
    call tls_store_u16
    add r13, 2
    mov rax, [rbx + TC_ALPN_LEN]
    mov [r14 + r13], al
    inc r13
    lea rdi, [r14 + r13]
    mov rsi, [rbx + TC_ALPN_PTR]
    mov rdx, [rbx + TC_ALPN_LEN]
    mov rcx, rdx
    rep movsb
    add r13, [rbx + TC_ALPN_LEN]
.no_alpn:
    ; cookie
    mov rax, [rbx + TC_COOKIE_LEN]
    test rax, rax
    jz .no_cookie
    lea rdi, [r14 + r13]
    mov esi, 0x002c
    call tls_store_u16
    add r13, 2
    mov rax, [rbx + TC_COOKIE_LEN]
    add rax, 2
    lea rdi, [r14 + r13]
    mov rsi, rax
    call tls_store_u16
    add r13, 2
    mov rax, [rbx + TC_COOKIE_LEN]
    lea rdi, [r14 + r13]
    mov rsi, rax
    call tls_store_u16
    add r13, 2
    lea rdi, [r14 + r13]
    lea rsi, [rbx + TC_COOKIE]
    mov rdx, [rbx + TC_COOKIE_LEN]
    mov rcx, rdx
    rep movsb
    add r13, [rbx + TC_COOKIE_LEN]
.no_cookie:
    ; fix the ALPN length accounting (extension header adds 4 bytes)
    ; ALPN wrote extlen/listlen before its body; recompute is unnecessary
    ; because those lengths were computed from TC_ALPN_LEN above.
    ; extensions length
    mov rax, r13
    sub rax, [rsp + 8]
    mov rdi, r14
    add rdi, [rsp + 0]
    mov rsi, rax
    call tls_store_u16
    ; handshake length
    mov rax, r13
    sub rax, 4
    lea rdi, [r14 + 1]
    mov rsi, rax
    call tls_store_u24
    mov rdi, rbx
    mov rsi, r14
    mov rdx, r13
    call tls_transcript_update
    mov rdi, rbx
    mov esi, TLS_CT_HANDSHAKE
    mov rdx, r14
    mov rcx, r13
    call tls_send_record
    jmp .done
.bad:
    mov eax, TLS_E_HANDSHAKE
.done:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_parse_sh - parse ServerHello (or HelloRetryRequest).
; in: RDI = ctx; out: EAX = 0 or error; TC_HRR set for HRR
tls_parse_sh:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov r12, [rbx + TC_MSG_PTR]
    mov r13d, [rbx + TC_MSG_LEN]
    mov dword [rbx + TC_HRR], 0
    cmp r13, 40
    jb .bad
    cmp byte [r12], 3
    jne .bad
    cmp byte [r12 + 1], 3
    jne .bad
    lea rdi, [r12 + 2]
    lea rsi, [hrr_random]
    mov edx, 32
    call crypto_ct_memcmp
    test eax, eax
    jnz .not_hrr
    mov dword [rbx + TC_HRR], 1
.not_hrr:
    cmp byte [r12 + 34], 0
    jne .bad
    lea rdi, [r12 + 35]
    call tls_load_u16
    cmp eax, TLS_SUITE_AES128_GCM
    je .suite_ok
    cmp eax, TLS_SUITE_CHACHA20
    jne .bad
.suite_ok:
    mov dword [rbx + TC_CIPHER], TLS_CIPHER_AES128
    cmp eax, TLS_SUITE_CHACHA20
    jne .cipher_done
    mov dword [rbx + TC_CIPHER], TLS_CIPHER_CHACHA
.cipher_done:
    cmp byte [r12 + 37], 0
    jne .bad
    lea rdi, [r12 + 38]
    call tls_load_u16
    mov r14, rax
    lea r15, [r12 + 40]
    add r15, r14
    lea rax, [r12 + 40]
    add rax, r14
    lea rcx, [r12 + r13]
    cmp rax, rcx
    jne .bad
    lea r12, [r12 + 40]
    mov dword [rsp], 0
    mov dword [rsp + 4], 0
    mov dword [rsp + 8], 0
.ext_loop:
    cmp r12, r15
    jae .ext_done
    mov rdi, r12
    call tls_load_u16
    mov ebp, eax
    lea rdi, [r12 + 2]
    call tls_load_u16
    mov r14d, eax
    add r12, 4
    lea rax, [r12 + r14]
    cmp rax, r15
    ja .bad
    cmp ebp, 0x002b
    je .ext_ver
    cmp ebp, 0x0033
    je .ext_ks
    cmp ebp, 0x002c
    je .ext_cookie
    jmp .bad
.ext_ver:
    cmp r14d, 2
    jne .bad
    lea rdi, [r12]
    call tls_load_u16
    cmp eax, 0x0304
    jne .bad
    mov dword [rsp], 1
    jmp .ext_next
.ext_ks:
    cmp dword [rbx + TC_HRR], 0
    jne .ext_ks_hrr
    cmp r14d, 4
    jb .bad
    lea rdi, [r12]
    call tls_load_u16
    mov ebp, eax
    lea rdi, [r12 + 2]
    call tls_load_u16
    mov r14d, eax
    cmp ebp, TLS_GROUP_X25519
    je .ks_len32
    cmp ebp, TLS_GROUP_P256
    je .ks_len65
    jmp .bad
.ks_len32:
    cmp r14d, 32
    jne .bad
    jmp .ks_len_ok
.ks_len65:
    cmp r14d, 65
    jne .bad
.ks_len_ok:
    lea rax, [r12 + 4]
    lea rcx, [rax + r14]
    cmp rcx, r15
    ja .bad
    mov [rsp + 16], rcx
    mov [rbx + TC_PEER_GROUP], ebp
    mov [rbx + TC_PEER_PUBLEN], r14d
    lea rdi, [rbx + TC_PEER_PUB]
    mov rsi, rax
    mov rdx, r14
    mov rcx, rdx
    rep movsb
    mov dword [rsp + 4], 1
    mov r12, [rsp + 16]
    jmp .ext_loop
.ext_ks_hrr:
    cmp r14d, 2
    jne .bad
    lea rdi, [r12]
    call tls_load_u16
    cmp eax, TLS_GROUP_X25519
    je .hrr_group_ok
    cmp eax, TLS_GROUP_P256
    jne .bad
.hrr_group_ok:
    mov [rbx + TC_PEER_GROUP], eax
    mov dword [rsp + 4], 1
    jmp .ext_next
.ext_cookie:
    cmp dword [rbx + TC_HRR], 0
    je .bad
    cmp r14d, 3
    jb .bad
    lea rdi, [r12]
    call tls_load_u16
    mov ebp, eax
    cmp ebp, 512
    ja .bad
    lea rax, [rbp + 2]
    cmp rax, r14
    jne .bad
    lea rdi, [rbx + TC_COOKIE]
    lea rsi, [r12 + 2]
    mov rdx, rbp
    mov rcx, rdx
    rep movsb
    mov [rbx + TC_COOKIE_LEN], rbp
    mov dword [rsp + 8], 1
    jmp .ext_next
.ext_next:
    add r12, r14
    jmp .ext_loop
.ext_done:
    cmp dword [rsp], 0
    je .bad
    cmp dword [rsp + 4], 0
    je .bad
    cmp dword [rbx + TC_HRR], 0
    jne .ok
    mov rdi, rbx
    call tls_ecdhe
    test eax, eax
    jnz .bad
.ok:
    xor eax, eax
    jmp .done
.bad:
    mov eax, TLS_E_HANDSHAKE
.done:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_ecdhe - derive the (EC)DHE shared secret into TC_ECDHE (RFC 8446
; 7.4) from TC_PEER_GROUP/TC_PEER_PUB and the matching private key.
; X25519 (RFC 7748 6.1): the 32-byte u-coordinate; an all-zero result
; (small-order peer point) is rejected.  P-256 (RFC 8446 7.4.2): the 32-byte
; big-endian X coordinate of d * Q; p256_ecdh rejects off-curve points.
; in: RDI = ctx; out: EAX = 0, or 1 on an invalid peer share
tls_ecdhe:
    push rbx
    mov rbx, rdi
    cmp dword [rbx + TC_PEER_GROUP], TLS_GROUP_X25519
    jne .p256
    lea rdi, [rbx + TC_ECDHE]
    lea rsi, [rbx + TC_X_PRIV]
    lea rdx, [rbx + TC_PEER_PUB]
    call x25519_scalarmult
    test eax, eax
    jnz .bad
    xor eax, eax
    xor ecx, ecx
.zero:
    or al, [rbx + TC_ECDHE + rcx]
    inc ecx
    cmp ecx, 32
    jb .zero
    test al, al
    jz .bad
    xor eax, eax
    pop rbx
    ret
.p256:
    cmp dword [rbx + TC_PEER_GROUP], TLS_GROUP_P256
    jne .bad
    cmp byte [rbx + TC_PEER_PUB], 4
    jne .bad
    lea rdi, [rbx + TC_TMP]
    lea rsi, [rbx + TC_P_PRIV]
    lea rdx, [rbx + TC_PEER_PUB + 1]
    call p256_ecdh
    test eax, eax
    jnz .wipe_bad
    lea rdi, [rbx + TC_ECDHE]
    lea rsi, [rbx + TC_TMP]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    lea rdi, [rbx + TC_TMP]
    mov esi, 64
    call crypto_ct_zero
    xor eax, eax
    pop rbx
    ret
.wipe_bad:
    lea rdi, [rbx + TC_TMP]
    mov esi, 64
    call crypto_ct_zero
.bad:
    mov eax, 1
    pop rbx
    ret

; tls_parse_ee - parse EncryptedExtensions (ALPN only).
tls_parse_ee:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, [rbx + TC_MSG_PTR]
    mov r13d, [rbx + TC_MSG_LEN]
    cmp r13, 2
    jb .bad
    lea rdi, [r12]
    call tls_load_u16
    mov r14, rax
    lea rax, [r12 + 2]
    add rax, r14
    lea rcx, [r12 + r13]
    cmp rax, rcx
    jne .bad
    lea r12, [r12 + 2]
    lea r15, [r12 + r14]
.loop:
    cmp r12, r15
    jae .ok
    mov rdi, r12
    call tls_load_u16
    mov ebp, eax
    lea rdi, [r12 + 2]
    call tls_load_u16
    mov r14d, eax
    add r12, 4
    lea rax, [r12 + r14]
    cmp rax, r15
    ja .bad
    cmp ebp, 0x0010
    jne .skip_ext
    cmp r14d, 3
    jb .bad
    lea rdi, [r12]
    call tls_load_u16
    mov ebp, eax
    lea rax, [rbp + 2]
    cmp rax, r14
    jne .bad
    movzx eax, byte [r12 + 2]
    mov ecx, eax
    inc ecx
    cmp rcx, rbp
    jne .bad
    mov rdx, [rbx + TC_ALPN_LEN]
    test rdx, rdx
    jz .bad
    cmp rax, rdx
    jne .bad
    lea rdi, [r12 + 3]
    mov rsi, [rbx + TC_ALPN_PTR]
    call crypto_ct_memcmp
    test eax, eax
    jnz .bad
    add r12, r14
    jmp .loop
.skip_ext:
    add r12, r14
    jmp .loop
.ok:
    xor eax, eax
    jmp .done
.bad:
    mov eax, TLS_E_HANDSHAKE
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_wall_seconds - wall-clock seconds since the Unix epoch.
; out: RAX = seconds, or 0 when the RTC wall clock is not established
tls_wall_seconds:
    sub rsp, 8
    mov rdi, rsp
    call rtc_wall_ns
    test eax, eax
    jnz .unknown
    mov rax, [rsp]
    xor edx, edx
    mov ecx, 1000000000
    div rcx
    add rsp, 8
    ret
.unknown:
    xor eax, eax
    add rsp, 8
    ret

; tls_parse_cert_msg - parse the server Certificate and validate the chain.
tls_parse_cert_msg:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 224
    mov rbx, rdi
    mov r12, [rbx + TC_MSG_PTR]
    mov r13d, [rbx + TC_MSG_LEN]
    cmp r13, 4
    jb .bad
    cmp byte [r12], 0
    jne .bad
    lea rdi, [r12 + 1]
    call tls_load_u24
    mov r14d, eax
    add r14, r12
    add r14, 4
    lea rax, [r12 + r13]
    cmp r14, rax
    jne .bad
    lea r12, [r12 + 4]
    mov dword [rbx + TC_CERT_COUNT], 0
.count_loop:
    cmp r12, r14
    jae .count_done
    mov eax, [rbx + TC_CERT_COUNT]
    cmp eax, TLS_MAX_CERTS
    jae .bad
    lea rdi, [r12]
    call tls_load_u24
    mov r15d, eax
    add r12, 3
    lea rax, [r12 + r15]
    cmp rax, r14
    ja .bad
    mov ecx, [rbx + TC_CERT_COUNT]
    mov [rbx + TC_CERT_PTR + rcx*8], r12
    mov [rbx + TC_CERT_LEN + rcx*8], r15
    add r12, r15
    add r12, 2
    cmp r12, r14
    ja .bad
    lea rdi, [r12 - 2]
    call tls_load_u16
    add r12, rax
    cmp r12, r14
    ja .bad
    inc dword [rbx + TC_CERT_COUNT]
    jmp .count_loop
.count_done:
    cmp dword [rbx + TC_CERT_COUNT], 0
    je .bad
    mov rdi, [rbx + TC_CERT_PTR]
    mov rsi, [rbx + TC_CERT_LEN]
    lea rdx, [rsp]
    call tls_cert_parse
    test eax, eax
    jnz .bad
    mov eax, [rsp + CI_PUBTYPE]
    mov [rbx + TC_LEAF_PUBTYPE], eax
    cmp eax, PUBTYPE_RSA
    je .leaf_rsa
    lea rdi, [rbx + TC_LEAF_PUB]
    mov rsi, [rsp + CI_PUB]
    mov rcx, [rsp + CI_PUBLEN]
    rep movsb
    jmp .leaf_done
.leaf_rsa:
    mov rdx, [rsp + CI_RSA_NLEN]
    lea rdi, [rbx + TC_RSA_N]
    mov rsi, [rsp + CI_RSA_N]
    mov rcx, rdx
    rep movsb
    mov rax, [rsp + CI_RSA_NLEN]
    mov [rbx + TC_RSA_NLEN], rax
    mov rdx, [rsp + CI_RSA_ELEN]
    lea rdi, [rbx + TC_RSA_E]
    mov rsi, [rsp + CI_RSA_E]
    mov rcx, rdx
    rep movsb
    mov rax, [rsp + CI_RSA_ELEN]
    mov [rbx + TC_RSA_ELEN], rax
.leaf_done:
    call tls_wall_seconds
    mov r10, rax
    mov rdi, rbx
    lea rsi, [rbx + TC_CERT_PTR]
    lea rdx, [rbx + TC_CERT_LEN]
    mov ecx, [rbx + TC_CERT_COUNT]
    mov r8, [rbx + TC_SNI_PTR]
    mov r9, [rbx + TC_SNI_LEN]
    call tls_verify_chain
    test eax, eax
    jnz .bad
    xor eax, eax
    jmp .done
.bad:
    mov eax, TLS_E_CERT
.done:
    add rsp, 224
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_parse_cert_verify - verify the server CertificateVerify.
tls_parse_cert_verify:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, [rbx + TC_MSG_PTR]
    mov r13d, [rbx + TC_MSG_LEN]
    cmp r13, 4
    jb .bad
    mov rdi, r12
    call tls_load_u16
    cmp eax, TLS_SIG_ED25519
    je .alg_ed
    cmp eax, TLS_SIG_ECDSA_P256
    je .alg_ec
    cmp eax, TLS_SIG_RSA_PSS
    jne .bad
    mov ebp, SIGALG_RSA_PSS
    jmp .alg_done
.alg_ec:
    mov ebp, SIGALG_ECDSA256
    jmp .alg_done
.alg_ed:
    mov ebp, SIGALG_ED25519
.alg_done:
    lea rdi, [r12 + 2]
    call tls_load_u16
    mov r14d, eax
    lea rax, [r12 + 4]
    add rax, r14
    lea rcx, [r12 + r13]
    cmp rax, rcx
    jne .bad
    mov rdi, rbx
    lea rsi, [rbx + TC_TH]
    call tls_transcript_hash
    test eax, eax
    jnz .bad
    mov rdi, rbx
    mov esi, ebp
    lea rdx, [r12 + 4]
    mov rcx, r14
    lea r8, [rbx + TC_TH]
    call tls_cert_verify_now
    test eax, eax
    jnz .bad
    xor eax, eax
    jmp .done
.bad:
    mov eax, TLS_E_CERT
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_parse_finished - verify the server Finished.
tls_parse_finished:
    push rbx
    mov rbx, rdi
    cmp dword [rbx + TC_MSG_LEN], 32
    jne .bad
    mov rdi, rbx
    lea rsi, [rbx + TC_FIN_S]
    mov rdx, [rbx + TC_MSG_PTR]
    call tls_check_finished
    test eax, eax
    jnz .bad
    xor eax, eax
    pop rbx
    ret
.bad:
    mov eax, TLS_E_CRYPTO
    pop rbx
    ret

; tls_send_empty_cert - send an empty client Certificate.
tls_send_empty_cert:
    push rbx
    mov rbx, rdi
    lea rax, [rbx + TC_TMP2]
    mov byte [rax + 0], TLS_HS_CERTIFICATE
    mov byte [rax + 1], 0
    mov byte [rax + 2], 0
    mov byte [rax + 3], 4
    mov byte [rax + 4], 0
    mov byte [rax + 5], 0
    mov byte [rax + 6], 0
    mov byte [rax + 7], 0
    mov rdi, rbx
    mov rsi, rax
    mov edx, 8
    call tls_transcript_update
    mov rdi, rbx
    mov esi, TLS_CT_HANDSHAKE
    lea rdx, [rbx + TC_TMP2]
    mov ecx, 8
    call tls_send_record
    pop rbx
    ret

; tls_send_client_finished - compute and send the client Finished.
tls_send_client_finished:
    push rbx
    sub rsp, 8
    mov rbx, rdi
    mov rdi, rbx
    lea rsi, [rbx + TC_TH]
    call tls_transcript_hash
    test eax, eax
    jnz .bad
    lea rdi, [rbx + TC_FIN_C]
    lea rsi, [rbx + TC_TH]
    lea rdx, [rbx + TC_TMP]
    call tls_finished
    test eax, eax
    jnz .bad
    lea rax, [rbx + TC_TMP2]
    mov byte [rax + 0], TLS_HS_FINISHED
    mov byte [rax + 1], 0
    mov byte [rax + 2], 0
    mov byte [rax + 3], 32
    lea rdi, [rax + 4]
    lea rsi, [rbx + TC_TMP]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    mov rdi, rbx
    lea rsi, [rbx + TC_TMP2]
    mov edx, 36
    call tls_transcript_update
    mov rdi, rbx
    mov esi, TLS_CT_HANDSHAKE
    lea rdx, [rbx + TC_TMP2]
    mov ecx, 36
    call tls_send_record
    jmp .done
.bad:
    mov eax, TLS_E_CRYPTO
.done:
    add rsp, 8
    pop rbx
    ret

; ------------------------------------------------------------ handshake ---

; tls_connect - run the TLS 1.3 client handshake (RFC 8446 2, 4).
; in:  RDI = ctx with the configuration fields set
; out: EAX = 0 once the handshake is complete and the client's final flight
;      has been handed to the transport, TLS_NEED_IO (service the published
;      span, report it with tls_io_done, call again), or TLS_E_*.  An error
;      is final: later calls return TLS_E_STATE.
; Each server handshake message is processed whole once tls_hs_read has
; assembled it, so a return for I/O never leaves a message half-processed;
; TC_HSTATE alone records where the next call resumes.
tls_connect:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    test rbx, rbx
    jz .args
    cmp dword [rbx + TC_MAGIC], TLS_CTX_MAGIC
    jne .args
    cmp dword [rbx + TC_VERSION], TLS_CTX_VERSION
    jne .args
    cmp dword [rbx + TC_IO_OP], 0
    jne .misuse
    mov eax, [rbx + TC_HSTATE]
    test eax, eax
    jz .start
    cmp eax, TLS_HST_DONE
    je .flush
    cmp eax, TLS_HST_FAILED
    je .misuse
    jmp .main
.start:
    cmp qword [rbx + TC_SNI_PTR], 0
    je .args
    cmp qword [rbx + TC_SNI_LEN], 0
    je .args
    cmp qword [rbx + TC_ANCHOR_PTR], 0
    je .args
    cmp qword [rbx + TC_ANCHOR_LEN], 0
    je .args
    mov dword [rbx + TC_FLAGS], 0
    mov dword [rbx + TC_HS_RETRIES], 0
    mov dword [rbx + TC_KEY_UPDATES], 0
    mov dword [rbx + TC_HRR], 0
    mov dword [rbx + TC_CERT_COUNT], 0
    mov dword [rbx + TC_RECV_LEN], 0
    mov dword [rbx + TC_RECV_OFF], 0
    mov qword [rbx + TC_COOKIE_LEN], 0
    mov dword [rbx + TC_HS_LEN], 0
    mov dword [rbx + TC_HS_OFF], 0
    mov dword [rbx + TC_OUT_LEN], 0
    mov dword [rbx + TC_OUT_OFF], 0
    mov dword [rbx + TC_IN_LEN], 0
    mov dword [rbx + TC_WRITE_PEND], 0
    mov dword [rbx + TC_HSTATE], TLS_HST_SH
    lea rdi, [rbx + TC_SHA]
    mov esi, [cpu_caps]
    call crypto_sha256_init
    test eax, eax
    jnz .internal
    mov rdi, rbx
    call tls_gen_x25519
    test eax, eax
    jnz .internal
    mov rdi, rbx
    call tls_gen_p256
    test eax, eax
    jnz .internal
    mov rdi, rbx
    xor esi, esi
    call tls_build_ch
    test eax, eax
    jnz .done
.main:
    mov rdi, rbx
    call tls_hs_read
    test eax, eax
    jnz .done
    mov eax, [rbx + TC_MSG_TYPE]
    cmp eax, TLS_HS_SERVER_HELLO
    je .sh
    cmp eax, TLS_HS_ENCRYPTED_EXT
    je .ee
    cmp eax, TLS_HS_CERT_REQ
    je .creq
    cmp eax, TLS_HS_CERTIFICATE
    je .cert
    cmp eax, TLS_HS_CERT_VERIFY
    je .cv
    cmp eax, TLS_HS_FINISHED
    je .fin
    mov eax, TLS_E_HANDSHAKE
    jmp .done
.sh:
    cmp dword [rbx + TC_HSTATE], TLS_HST_SH
    jne .state
    mov rdi, rbx
    call tls_parse_sh
    test eax, eax
    jnz .done
    cmp dword [rbx + TC_HRR], 0
    jne .hrr
    mov rdi, rbx
    mov rsi, [rbx + TC_MSG_PTR]
    sub rsi, 4
    mov edx, [rbx + TC_MSG_LEN]
    add rdx, 4
    call tls_transcript_update
    mov rdi, rbx
    lea rsi, [rbx + TC_TH]
    call tls_transcript_hash
    test eax, eax
    jnz .internal
    mov rdi, rbx
    lea rsi, [rbx + TC_TH]
    call tls_key_schedule
    test eax, eax
    jnz .internal
    mov rdi, rbx
    call tls_install_hs_keys
    test eax, eax
    jnz .internal
    mov dword [rbx + TC_HSTATE], TLS_HST_EE
    mov rdi, rbx
    call tls_hs_advance
    jmp .main
.hrr:
    cmp dword [rbx + TC_HS_RETRIES], TLS_MAX_HRR
    jae .handshake
    inc dword [rbx + TC_HS_RETRIES]
    mov dword [rbx + TC_HRR], 0
    mov rdi, rbx
    lea rsi, [rbx + TC_TMP]
    call tls_transcript_hash
    test eax, eax
    jnz .internal
    lea rdi, [rbx + TC_SHA]
    mov esi, [cpu_caps]
    call crypto_sha256_init
    test eax, eax
    jnz .internal
    lea rax, [rbx + TC_TMP2]
    mov byte [rax + 0], 254
    mov byte [rax + 1], 0
    mov byte [rax + 2], 0
    mov byte [rax + 3], 32
    lea rdi, [rax + 4]
    lea rsi, [rbx + TC_TMP]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    mov rdi, rbx
    lea rsi, [rbx + TC_TMP2]
    mov edx, 36
    call tls_transcript_update
    mov rdi, rbx
    mov rsi, [rbx + TC_MSG_PTR]
    sub rsi, 4
    mov edx, [rbx + TC_MSG_LEN]
    add rdx, 4
    call tls_transcript_update
    mov rdi, rbx
    call tls_hs_advance
    mov eax, [rbx + TC_PEER_GROUP]
    cmp eax, TLS_GROUP_X25519
    jne .hrr_p256
    mov rdi, rbx
    call tls_gen_x25519
    jmp .hrr_gen_done
.hrr_p256:
    mov rdi, rbx
    call tls_gen_p256
.hrr_gen_done:
    test eax, eax
    jnz .internal
    mov rdi, rbx
    mov esi, [rbx + TC_PEER_GROUP]
    call tls_build_ch
    test eax, eax
    jnz .done
    mov dword [rbx + TC_HSTATE], TLS_HST_SH
    jmp .main
.ee:
    cmp dword [rbx + TC_HSTATE], TLS_HST_EE
    jne .state
    mov rdi, rbx
    call tls_parse_ee
    test eax, eax
    jnz .done
    mov rdi, rbx
    mov rsi, [rbx + TC_MSG_PTR]
    sub rsi, 4
    mov edx, [rbx + TC_MSG_LEN]
    add rdx, 4
    call tls_transcript_update
    mov dword [rbx + TC_HSTATE], TLS_HST_CERT
    mov rdi, rbx
    call tls_hs_advance
    jmp .main
.creq:
    cmp dword [rbx + TC_HSTATE], TLS_HST_CERT
    jne .state
    mov r12, [rbx + TC_MSG_PTR]
    mov r13d, [rbx + TC_MSG_LEN]
    cmp r13, 3
    jb .handshake
    movzx eax, byte [r12]
    lea rcx, [rax + 3]
    cmp rcx, r13
    ja .handshake
    lea rdi, [r12 + 1]
    add rdi, rax
    call tls_load_u16
    lea rcx, [rax + 1]
    movzx edx, byte [r12]
    add rcx, rdx
    add rcx, 2
    cmp rcx, r13
    jne .handshake
    or dword [rbx + TC_FLAGS], TLS_F_CERT_REQ
    mov rdi, rbx
    lea rsi, [r12 - 4]
    mov rdx, r13
    add rdx, 4
    call tls_transcript_update
    mov rdi, rbx
    call tls_hs_advance
    jmp .main
.cert:
    cmp dword [rbx + TC_HSTATE], TLS_HST_CERT
    jne .state
    mov rdi, rbx
    call tls_parse_cert_msg
    test eax, eax
    jnz .done
    mov rdi, rbx
    mov rsi, [rbx + TC_MSG_PTR]
    sub rsi, 4
    mov edx, [rbx + TC_MSG_LEN]
    add rdx, 4
    call tls_transcript_update
    mov dword [rbx + TC_HSTATE], TLS_HST_CV
    mov rdi, rbx
    call tls_hs_advance
    jmp .main
.cv:
    cmp dword [rbx + TC_HSTATE], TLS_HST_CV
    jne .state
    mov rdi, rbx
    call tls_parse_cert_verify
    test eax, eax
    jnz .done
    mov rdi, rbx
    mov rsi, [rbx + TC_MSG_PTR]
    sub rsi, 4
    mov edx, [rbx + TC_MSG_LEN]
    add rdx, 4
    call tls_transcript_update
    mov dword [rbx + TC_HSTATE], TLS_HST_FINISHED
    mov rdi, rbx
    call tls_hs_advance
    jmp .main
.fin:
    cmp dword [rbx + TC_HSTATE], TLS_HST_FINISHED
    jne .state
    mov rdi, rbx
    call tls_parse_finished
    test eax, eax
    jnz .done
    mov rdi, rbx
    mov rsi, [rbx + TC_MSG_PTR]
    sub rsi, 4
    mov edx, [rbx + TC_MSG_LEN]
    add rdx, 4
    call tls_transcript_update
    mov rdi, rbx
    lea rsi, [rbx + TC_TH]
    call tls_transcript_hash
    test eax, eax
    jnz .internal
    mov rdi, rbx
    lea rsi, [rbx + TC_TH]
    call tls_derive_app
    test eax, eax
    jnz .internal
    mov rdi, rbx
    mov esi, 1
    call tls_install_dir
    test eax, eax
    jnz .internal
    test dword [rbx + TC_FLAGS], TLS_F_CERT_REQ
    jz .no_client_cert
    mov rdi, rbx
    call tls_send_empty_cert
    test eax, eax
    jnz .done
.no_client_cert:
    mov rdi, rbx
    call tls_send_client_finished
    test eax, eax
    jnz .done
    mov rdi, rbx
    xor esi, esi
    call tls_install_dir
    test eax, eax
    jnz .internal
    or dword [rbx + TC_FLAGS], TLS_F_HS_DONE
    mov dword [rbx + TC_HSTATE], TLS_HST_DONE
    mov rdi, rbx
    call tls_hs_advance
.flush:
    mov eax, [rbx + TC_OUT_OFF]
    cmp eax, [rbx + TC_OUT_LEN]
    jb .need
    xor eax, eax
    jmp .ret
.need:
    mov rdi, rbx
    call tls_io_request
    jmp .ret
.state:
    mov eax, TLS_E_STATE
    jmp .done
.handshake:
    mov eax, TLS_E_HANDSHAKE
    jmp .done
.internal:
    mov eax, TLS_E_INTERNAL
.done:
    cmp eax, TLS_NEED_IO
    je .need
    mov dword [rbx + TC_HSTATE], TLS_HST_FAILED
    jmp .ret
.misuse:
    mov eax, TLS_E_STATE
    jmp .ret
.args:
    mov eax, TLS_E_ARGS
.ret:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------- post-handshake ---

; tls_post_handshake - handle one post-handshake message body.
; in: RDI = ctx, ESI = handshake type, RDX = body, RCX = length
tls_post_handshake:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov ebp, esi
    mov r12, rdx
    mov r13, rcx
    cmp ebp, TLS_HS_NEW_SESSION
    je .nst
    cmp ebp, TLS_HS_KEY_UPDATE
    je .ku
    mov eax, TLS_E_HANDSHAKE
    jmp .done
.nst:
    cmp r13, 11
    jb .handshake
    lea r14, [r12 + 8]
    lea r15, [r12 + r13]
    movzx eax, byte [r14]
    inc r14
    add r14, rax
    cmp r14, r15
    ja .handshake
    mov rdi, r14
    call tls_load_u16
    add r14, 2
    test rax, rax
    jz .handshake
    add r14, rax
    cmp r14, r15
    ja .handshake
    mov rdi, r14
    call tls_load_u16
    add r14, 2
    add r14, rax
    cmp r14, r15
    jne .handshake
    xor eax, eax
    jmp .done
.ku:
    cmp r13, 1
    jne .handshake
    movzx r14d, byte [r12]
    cmp r14d, 1
    ja .handshake
    mov eax, [rbx + TC_KEY_UPDATES]
    cmp eax, TLS_MAX_KEY_UPDATES
    jae .overflow
    lea rdi, [rbx + TC_SAS_SECRET]
    lea rsi, [lbl_traffic]
    mov edx, 11
    xor ecx, ecx
    xor r8d, r8d
    lea r9, [rbx + TC_TMP]
    mov r10d, 32
    call tls_expand_label
    test eax, eax
    jnz .internal
    lea rdi, [rbx + TC_SAS_SECRET]
    lea rsi, [rbx + TC_TMP]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    mov rdi, rbx
    mov esi, 1
    call tls_install_dir
    test eax, eax
    jnz .internal
    inc dword [rbx + TC_KEY_UPDATES]
    test r14d, r14d
    jz .ok
    lea rax, [rbx + TC_TMP2]
    mov byte [rax + 0], TLS_HS_KEY_UPDATE
    mov byte [rax + 1], 0
    mov byte [rax + 2], 0
    mov byte [rax + 3], 1
    mov byte [rax + 4], 0
    mov rdi, rbx
    mov esi, TLS_CT_HANDSHAKE
    mov rdx, rax
    mov ecx, 5
    call tls_send_record
    test eax, eax
    jnz .done
    lea rdi, [rbx + TC_CAS_SECRET]
    lea rsi, [lbl_traffic]
    mov edx, 11
    xor ecx, ecx
    xor r8d, r8d
    lea r9, [rbx + TC_TMP]
    mov r10d, 32
    call tls_expand_label
    test eax, eax
    jnz .internal
    lea rdi, [rbx + TC_CAS_SECRET]
    lea rsi, [rbx + TC_TMP]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    mov rdi, rbx
    xor esi, esi
    call tls_install_dir
    test eax, eax
    jnz .internal
    inc dword [rbx + TC_KEY_UPDATES]
.ok:
    xor eax, eax
    jmp .done
.overflow:
    mov eax, TLS_E_OVERFLOW
    jmp .done
.handshake:
    mov eax, TLS_E_HANDSHAKE
    jmp .done
.internal:
    mov eax, TLS_E_INTERNAL
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------- public API ---

; tls_write - send application data.
; in:  RDI = ctx, RSI = buffer, RDX = length
; out: EAX = 0 with RDX = bytes taken (at most TLS_REC_PLAIN_MAX), TLS_NEED_IO,
;      or TLS_E_*.  The first call seals one record into the output queue and
;      returns TLS_NEED_IO; the call that finds the queue drained reports the
;      bytes, so a count is returned only once its record has been handed to
;      the transport.  Repeat the call with the same arguments after
;      servicing each request.
tls_write:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test rbx, rbx
    jz .args
    cmp dword [rbx + TC_MAGIC], TLS_CTX_MAGIC
    jne .args
    cmp dword [rbx + TC_IO_OP], 0
    jne .state
    test dword [rbx + TC_FLAGS], TLS_F_HS_DONE
    jz .state
    test dword [rbx + TC_FLAGS], TLS_F_CLOSE_SENT
    jnz .state
    mov eax, [rbx + TC_OUT_OFF]
    cmp eax, [rbx + TC_OUT_LEN]
    jb .need
    mov edx, [rbx + TC_WRITE_PEND]
    test edx, edx
    jnz .complete
    test r13, r13
    jz .zero
    cmp r13, TLS_REC_PLAIN_MAX
    jbe .chunk
    mov r13d, TLS_REC_PLAIN_MAX
.chunk:
    mov rdi, rbx
    mov esi, TLS_CT_APPDATA
    mov rdx, r12
    mov rcx, r13
    call tls_send_record
    test eax, eax
    jnz .done
    mov [rbx + TC_WRITE_PEND], r13d
.need:
    mov rdi, rbx
    call tls_io_request
    jmp .done
.complete:
    mov dword [rbx + TC_WRITE_PEND], 0
    xor eax, eax
    jmp .done
.zero:
    xor eax, eax
    xor edx, edx
    jmp .done
.state:
    mov eax, TLS_E_STATE
    jmp .done
.args:
    mov eax, TLS_E_ARGS
.done:
    pop r13
    pop r12
    pop rbx
    ret

; tls_read - receive application data.
; in:  RDI = ctx, RSI = buffer, RDX = length
; out: EAX = 0 with RDX = bytes copied (RDX = 0 once the peer has sent
;      close_notify), TLS_NEED_IO, or TLS_E_*.  Queued output (KeyUpdate
;      replies) is flushed before more input is requested.  Bytes of a record
;      larger than the buffer stay in TC_REC_BUF for the next call.
tls_read:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test rbx, rbx
    jz .args
    cmp dword [rbx + TC_MAGIC], TLS_CTX_MAGIC
    jne .args
    cmp dword [rbx + TC_IO_OP], 0
    jne .state
    test dword [rbx + TC_FLAGS], TLS_F_HS_DONE
    jz .state
    test r13, r13
    jz .zero
    mov eax, [rbx + TC_RECV_LEN]
    test eax, eax
    jz .fetch
    mov ecx, eax
    sub ecx, [rbx + TC_RECV_OFF]
    mov edx, r13d
    cmp r13, rcx
    jbe .pend_take
    mov edx, ecx
.pend_take:
    lea rsi, [rbx + TC_REC_BUF]
    mov eax, [rbx + TC_RECV_OFF]
    add rsi, rax
    mov rdi, r12
    mov r14d, edx
    mov rcx, rdx
    rep movsb
    mov eax, [rbx + TC_RECV_OFF]
    add eax, r14d
    mov [rbx + TC_RECV_OFF], eax
    cmp eax, [rbx + TC_RECV_LEN]
    jb .pend_done
    mov dword [rbx + TC_RECV_LEN], 0
    mov dword [rbx + TC_RECV_OFF], 0
.pend_done:
    xor eax, eax
    mov edx, r14d
    jmp .done
.fetch:
    test dword [rbx + TC_FLAGS], TLS_F_CLOSE_RECV
    jnz .zero
    mov eax, [rbx + TC_OUT_OFF]
    cmp eax, [rbx + TC_OUT_LEN]
    jb .need
    mov rdi, rbx
    call tls_recv_record
    test rax, rax
    jz .rec_err
    mov r14, rax
    mov r15, rdx
    mov ebp, ecx
    cmp ebp, TLS_CT_APPDATA
    je .app
    cmp ebp, TLS_CT_ALERT
    je .alert
    cmp ebp, TLS_CT_HANDSHAKE
    je .post_hs
    mov eax, TLS_E_RECORD
    jmp .done
.app:
    ; zero-length application records are legal (RFC 8446 5.1)
    test r15, r15
    jz .fetch
    mov rdx, r15
    cmp rdx, r13
    jbe .app_copy
    mov rdx, r13
.app_copy:
    mov rdi, r12
    mov rsi, r14
    mov r14, rdx
    mov rcx, rdx
    rep movsb
    cmp r14, r15
    jae .app_done
    mov [rbx + TC_RECV_LEN], r15d
    mov [rbx + TC_RECV_OFF], r14d
.app_done:
    xor eax, eax
    mov rdx, r14
    jmp .done
.alert:
    cmp r15, 2
    jne .bad_alert
    cmp byte [r14 + 1], 0
    jne .bad_alert
    or dword [rbx + TC_FLAGS], TLS_F_CLOSE_RECV
    jmp .zero
.bad_alert:
    mov eax, TLS_E_CRYPTO
    jmp .done
.post_hs:
    xor r14d, r14d
.ph_loop:
    cmp r14, r15
    jae .fetch
    mov rax, r15
    sub rax, r14
    cmp rax, 4
    jb .bad_record
    lea rdi, [rbx + TC_REC_BUF]
    add rdi, r14
    movzx ebp, byte [rdi]
    lea rdi, [rdi + 1]
    call tls_load_u24
    mov edx, eax
    lea rax, [rdx + 4]
    add rax, r14
    cmp rax, r15
    ja .bad_record
    mov [rsp], rdx
    mov rdi, rbx
    mov esi, ebp
    lea rdx, [rbx + TC_REC_BUF]
    add rdx, r14
    add rdx, 4
    mov rcx, rax
    sub rcx, r14
    sub rcx, 4
    call tls_post_handshake
    test eax, eax
    jnz .done
    mov rdx, [rsp]
    lea rax, [rdx + 4]
    add r14, rax
    jmp .ph_loop
.rec_err:
    cmp edx, TLS_NEED_IO
    je .need
    mov eax, edx
    jmp .done
.need:
    mov rdi, rbx
    call tls_io_request
    jmp .done
.bad_record:
    mov eax, TLS_E_RECORD
    jmp .done
.zero:
    xor eax, eax
    xor edx, edx
    jmp .done
.state:
    mov eax, TLS_E_STATE
    jmp .done
.args:
    mov eax, TLS_E_ARGS
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tls_close - queue close_notify (RFC 8446 6.1), wipe the traffic secrets and
; flush the output queue.
; in:  RDI = ctx
; out: EAX = 0 once the queue is drained, TLS_NEED_IO (service and call
;      again), or TLS_E_*.  The secrets are wiped on the first call whatever
;      the outcome; a caller abandoning the connection may skip the flush.
tls_close:
    push rbx
    push rbp
    sub rsp, 8
    mov rbx, rdi
    test rbx, rbx
    jz .args
    cmp dword [rbx + TC_MAGIC], TLS_CTX_MAGIC
    jne .args
    cmp dword [rbx + TC_IO_OP], 0
    jne .state
    test dword [rbx + TC_FLAGS], TLS_F_CLOSE_SENT
    jnz .flush
    xor ebp, ebp
    test dword [rbx + TC_FLAGS], TLS_F_HS_DONE
    jz .wipe
    lea rdx, [rbx + TC_TMP]
    mov byte [rdx + 0], 1
    mov byte [rdx + 1], 0
    mov rdi, rbx
    mov esi, TLS_CT_ALERT
    mov ecx, 2
    call tls_send_record
    mov ebp, eax
.wipe:
    or dword [rbx + TC_FLAGS], TLS_F_CLOSE_SENT
    lea rdi, [rbx + TC_ECDHE]
    mov esi, TC_TMP - TC_ECDHE
    call crypto_ct_zero
    lea rdi, [rbx + TC_CLIENT_GCM]
    mov esi, 2 * GCMK_SIZE
    call crypto_ct_zero
    and dword [rbx + TC_FLAGS], -1 - (TLS_F_ENC_WRITE + TLS_F_ENC_READ + TLS_F_HS_DONE)
    mov eax, ebp
    test eax, eax
    jnz .done
.flush:
    mov eax, [rbx + TC_OUT_OFF]
    cmp eax, [rbx + TC_OUT_LEN]
    jae .closed
    mov rdi, rbx
    call tls_io_request
    jmp .done
.closed:
    xor eax, eax
    jmp .done
.state:
    mov eax, TLS_E_STATE
    jmp .done
.args:
    mov eax, TLS_E_ARGS
.done:
    add rsp, 8
    pop rbp
    pop rbx
    ret

if defined BOOT_DIAGNOSTICS
section '.text' executable
; ===================================================== self-test support ===

ST_CI    = 0
ST_PTRS  = 208
ST_LENS  = 224
ST_OUT   = 240
ST_BODY  = 304
ST_TMP   = 368
ST_FRAME = 512

; st_service - serve the published I/O request of test_ctx from the mock
; streams: sends append to mock_out, receives drain mock_in (0 = EOF).
st_service:
    push rbx
    cmp dword [test_ctx + TC_IO_OP], TLS_IO_SEND
    je .send
    mov rbx, [mock_in_len]
    sub rbx, [mock_in_off]
    mov eax, [test_ctx + TC_IO_LEN]
    cmp rbx, rax
    jbe .take
    mov rbx, rax
.take:
    mov rdi, [test_ctx + TC_IO_PTR]
    lea rsi, [mock_in]
    add rsi, [mock_in_off]
    mov rdx, rbx
    mov rcx, rdx
    rep movsb
    add [mock_in_off], rbx
    jmp .report
.send:
    mov ebx, [test_ctx + TC_IO_LEN]
    lea rax, [rbx + 0]
    add rax, [mock_out_len]
    cmp rax, 40960
    ja .fail
    lea rdi, [mock_out]
    add rdi, [mock_out_len]
    mov rsi, [test_ctx + TC_IO_PTR]
    mov rdx, rbx
    mov rcx, rdx
    rep movsb
    add [mock_out_len], rbx
.report:
    lea rdi, [test_ctx]
    mov rsi, rbx
    call tls_io_done
    pop rbx
    ret
.fail:
    mov eax, TLS_E_IO
    pop rbx
    ret

; st_send - tls_send_record on test_ctx, then flush the queue to mock_out.
; out: EAX as tls_send_record (or TLS_E_IO from the mock)
st_send:
    call tls_send_record
    test eax, eax
    jnz .done
.flush:
    mov eax, [test_ctx + TC_OUT_OFF]
    cmp eax, [test_ctx + TC_OUT_LEN]
    jae .ok
    lea rdi, [test_ctx]
    call tls_io_request
    call st_service
    test eax, eax
    jz .flush
    ret
.ok:
    xor eax, eax
.done:
    ret

; st_recv - tls_recv_record on test_ctx, servicing receive requests.
st_recv:
.loop:
    lea rdi, [test_ctx]
    call tls_recv_record
    test rax, rax
    jnz .done
    cmp edx, TLS_NEED_IO
    jne .done
    lea rdi, [test_ctx]
    call tls_io_request
    call st_service
    test eax, eax
    jz .loop
    xor eax, eax
    mov edx, TLS_E_IO
.done:
    ret

; st_hs_read - tls_hs_read on test_ctx, servicing receive requests.
st_hs_read:
.loop:
    lea rdi, [test_ctx]
    call tls_hs_read
    cmp eax, TLS_NEED_IO
    jne .done
    lea rdi, [test_ctx]
    call tls_io_request
    call st_service
    test eax, eax
    jz .loop
.done:
    ret

; st_init - reset the shared context and mock streams.
st_init:
    lea rdi, [test_ctx]
    call tls_ctx_init
    mov qword [mock_out_len], 0
    mov qword [mock_in_len], 0
    mov qword [mock_in_off], 0
    ret

; tls_self_test - deterministic component and protocol self-test.
; out: EAX = 0 on success, or the first failing test number.
tls_self_test:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, ST_FRAME
    ; 1. context initialisation and argument checking
    xor edi, edi
    call tls_ctx_init
    cmp eax, TLS_E_ARGS
    jne .f1
    lea rdi, [test_ctx]
    call tls_ctx_init
    test eax, eax
    jnz .f1
    cmp dword [test_ctx + TC_MAGIC], TLS_CTX_MAGIC
    jne .f1
    ; 2. plaintext record framing
    call st_init
    test eax, eax
    jnz .f2
    mov rdi, test_ctx
    mov esi, TLS_CT_HANDSHAKE
    lea rdx, [test_hello]
    mov ecx, 5
    call st_send
    test eax, eax
    jnz .f2
    cmp qword [mock_out_len], 10
    jne .f2
    cmp byte [mock_out + 0], TLS_CT_HANDSHAKE
    jne .f2
    cmp byte [mock_out + 1], 3
    jne .f2
    cmp byte [mock_out + 2], 3
    jne .f2
    cmp byte [mock_out + 3], 0
    jne .f2
    cmp byte [mock_out + 4], 5
    jne .f2
    lea rdi, [mock_out + 5]
    lea rsi, [test_hello]
    mov edx, 5
    call crypto_ct_memcmp
    test eax, eax
    jnz .f2
    ; 3. malformed record headers
    call st_init
    mov byte [mock_in + 0], TLS_CT_HANDSHAKE
    mov byte [mock_in + 1], 3
    mov byte [mock_in + 2], 3
    mov byte [mock_in + 3], 0
    mov byte [mock_in + 4], 0
    mov qword [mock_in_len], 5
    mov qword [mock_in_off], 0
    call st_recv
    test rax, rax
    jnz .f3
    call st_init
    mov byte [mock_in + 0], TLS_CT_HANDSHAKE
    mov byte [mock_in + 1], 3
    mov byte [mock_in + 2], 2
    mov byte [mock_in + 3], 0
    mov byte [mock_in + 4], 1
    mov qword [mock_in_len], 5
    mov qword [mock_in_off], 0
    call st_recv
    test rax, rax
    jnz .f3
    call st_init
    mov byte [mock_in + 0], TLS_CT_APPDATA
    mov byte [mock_in + 1], 3
    mov byte [mock_in + 2], 3
    mov byte [mock_in + 3], 0
    mov byte [mock_in + 4], 1
    mov qword [mock_in_len], 5
    mov qword [mock_in_off], 0
    call st_recv
    test rax, rax
    jnz .f3
    call st_init
    mov byte [mock_in + 0], TLS_CT_HANDSHAKE
    mov byte [mock_in + 1], 3
    mov byte [mock_in + 2], 3
    mov byte [mock_in + 3], 0x40
    mov byte [mock_in + 4], 1
    mov qword [mock_in_len], 5
    mov qword [mock_in_off], 0
    call st_recv
    test rax, rax
    jnz .f3
    ; 4. ChaCha20-Poly1305 record round trip
    call st_init
    mov dword [test_ctx + TC_CIPHER], TLS_CIPHER_CHACHA
    mov dword [test_ctx + TC_FLAGS], TLS_F_HS_DONE + TLS_F_ENC_WRITE + TLS_F_ENC_READ
    mov qword [test_ctx + TC_SEQ_SEND], 0
    mov qword [test_ctx + TC_SEQ_RECV], 0
    lea rdi, [test_ctx + TC_CLIENT_KEY]
    lea rsi, [test_key32]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    lea rdi, [test_ctx + TC_SERVER_KEY]
    lea rsi, [test_key32]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    lea rdi, [test_ctx + TC_CLIENT_IV]
    lea rsi, [test_iv12]
    mov edx, 12
    mov rcx, rdx
    rep movsb
    lea rdi, [test_ctx + TC_SERVER_IV]
    lea rsi, [test_iv12]
    mov edx, 12
    mov rcx, rdx
    rep movsb
    mov qword [mock_out_len], 0
    mov rdi, test_ctx
    mov esi, TLS_CT_APPDATA
    lea rdx, [test_hello]
    mov ecx, 5
    call st_send
    test eax, eax
    jnz .f4
    lea rdi, [mock_in]
    lea rsi, [mock_out]
    mov rdx, [mock_out_len]
    mov rcx, rdx
    rep movsb
    mov rax, [mock_out_len]
    mov [mock_in_len], rax
    mov qword [mock_in_off], 0
    call st_recv
    test rax, rax
    jz .f4
    cmp rdx, 5
    jne .f4
    cmp ecx, TLS_CT_APPDATA
    jne .f4
    mov rdi, rax
    lea rsi, [test_hello]
    mov edx, 5
    call crypto_ct_memcmp
    test eax, eax
    jnz .f4
    ; 5. AES-128-GCM record round trip
    call st_init
    mov dword [test_ctx + TC_CIPHER], TLS_CIPHER_AES128
    mov dword [test_ctx + TC_FLAGS], TLS_F_HS_DONE + TLS_F_ENC_WRITE + TLS_F_ENC_READ
    mov qword [test_ctx + TC_SEQ_SEND], 0
    mov qword [test_ctx + TC_SEQ_RECV], 0
    lea rdi, [test_ctx + TC_CLIENT_KEY]
    lea rsi, [test_key16]
    mov edx, 16
    mov rcx, rdx
    rep movsb
    lea rdi, [test_ctx + TC_SERVER_KEY]
    lea rsi, [test_key16]
    mov edx, 16
    mov rcx, rdx
    rep movsb
    lea rdi, [test_ctx + TC_CLIENT_IV]
    lea rsi, [test_iv12]
    mov edx, 12
    mov rcx, rdx
    rep movsb
    lea rdi, [test_ctx + TC_SERVER_IV]
    lea rsi, [test_iv12]
    mov edx, 12
    mov rcx, rdx
    rep movsb
    mov rdi, test_ctx
    xor esi, esi
    call tls_gcm_key
    test eax, eax
    jnz .f5
    mov rdi, test_ctx
    mov esi, 1
    call tls_gcm_key
    test eax, eax
    jnz .f5
    mov qword [mock_out_len], 0
    mov rdi, test_ctx
    mov esi, TLS_CT_APPDATA
    lea rdx, [test_hello]
    mov ecx, 5
    call st_send
    test eax, eax
    jnz .f5
    lea rdi, [mock_in]
    lea rsi, [mock_out]
    mov rdx, [mock_out_len]
    mov rcx, rdx
    rep movsb
    mov rax, [mock_out_len]
    mov [mock_in_len], rax
    mov qword [mock_in_off], 0
    call st_recv
    test rax, rax
    jz .f5
    cmp rdx, 5
    jne .f5
    mov rdi, rax
    lea rsi, [test_hello]
    mov edx, 5
    call crypto_ct_memcmp
    test eax, eax
    jnz .f5
    ; 6. sequence-number overflow
    mov qword [test_ctx + TC_SEQ_SEND], -1
    mov rdi, test_ctx
    mov esi, TLS_CT_APPDATA
    lea rdx, [test_hello]
    mov ecx, 5
    call st_send
    cmp eax, TLS_E_OVERFLOW
    jne .f6
    mov qword [test_ctx + TC_SEQ_SEND], 0
    mov qword [test_ctx + TC_SEQ_RECV], -1
    mov qword [mock_in_len], 26
    mov qword [mock_in_off], 0
    call st_recv
    test rax, rax
    jnz .f6
    ; 7. transcript vector
    call st_init
    lea rdi, [test_ctx + TC_SHA]
    mov esi, [cpu_caps]
    call crypto_sha256_init
    lea rdi, [test_ctx + TC_SHA]
    lea rsi, [test_m1]
    mov edx, 5
    call crypto_sha256_update
    lea rdi, [test_ctx + TC_SHA]
    lea rsi, [test_m2]
    mov edx, 6
    call crypto_sha256_update
    lea rdi, [test_ctx]
    lea rsi, [rsp + ST_OUT]
    call tls_transcript_hash
    test eax, eax
    jnz .f7
    lea rdi, [rsp + ST_OUT]
    lea rsi, [test_transcript_hash]
    mov edx, 32
    call crypto_ct_memcmp
    test eax, eax
    jnz .f7
    ; 8. key schedule vector
    call st_init
    lea rdi, [test_ctx + TC_ECDHE]
    lea rsi, [test_ecdhe]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    mov rdi, test_ctx
    lea rsi, [test_ks_th]
    call tls_key_schedule
    test eax, eax
    jnz .f8
    lea rdi, [test_ctx + TC_EARLY]
    lea rsi, [test_early]
    mov edx, 32
    call crypto_ct_memcmp
    test eax, eax
    jnz .f8
    lea rdi, [test_ctx + TC_HANDSHAKE]
    lea rsi, [test_hs_secret]
    mov edx, 32
    call crypto_ct_memcmp
    test eax, eax
    jnz .f8
    lea rdi, [test_ctx + TC_CHS_SECRET]
    lea rsi, [test_chs]
    mov edx, 32
    call crypto_ct_memcmp
    test eax, eax
    jnz .f8
    lea rdi, [test_ctx + TC_SHS_SECRET]
    lea rsi, [test_shs]
    mov edx, 32
    call crypto_ct_memcmp
    test eax, eax
    jnz .f8
    lea rdi, [test_ctx + TC_MASTER]
    lea rsi, [test_master]
    mov edx, 32
    call crypto_ct_memcmp
    test eax, eax
    jnz .f8
    ; 9. handshake traffic keys and finished keys
    mov dword [test_ctx + TC_CIPHER], TLS_CIPHER_AES128
    mov rdi, test_ctx
    call tls_install_hs_keys
    test eax, eax
    jnz .f9
    lea rdi, [test_ctx + TC_CLIENT_KEY]
    lea rsi, [test_chs_key16]
    mov edx, 16
    call crypto_ct_memcmp
    test eax, eax
    jnz .f9
    lea rdi, [test_ctx + TC_CLIENT_IV]
    lea rsi, [test_chs_iv]
    mov edx, 12
    call crypto_ct_memcmp
    test eax, eax
    jnz .f9
    lea rdi, [test_ctx + TC_SERVER_KEY]
    lea rsi, [test_shs_key16]
    mov edx, 16
    call crypto_ct_memcmp
    test eax, eax
    jnz .f9
    lea rdi, [test_ctx + TC_SERVER_IV]
    lea rsi, [test_shs_iv]
    mov edx, 12
    call crypto_ct_memcmp
    test eax, eax
    jnz .f9
    lea rdi, [test_ctx + TC_FIN_C]
    lea rsi, [test_fin_key_c]
    mov edx, 32
    call crypto_ct_memcmp
    test eax, eax
    jnz .f9
    ; 10. Finished HMAC vector
    lea rdi, [test_ctx + TC_FIN_C]
    lea rsi, [test_ks_th]
    lea rdx, [rsp + ST_OUT]
    call tls_finished
    test eax, eax
    jnz .f10
    lea rdi, [rsp + ST_OUT]
    lea rsi, [test_finished_c]
    mov edx, 32
    call crypto_ct_memcmp
    test eax, eax
    jnz .f10
    ; 11. certificate chain, Ed25519 leaf and root (root is the anchor)
    call st_init
    lea rax, [test_ed_root]
    mov [test_ctx + TC_ANCHOR_PTR], rax
    mov qword [test_ctx + TC_ANCHOR_LEN], 257
    lea rax, [test_ed_leaf]
    mov [rsp + ST_PTRS], rax
    lea rax, [test_ed_root]
    mov [rsp + ST_PTRS + 8], rax
    mov qword [rsp + ST_LENS], 268
    mov qword [rsp + ST_LENS + 8], 257
    mov rdi, test_ctx
    lea rsi, [rsp + ST_PTRS]
    lea rdx, [rsp + ST_LENS]
    mov ecx, 2
    lea r8, [test_host]
    mov r9d, 8
    mov r10, 1780272000
    call tls_verify_chain
    test eax, eax
    jnz .f11
    ; 12. hostname, expiry, trust-anchor and clock failures
    mov rdi, test_ctx
    lea rsi, [rsp + ST_PTRS]
    lea rdx, [rsp + ST_LENS]
    mov ecx, 2
    lea r8, [test_bad_host]
    mov r9d, 10
    mov r10, 1780272000
    call tls_verify_chain
    test eax, eax
    jz .f12
    lea rax, [test_ed_expired]
    mov [rsp + ST_PTRS], rax
    mov rdi, test_ctx
    lea rsi, [rsp + ST_PTRS]
    lea rdx, [rsp + ST_LENS]
    mov ecx, 2
    lea r8, [test_host]
    mov r9d, 8
    mov r10, 1780272000
    call tls_verify_chain
    test eax, eax
    jz .f12
    lea rax, [test_ed_leaf]
    mov [rsp + ST_PTRS], rax
    ; a different anchor of the same length must not be accepted
    lea rax, [test_ed_leaf]
    mov [test_ctx + TC_ANCHOR_PTR], rax
    mov rdi, test_ctx
    lea rsi, [rsp + ST_PTRS]
    lea rdx, [rsp + ST_LENS]
    mov ecx, 2
    lea r8, [test_host]
    mov r9d, 8
    mov r10, 1780272000
    call tls_verify_chain
    test eax, eax
    jz .f12
    lea rax, [test_ed_root]
    mov [test_ctx + TC_ANCHOR_PTR], rax
    mov qword [test_ctx + TC_ANCHOR_LEN], 256
    mov rdi, test_ctx
    lea rsi, [rsp + ST_PTRS]
    lea rdx, [rsp + ST_LENS]
    mov ecx, 2
    lea r8, [test_host]
    mov r9d, 8
    mov r10, 1780272000
    call tls_verify_chain
    test eax, eax
    jz .f12
    mov qword [test_ctx + TC_ANCHOR_LEN], 257
    ; unknown wall clock
    mov rdi, test_ctx
    lea rsi, [rsp + ST_PTRS]
    lea rdx, [rsp + ST_LENS]
    mov ecx, 2
    lea r8, [test_host]
    mov r9d, 8
    mov r10, 0
    call tls_verify_chain
    test eax, eax
    jz .f12
    ; 13. malformed certificate DER
    lea rdi, [test_ed_leaf]
    mov esi, 267
    lea rdx, [rsp + ST_CI]
    call tls_cert_parse
    test eax, eax
    jz .f13
    ; 14. X25519 shared secret (RFC 7748 5.2) and small-order rejection
    call st_init
    mov dword [test_ctx + TC_PEER_GROUP], TLS_GROUP_X25519
    lea rdi, [test_ctx + TC_X_PRIV]
    lea rsi, [test_x25519_scalar]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    lea rdi, [test_ctx + TC_PEER_PUB]
    lea rsi, [test_x25519_u]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    lea rdi, [test_ctx]
    call tls_ecdhe
    test eax, eax
    jnz .f14
    lea rdi, [test_ctx + TC_ECDHE]
    lea rsi, [test_x25519_out]
    mov edx, 32
    call crypto_ct_memcmp
    test eax, eax
    jnz .f14
    lea rdi, [test_ctx + TC_PEER_PUB]
    mov esi, 32
    mov rcx, rsi
    xor eax, eax
    rep stosb
    lea rdi, [test_ctx]
    call tls_ecdhe
    test eax, eax
    jz .f14
    ; 15. Ed25519 RFC 8032 vector through the certificate signature path
    mov edi, SIGALG_ED25519
    mov esi, PUBTYPE_ED25519
    lea rdx, [test_ed_rfc_pk]
    lea rcx, [test_p256_msg]
    xor r8d, r8d
    lea r9, [test_ed_rfc_sig]
    mov r10d, 64
    call tls_verify_sig
    test eax, eax
    jnz .f15
    mov edi, SIGALG_ED25519
    mov esi, PUBTYPE_ED25519
    lea rdx, [test_ed_rfc_pk]
    lea rcx, [test_p256_msg]
    xor r8d, r8d
    lea r9, [test_ed_rfc_sig]
    mov r10d, 63
    call tls_verify_sig
    test eax, eax
    jz .f15
    lea rdi, [rsp + ST_BODY]
    lea rsi, [test_ed_rfc_sig]
    mov edx, 64
    mov rcx, rdx
    rep movsb
    xor byte [rsp + ST_BODY], 1
    mov edi, SIGALG_ED25519
    mov esi, PUBTYPE_ED25519
    lea rdx, [test_ed_rfc_pk]
    lea rcx, [test_p256_msg]
    xor r8d, r8d
    lea r9, [rsp + ST_BODY]
    mov r10d, 64
    call tls_verify_sig
    test eax, eax
    jz .f15
    ; 16. P-256 ECDSA vector from the EC leaf (DER signature decoding)
    lea rdi, [test_ec_leaf]
    mov esi, 334
    lea rdx, [rsp + ST_CI]
    call tls_cert_parse
    test eax, eax
    jnz .f16
    mov rdi, [rsp + ST_CI + CI_PUB]
    lea rsi, [test_p256_msg]
    mov edx, 21
    lea rcx, [test_ec_sig_der]
    mov r8d, 72
    call tls_ecdsa_verify
    test eax, eax
    jnz .f16
    lea rdi, [rsp + ST_BODY]
    lea rsi, [test_ec_sig_der]
    mov edx, 72
    mov rcx, rdx
    rep movsb
    xor byte [rsp + ST_BODY + 10], 1
    mov rdi, [rsp + ST_CI + CI_PUB]
    lea rsi, [test_p256_msg]
    mov edx, 21
    lea rcx, [rsp + ST_BODY]
    mov r8d, 72
    call tls_ecdsa_verify
    test eax, eax
    jz .f16
    ; a non-minimal INTEGER encoding (extra 0x00 before r) is rejected
    lea rdi, [rsp + ST_BODY]
    lea rsi, [test_ec_sig_der]
    mov edx, 72
    mov rcx, rdx
    rep movsb
    mov byte [rsp + ST_BODY + 5], 0
    mov byte [rsp + ST_BODY + 4], 0
    mov rdi, [rsp + ST_CI + CI_PUB]
    lea rsi, [test_p256_msg]
    mov edx, 21
    lea rcx, [rsp + ST_BODY]
    mov r8d, 72
    call tls_ecdsa_verify
    test eax, eax
    jz .f16
    ; 17. CertificateVerify construction and verification
    lea rdi, [test_ed_leaf]
    mov esi, 268
    lea rdx, [rsp + ST_CI]
    call tls_cert_parse
    test eax, eax
    jnz .f17
    mov eax, [rsp + ST_CI + CI_PUBTYPE]
    mov [test_ctx + TC_LEAF_PUBTYPE], eax
    lea rdi, [test_ctx + TC_LEAF_PUB]
    mov rsi, [rsp + ST_CI + CI_PUB]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    mov rdi, test_ctx
    mov esi, SIGALG_ED25519
    lea rdx, [test_ed_cv_sig]
    mov ecx, 64
    lea r8, [test_cv_hash]
    call tls_cert_verify_now
    test eax, eax
    jnz .f17
    lea rdi, [rsp + ST_BODY]
    lea rsi, [test_cv_hash]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    xor byte [rsp + ST_BODY], 1
    mov rdi, test_ctx
    mov esi, SIGALG_ED25519
    lea rdx, [test_ed_cv_sig]
    mov ecx, 64
    lea r8, [rsp + ST_BODY]
    call tls_cert_verify_now
    test eax, eax
    jz .f17
    ; 18. renegotiation and unknown post-handshake messages
    call st_init
    mov dword [test_ctx + TC_FLAGS], TLS_F_HS_DONE
    mov rdi, test_ctx
    mov esi, TLS_HS_CLIENT_HELLO
    lea rdx, [test_hello]
    mov ecx, 5
    call tls_post_handshake
    test eax, eax
    jz .f18
    mov rdi, test_ctx
    mov esi, 0x7f
    lea rdx, [test_hello]
    mov ecx, 5
    call tls_post_handshake
    test eax, eax
    jz .f18
    ; 19. NewSessionTicket parsing
    lea rdi, [rsp + ST_BODY]
    mov byte [rdi + 0], 0
    mov byte [rdi + 1], 0
    mov byte [rdi + 2], 0
    mov byte [rdi + 3], 0
    mov byte [rdi + 4], 0
    mov byte [rdi + 5], 0
    mov byte [rdi + 6], 0
    mov byte [rdi + 7], 0
    mov byte [rdi + 8], 0
    mov byte [rdi + 9], 0
    mov byte [rdi + 10], 1
    mov byte [rdi + 11], 0xab
    mov byte [rdi + 12], 0
    mov byte [rdi + 13], 0
    mov rdi, test_ctx
    mov esi, TLS_HS_NEW_SESSION
    lea rdx, [rsp + ST_BODY]
    mov ecx, 14
    call tls_post_handshake
    test eax, eax
    jnz .f19
    mov rdi, test_ctx
    mov esi, TLS_HS_NEW_SESSION
    lea rdx, [rsp + ST_BODY]
    mov ecx, 5
    call tls_post_handshake
    test eax, eax
    jz .f19
    ; 20. KeyUpdate application and limit
    call st_init
    mov dword [test_ctx + TC_CIPHER], TLS_CIPHER_AES128
    mov dword [test_ctx + TC_FLAGS], TLS_F_HS_DONE + TLS_F_ENC_WRITE + TLS_F_ENC_READ
    mov qword [test_ctx + TC_SEQ_SEND], 0
    mov qword [test_ctx + TC_SEQ_RECV], 0
    mov dword [test_ctx + TC_KEY_UPDATES], 0
    lea rdi, [test_ctx + TC_SAS_SECRET]
    lea rsi, [test_sas_in]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    lea rdi, [test_ctx + TC_CAS_SECRET]
    lea rsi, [test_cas_in]
    mov edx, 32
    mov rcx, rdx
    rep movsb
    mov byte [rsp + ST_BODY], 0
    mov rdi, test_ctx
    mov esi, TLS_HS_KEY_UPDATE
    lea rdx, [rsp + ST_BODY]
    mov ecx, 1
    call tls_post_handshake
    test eax, eax
    jnz .f20
    cmp dword [test_ctx + TC_KEY_UPDATES], 1
    jne .f20
    cmp qword [test_ctx + TC_SEQ_RECV], 0
    jne .f20
    lea rdi, [test_ctx + TC_SAS_SECRET]
    lea rsi, [test_sas_in]
    mov edx, 32
    call crypto_ct_memcmp
    test eax, eax
    jz .f20
    mov dword [test_ctx + TC_KEY_UPDATES], TLS_MAX_KEY_UPDATES
    mov rdi, test_ctx
    mov esi, TLS_HS_KEY_UPDATE
    lea rdx, [rsp + ST_BODY]
    mov ecx, 1
    call tls_post_handshake
    test eax, eax
    jz .f20
    ; 21. record fragmentation
    call st_init
    mov qword [mock_out_len], 0
    mov rdi, test_ctx
    mov esi, TLS_CT_HANDSHAKE
    lea rdx, [test_big]
    mov ecx, 20000
    call st_send
    test eax, eax
    jnz .f21
    cmp qword [mock_out_len], 20010
    jne .f21
    cmp byte [mock_out + 0], TLS_CT_HANDSHAKE
    jne .f21
    lea rdi, [mock_out + 3]
    call tls_load_u16
    cmp eax, 16384
    jne .f21
    lea rdi, [mock_out + 16392]
    call tls_load_u16
    cmp eax, 3616
    jne .f21
    cmp byte [mock_out + 16389], TLS_CT_HANDSHAKE
    jne .f21






    ; 22. handshake reassembly across records
    call st_init
    mov dword [test_ctx + TC_HS_LEN], 0
    mov dword [test_ctx + TC_HS_OFF], 0
    lea rdi, [mock_in]
    mov byte [rdi + 0], TLS_CT_HANDSHAKE
    mov byte [rdi + 1], 3
    mov byte [rdi + 2], 3
    mov byte [rdi + 3], 0
    mov byte [rdi + 4], 9
    mov byte [rdi + 5], TLS_HS_ENCRYPTED_EXT
    mov byte [rdi + 6], 0
    mov byte [rdi + 7], 0
    mov byte [rdi + 8], 12
    lea rsi, [test_hs_body]
    mov edx, 5
    lea rdi, [mock_in + 9]
    mov rcx, rdx
    rep movsb
    lea rdi, [mock_in + 14]
    mov byte [rdi + 0], TLS_CT_HANDSHAKE
    mov byte [rdi + 1], 3
    mov byte [rdi + 2], 3
    mov byte [rdi + 3], 0
    mov byte [rdi + 4], 7
    lea rsi, [test_hs_body + 5]
    mov edx, 7
    lea rdi, [mock_in + 19]
    mov rcx, rdx
    rep movsb
    mov qword [mock_in_len], 26
    mov qword [mock_in_off], 0
    call st_hs_read
    test eax, eax
    jnz .f22
    cmp dword [test_ctx + TC_MSG_TYPE], TLS_HS_ENCRYPTED_EXT
    jne .f22
    cmp dword [test_ctx + TC_MSG_LEN], 12
    jne .f22
    mov rdi, [test_ctx + TC_MSG_PTR]
    lea rsi, [test_hs_body]
    mov edx, 12
    call crypto_ct_memcmp
    test eax, eax
    jnz .f22
    ; 23. I/O request protocol: end of stream inside a record header is
    ; TLS_E_IO; tls_io_done without a request and over-long counts fail
    call st_init
    mov byte [mock_in + 0], TLS_CT_HANDSHAKE
    mov byte [mock_in + 1], 3
    mov qword [mock_in_len], 2
    call st_recv
    test rax, rax
    jnz .f23
    cmp edx, TLS_E_IO
    jne .f23
    lea rdi, [test_ctx]
    mov esi, 1
    call tls_io_done
    cmp eax, TLS_E_ARGS
    jne .f23
    call st_init
    lea rdi, [test_ctx]
    call tls_io_request
    cmp eax, TLS_NEED_IO
    jne .f23
    cmp dword [test_ctx + TC_IO_OP], TLS_IO_RECV
    jne .f23
    cmp dword [test_ctx + TC_IO_LEN], TLS_HEADER_LEN
    jne .f23
    lea rdi, [test_ctx]
    mov esi, TLS_HEADER_LEN + 1
    call tls_io_done
    cmp eax, TLS_E_ARGS
    jne .f23
    ; all tests passed
    xor eax, eax
    jmp .done
.f1:
    mov eax, 1
    jmp .done
.f2:
    mov eax, 2
    jmp .done
.f3:
    mov eax, 3
    jmp .done
.f4:
    mov eax, 4
    jmp .done
.f5:
    mov eax, 5
    jmp .done
.f6:
    mov eax, 6
    jmp .done
.f7:
    mov eax, 7
    jmp .done
.f8:
    mov eax, 8
    jmp .done
.f9:
    mov eax, 9
    jmp .done
.f10:
    mov eax, 10
    jmp .done
.f11:
    mov eax, 11
    jmp .done
.f12:
    mov eax, 12
    jmp .done
.f13:
    mov eax, 13
    jmp .done
.f14:
    mov eax, 14
    jmp .done
.f15:
    mov eax, 15
    jmp .done
.f16:
    mov eax, 16
    jmp .done
.f17:
    mov eax, 17
    jmp .done
.f18:
    mov eax, 18
    jmp .done
.f19:
    mov eax, 19
    jmp .done
.f20:
    mov eax, 20
    jmp .done
.f21:
    mov eax, 21
    jmp .done
.f22:
    mov eax, 22
    jmp .done
.f23:
    mov eax, 23
.done:
    add rsp, ST_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
test_hello:
    db 'hello'
test_host:
    db 'tls.test'
test_bad_host:
    db 'wrong.test'
test_key32:
    db 0x00,0x01,0x02,0x03,0x04,0x05,0x06,0x07,0x08,0x09,0x0a,0x0b,0x0c,0x0d,0x0e,0x0f
    db 0x10,0x11,0x12,0x13,0x14,0x15,0x16,0x17,0x18,0x19,0x1a,0x1b,0x1c,0x1d,0x1e,0x1f
test_key16:
    db 0x00,0x01,0x02,0x03,0x04,0x05,0x06,0x07,0x08,0x09,0x0a,0x0b,0x0c,0x0d,0x0e,0x0f
test_iv12:
    db 0x10,0x11,0x12,0x13,0x14,0x15,0x16,0x17,0x18,0x19,0x1a,0x1b
test_m1:
    db 1,0,0,1,0x41
test_m2:
    db 2,0,0,2,0x42,0x43
test_transcript_hash:
    db 0x6a,0x98,0x9f,0x94,0x67,0xb2,0x3a,0x5e,0xdc,0x55,0x95,0x4b,0xd8,0xfd,0xfa,0x03
    db 0x05,0xf7,0xa9,0x27,0x10,0xff,0xac,0xd5,0xb0,0xac,0xc9,0x45,0x4d,0x0a,0x5e,0xea
test_ks_th:
    db 0xe3,0x30,0x7d,0xff,0x1a,0xdf,0xa4,0xae,0x20,0x05,0xb5,0xae,0xfd,0x99,0x18,0xfc
    db 0xd5,0xdb,0x85,0x45,0x48,0xd9,0x8f,0x6b,0x8b,0x1e,0x45,0x4f,0x58,0xc8,0x5d,0xb6
test_ecdhe:
    db 0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42
    db 0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42
test_early:
    db 0x33,0xad,0x0a,0x1c,0x60,0x7e,0xc0,0x3b,0x09,0xe6,0xcd,0x98,0x93,0x68,0x0c,0xe2
    db 0x10,0xad,0xf3,0x00,0xaa,0x1f,0x26,0x60,0xe1,0xb2,0x2e,0x10,0xf1,0x70,0xf9,0x2a
test_hs_secret:
    db 0xbb,0x51,0x8f,0x06,0x1c,0x91,0x10,0x17,0xf1,0xd2,0x64,0x03,0x16,0x55,0x41,0x25
    db 0xae,0xc1,0x21,0x03,0x60,0xff,0x49,0xb8,0x91,0x94,0x57,0xef,0x57,0xae,0xce,0xc1
test_chs:
    db 0xab,0xd8,0x11,0x28,0x94,0x40,0x83,0xf4,0x92,0x64,0xdc,0x35,0xc3,0xc9,0x55,0x26
    db 0xea,0x37,0x04,0x49,0x74,0x46,0x2d,0xc2,0x07,0x2a,0x15,0xd0,0xab,0x54,0xa8,0xbc
test_shs:
    db 0x64,0x95,0x5c,0xe5,0x55,0x85,0x3f,0xfa,0x1e,0xb2,0x7d,0xc3,0x38,0xab,0x6f,0x3c
    db 0xc1,0x16,0x25,0xa4,0xd8,0x53,0x46,0x8e,0xfa,0x67,0xe8,0xb0,0x88,0x20,0xf9,0x51
test_master:
    db 0xcc,0xbc,0x30,0xe1,0xcd,0x73,0x6f,0x5f,0x4a,0x96,0xb9,0x16,0x53,0x06,0x11,0x7b
    db 0xd6,0xff,0x8c,0xf0,0x1c,0x84,0x46,0x58,0x1b,0x5a,0x7a,0x59,0xdf,0x7b,0xad,0x05
test_chs_key16:
    db 0x15,0xac,0x06,0xb2,0x6e,0x76,0x18,0xd6,0xe3,0xa6,0xa6,0x9d,0xe6,0xff,0xae,0x89
test_chs_iv:
    db 0x00,0x05,0x43,0x6d,0xe3,0x49,0xeb,0x25,0x68,0x43,0xe6,0xf3
test_shs_key16:
    db 0x18,0x0e,0x31,0x4d,0xd7,0x07,0x98,0x4d,0xa8,0x13,0xeb,0x84,0x98,0xa7,0x5a,0xc0
test_shs_iv:
    db 0x0c,0x7d,0xca,0xbd,0x7b,0xd2,0x33,0xcf,0x06,0xd4,0x70,0x01
test_fin_key_c:
    db 0x60,0x89,0x72,0xc2,0xa7,0xc0,0x46,0x44,0xe5,0xb6,0x68,0xa7,0x6d,0xa1,0x0c,0x80
    db 0xbd,0xaf,0x81,0x2d,0x32,0x70,0x45,0x10,0x6f,0x49,0x99,0x32,0x47,0x7b,0xfe,0xc6
test_finished_c:
    db 0x91,0x1b,0xa0,0xae,0x1e,0x75,0x02,0x58,0x6b,0x46,0x42,0xc5,0xf4,0xe4,0x4b,0xbc
    db 0xcb,0x68,0xbb,0x96,0xcc,0x56,0x9a,0xfb,0x73,0xd1,0x72,0xed,0xef,0xb4,0x79,0xe8
test_sas_in:
    db 0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11
    db 0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11
test_cas_in:
    db 0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22
    db 0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22,0x22
test_hs_body:
    db 0x30,0x31,0x32,0x33,0x34,0x35,0x36,0x37,0x38,0x39,0x3a,0x3b

section '.bss' writeable
align 8
test_ctx:
    rb TC_SIZE
mock_out:
    rb 40960
mock_in:
    rb 40960
mock_out_len:
    rb 8
mock_in_len:
    rb 8
mock_in_off:
    rb 8
test_big:
    rb 20000

section '.rodata' align 16
test_ed_root:
    db 0x30,0x81,0xfe,0x30,0x81,0xb1,0xa0,0x03,0x02,0x01,0x02,0x02,0x08,0x12,0x34,0x56
    db 0x78,0x90,0xab,0xcd,0xef,0x30,0x05,0x06,0x03,0x2b,0x65,0x70,0x30,0x1b,0x31,0x19
    db 0x30,0x17,0x06,0x03,0x55,0x04,0x03,0x0c,0x10,0x54,0x4c,0x53,0x20,0x54,0x65,0x73
    db 0x74,0x20,0x45,0x64,0x20,0x52,0x6f,0x6f,0x74,0x30,0x1e,0x17,0x0d,0x32,0x35,0x30
    db 0x31,0x30,0x31,0x30,0x30,0x30,0x30,0x30,0x30,0x5a,0x17,0x0d,0x33,0x35,0x30,0x31
    db 0x30,0x31,0x30,0x30,0x30,0x30,0x30,0x30,0x5a,0x30,0x1b,0x31,0x19,0x30,0x17,0x06
    db 0x03,0x55,0x04,0x03,0x0c,0x10,0x54,0x4c,0x53,0x20,0x54,0x65,0x73,0x74,0x20,0x45
    db 0x64,0x20,0x52,0x6f,0x6f,0x74,0x30,0x2a,0x30,0x05,0x06,0x03,0x2b,0x65,0x70,0x03
    db 0x21,0x00,0x79,0xb5,0x56,0x2e,0x8f,0xe6,0x54,0xf9,0x40,0x78,0xb1,0x12,0xe8,0xa9
    db 0x8b,0xa7,0x90,0x1f,0x85,0x3a,0xe6,0x95,0xbe,0xd7,0xe0,0xe3,0x91,0x0b,0xad,0x04
    db 0x96,0x64,0xa3,0x13,0x30,0x11,0x30,0x0f,0x06,0x03,0x55,0x1d,0x13,0x01,0x01,0xff
    db 0x04,0x05,0x30,0x03,0x01,0x01,0xff,0x30,0x05,0x06,0x03,0x2b,0x65,0x70,0x03,0x41
    db 0x00,0x65,0xe8,0xe5,0x5c,0x5b,0x8f,0x87,0xed,0xef,0x48,0x0a,0x39,0xc4,0xd8,0xed
    db 0xe3,0x32,0x8b,0x04,0x58,0x5e,0xef,0xf5,0xfb,0x0c,0x3a,0x77,0x6a,0x9a,0x77,0x04
    db 0xaf,0x78,0x23,0xbc,0xbd,0x9f,0x92,0x7c,0xc1,0x9e,0x49,0x41,0xb2,0x26,0xb6,0x35
    db 0xaf,0x23,0x01,0x2b,0xb3,0xb3,0xc6,0x49,0x8f,0x70,0x70,0xc9,0x2d,0x88,0x22,0x5d
    db 0x06

test_ed_root_len = 257

test_ed_leaf:
    db 0x30,0x82,0x01,0x08,0x30,0x81,0xbb,0xa0,0x03,0x02,0x01,0x02,0x02,0x08,0x12,0x34
    db 0x56,0x78,0x90,0xab,0xcd,0xef,0x30,0x05,0x06,0x03,0x2b,0x65,0x70,0x30,0x1b,0x31
    db 0x19,0x30,0x17,0x06,0x03,0x55,0x04,0x03,0x0c,0x10,0x54,0x4c,0x53,0x20,0x54,0x65
    db 0x73,0x74,0x20,0x45,0x64,0x20,0x52,0x6f,0x6f,0x74,0x30,0x1e,0x17,0x0d,0x32,0x36
    db 0x30,0x31,0x30,0x31,0x30,0x30,0x30,0x30,0x30,0x30,0x5a,0x17,0x0d,0x32,0x37,0x30
    db 0x31,0x30,0x31,0x30,0x30,0x30,0x30,0x30,0x30,0x5a,0x30,0x13,0x31,0x11,0x30,0x0f
    db 0x06,0x03,0x55,0x04,0x03,0x0c,0x08,0x74,0x6c,0x73,0x2e,0x74,0x65,0x73,0x74,0x30
    db 0x2a,0x30,0x05,0x06,0x03,0x2b,0x65,0x70,0x03,0x21,0x00,0xe7,0xf1,0x62,0xa1,0x0b
    db 0xec,0x55,0x9a,0xfe,0xa1,0x95,0xe4,0xdc,0xe8,0x4b,0x69,0x56,0x8d,0x5d,0x2c,0xb0
    db 0x96,0x3e,0xb4,0x46,0xc0,0x68,0x5e,0x2b,0x17,0xf2,0xf0,0xa3,0x25,0x30,0x23,0x30
    db 0x0c,0x06,0x03,0x55,0x1d,0x13,0x01,0x01,0xff,0x04,0x02,0x30,0x00,0x30,0x13,0x06
    db 0x03,0x55,0x1d,0x11,0x04,0x0c,0x30,0x0a,0x82,0x08,0x74,0x6c,0x73,0x2e,0x74,0x65
    db 0x73,0x74,0x30,0x05,0x06,0x03,0x2b,0x65,0x70,0x03,0x41,0x00,0x70,0x62,0x42,0xd8
    db 0xfd,0x0e,0x70,0xaa,0x58,0x2d,0x0c,0xed,0x56,0xa6,0xf4,0xcd,0x82,0xfb,0xd7,0x8b
    db 0x7d,0x40,0x87,0xa2,0x1e,0xa3,0x5a,0x48,0x74,0x7a,0xdc,0xd1,0x9d,0x4d,0x3e,0xf4
    db 0x05,0xd8,0x1b,0x06,0xf2,0x8f,0x9d,0xe7,0xa7,0xce,0x43,0x84,0xb3,0x16,0xd3,0x65
    db 0xcc,0x64,0x52,0xbf,0xfe,0xb0,0x3f,0x88,0x67,0x0a,0xf9,0x0a

test_ed_leaf_len = 268

test_ed_expired:
    db 0x30,0x82,0x01,0x08,0x30,0x81,0xbb,0xa0,0x03,0x02,0x01,0x02,0x02,0x08,0x12,0x34
    db 0x56,0x78,0x90,0xab,0xcd,0xef,0x30,0x05,0x06,0x03,0x2b,0x65,0x70,0x30,0x1b,0x31
    db 0x19,0x30,0x17,0x06,0x03,0x55,0x04,0x03,0x0c,0x10,0x54,0x4c,0x53,0x20,0x54,0x65
    db 0x73,0x74,0x20,0x45,0x64,0x20,0x52,0x6f,0x6f,0x74,0x30,0x1e,0x17,0x0d,0x31,0x39
    db 0x30,0x31,0x30,0x31,0x30,0x30,0x30,0x30,0x30,0x30,0x5a,0x17,0x0d,0x32,0x30,0x30
    db 0x31,0x30,0x31,0x30,0x30,0x30,0x30,0x30,0x30,0x5a,0x30,0x13,0x31,0x11,0x30,0x0f
    db 0x06,0x03,0x55,0x04,0x03,0x0c,0x08,0x74,0x6c,0x73,0x2e,0x74,0x65,0x73,0x74,0x30
    db 0x2a,0x30,0x05,0x06,0x03,0x2b,0x65,0x70,0x03,0x21,0x00,0xe7,0xf1,0x62,0xa1,0x0b
    db 0xec,0x55,0x9a,0xfe,0xa1,0x95,0xe4,0xdc,0xe8,0x4b,0x69,0x56,0x8d,0x5d,0x2c,0xb0
    db 0x96,0x3e,0xb4,0x46,0xc0,0x68,0x5e,0x2b,0x17,0xf2,0xf0,0xa3,0x25,0x30,0x23,0x30
    db 0x0c,0x06,0x03,0x55,0x1d,0x13,0x01,0x01,0xff,0x04,0x02,0x30,0x00,0x30,0x13,0x06
    db 0x03,0x55,0x1d,0x11,0x04,0x0c,0x30,0x0a,0x82,0x08,0x74,0x6c,0x73,0x2e,0x74,0x65
    db 0x73,0x74,0x30,0x05,0x06,0x03,0x2b,0x65,0x70,0x03,0x41,0x00,0xe6,0x53,0x79,0x65
    db 0xef,0x8c,0x44,0x08,0x5f,0x1c,0x99,0xfb,0xdc,0x83,0xb2,0xdc,0xd3,0x33,0x55,0x39
    db 0x8a,0x93,0x7d,0xb6,0x55,0x74,0x3d,0xac,0x1d,0x98,0x65,0x39,0x9e,0x69,0xef,0x1f
    db 0xea,0x0e,0xbf,0x28,0xfa,0x05,0xcb,0x9f,0xbe,0x66,0xde,0x56,0x05,0xcf,0x9a,0xfb
    db 0x8b,0xc0,0x3c,0x6d,0xb3,0x8b,0xf6,0xc0,0x38,0x09,0xd9,0x0b

test_ed_expired_len = 268

test_ec_root:
    db 0x30,0x82,0x01,0x3e,0x30,0x81,0xe5,0xa0,0x03,0x02,0x01,0x02,0x02,0x08,0x12,0x34
    db 0x56,0x78,0x90,0xab,0xcd,0xef,0x30,0x0a,0x06,0x08,0x2a,0x86,0x48,0xce,0x3d,0x04
    db 0x03,0x02,0x30,0x1b,0x31,0x19,0x30,0x17,0x06,0x03,0x55,0x04,0x03,0x0c,0x10,0x54
    db 0x4c,0x53,0x20,0x54,0x65,0x73,0x74,0x20,0x45,0x43,0x20,0x52,0x6f,0x6f,0x74,0x30
    db 0x1e,0x17,0x0d,0x32,0x35,0x30,0x31,0x30,0x31,0x30,0x30,0x30,0x30,0x30,0x30,0x5a
    db 0x17,0x0d,0x33,0x35,0x30,0x31,0x30,0x31,0x30,0x30,0x30,0x30,0x30,0x30,0x5a,0x30
    db 0x1b,0x31,0x19,0x30,0x17,0x06,0x03,0x55,0x04,0x03,0x0c,0x10,0x54,0x4c,0x53,0x20
    db 0x54,0x65,0x73,0x74,0x20,0x45,0x43,0x20,0x52,0x6f,0x6f,0x74,0x30,0x59,0x30,0x13
    db 0x06,0x07,0x2a,0x86,0x48,0xce,0x3d,0x02,0x01,0x06,0x08,0x2a,0x86,0x48,0xce,0x3d
    db 0x03,0x01,0x07,0x03,0x42,0x00,0x04,0x02,0x17,0xe6,0x17,0xf0,0xb6,0x44,0x39,0x28
    db 0x27,0x8f,0x96,0x99,0x9e,0x69,0xa2,0x3a,0x4f,0x2c,0x15,0x2b,0xdf,0x6d,0x6c,0xdf
    db 0x66,0xe5,0xb8,0x02,0x82,0xd4,0xed,0x19,0x4a,0x7d,0xeb,0xcb,0x97,0x71,0x2d,0x2d
    db 0xda,0x3c,0xa8,0x5a,0xa8,0x76,0x5a,0x56,0xf4,0x5f,0xc7,0x58,0x59,0x96,0x52,0xf2
    db 0x89,0x7c,0x65,0x30,0x6e,0x57,0x94,0xa3,0x13,0x30,0x11,0x30,0x0f,0x06,0x03,0x55
    db 0x1d,0x13,0x01,0x01,0xff,0x04,0x05,0x30,0x03,0x01,0x01,0xff,0x30,0x0a,0x06,0x08
    db 0x2a,0x86,0x48,0xce,0x3d,0x04,0x03,0x02,0x03,0x48,0x00,0x30,0x45,0x02,0x20,0x1d
    db 0x26,0xab,0x69,0xac,0x73,0x5e,0xa4,0xaf,0xa9,0x4f,0x8d,0xba,0xc1,0xbc,0xd5,0x0d
    db 0x45,0xd6,0xa7,0xc7,0xc8,0x3a,0xd7,0x38,0x2f,0x34,0x7a,0x45,0x85,0xc5,0x39,0x02
    db 0x21,0x00,0xf6,0xd9,0xc0,0x82,0x13,0x5d,0x10,0x41,0x0a,0x07,0x9f,0xa4,0x63,0xd9
    db 0xd6,0x18,0xc7,0x82,0x8d,0xbf,0xdd,0xd8,0x3c,0x94,0x3a,0x2e,0x85,0x29,0x4a,0x47
    db 0xc0,0x30

test_ec_root_len = 322

test_ec_leaf:
    db 0x30,0x82,0x01,0x4a,0x30,0x81,0xf1,0xa0,0x03,0x02,0x01,0x02,0x02,0x08,0x12,0x34
    db 0x56,0x78,0x90,0xab,0xcd,0xef,0x30,0x0a,0x06,0x08,0x2a,0x86,0x48,0xce,0x3d,0x04
    db 0x03,0x02,0x30,0x1b,0x31,0x19,0x30,0x17,0x06,0x03,0x55,0x04,0x03,0x0c,0x10,0x54
    db 0x4c,0x53,0x20,0x54,0x65,0x73,0x74,0x20,0x45,0x43,0x20,0x52,0x6f,0x6f,0x74,0x30
    db 0x1e,0x17,0x0d,0x32,0x36,0x30,0x31,0x30,0x31,0x30,0x30,0x30,0x30,0x30,0x30,0x5a
    db 0x17,0x0d,0x32,0x37,0x30,0x31,0x30,0x31,0x30,0x30,0x30,0x30,0x30,0x30,0x5a,0x30
    db 0x14,0x31,0x12,0x30,0x10,0x06,0x03,0x55,0x04,0x03,0x0c,0x09,0x70,0x32,0x35,0x36
    db 0x2e,0x74,0x65,0x73,0x74,0x30,0x59,0x30,0x13,0x06,0x07,0x2a,0x86,0x48,0xce,0x3d
    db 0x02,0x01,0x06,0x08,0x2a,0x86,0x48,0xce,0x3d,0x03,0x01,0x07,0x03,0x42,0x00,0x04
    db 0xd6,0x5a,0x93,0x97,0x7c,0xaa,0x3d,0x1b,0x08,0x18,0x52,0xff,0x57,0xa7,0x9e,0x46
    db 0x5f,0x16,0x60,0x57,0x73,0x04,0xba,0xea,0xd5,0x05,0xdd,0x3a,0x48,0x58,0x9c,0xf3
    db 0x50,0x18,0x5e,0x89,0x53,0x72,0xdf,0x62,0x21,0xea,0x3a,0x13,0x75,0x57,0xe4,0x73
    db 0xfd,0xdb,0x67,0x55,0xf0,0x5b,0xd5,0x07,0xc3,0xc5,0x33,0xfc,0xe9,0xc9,0x12,0x85
    db 0xa3,0x26,0x30,0x24,0x30,0x0c,0x06,0x03,0x55,0x1d,0x13,0x01,0x01,0xff,0x04,0x02
    db 0x30,0x00,0x30,0x14,0x06,0x03,0x55,0x1d,0x11,0x04,0x0d,0x30,0x0b,0x82,0x09,0x70
    db 0x32,0x35,0x36,0x2e,0x74,0x65,0x73,0x74,0x30,0x0a,0x06,0x08,0x2a,0x86,0x48,0xce
    db 0x3d,0x04,0x03,0x02,0x03,0x48,0x00,0x30,0x45,0x02,0x20,0x0f,0xbe,0x19,0x95,0xa9
    db 0x01,0x51,0x8e,0x51,0x39,0xa1,0xec,0x2e,0xce,0x8c,0xac,0x72,0x2e,0x88,0x0f,0x58
    db 0x86,0x67,0xea,0x3e,0xac,0x51,0xeb,0x8c,0x1f,0x47,0xc5,0x02,0x21,0x00,0xc6,0x03
    db 0x6c,0x20,0xcd,0x34,0xa7,0x2d,0x55,0x19,0xdc,0xa0,0x2a,0xb0,0x12,0x70,0x99,0x73
    db 0xa4,0x1e,0x54,0xef,0x2d,0x6f,0x17,0x06,0xd8,0xac,0xca,0x64,0x48,0x45

test_ec_leaf_len = 334

test_ed_cv_sig:
    db 0x68,0x18,0x1d,0xd6,0x41,0x09,0xc8,0xb5,0xc8,0x67,0xda,0x1c,0xd8,0x1c,0xa6,0xd2
    db 0x47,0xfe,0xaf,0x58,0x5e,0x6c,0xb0,0x75,0x9f,0x9d,0x82,0xd1,0x6b,0xa7,0x88,0x82
    db 0x44,0xfa,0x50,0x80,0x35,0xfa,0x3f,0xb2,0x4b,0x4c,0x14,0x28,0x54,0x2e,0x87,0xb1
    db 0x97,0x4f,0x59,0x41,0xcc,0x56,0x7f,0xdf,0x7f,0xe2,0x1e,0x25,0xd6,0xf4,0x12,0x04

test_ec_sig_der:
    db 0x30,0x46,0x02,0x21,0x00,0x9f,0x96,0x60,0xff,0xde,0x23,0x78,0x9a,0x6b,0x24,0x06
    db 0x55,0x29,0xbc,0x65,0x30,0xb1,0x1b,0x51,0xeb,0xc5,0xcf,0xcc,0x24,0xdf,0xc4,0x89
    db 0x82,0x39,0x10,0x80,0x4f,0x02,0x21,0x00,0xda,0x82,0xba,0x34,0x7c,0xd7,0x00,0x0a
    db 0xf7,0x66,0x8a,0xdc,0xbc,0xfd,0x93,0xe9,0xd4,0x08,0x29,0x3e,0x06,0x0a,0x06,0x41
    db 0x83,0x62,0x92,0x9a,0xec,0x9b,0x7e,0x77

test_ec_sig_r:
    dq 0xdfc489823910804f,0xb11b51ebc5cfcc24,0x6b24065529bc6530,0x9f9660ffde23789a

test_ec_sig_s:
    dq 0x8362929aec9b7e77,0xd408293e060a0641,0xf7668adcbcfd93e9,0xda82ba347cd7000a

test_ed_rfc_pk:
    db 0xd7,0x5a,0x98,0x01,0x82,0xb1,0x0a,0xb7,0xd5,0x4b,0xfe,0xd3,0xc9,0x64,0x07,0x3a
    db 0x0e,0xe1,0x72,0xf3,0xda,0xa6,0x23,0x25,0xaf,0x02,0x1a,0x68,0xf7,0x07,0x51,0x1a

test_ed_rfc_sig:
    db 0xe5,0x56,0x43,0x00,0xc3,0x60,0xac,0x72,0x90,0x86,0xe2,0xcc,0x80,0x6e,0x82,0x8a
    db 0x84,0x87,0x7f,0x1e,0xb8,0xe5,0xd9,0x74,0xd8,0x73,0xe0,0x65,0x22,0x49,0x01,0x55
    db 0x5f,0xb8,0x82,0x15,0x90,0xa3,0x3b,0xac,0xc6,0x1e,0x39,0x70,0x1c,0xf9,0xb4,0x6b
    db 0xd2,0x5b,0xf5,0xf0,0x59,0x5b,0xbe,0x24,0x65,0x51,0x41,0x43,0x8e,0x7a,0x10,0x0b

test_x25519_scalar:
    db 0xa5,0x46,0xe3,0x6b,0xf0,0x52,0x7c,0x9d,0x3b,0x16,0x15,0x4b,0x82,0x46,0x5e,0xdd
    db 0x62,0x14,0x4c,0x0a,0xc1,0xfc,0x5a,0x18,0x50,0x6a,0x22,0x44,0xba,0x44,0x9a,0xc4

test_x25519_u:
    db 0xe6,0xdb,0x68,0x67,0x58,0x30,0x30,0xdb,0x35,0x94,0xc1,0xa4,0x24,0xb1,0x5f,0x7c
    db 0x72,0x66,0x24,0xec,0x26,0xb3,0x35,0x3b,0x10,0xa9,0x03,0xa6,0xd0,0xab,0x1c,0x4c

test_x25519_out:
    db 0xc3,0xda,0x55,0x37,0x9d,0xe9,0xc6,0x90,0x8e,0x94,0xea,0x4d,0xf2,0x8d,0x08,0x4f
    db 0x32,0xec,0xcf,0x03,0x49,0x1c,0x71,0xf7,0x54,0xb4,0x07,0x55,0x77,0xa2,0x85,0x52

test_cv_hash:
    db 0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11
    db 0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11,0x11

test_p256_msg:
    db 0x74,0x6c,0x73,0x20,0x70,0x32,0x35,0x36,0x20,0x74,0x65,0x73,0x74,0x20,0x6d,0x65
    db 0x73,0x73,0x61,0x67,0x65
end if
