; segment_arrangement_boolean_build.inc - segment-to-boolean-result pipeline.
;
; Runs the complete arrangement boolean pipeline from source segments:
;   pairwise intersections -> split pieces -> arrangement graph -> faces ->
;   orientation -> two-plane parity -> nesting -> boolean face selection ->
;   result rings -> result vertex indices.
;
; The caller owns every buffer and capacity. Intermediate counts are written
; back to the context as each stage completes, so a later capacity failure
; leaves the completed counts available for diagnosis and retry.
;
; Context (B2_*, 424 bytes, caller-owned):
;   +0   segments          const SegmentI32[]
;   +8   segment_count     u64
;   +16  op                u32 (0 union, 1 intersection, 2 A-B, 3 B-A)
;   +24  segment_mask      const u8[segment_count]
;   +32  intersections     OutputRec[] scratch (64 bytes each)
;   +40  intersection_cap  u64
;   +48  intersection_count u64 written
;   +56  pieces            Piece[] scratch (112 bytes each)
;   +64  piece_cap         u64
;   +72  piece_count       u64 written
;   +80  vertices          HPoint[] output/scratch
;   +88  vertex_cap        u64
;   +96  vertex_count      u64 written
;   +104 edges             Edge[] output/scratch
;   +112 edge_cap          u64
;   +120 edge_count        u64 written
;   +128 next              u32[2*edge_count] scratch
;   +136 next_cap          u64
;   +144 face              u32[2*edge_count] scratch
;   +152 face_cap          u64
;   +160 dirs              direction scratch (64 bytes per half-edge)
;   +168 dir_cap           u64
;   +176 face_count        u32 written
;   +184 starts            u32[face_count] scratch
;   +192 starts_cap        u64
;   +200 orient            i32[face_count] scratch
;   +208 orient_cap        u32
;   +216 bits              u8[face_count] scratch/parity
;   +224 bits_cap          u32
;   +232 parent            u32[face_count] scratch
;   +240 rank              u8[face_count] scratch
;   +248 parity            u8[face_count] scratch
;   +256 anchor            u8[face_count] scratch
;   +264 parity_cap        u32
;   +272 label             u32[vertex_count] scratch
;   +280 roots             u32[vertex_count] scratch
;   +288 baseline          u8[vertex_count] scratch
;   +296 face_comp         u32[face_count] scratch
;   +304 nest_cap          u32
;   +312 inside            u8[face_count] scratch
;   +320 inside_cap        u32
;   +328 selected          u32[edge_count] scratch
;   +336 selected_cap      u32
;   +344 link              u32[edge_count] scratch
;   +352 link_cap          u32
;   +360 seen              u8[edge_count] scratch
;   +368 seen_cap          u32
;   +376 rings             u32[edge_count] output
;   +384 rings_cap         u32
;   +392 offsets           u32[edge_count + 1] output
;   +400 offsets_cap       u32
;   +408 out_vertices      u32[edge_count] output
;   +416 out_cap           u32
;   +420 ring_count        u32 written
;   +424 edge_mask         u8[edge_count] scratch/output
;   +432 edge_mask_cap     u64
;   +440 size
;
; segment_arrangement_boolean_build(rdi=context) -> EAX
;   0 success, 1 capacity too small, 2 degenerate geometry, 3 invalid.
;   segment_count == 0 succeeds with zero counts and zero rings.

B2_SEGMENTS = 0
B2_SEGMENT_COUNT = 8
B2_OP = 16
B2_RESERVED0 = 20
B2_SEGMENT_MASK = 24
B2_INTERSECTIONS = 32
B2_INTERSECTION_CAP = 40
B2_INTERSECTION_COUNT = 48
B2_PIECES = 56
B2_PIECE_CAP = 64
B2_PIECE_COUNT = 72
B2_VERTICES = 80
B2_VERTEX_CAP = 88
B2_VERTEX_COUNT = 96
B2_EDGES = 104
B2_EDGE_CAP = 112
B2_EDGE_COUNT = 120
B2_NEXT = 128
B2_NEXT_CAP = 136
B2_FACE = 144
B2_FACE_CAP = 152
B2_DIRS = 160
B2_DIR_CAP = 168
B2_FACE_COUNT = 176
B2_RESERVED1 = 180
B2_STARTS = 184
B2_STARTS_CAP = 192
B2_ORIENT = 200
B2_ORIENT_CAP = 208
B2_RESERVED2 = 212
B2_BITS = 216
B2_BITS_CAP = 224
B2_RESERVED3 = 228
B2_PARENT = 232
B2_RANK = 240
B2_PARITY = 248
B2_ANCHOR = 256
B2_PARITY_CAP = 264
B2_RESERVED4 = 268
B2_LABEL = 272
B2_ROOTS = 280
B2_BASELINE = 288
B2_FACE_COMP = 296
B2_NEST_CAP = 304
B2_RESERVED5 = 308
B2_INSIDE = 312
B2_INSIDE_CAP = 320
B2_RESERVED6 = 324
B2_SELECTED = 328
B2_SELECTED_CAP = 336
B2_RESERVED7 = 340
B2_LINK = 344
B2_LINK_CAP = 352
B2_RESERVED8 = 356
B2_SEEN = 360
B2_SEEN_CAP = 368
B2_RESERVED9 = 372
B2_RINGS = 376
B2_RINGS_CAP = 384
B2_RESERVED10 = 388
B2_OFFSETS = 392
B2_OFFSETS_CAP = 400
B2_RESERVED11 = 404
B2_OUT_VERTICES = 408
B2_OUT_CAP = 416
B2_RING_COUNT = 420
B2_EDGE_MASK = 424
B2_EDGE_MASK_CAP = 432
B2_SIZE = 440

B2_OK = 0
B2_FULL = 1
B2_DEGENERATE = 2
B2_INVALID = 3
