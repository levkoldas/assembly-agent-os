; FASM 1 proof: guarded declarations emit no storage into the object.
match =SHARING_LAYOUTS_INCLUDED, SHARING_LAYOUTS_INCLUDED {
    define SHARING_LAYOUTS_INCLUDED 1

    struc SpanU32 \{
        .data rq 1
        .count rq 1
    \}
    struc SpanU64 \{
        .data rq 1
        .count rq 1
    \}
    struc CursorU32 \{
        .data rq 1
        .count rq 1
        .position rq 1
    \}

    virtual at 0
        SU32 SpanU32
        SPAN_U32_SIZE = $ - SU32
    end virtual
    virtual at 0
        SU64 SpanU64
        SPAN_U64_SIZE = $ - SU64
    end virtual
    virtual at 0
        CU32 CursorU32
        CURSOR_U32_SIZE = $ - CU32
    end virtual

    SPAN_U32_ALIGN = 8
    SPAN_U64_ALIGN = 8
    CURSOR_U32_ALIGN = 8
    assert SU32.data = 0 & SU32.count = 8
    assert SU64.data = 0 & SU64.count = 8
    assert CU32.position = 16
    assert SPAN_U32_SIZE = 16
    assert SPAN_U64_SIZE = 16
    assert CURSOR_U32_SIZE = 24
    assert SPAN_U32_SIZE mod SPAN_U32_ALIGN = 0
    assert SPAN_U64_SIZE mod SPAN_U64_ALIGN = 0
    assert CURSOR_U32_SIZE mod CURSOR_U32_ALIGN = 0
    assert CU32.position mod 8 = 0
}
