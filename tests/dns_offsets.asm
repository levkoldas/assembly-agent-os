; dns_offsets.asm - emits tests/dns_offsets.gen.h for tests/dns_test.c: the
; transmit block offsets of runtime/net/net.inc, the TCP states the resolver
; consumes from runtime/net/tcp.inc and the resolver API constants of
; runtime/net/dns.inc as C #defines, so the host test never hand-copies
; contract values.
; Build: fasm tests/dns_offsets.asm tests/dns_offsets.gen.h

format binary as 'h'

include 'runtime/net/net.inc'
include 'runtime/net/tcp.inc'
include 'runtime/net/dns.inc'

; #define <name> <value as signed decimal, parenthesised>
macro hdef name, val {
        local   v, p, d
        db      '#define ', `name, ' ('
        v = val
        if v < 0
                db      '-'
                v = -v
        end if
        p = 1
        while p * 10 <= v
                p = p * 10
        end while
        while p > 0
                d = (v / p) mod 10
                db      '0' + d
                p = p / 10
        end while
        db      ')', 10
}

        db      '/* Generated from runtime/net/{net,tcp,dns}.inc by tests/dns_offsets.asm. */', 10
        hdef    NET_L4_OFF4, NET_L4_OFF4
        hdef    NET_L4_OFF6, NET_L4_OFF6
        hdef    NET_TCP_SYN_SENT, NET_TCP_SYN_SENT
        hdef    NET_TCP_ESTABLISHED, NET_TCP_ESTABLISHED
        hdef    NET_TCP_CLOSE_ABORT, NET_TCP_CLOSE_ABORT
        hdef    DNS_MAX_QUERIES, DNS_MAX_QUERIES
        hdef    DNS_QTYPE_A, DNS_QTYPE_A
        hdef    DNS_QTYPE_AAAA, DNS_QTYPE_AAAA
        hdef    DNS_DONE, DNS_DONE
        hdef    DNS_PENDING, DNS_PENDING
        hdef    DNS_EINVAL, DNS_EINVAL
        hdef    DNS_ENORESOLVER, DNS_ENORESOLVER
        hdef    DNS_EBUSY, DNS_EBUSY
        hdef    DNS_ERNG, DNS_ERNG
        hdef    DNS_EBADHANDLE, DNS_EBADHANDLE
        hdef    DNS_ETIMEDOUT, DNS_ETIMEDOUT
        hdef    DNS_ENXDOMAIN, DNS_ENXDOMAIN
        hdef    DNS_ENODATA, DNS_ENODATA
        hdef    DNS_ESERVER, DNS_ESERVER
        hdef    DNS_ETRUNC, DNS_ETRUNC
        hdef    DNS_ETCP, DNS_ETCP
        hdef    DNS_ENOMEM, DNS_ENOMEM
