; codec_jpeg.inc - JPEG (ITU-T T.81) Huffman-coded image decoder.
;
; Implemented in lib/media/codec_jpeg.asm (pure library: no imports, all
; mutable state in caller-owned work memory).
;
;   jpeg_info(bytes, len, info)
;       rdi=bytes, rsi=len, rdx=JPEG_INFO record (JI_SIZE bytes)
;       -> eax JPEG_OK or JPEG_E_*
;       Parses the marker segments up to the first SOS and fills the
;       record: frame size, component count, colour space, coding process,
;       EXIF orientation and the exact work bytes the decode needs at each
;       scale (shared JI_WORK, per participant JI_PART).  Entropy-coded
;       data is not examined, so a stream accepted by jpeg_info can still
;       fail to decode.
;
; Decoding runs as a sequence of task graphs (lib/containers/dag.inc
; layout) that the library emits into the caller's work memory; the caller
; runs each graph's nodes on any schedule that respects its edges - in
; index order (indices are topologically ordered), in any other
; topological order, or concurrently (runtime/exec.inc) - and every
; schedule writes the same bytes.
;
;   jpeg_start(work, work_bytes, bytes, len, dst, dst_stride, scale, simd)
;       rdi=work (64-byte aligned), rsi=work_bytes, rdx=bytes, rcx=len,
;       r8=dst, r9=dst_stride (bytes), [rsp+8]=scale u32 (log2 of the
;       reduction, 0..3), [rsp+16]=simd u32 (JPEG_SIMD_*)
;       -> eax JPEG_OK or JPEG_E_ARGS / JPEG_E_WORK (work_bytes below the
;       context alone)
;       Binds the stream and emits the first graph: the JG header at work
;       describes it.  The context lives at work until the decode ends.
;   jpeg_node(rdi=work, esi=node, rdx=participant work) -> eax JPEG_OK or
;       JPEG_E_*
;       Runs one node of the current graph.  The participant work is
;       JI_PART[scale] bytes, 64-byte aligned, private to the caller of
;       jpeg_node for the call (one block per concurrently running node,
;       e.g. per executor worker); nodes keep nothing in it between calls.
;   Driver: after jpeg_start, while JG_NNODES != 0, run the graph's nodes;
;   stop at the first failing node (its status is the result; once a node
;   failed the graph's remaining nodes need not run).  When every node of a
;   graph succeeded, read the JG header again: the graph's last node
;   emitted the next graph or set JG_NNODES = 0 (decoded).  A failing node
;   leaves the decode failed; the lowest-index failure among the nodes that
;   ran is the serial (index order) result, so a corrupt stream fails under
;   every schedule but its status may differ between schedules.
;
;   The decode is to 8-bit BGRA pixels (bytes B, G, R, A with A = 255:
;   opaque, so also valid premultiplied BGRA/BGRX surfaces).  Output size
;   is ceil(width / 2^scale) x ceil(height / 2^scale); each row is 4 *
;   out_width bytes at dst + y * dst_stride and nothing else in dst is
;   written.  Rows are written as their data decodes, so after a failure
;   dst holds unspecified pixels inside those rows.  work needs
;   JI_WORK[scale] bytes (the begin node fails with JPEG_E_WORK below
;   that).  simd selects the 8x8 IDCT kernel once per decode:
;   JPEG_SIMD_AVX2 only when the CPU and OS support AVX2 (the platform
;   cpu_caps CAP_AVX2); both kernels give identical output.
;
; JPEG_INFO record
JI_WIDTH        = 0     ; u32 frame width (samples)
JI_HEIGHT       = 4     ; u32 frame height (lines)
JI_COMPONENTS   = 8     ; u8 1, 3 or 4
JI_COLOR        = 9     ; u8 JPEG_CS_*
JI_PROCESS      = 10    ; u8 JPEG_PROC_*
JI_ORIENTATION  = 11    ; u8 EXIF Orientation 1..8 (1 when absent/invalid)
JI_WORK         = 16    ; u64[4] shared work bytes for scale 0, 1, 2, 3
JI_PART         = 48    ; u32[4] participant work bytes for scale 0..3
JI_SIZE         = 64

; Graph header at the start of the work memory (written by jpeg_start and
; by the node that ends each graph; read by the driver between graphs)
JG_NODES        = 0     ; u64 DAG_NODE[JG_NNODES]
JG_SUCC         = 8     ; u64 u32[JG_NSUCC] successor lists
JG_REMAIN       = 16    ; u64 u32[JG_NNODES] countdown array for the driver
JG_NNODES       = 24    ; u32 nodes of the graph to run next, 0 = done
JG_NSUCC        = 28    ; u32
JG_SIZE         = 32

; Colour spaces (libjpeg-turbo default_decompress_parms rules)
JPEG_CS_GRAY    = 0
JPEG_CS_YCBCR   = 1
JPEG_CS_RGB     = 2
JPEG_CS_CMYK    = 3
JPEG_CS_YCCK    = 4

; Coding processes (frame marker)
JPEG_PROC_BASELINE    = 0     ; SOF0
JPEG_PROC_EXTENDED    = 1     ; SOF1, 8-bit samples
JPEG_PROC_PROGRESSIVE = 2     ; SOF2, 8-bit samples

; IDCT kernel selection
JPEG_SIMD_SSE2  = 0
JPEG_SIMD_AVX2  = 1

; Status codes
JPEG_OK             = 0
JPEG_E_ARGS         = 1   ; null pointer, unaligned work, scale > 3,
                          ; simd > 1, short dst_stride
JPEG_E_FORMAT       = 2   ; not JPEG, malformed segment, invalid parameter,
                          ; undefined table, illegal progression
JPEG_E_UNSUPPORTED  = 3   ; arithmetic/lossless/hierarchical process, precision
                          ; other than 8, 2 components, DNL height,
                          ; non-integral sampling ratios
JPEG_E_DATA         = 4   ; corrupt entropy-coded data (invalid Huffman code,
                          ; missing/out-of-order RSTn, bits past a marker)
JPEG_E_TRUNCATED    = 5   ; input ends before EOI
JPEG_E_WORK         = 6   ; work_bytes below JI_WORK[scale]
