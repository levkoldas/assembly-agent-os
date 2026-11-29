; tls.inc - caller-visible TLS 1.3 context, status codes and I/O requests.
;
; The context is caller-owned and must be TLS_CTX_SIZE bytes.  Set only the
; configuration fields (TC_SNI_*, TC_ALPN_*, TC_ANCHOR_*) after tls_ctx_init;
; read TC_IO_OP/TC_IO_PTR/TC_IO_LEN after a TLS_NEED_IO return.  Every other
; field is protocol state.  See runtime/tls.asm for the I/O contract.

include 'lib/crypto/aes_gcm.inc'

; Status codes (EAX of every public call).
TLS_E_ARGS       = 1        ; bad arguments / uninitialised context
TLS_E_RECORD     = 2        ; malformed or unacceptable record
TLS_E_HANDSHAKE  = 3        ; malformed or unexpected handshake message
TLS_E_CRYPTO     = 4        ; authentication failure
TLS_E_IO         = 5        ; premature end of stream
TLS_E_STATE      = 6        ; operation not valid in this state
TLS_E_OVERFLOW   = 7        ; sequence/key-update/buffer bound exceeded
TLS_E_CERT       = 8        ; certificate validation failure
TLS_E_UNSUPPORTED= 9        ; unsupported algorithm or extension
TLS_E_INTERNAL   = 10
TLS_NEED_IO      = 32       ; service TC_IO_*, call tls_io_done, call again

; TC_IO_OP values.
TLS_IO_SEND      = 1        ; send TC_IO_LEN bytes from TC_IO_PTR (short ok)
TLS_IO_RECV      = 2        ; receive up to TC_IO_LEN bytes into TC_IO_PTR

TC_MAGIC        = 0
TC_VERSION      = 4
TC_STATE        = 8
TC_HSTATE       = 12
TC_CIPHER       = 16
TC_FLAGS        = 20
TC_HS_RETRIES   = 24
TC_KEY_UPDATES  = 28
TC_RECV_LEN     = 32
TC_RECV_OFF     = 36
TC_HS_LEN       = 40
TC_HS_OFF       = 44
TC_CERT_COUNT   = 48
TC_PEER_GROUP   = 52
TC_CV_ALG       = 56
TC_LEAF_PUBTYPE = 60
TC_SEQ_SEND     = 64
TC_SEQ_RECV     = 72
TC_SNI_PTR      = 80
TC_SNI_LEN      = 88
TC_ALPN_PTR     = 96
TC_ALPN_LEN     = 104
TC_ANCHOR_PTR   = 112
TC_ANCHOR_LEN   = 120
TC_IO_PTR       = 128
TC_IO_LEN       = 136       ; dword
TC_IO_OP        = 140       ; dword, 0 = no request outstanding
TC_OUT_LEN      = 144       ; dword, queued output bytes
TC_OUT_OFF      = 148       ; dword, bytes of the queue already sent
TC_IN_LEN       = 152       ; dword, bytes of the current input record
TC_WRITE_PEND   = 156       ; dword, tls_write bytes awaiting the flush
TC_IN_HDR       = 160       ; 5-byte header of the current input record
TC_ECDHE        = 168
TC_EARLY        = 200
TC_HANDSHAKE    = 232
TC_MASTER       = 264
TC_CHS_SECRET   = 296
TC_SHS_SECRET   = 328
TC_CAS_SECRET   = 360
TC_SAS_SECRET   = 392
TC_CLIENT_KEY   = 424
TC_CLIENT_IV    = 456
TC_SERVER_KEY   = 468
TC_SERVER_IV    = 500
TC_FIN_C        = 512
TC_FIN_S        = 544
TC_TH           = 576
TC_SHA          = 608
TC_AEAD         = 720
TC_X_PRIV       = 800
TC_X_PUB        = 832
TC_P_PRIV       = 864
TC_P_PUB        = 896
TC_LEAF_PUB     = 961
TC_CERT_PTR     = 1028
TC_CERT_LEN     = 1092
TC_TMP          = 1156
TC_TMP2         = 1220
TC_PEER_PUB     = 1284
TC_MSG_PTR      = 1352
TC_MSG_LEN      = 1360
TC_MSG_TYPE     = 1364
TC_PEER_PUBLEN  = 1368
TC_HRR          = 1372
TC_COOKIE       = 1376
TC_COOKIE_LEN   = 1888
TC_HS_BUF       = 1904
TC_REC_BUF      = 18288
TC_BASE_SIZE    = 34944
TC_RSA_N        = TC_BASE_SIZE
TC_RSA_NLEN     = TC_RSA_N + 512
TC_RSA_E        = TC_RSA_NLEN + 8
TC_RSA_ELEN     = TC_RSA_E + 8
TC_CLIENT_GCM   = TC_RSA_ELEN + 8           ; expanded AES-GCM write key (GCMK)
TC_SERVER_GCM   = TC_CLIENT_GCM + GCMK_SIZE ; expanded AES-GCM read key (GCMK)
TC_OUT_BUF      = TC_SERVER_GCM + GCMK_SIZE
TC_OUT_MAX      = 32816     ; >= 2 * (16384 + 5 + 1 + 16), multiple of 8
TC_SIZE         = TC_OUT_BUF + TC_OUT_MAX
TLS_CTX_SIZE    = TC_SIZE

TLS_CTX_MAGIC   = 0x544C5331
TLS_CTX_VERSION = 2
