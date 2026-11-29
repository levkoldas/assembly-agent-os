; zstd_dict_sizes.asm - exports the Zstandard layout constants to the C
; dictionary tests (order: enum in tests/zstd_dict_corpus.h), so the tests
; size buffers and request fields from the assembly contract itself.
format ELF64
use64
include '../lib/compression/zstd_dict.inc'

public zstd_test_sizes

section '.rodata' align 8
zstd_test_sizes:
    dq ZSTD_CTX_SIZE, ZSTD_CWORK_SIZE, ZSTD_DICT_SIZE, ZSTD_DICT_ID
    dq ZSTD_DICT_CONTENT_LEN, ZSTD_COMPRESS_SRC_MAX, ZSTD_CFRAME_OVERHEAD
    dq ZDT_SIZE, ZDT_WORK_BYTES, ZDT_HEADER_MAX
    dq ZDT_SAMPLES, ZDT_SIZES, ZDT_COUNT, ZDT_DICT_ID, ZDT_OUT, ZDT_OUT_CAP
    dq ZDT_WORK, ZDT_WORK_CAP, ZDT_D, ZDT_K, ZDT_F, ZDT_CONTENT_CAP
    dq ZDT_OUT_LEN, ZDT_SAMPLES_USED, ZDT_CONTENT_LEN
    dq ZDT_D_DEFAULT, ZDT_K_DEFAULT, ZDT_F_DEFAULT, ZDT_CONTENT_DEFAULT
    dq ZSTD_OK, ZSTD_ERR_ARG, ZSTD_ERR_CAP, ZSTD_ERR_FMT
