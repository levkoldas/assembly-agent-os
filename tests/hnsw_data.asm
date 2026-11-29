; hnsw_data.asm - links the generated vector-search fixture (tests/hnsw_data.inc:
; four separated f32 clusters, HNSW_TEST_N = 128 vectors of HNSW_TEST_D = 4,
; HNSW_TEST_Q = 8 queries and their exact top-5 ids) into host C tests.

format ELF64

public hnsw_vecs
public hnsw_queries
public hnsw_expect

section '.rodata' align 16
include 'hnsw_data.inc'
