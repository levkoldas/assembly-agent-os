# Third-party material

These notices apply to the material identified below, not to the project as a whole. Project-owned code is licensed under [GPLv3 only](../LICENSE). Keep the applicable notices with any copy that includes third-party material, including material embedded in a binary or disk image.

| Material | Source and notices |
| --- | --- |
| Opus assembly codec (`lib/media/codec_audio.asm` Opus routines and `lib/media/opus_*.asm` / `opus_*.inc`) | Ported from [libopus 1.5.2](https://github.com/xiph/opus/tree/v1.5.2). See the [upstream copyright, BSD terms and patent references](licenses/libopus-COPYING) and the [individual source-file copyright notices](licenses/libopus-SOURCE-NOTICES). |
| CommonMark parser and host test renderer | Portions of [`lib/text/markdown.asm`](../lib/text/markdown.asm), its block and inline includes, and [`tests/markdown_test.c`](../tests/markdown_test.c) follow [cmark 0.31.2](https://github.com/commonmark/cmark/tree/0.31.2). See the [bundled `COPYING`](licenses/cmark-COPYING). |
| GFM table, strikethrough and autolink extensions | The Markdown parser and host test renderer follow [cmark-gfm's extensions](https://github.com/github/cmark-gfm/tree/828322d1ee4facdab56f0d3edccb13e9af90dcd2/extensions). The `COPYING` at that revision (also the fixture source revision) is byte-for-byte identical to the [bundled `COPYING`](licenses/cmark-COPYING). |
| AV1 range-coder reference in the host entropy test; libaom-derived decoder window in the assembly codec | [`tests/av1_entropy_test.c`](../tests/av1_entropy_test.c) transcribes [libaom's encoder helpers](https://aomedia.googlesource.com/aom/+/04fc2a69e977441fc09d7fed0123197813e547bd/aom_dsp/entenc.h), [flush and finalization](https://aomedia.googlesource.com/aom/+/04fc2a69e977441fc09d7fed0123197813e547bd/aom_dsp/entenc.c), and [decoder](https://aomedia.googlesource.com/aom/+/04fc2a69e977441fc09d7fed0123197813e547bd/aom_dsp/entdec.c). [`lib/media/av1_entropy.asm`](../lib/media/av1_entropy.asm) adapts the decoder window. Copyright (c) 2001-2016, Alliance for Open Media. All rights reserved. See the [BSD 2-Clause terms](../assets/spec/av1-conformance/LICENSE) and the [AOMedia Patent License 1.0](../PATENTS). |
| DEFLATE decoder | [`lib/compression/deflate.asm`](../lib/compression/deflate.asm) follows libdeflate's [Huffman decode-table construction and refill](https://github.com/ebiggers/libdeflate/blob/d9561232b4c1495e905b39640381e5ebd0e5275a/lib/deflate_decompress.c) and [fast inflate loop](https://github.com/ebiggers/libdeflate/blob/d9561232b4c1495e905b39640381e5ebd0e5275a/lib/decompress_template.h). See the [bundled MIT notice](licenses/libdeflate-COPYING). |
| AV1 SIMD kernels and AV1/AV2 decoder organization | The native codecs reference [dav1d's](https://github.com/videolan/dav1d/tree/114adddfa8b6f783c3deff10fe61b112329f1810/src) range coder, motion-field layout, SIMD prediction, inverse transform and filter kernels, and row and frame scheduling. See the [bundled BSD 2-Clause terms](licenses/dav1d-COPYING) and [individual source-file copyright notices](licenses/dav1d-SOURCE-NOTICES). |
| Cozette 1.30.0 bitmap font | [Upstream release](https://github.com/slavfox/Cozette/releases/tag/v1.30.0); bundled [license](../assets/Cozette-LICENSE). |
| Inter UI, IBM Plex Serif and Victor Mono Console | Bundled SIL Open Font License notices for [Inter](../assets/fonts/Inter-OFL.txt), [IBM Plex Serif](../assets/fonts/IBMPlexSerif-OFL.txt) and [Victor Mono](../assets/fonts/VictorMono-OFL.txt). |
| Cantarell, Fantasque Sans Mono, Geist, Noto Sans Arabic and Open Sans parser fixtures | Bundled [font source, modification and SIL Open Font License notices](../assets/fonts/OFL.txt). |
| `assets/testfont.ttf` | The font's embedded metadata identifies it as DejaVu Sans Book 2.37. [Upstream license](https://github.com/dejavu-fonts/dejavu-fonts/blob/version_2_37/LICENSE); bundled [DejaVu, Bitstream Vera and Arev notices](../assets/testfont-LICENSE). |
| Unicode Character Database 18.0.0 | [Unicode Character Database](https://www.unicode.org/ucd/); bundled [Unicode license](../assets/ucd-18.0.0/LICENSE). |
| SVG conformance fixtures and reference PNGs | [resvg v0.45.1](https://github.com/linebender/resvg/tree/v0.45.1/crates/resvg/tests); bundled [provenance](../assets/spec/svg/SOURCE) and [MIT notice](../assets/spec/svg/LICENSE-MIT). |
| Brotli static dictionary | [RFC 7932, Appendix A](https://www.rfc-editor.org/rfc/rfc7932.html#appendix-A); [provenance and IETF notice](../assets/brotli_dictionary-SOURCE) and [Brotli MIT notice](../assets/brotli_dictionary-LICENSE) for the identical dictionary in the reference implementation. |
| CommonMark and GitHub Flavored Markdown examples | [CommonMark 0.31.2](https://spec.commonmark.org/0.31.2/) and [GFM specification](https://github.github.com/gfm/), [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/); bundled [source and extraction details](../assets/spec/commonmark/SOURCE). |
| HTML character reference table | [WHATWG HTML Standard](https://html.spec.whatwg.org/), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/); bundled [source and table-generation details](../assets/spec/html/SOURCE). |
| AV1 conformance streams | Bundled [source](../assets/spec/av1-conformance/SOURCE), [copyright license](../assets/spec/av1-conformance/LICENSE) and [patent license](../PATENTS). |
| AV2 conformance streams | Bundled [source](../assets/spec/av2-conformance/SOURCE), [copyright license](../assets/spec/av2-conformance/LICENSE) and [patent license](../assets/spec/av2-conformance/PATENTS). |
| Big Buck Bunny excerpt | (c) copyright 2008, Blender Foundation / www.bigbuckbunny.org. [Upstream attribution instructions](https://peach.blender.org/about/), [CC BY 3.0 Unported](https://creativecommons.org/licenses/by/3.0/), and bundled [credit and modification statement](../assets/spec/video/SOURCE). |
| RFC 8251 Opus conformance vectors (not bundled) | Download either upstream archive listed in the [provenance notice](../assets/spec/opus/SOURCE), verify its SHA-256, and extract the `opus_newvectors` directory. Run `make opus-vectors-test OPUS_VECTORS=/path/to/opus_newvectors` with the original `.bit` and `.dec` files. |

The libaom pin above is the upstream `main` revision at the time of the
original source reads, reconstructed from the archived fetch time and upstream
commit history. The matching code includes the encoder's 40-bit flush threshold
and backward carry loop, its CDF interval calculation and finalization, and
the decoder's refill and normalization.

The **AV1/AV2 codec tables** are separate from the conformance streams. Some
tracked table values are transcribed or generated from the specifications and
their attachments. The [AV1](https://github.com/AOMediaCodec/av1-spec/blob/master/LICENSE)
and [AV2](https://github.com/AOMediaCodec/av2-spec/blob/main/LICENSE) specification
notices do not expressly grant copyright redistribution rights for that
material. Neither the project GPL grant nor the conformance-stream licenses
resolve those rights.
