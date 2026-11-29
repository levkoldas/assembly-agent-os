; tcp.asm - TCP (RFC 9293) over IPv4 and IPv6 for the native API in
; runtime/net/tcp.inc.
;
; Owner: every global, table, record and buffer below belongs to the net
; owner task (system/work_dispatch.asm), which runs net_poll (RX upcall,
; tcp_tick, tcp_kick_run) and the control entry points.  Applications on
; other tasks use the data-path calls under the per-id-index connection lock
; (TT_LOCKS), which the owner task holds while it processes that
; connection; the kick list has tcp_kick_lock.  Contract: tcp.inc.  The
; timer IRQ only completes the owner task's WAIT (TK_WAIT_EVENT).
;
; Structure, with costs for n live connections:
;   * Admission.  Records come from the tcp_rec_cache slab, at most
;     NET_TCP_MAX_CONNS.  A SwissTable (lib/containers/map_connection) over
;     TCP_MAP_SLOTS slots maps SipHash-2-4 of the 24-byte key under a boot
;     random key to the record: expected O(1) lookup and claim.  When claim
;     reports the 7/8 live+tombstone bound the table is rebuilt in place from
;     the stored hashes, O(slots + n), at most once per 3/8 * slots claims.
;     Ids index a generational id table (O(1) validate).  An intrusive live
;     list serves stats, listing and ARP completion walks, O(n).
;   * Receive.  A per-connection ring of NET_TCP_RCV_BUF bytes is the
;     advertised window.  Out-of-order bytes are written straight to their
;     ring position and their range recorded in a seq_gaps interval tree
;     (lib/net/seq_gaps, O(log g) amortised per segment); in-order arrival
;     advances RCV.NXT across the lowest stored range.  SACK blocks
;     (RFC 2018) come from the tree's recency order.  Delayed ACK per
;     RFC 1122 section 4.2.3.2 and RFC 5681 section 4.2: every second
;     full-size segment, any out-of-order or gap-filling segment and every
;     FIN are acknowledged at once, everything else within TCP_DELACK_NS.
;   * Send.  A NET_TCP_SND_BUF byte ring holds unacknowledged and unsent
;     data; TCP_SEG_SLOTS descriptors carry each sent segment's sequence,
;     length, transmit time and SACK scoreboard bits.  Output is limited by
;     min(peer window, cwnd).  Loss is detected by three duplicate ACKs
;     (RFC 5681 section 3.2) and by RACK (RFC 8985 section 6) over SACKed and
;     cumulatively acknowledged descriptors; recovery retransmits the
;     descriptors marked lost; CUBIC (RFC 9438) sets cwnd.  The RTO
;     (RFC 6298, Karn's rule via SDF_RETX) backs off and goes back to
;     SND.UNA, clearing the scoreboard as RFC 2018 section 8 requires.
;   * Time.  Every interval is nanoseconds from time_now_ns.  Each
;     connection has one entry in the connection-timer heap (RTO, persist,
;     RACK reordering, idle and TIME_WAIT deadlines) and one in the
;     delayed-ACK heap (lib/containers/heap_timer, O(log n)).  A deadline
;     that moves later is left queued and re-evaluated when it fires, so
;     only earlier deadlines cost a heap update.  One per-CPU TK_WAIT_EVENT
;     timer per heap is armed at that heap's minimum; its expiry wakes the
;     net owner task, whose tcp_tick (from net_poll) runs every expired
;     deadline.
;   * Close.  A received FIN moves ESTABLISHED to CLOSE_WAIT and never sends
;     our FIN: the application sends its reply and then closes, which queues
;     our FIN behind the data (LAST_ACK).  Idle expiry reclaims only
;     half-open handshakes, abandoned CLOSE_WAIT and orphaned FIN-WAIT-2
;     records (tcp_idle_bounded); established connections never idle out.

format ELF64
use64

include 'defs.inc'
include 'runtime/mem.inc'
include 'platform/time.inc'
include 'runtime/net/net.inc'
include 'runtime/net/tcp_conn.inc'
include 'lib/net/net_id.inc'
include 'lib/containers/map_connection.inc'
include 'platform/spinlock.inc'

extrn serial_print
extrn serial_putc
extrn serial_hex32
extrn rng_bytes
extrn time_now_ns
extrn timer_arm
extrn time_ns_to_tsc
extrn timer_cancel
extrn wait_complete
extrn slab_alloc
extrn slab_free
extrn tlsf_alloc
extrn tlsf_free
extrn crypto_siphash24
extrn map_connection_init_slots
extrn map_connection_find
extrn map_connection_find_next
extrn map_connection_claim
extrn map_connection_erase
extrn htimer_init
extrn htimer_insert
extrn htimer_remove
extrn htimer_change
extrn htimer_min
extrn seq_gaps_init
extrn seq_gaps_insert
extrn seq_gaps_first
extrn seq_gaps_remove_below
extrn seq_gaps_sack
extrn seq_gaps_count
extrn net_id_isn
extrn net_id_port_offset
extrn inet_sum
extrn net_l4_checksum
extrn net_rx_csum_valid
extrn inet_pseudo4
extrn inet_pseudo6
extrn net_tx_alloc
extrn rx_src_mac
extrn rx_ip_src
extrn rx_ip_dst
extrn net_ip
extrn ip_send_mac
extrn ip6_ll
extrn ip6_global
extrn ip6_rx_src
extrn ip6_rx_dst
extrn ip6_send_mac
extrn arp_lookup
extrn arp_request

if defined BOOT_DIAGNOSTICS
extrn net_quiesce
extrn net_resume
; Used only by net_tcp_self_test to smoke-test the app command surfaces at
; boot; the production data path never calls the app layer.
public tcp_boot_checks
end if

public tcp_init
public net_tcp_listen
public net_tcp_accept
public net_tcp_connect
public net_tcp_state
public net_tcp_send
public net_tcp_send_space
public net_tcp_read
public net_tcp_peek
public net_tcp_consume
public net_tcp_reserve
public net_tcp_commit
public net_tcp_close
public net_tcp_list
public net_tcp_stats
public tcp_receive
public tcp6_receive
public tcp_pmtu4
public tcp_pmtu6
public tcp_arp_ready
public tcp_tick
public net_tcp_lock
public net_tcp_unlock
public tcp_kick_run
public tcp_take_app_event

ID_FREE_END     = 0xFFFFFFFF        ; id free-list terminator (not an index)

; Index tables, one TLSF block from tcp_init (tcp_tables): map control bytes
; (16-aligned), record per map slot, id table, id generations, the slot
; arrays of the two timer heaps and the per-index connection locks.
TT_CTRL         = 0
TT_RECS         = TT_CTRL + TCP_MAP_SLOTS
TT_IDS          = TT_RECS + TCP_MAP_SLOTS * 8   ; record, or (next << 1) | 1
TT_GEN          = TT_IDS + NET_TCP_MAX_CONNS * 8
TT_RTO          = TT_GEN + NET_TCP_MAX_CONNS * 2
TT_DACK         = TT_RTO + NET_TCP_MAX_CONNS * 8
TT_LOCKS        = TT_DACK + NET_TCP_MAX_CONNS * 8   ; ticket lock per id index
TT_BYTES        = TT_LOCKS + NET_TCP_MAX_CONNS * TICKET_SIZE

section '.text' executable

; ------------------------------------------------------------------ init --
; rdi = net owner WAIT (TCP timer expiries and application kicks complete
; it) -> eax 0 ready, -1 when no entropy or no memory for the index tables
; (TCP then admits nothing).  Draws the lookup, ISN and port keys in one
; rng_bytes call and builds the empty map, id table and timer heaps in one
; TT_BYTES block.  O(TCP_MAP_SLOTS + NET_TCP_MAX_CONNS).
tcp_init:
    push rbx
    mov [tcp_owner_wait], rdi
    mov rdi, tcp_hash_key
    mov esi, 16 + NET_ID_KEY_BYTES * 2  ; tcp_hash_key, net_isn_key, net_port_key
    call rng_bytes
    test eax, eax
    jnz .fail
    mov edi, TT_BYTES
    call tlsf_alloc                 ; 16-byte aligned, as TT_CTRL requires
    test rax, rax
    jz .fail
    mov rbx, rax
    mov [tcp_tables], rax
    mov rdi, tcp_map
    lea rsi, [rbx + TT_CTRL]
    mov edx, TCP_MAP_SLOTS
    call map_connection_init_slots
    test eax, eax
    jnz .fail
    ; id free list 0 -> 1 -> ... -> MAX-1 -> end, every generation 1
    xor ecx, ecx
.ids:
    lea eax, [rcx + 1]
    cmp eax, NET_TCP_MAX_CONNS
    jb .link
    mov eax, ID_FREE_END
.link:
    lea rax, [rax * 2 + 1]
    mov [rbx + TT_IDS + rcx * 8], rax
    mov word [rbx + TT_GEN + rcx * 2], 1
    mov qword [rbx + TT_LOCKS + rcx * TICKET_SIZE], 0
    inc ecx
    cmp ecx, NET_TCP_MAX_CONNS
    jb .ids
    mov dword [tcp_id_free], 0
    mov rdi, tcp_rto_heap
    lea rsi, [rbx + TT_RTO]
    mov edx, NET_TCP_MAX_CONNS
    call htimer_init
    mov rdi, tcp_dack_heap
    lea rsi, [rbx + TT_DACK]
    mov edx, NET_TCP_MAX_CONNS
    call htimer_init
    mov dword [tcp_rto_timer + HTIMER_INDEX], HTIMER_NONE
    mov dword [tcp_dack_timer + HTIMER_INDEX], HTIMER_NONE
    mov qword [tcp_rto_armed], -1
    mov qword [tcp_dack_armed], -1
    mov qword [tcp_live_head], 0
    mov qword [tcp_live_tail], 0
    mov dword [tcp_live_count], 0
    mov qword [tcp_kick_head], 0
    mov qword [tcp_kick_tail], 0
    mov byte [tcp_ready], 1
    xor eax, eax
    pop rbx
    ret
.fail:
    mov byte [tcp_ready], 0
    mov eax, -1
    pop rbx
    ret

; ---------------------------------------------------------------- lookup --
; rdi = 24-byte key -> rax SipHash-2-4 under tcp_hash_key.
tcp_key_hash:
    mov rsi, rdi
    mov rdi, tcp_hash_key
    mov edx, TCP_KEY_BYTES
    jmp crypto_siphash24

; rdi = key, rsi = hash -> rax record or 0.  Expected O(1).
tcp_lookup_hashed:
    push rbx
    push r12
    sub rsp, MCQ_SIZE + 8
    mov rbx, rdi
    mov rdi, tcp_map
    mov rdx, rsp
    call map_connection_find
.cand:
    cmp eax, MC_NONE
    je .miss
    mov r12, [tcp_tables]
    mov r12, [r12 + TT_RECS + rax * 8]
    mov rcx, [rbx]
    cmp rcx, [r12 + TC_KEY]
    jne .next
    mov rcx, [rbx + 8]
    cmp rcx, [r12 + TC_KEY + 8]
    jne .next
    mov rcx, [rbx + 16]
    cmp rcx, [r12 + TC_KEY + 16]
    jne .next
    mov rax, r12
    jmp .out
.next:
    mov rdi, tcp_map
    mov rsi, rsp
    call map_connection_find_next
    jmp .cand
.miss:
    xor eax, eax
.out:
    add rsp, MCQ_SIZE + 8
    pop r12
    pop rbx
    ret

; rdi = 24-byte key -> rax record or 0.
tcp_lookup:
    push rbx
    mov rbx, rdi
    call tcp_key_hash
    mov rdi, rbx
    mov rsi, rax
    call tcp_lookup_hashed
    pop rbx
    ret

; Rebuild the map from the live list: clear every control byte (dropping all
; tombstones) and re-claim each record's slot from its stored hash.
; O(TCP_MAP_SLOTS + n).
tcp_map_rebuild:
    push rbx
    mov rdi, tcp_map
    mov rsi, [tcp_tables]
    add rsi, TT_CTRL
    mov edx, TCP_MAP_SLOTS
    call map_connection_init_slots
    mov rbx, [tcp_live_head]
.loop:
    test rbx, rbx
    jz .done
    mov rdi, tcp_map
    mov rsi, [rbx + TC_HASH]
    call map_connection_claim
    mov [rbx + TC_SLOT], eax
    mov rdx, [tcp_tables]
    mov [rdx + TT_RECS + rax * 8], rbx
    mov rbx, [rbx + TC_LIVE_NEXT]
    jmp .loop
.done:
    pop rbx
    ret

; edi = id -> rax record, or 0 when malformed or stale.  Clobbers rcx.
tcp_rec_from_id:
    test edi, 0x80000000
    jnz .bad
    test edi, 0x7FFF0000
    jz .bad
    movzx ecx, di
    mov rax, [tcp_tables]
    mov rax, [rax + TT_IDS + rcx * 8]
    test al, 1
    jnz .bad
    test rax, rax
    jz .bad
    cmp [rax + TC_ID], edi
    jne .bad
    ret
.bad:
    xor eax, eax
    ret

; ------------------------------------------------------------ conn locks --
; edi = id index -> rax RFLAGS before the lock, for tcp_idx_unlock.  Takes
; the index's ticket lock with IRQs disabled (a holder is never preempted
; on its CPU).  No lock exists before tcp_init built the tables; then only
; IRQs are disabled.  Clobbers rcx, rdx.
tcp_idx_lock:
    pushfq
    pop rdx
    cli
    mov rcx, [tcp_tables]
    test rcx, rcx
    jz .out
    mov edi, edi
    lea rcx, [rcx + TT_LOCKS + rdi * TICKET_SIZE]
    ticket_lock rcx
.out:
    mov rax, rdx
    ret

; edi = id index, rsi = RFLAGS from tcp_idx_lock.  Clobbers rcx.
tcp_idx_unlock:
    mov rcx, [tcp_tables]
    test rcx, rcx
    jz .flags
    mov edi, edi
    lea rcx, [rcx + TT_LOCKS + rdi * TICKET_SIZE]
    ticket_unlock rcx
.flags:
    push rsi
    popfq
    ret

; edi = connection id -> rax lock token.  Contract in tcp.inc: takes the
; connection's lock (its id index's), so any id may be passed; the calls
; made under it validate the id.  O(1).
net_tcp_lock:
    movzx edi, di
    jmp tcp_idx_lock

; edi = connection id, rsi = token from net_tcp_lock.
net_tcp_unlock:
    movzx edi, di
    jmp tcp_idx_unlock

; ------------------------------------------------------------------ kicks --
; rdi = connection, its lock held: queue it for the net owner task's next
; tcp_kick_run (transmit committed bytes, advertise a reopened window) and
; wake that task.  A connection is queued at most once (TCF_KICKED).
tcp_kick:
    push rbx
    mov rbx, rdi
    test word [rbx + TC_FLAGS], TCF_KICKED
    jnz .wake
    or word [rbx + TC_FLAGS], TCF_KICKED
    ticket_lock tcp_kick_lock       ; IRQs are off: the connection lock is held
    mov rax, [tcp_kick_tail]
    mov [rbx + TC_KICK_PREV], rax
    mov qword [rbx + TC_KICK_NEXT], 0
    test rax, rax
    jz .first
    mov [rax + TC_KICK_NEXT], rbx
    jmp .linked
.first:
    mov [tcp_kick_head], rbx
.linked:
    mov [tcp_kick_tail], rbx
    ticket_unlock tcp_kick_lock
.wake:
    mov rdi, [tcp_owner_wait]
    test rdi, rdi
    jz .out
    xor esi, esi
    call wait_complete
.out:
    pop rbx
    ret

; rdi = connection on the kick list; tcp_kick_lock held.  Clobbers rax, rdx.
tcp_kick_unlink:
    mov rax, [rdi + TC_KICK_PREV]
    mov rdx, [rdi + TC_KICK_NEXT]
    test rax, rax
    jz .head
    mov [rax + TC_KICK_NEXT], rdx
    jmp .next
.head:
    mov [tcp_kick_head], rdx
.next:
    test rdx, rdx
    jz .tail
    mov [rdx + TC_KICK_PREV], rax
    ret
.tail:
    mov [tcp_kick_tail], rax
    ret

; Net owner task (net_poll): serve every kicked connection under its lock:
; a window update when the application's reads reopened the window by the
; receiver SWS threshold (RFC 9293 section 3.8.6.2.2), then the transmit
; path for committed bytes.  O(kicked connections).
tcp_kick_run:
    push rbx
    push r12
    push r13
.loop:
    pushfq
    cli
    ticket_lock tcp_kick_lock
    mov rbx, [tcp_kick_head]
    test rbx, rbx
    jz .empty
    mov rdi, rbx
    call tcp_kick_unlink
    ticket_unlock tcp_kick_lock
    popfq
    ; Only this task frees records, so rbx stays live until its lock.
    movzx r12d, word [rbx + TC_ID]
    mov edi, r12d
    call tcp_idx_lock
    mov r13, rax
    and word [rbx + TC_FLAGS], not TCF_KICKED
    mov rdi, rbx
    call tcp_note_app
    test word [rbx + TC_FLAGS], TCF_FIN_RCVD
    jnz .output
    mov al, [rbx + TC_STATE]
    cmp al, NET_TCP_ESTABLISHED
    je .wnd
    cmp al, NET_TCP_FIN_WAIT
    jne .output
.wnd:
    mov rdi, rbx
    call tcp_rcv_space
    add eax, [rbx + TC_RCV_NXT]
    sub eax, [rbx + TC_RCV_ADV]
    jle .output
    mov ecx, NET_TCP_RCV_BUF / 2
    cmp ecx, [rbx + TC_MSS]
    jbe .thresh
    mov ecx, [rbx + TC_MSS]
.thresh:
    cmp eax, ecx
    jb .output
    mov rdi, rbx
    call tcp_send_ack
.output:
    mov rdi, rbx
    call tcp_output
    mov rdi, rbx
    call tcp_timer_schedule
    mov edi, r12d
    mov rsi, r13
    call tcp_idx_unlock
    jmp .loop
.empty:
    ticket_unlock tcp_kick_lock
    popfq
    pop r13
    pop r12
    pop rbx
    ret

; rdi = connection: an application holds its id (TCF_APP), so its change
; is an application-visible event (tcp_take_app_event).
tcp_note_app:
    test word [rdi + TC_FLAGS], TCF_APP
    jz .out
    mov byte [tcp_app_event], 1
.out:
    ret

; Net owner task: -> eax 1 when a connection an application holds changed
; since the last call (segments, timers, kicks, close), else 0.  Clears it.
tcp_take_app_event:
    xor eax, eax
    xchg al, [tcp_app_event]
    ret

; ------------------------------------------------------------- admission --
; rdi = 24-byte key (absent from the map) -> rax zeroed record holding the
; key, its id, map slot and live-list links, timers idle; or rax 0 when the
; cap is reached or the slab is exhausted (counted in tcp_admit_fail).
; Buffers are attached separately (tcp_rx_attach).  Expected O(1).
tcp_conn_admit:
    push rbx
    push r12
    push r13
    mov r13, rdi
    cmp byte [tcp_ready], 0
    je .fail
    cmp dword [tcp_live_count], NET_TCP_MAX_CONNS
    jae .fail
    mov edx, [tcp_id_free]
    cmp edx, ID_FREE_END
    je .fail
    mov rdi, tcp_rec_cache
    call slab_alloc
    test rax, rax
    jz .fail
    mov r12, rax
    mov rdi, r12
    xor eax, eax
    mov ecx, TCP_CONN_SIZE / 8
    rep stosq
    mov rax, [r13]
    mov [r12 + TC_KEY], rax
    mov rax, [r13 + 8]
    mov [r12 + TC_KEY + 8], rax
    mov rax, [r13 + 16]
    mov [r12 + TC_KEY + 16], rax
    mov rdi, r12
    call tcp_key_hash
    mov [r12 + TC_HASH], rax
    mov rdi, tcp_map
    mov rsi, rax
    call map_connection_claim
    cmp eax, MC_NONE
    jne .slot
    call tcp_map_rebuild
    mov rdi, tcp_map
    mov rsi, [r12 + TC_HASH]
    call map_connection_claim
.slot:
    mov [r12 + TC_SLOT], eax
    mov rdx, [tcp_tables]
    mov [rdx + TT_RECS + rax * 8], r12
    ; id: pop the free list
    mov ecx, [tcp_id_free]
    mov rax, [rdx + TT_IDS + rcx * 8]
    shr rax, 1
    mov [tcp_id_free], eax
    mov [rdx + TT_IDS + rcx * 8], r12
    movzx eax, word [rdx + TT_GEN + rcx * 2]
    shl eax, NET_TCP_INDEX_BITS
    or eax, ecx
    mov [r12 + TC_ID], eax
    ; live list: append
    mov rax, [tcp_live_tail]
    mov [r12 + TC_LIVE_PREV], rax
    mov qword [r12 + TC_LIVE_NEXT], 0
    test rax, rax
    jz .first
    mov [rax + TC_LIVE_NEXT], r12
    jmp .linked
.first:
    mov [tcp_live_head], r12
.linked:
    mov [tcp_live_tail], r12
    inc dword [tcp_live_count]
    mov dword [r12 + TC_TMR + HTIMER_INDEX], HTIMER_NONE
    mov dword [r12 + TC_DACK + HTIMER_INDEX], HTIMER_NONE
    mov rax, r12
    jmp .out
.fail:
    inc dword [tcp_admit_fail]
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rdi = record -> eax 0, -1 when the receive block cannot be allocated.
; Attaches the receive ring and its gap-tree nodes.
tcp_rx_attach:
    push rbx
    mov rbx, rdi
    mov edi, TCP_RX_BLOCK
    call tlsf_alloc
    test rax, rax
    jz .fail
    mov [rbx + TC_RX], rax
    lea rdi, [rbx + TC_GAPS]
    lea rsi, [rax + TCP_RX_NODES]
    mov edx, TCP_GAP_NODES
    call seq_gaps_init
    xor eax, eax
    pop rbx
    ret
.fail:
    mov eax, -1
    pop rbx
    ret

; rdi = record: unlink it from the accept queue or ARP-wait list it is on.
tcp_q_unlink:
    test word [rdi + TC_FLAGS], TCF_QUEUED
    jz .out
    and word [rdi + TC_FLAGS], not TCF_QUEUED
    mov rax, [rdi + TC_Q_PREV]
    mov rdx, [rdi + TC_Q_NEXT]
    test rax, rax
    jz .head
    mov [rax + TC_Q_NEXT], rdx
    jmp .fix_next
.head:
    call tcp_q_head_of
    mov [rcx], rdx
.fix_next:
    test rdx, rdx
    jz .tail
    mov rax, [rdi + TC_Q_PREV]
    mov [rdx + TC_Q_PREV], rax
    jmp .out
.tail:
    call tcp_q_head_of
    mov rax, [rdi + TC_Q_PREV]
    mov [rcx + 8], rax
.out:
    ret

; rdi = queued record -> rcx address of its list's {head, tail} pair.
; Passive records sit on their listener's accept queue, active ones on the
; ARP-wait list.  Clobbers rax.
tcp_q_head_of:
    test word [rdi + TC_FLAGS], TCF_PASSIVE
    jz .arp
    movzx eax, byte [rdi + TC_LISTEN]
    shl eax, 4
    lea rcx, [tcp_listen_q + rax]
    ret
.arp:
    lea rcx, [tcp_arp_q]
    ret

; rdi = record, rsi = {head, tail} pair: append.
tcp_q_append:
    or word [rdi + TC_FLAGS], TCF_QUEUED
    mov rax, [rsi + 8]
    mov [rdi + TC_Q_PREV], rax
    mov qword [rdi + TC_Q_NEXT], 0
    test rax, rax
    jz .first
    mov [rax + TC_Q_NEXT], rdi
    jmp .tail
.first:
    mov [rsi], rdi
.tail:
    mov [rsi + 8], rdi
    ret

; rdi = record: release everything it owns and invalidate its id.  O(log n)
; for the heap removals, O(1) otherwise.  Net owner task; the caller holds
; the record's connection lock whenever its id may be known to another task
; (tcp.inc), so no borrower can still hold one of its spans.
tcp_conn_free:
    push rbx
    mov rbx, rdi
    call tcp_note_app
    test word [rbx + TC_FLAGS], TCF_KICKED
    jz .not_kicked
    pushfq
    cli
    ticket_lock tcp_kick_lock
    mov rdi, rbx
    call tcp_kick_unlink
    ticket_unlock tcp_kick_lock
    popfq
.not_kicked:
    mov rdi, rbx
    call tcp_q_unlink
    cmp dword [rbx + TC_TMR + HTIMER_INDEX], HTIMER_NONE
    je .no_tmr
    mov rdi, tcp_rto_heap
    lea rsi, [rbx + TC_TMR]
    call htimer_remove
.no_tmr:
    cmp dword [rbx + TC_DACK + HTIMER_INDEX], HTIMER_NONE
    je .no_dack
    mov rdi, tcp_dack_heap
    lea rsi, [rbx + TC_DACK]
    call htimer_remove
.no_dack:
    mov rdi, tcp_map
    mov esi, [rbx + TC_SLOT]
    call map_connection_erase
    ; id: bump the generation and push the index on the free list
    movzx ecx, word [rbx + TC_ID]
    mov rdx, [tcp_tables]
    movzx eax, word [rdx + TT_GEN + rcx * 2]
    inc eax
    cmp eax, NET_TCP_GEN_MAX
    jbe .gen_ok
    mov eax, 1
.gen_ok:
    mov [rdx + TT_GEN + rcx * 2], ax
    mov eax, [tcp_id_free]
    lea rax, [rax * 2 + 1]
    mov [rdx + TT_IDS + rcx * 8], rax
    mov [tcp_id_free], ecx
    ; live list
    mov rax, [rbx + TC_LIVE_PREV]
    mov rdx, [rbx + TC_LIVE_NEXT]
    test rax, rax
    jz .live_head
    mov [rax + TC_LIVE_NEXT], rdx
    jmp .live_next
.live_head:
    mov [tcp_live_head], rdx
.live_next:
    test rdx, rdx
    jz .live_tail
    mov [rdx + TC_LIVE_PREV], rax
    jmp .live_done
.live_tail:
    mov [tcp_live_tail], rax
.live_done:
    dec dword [tcp_live_count]
    mov byte [rbx + TC_STATE], NET_TCP_FREE
    mov rdi, [rbx + TC_TX]
    call tlsf_free
    mov rdi, [rbx + TC_RX]
    call tlsf_free
    mov rdi, tcp_rec_cache
    mov rsi, rbx
    call slab_free
    pop rbx
    ret

; ------------------------------------------------------ identifier secrets --
; rdi = connection, rsi = out[TCP_TUPLE_BYTES]: local port, remote port,
; IP version, remote address (16 bytes), local IPv4.
tcp_tuple_build:
    push rdi
    push rsi
    mov rdi, rsi
    xor eax, eax
    mov ecx, TCP_TUPLE_BYTES / 4
    rep stosd
    pop rsi
    pop rdi
    mov ax, [rdi + TC_LOCAL_PORT]
    mov [rsi], ax
    mov ax, [rdi + TC_REMOTE_PORT]
    mov [rsi + 2], ax
    mov al, [rdi + TC_IPVER]
    mov [rsi + 4], al
    mov rax, [rdi + TC_REMOTE_IP6]
    mov [rsi + 8], rax
    mov rax, [rdi + TC_REMOTE_IP6 + 8]
    mov [rsi + 16], rax
    cmp byte [rdi + TC_IPVER], 6
    je .out
    mov eax, [net_ip]
    mov [rsi + 24], eax
.out:
    ret

; rdi = connection with its 4-tuple set -> eax ISN (RFC 6528 via net_id).
tcp_isn_for:
    push rbx
    sub rsp, 32
    mov rbx, rdi
    mov rsi, rsp
    call tcp_tuple_build
    call time_now_ns
    mov rcx, rax
    mov rdi, net_isn_key
    mov rsi, rsp
    mov edx, TCP_TUPLE_BYTES
    call net_id_isn
    add rsp, 32
    pop rbx
    ret

; rdi = IPv4 key with remote address and port set; RFC 6056 Algorithm 3.
; Stores the chosen local port in the key -> eax port, 0 when every port in
; the range is taken for this remote endpoint.  Each probe is one map lookup.
tcp_ephemeral_port:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rdi
    mov eax, [r12 + TC_REMOTE_IP]
    mov [rsp], eax
    movzx eax, word [r12 + TC_REMOTE_PORT]
    mov [rsp + 4], eax
    mov rdi, net_port_key
    mov rsi, rsp
    mov edx, 8
    call net_id_port_offset
    add eax, [tcp_port_counter]
    mov r13d, eax                   ; offset + next_ephemeral
    xor ebx, ebx
.probe:
    cmp ebx, NET_ID_PORT_SPAN
    jae .none
    lea eax, [r13 + rbx]
    and eax, NET_ID_PORT_SPAN - 1
    add eax, NET_ID_PORT_MIN
    mov r14d, eax
    mov [r12 + TC_LOCAL_PORT], ax
    mov rdi, r12
    call tcp_lookup
    test rax, rax
    jz .free
    inc ebx
    jmp .probe
.free:
    lea eax, [rbx + 1]
    add [tcp_port_counter], eax
    mov eax, r14d
    jmp .out
.none:
    xor eax, eax
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------- output --
; rdi = connection -> eax free receive-ring bytes (the window), 0 without a
; ring.
tcp_rcv_space:
    xor eax, eax
    cmp qword [rdi + TC_RX], 0
    je .out
    mov eax, NET_TCP_RCV_BUF
    sub eax, [rdi + TC_APP_LEN]
.out:
    ret

; rdi = connection, esi = TCP length (header + payload) -> rax transmit block
; for one segment to the connection's peer, rdx = its TCP header (first
; min(length, 32) bytes zeroed); rax 0 when the heap has no block (counted in
; net_tx_nomem; the caller treats the segment as lost).
tcp_seg_alloc:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13d, esi
    mov edi, esi
    add edi, ETH_HDR + IP4_HDR
    mov ebx, NET_L4_OFF4
    cmp byte [r12 + TC_IPVER], 6
    jne .alloc
    add edi, IP6_HDR - IP4_HDR
    mov ebx, NET_L4_OFF6
.alloc:
    call net_tx_alloc
    test rax, rax
    jz .out
    lea rdx, [rax + rbx]
    mov rbx, rax
    mov rdi, rdx
    mov ecx, r13d
    cmp ecx, 32
    jbe .zero
    mov ecx, 32
.zero:
    xor eax, eax
    rep stosb
    mov rax, rbx
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rdi = connection, rsi = transmit block, edx = TCP length: fill the
; checksum and hand the block to the IP layer, which owns it from here.
tcp_transmit:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov rbx, rsi
    mov r13d, edx
    cmp byte [r12 + TC_IPVER], 6
    jne .v4
    mov rdi, ip6_ll
    cmp byte [ip6_global], 0
    je .src6
    mov rdi, ip6_global
.src6:
    lea rsi, [r12 + TC_REMOTE_IP6]
    mov edx, IP_PROTO_TCP
    mov ecx, r13d
    call inet_pseudo6
    mov rdi, rbx
    mov esi, NET_L4_OFF6
    mov edx, r13d
    mov ecx, eax
    mov r8d, 16
    mov r9d, IP6_UNFRAG_MAX
    call net_l4_checksum
    mov rdi, rbx
    mov esi, r13d
    mov edx, IP_PROTO_TCP
    lea rcx, [r12 + TC_REMOTE_IP6]
    lea r8, [r12 + TC_REMOTE_MAC]
    xor r9d, r9d
    call ip6_send_mac
    jmp .out
.v4:
    mov edi, [net_ip]
    mov esi, [r12 + TC_REMOTE_IP]
    mov edx, IP_PROTO_TCP
    mov ecx, r13d
    call inet_pseudo4
    mov rdi, rbx
    mov esi, NET_L4_OFF4
    mov edx, r13d
    mov ecx, eax
    mov r8d, 16
    mov r9d, IP4_UNFRAG_MAX
    call net_l4_checksum
    mov rdi, rbx
    mov esi, r13d
    mov edx, IP_PROTO_TCP
    mov ecx, [r12 + TC_REMOTE_IP]
    lea r8, [r12 + TC_REMOTE_MAC]
    call ip_send_mac
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rdi = connection, esi = sequence number, edx = TCP flags, ecx = payload
; bytes, r8d = send-ring offset of the payload.  Builds and transmits one
; segment: SYN options (MSS, window scale and SACK-permitted as negotiated)
; on SYN segments, SACK blocks (RFC 2018, most recent first) on other ACKs
; while out-of-order data is held, the receive window (never shrinking the
; advertised right edge), and the payload copied out of the send ring.  An
; ACK clears the owed immediate and delayed ACKs.  O(len + log g).
tcp_emit:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56                     ; [rsp] block, +8 hdrlen, +16 sack pairs
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    mov r15d, ecx
    mov ebp, r8d
    mov dword [rsp + 8], 20
    mov dword [rsp + 12], 0         ; SACK blocks
    test r14d, TCP_SYN
    jz .sack_opts
    mov eax, 24                     ; MSS
    cmp byte [r12 + TC_STATE], NET_TCP_SYN_SENT
    je .syn_all
    test word [r12 + TC_FLAGS], TCF_WS_OK
    jz .syn_sack
    add eax, 4
.syn_sack:
    test word [r12 + TC_FLAGS], TCF_SACK_OK
    jz .syn_len
    add eax, 4
    jmp .syn_len
.syn_all:
    add eax, 8
.syn_len:
    mov [rsp + 8], eax
    jmp .alloc
.sack_opts:
    test r14d, TCP_ACK
    jz .alloc
    test word [r12 + TC_FLAGS], TCF_SACK_OK
    jz .alloc
    cmp qword [r12 + TC_RX], 0
    je .alloc
    cmp dword [r12 + TC_GAPS + SG_COUNT], 0
    je .alloc
    lea rdi, [r12 + TC_GAPS]
    lea rsi, [rsp + 16]
    mov edx, TCP_SACK_MAX
    call seq_gaps_sack
    mov [rsp + 12], eax
    lea eax, [rax * 8 + 24]
    mov [rsp + 8], eax
.alloc:
    mov rdi, r12
    mov esi, [rsp + 8]
    add esi, r15d
    call tcp_seg_alloc
    test rax, rax
    jz .acked                       ; counted in net_tx_nomem; segment lost
    mov [rsp], rax
    mov rbx, rdx
    mov ax, [r12 + TC_LOCAL_PORT]
    xchg al, ah
    mov [rbx + 0], ax
    mov ax, [r12 + TC_REMOTE_PORT]
    xchg al, ah
    mov [rbx + 2], ax
    mov eax, r13d
    bswap eax
    mov [rbx + 4], eax
    xor eax, eax
    test r14d, TCP_ACK
    jz .ack_field
    mov eax, [r12 + TC_RCV_NXT]
    bswap eax
.ack_field:
    mov [rbx + 8], eax
    mov eax, [rsp + 8]
    shl eax, 2                      ; (hdrlen / 4) << 4
    mov [rbx + 12], al
    mov [rbx + 13], r14b
    ; window
    mov rdi, r12
    call tcp_rcv_space
    xor ecx, ecx
    test r14d, TCP_SYN
    jnz .wnd_clamp
    test word [r12 + TC_FLAGS], TCF_WS_OK
    jz .wnd_clamp
    mov ecx, TCP_RCV_SCALE
.wnd_clamp:
    shr eax, cl
    cmp eax, 0xFFFF
    jbe .wnd_ok
    mov eax, 0xFFFF
.wnd_ok:
    mov edx, eax
    xchg dl, dh
    mov [rbx + 14], dx
    test r14d, TCP_ACK
    jz .wnd_done
    shl eax, cl
    add eax, [r12 + TC_RCV_NXT]
    mov edx, eax
    sub edx, [r12 + TC_RCV_ADV]
    js .wnd_done                    ; never move the advertised edge back
    mov [r12 + TC_RCV_ADV], eax
.wnd_done:
    mov dword [rbx + 16], 0         ; checksum, urgent pointer
    lea rdi, [rbx + 20]
    test r14d, TCP_SYN
    jz .sack_write
    mov byte [rdi], 2
    mov byte [rdi + 1], 4
    mov eax, TCP_MSS_V4
    cmp byte [r12 + TC_IPVER], 6
    jne .mss
    mov eax, TCP_MSS_V6
.mss:
    xchg al, ah
    mov [rdi + 2], ax
    add rdi, 4
    cmp byte [r12 + TC_STATE], NET_TCP_SYN_SENT
    je .opt_ws
    test word [r12 + TC_FLAGS], TCF_WS_OK
    jz .opt_sackok
.opt_ws:
    mov dword [rdi], 0x00030301 or (TCP_RCV_SCALE shl 24) ; NOP, WS 3 3 shift
    add rdi, 4
    cmp byte [r12 + TC_STATE], NET_TCP_SYN_SENT
    je .opt_sackok_put
.opt_sackok:
    test word [r12 + TC_FLAGS], TCF_SACK_OK
    jz .payload
.opt_sackok_put:
    mov dword [rdi], 0x02040101     ; NOP, NOP, SACK-permitted
    add rdi, 4
    jmp .payload
.sack_write:
    mov ecx, [rsp + 12]
    test ecx, ecx
    jz .payload
    mov byte [rdi], 1
    mov byte [rdi + 1], 1
    mov byte [rdi + 2], 5
    lea eax, [rcx * 8 + 2]
    mov [rdi + 3], al
    add rdi, 4
    lea rsi, [rsp + 16]
.sack_blk:
    mov eax, [rsi]
    bswap eax
    mov [rdi], eax
    mov eax, [rsi + 4]
    bswap eax
    mov [rdi + 4], eax
    add rsi, 8
    add rdi, 8
    dec ecx
    jnz .sack_blk
.payload:
    test r15d, r15d
    jz .send
    mov rsi, [r12 + TC_TX]
    lea rsi, [rsi + TCP_TX_RING + rbp]
    mov ecx, NET_TCP_SND_BUF
    sub ecx, ebp
    cmp ecx, r15d
    jbe .first
    mov ecx, r15d
.first:
    mov edx, r15d
    sub edx, ecx
    rep movsb
    mov ecx, edx
    mov rsi, [r12 + TC_TX]
    add rsi, TCP_TX_RING
    rep movsb
.send:
    mov rdi, r12
    mov rsi, [rsp]
    mov edx, [rsp + 8]
    add edx, r15d
    call tcp_transmit
.acked:
    test r14d, TCP_ACK
    jz .out
    and word [r12 + TC_FLAGS], not (TCF_ACK_NOW or TCF_DACK)
    mov byte [r12 + TC_ACK_SEGS], 0
.out:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; rdi = connection: one pure ACK at SND.NXT.
tcp_send_ack:
    mov esi, [rdi + TC_SND_NXT]
    mov edx, TCP_ACK
    xor ecx, ecx
    xor r8d, r8d
    jmp tcp_emit

; rdi = connection: SYN (active) or SYN-ACK (passive) at the ISS.
tcp_send_syn:
    mov esi, [rdi + TC_ISS]
    mov edx, TCP_SYN
    cmp byte [rdi + TC_STATE], NET_TCP_SYN_SENT
    je .go
    mov edx, TCP_SYN or TCP_ACK
.go:
    xor ecx, ecx
    xor r8d, r8d
    jmp tcp_emit

; rdi = connection: RST at SND.NXT, with ACK unless in SYN_SENT (RFC 9293
; section 3.10.4 ABORT).  The caller frees the record afterwards.
tcp_send_rst:
    mov esi, [rdi + TC_SND_NXT]
    mov edx, TCP_RST
    cmp byte [rdi + TC_STATE], NET_TCP_SYN_SENT
    je .go
    mov edx, TCP_RST or TCP_ACK
.go:
    xor ecx, ecx
    xor r8d, r8d
    jmp tcp_emit

; Reply to the current segment, which matches no connection (or is refused),
; with a RST per RFC 9293 section 3.10.7.1; never to a RST.  The reply goes
; to the segment's source through a scratch record that carries only the
; addressing fields.
tcp_reset_reply:
    push rbx
    push r12
    sub rsp, 8
    test byte [tcp_seg_flags], TCP_RST
    jnz .out
    mov r12, tcp_rst_rec
    mov rax, [tcp_seg_key]
    mov [r12 + TC_KEY], rax
    mov rax, [tcp_seg_key + 8]
    mov [r12 + TC_KEY + 8], rax
    mov rax, [tcp_seg_key + 16]
    mov [r12 + TC_KEY + 16], rax
    mov eax, [rx_src_mac]
    mov [r12 + TC_REMOTE_MAC], eax
    mov ax, [rx_src_mac + 4]
    mov [r12 + TC_REMOTE_MAC + 4], ax
    mov rdi, r12
    mov esi, 20
    call tcp_seg_alloc
    test rax, rax
    jz .out
    mov rbx, rax
    mov ax, [r12 + TC_LOCAL_PORT]
    xchg al, ah
    mov [rdx + 0], ax
    mov ax, [r12 + TC_REMOTE_PORT]
    xchg al, ah
    mov [rdx + 2], ax
    mov byte [rdx + 12], 0x50
    test byte [tcp_seg_flags], TCP_ACK
    jz .no_ack
    mov eax, [tcp_rx_ack]
    bswap eax
    mov [rdx + 4], eax
    mov byte [rdx + 13], TCP_RST
    jmp .send
.no_ack:
    mov eax, [tcp_rx_seq]
    add eax, [tcp_payload_len]
    test byte [tcp_seg_flags], TCP_SYN
    jz .no_syn
    inc eax
.no_syn:
    test byte [tcp_seg_flags], TCP_FIN
    jz .no_fin
    inc eax
.no_fin:
    bswap eax
    mov [rdx + 8], eax
    mov byte [rdx + 13], TCP_RST or TCP_ACK
.send:
    mov rdi, r12
    mov rsi, rbx
    mov edx, 20
    call tcp_transmit
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------- timers --
; rdi = connection -> eax 1 when the retransmission timer must run: a SYN or
; SYN-ACK is outstanding, sent sequence space is unacknowledged, or data
; waits behind a zero window (persist, RFC 9293 section 3.8.6.1).
tcp_rto_needed:
    mov al, [rdi + TC_STATE]
    cmp al, NET_TCP_SYN_SENT
    je .yes
    cmp al, NET_TCP_SYN_RCVD
    je .yes
    mov eax, [rdi + TC_SND_NXT]
    cmp eax, [rdi + TC_SND_UNA]
    jne .yes
    cmp dword [rdi + TC_TX_LEN], 0
    je .no
    cmp dword [rdi + TC_PEER_WND], 0
    je .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; rdi = connection -> eax 1 when TCP_IDLE_NS without an accepted segment
; reclaims it.  RFC 9293 gives an established connection no idle timeout
; (keepalive is optional, off by default and at least 2 h, RFC 1122
; section 4.2.3.6), so only these states are bounded:
;   * SYN_SENT / SYN_RCVD: a half-open handshake must complete in time.
;   * CLOSE_WAIT: the peer has finished; an owner that neither sends (which
;     would draw ACKs) nor closes for that long has abandoned the record.
;   * FIN_WAIT with our FIN acknowledged (FIN-WAIT-2): orphaned after the
;     local close until the peer's FIN, as Linux's tcp_fin_timeout.
; FIN_WAIT before that ack and LAST_ACK are bounded by the retransmission
; budget, TIME_WAIT by 2 MSL.
tcp_idle_bounded:
    mov al, [rdi + TC_STATE]
    cmp al, NET_TCP_SYN_SENT
    je .yes
    cmp al, NET_TCP_SYN_RCVD
    je .yes
    cmp al, NET_TCP_CLOSE_WAIT
    je .yes
    cmp al, NET_TCP_FIN_WAIT
    jne .no
    mov eax, [rdi + TC_FIN_SEQ]
    inc eax
    cmp eax, [rdi + TC_SND_UNA]
    je .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; rdi = connection -> rax its earliest connection-timer deadline (ns), -1
; when nothing is due.
tcp_conn_deadline:
    push rbx
    mov rbx, rdi
    cmp byte [rbx + TC_STATE], NET_TCP_TIME_WAIT
    jne .live
    mov rax, TCP_TIMEWAIT_NS
    add rax, [rbx + TC_TW_START]
    pop rbx
    ret
.live:
    mov rdx, -1
    call tcp_idle_bounded
    test eax, eax
    jz .rto
    mov rdx, TCP_IDLE_NS
    add rdx, [rbx + TC_LAST_RX]
.rto:
    mov rdi, rbx
    call tcp_rto_needed
    test eax, eax
    jz .rack
    mov rax, [rbx + TC_RTO_START]
    add rax, [rbx + TC_RTO]
    cmp rax, rdx
    jae .rack
    mov rdx, rax
.rack:
    mov rax, [rbx + TC_RACK_DL]
    test rax, rax
    jz .out
    cmp rax, rdx
    jae .out
    mov rdx, rax
.out:
    mov rax, rdx
    pop rbx
    ret

; rdi = connection: queue its connection timer at its deadline, or move a
; queued one earlier.  A later deadline is left for the queued entry to
; re-evaluate when it fires.  O(log n).
tcp_timer_schedule:
    push rbx
    mov rbx, rdi
    call tcp_conn_deadline
    cmp dword [rbx + TC_TMR + HTIMER_INDEX], HTIMER_NONE
    jne .queued
    mov [rbx + TC_TMR + HTIMER_DEADLINE], rax
    inc qword [tcp_tie]
    mov rax, [tcp_tie]
    mov [rbx + TC_TMR + HTIMER_TIE], rax
    mov rdi, tcp_rto_heap
    lea rsi, [rbx + TC_TMR]
    call htimer_insert
    jmp .sync
.queued:
    cmp rax, [rbx + TC_TMR + HTIMER_DEADLINE]
    jae .out
    mov [rbx + TC_TMR + HTIMER_DEADLINE], rax
    mov rdi, tcp_rto_heap
    lea rsi, [rbx + TC_TMR]
    call htimer_change
.sync:
    call tcp_sync_rto
.out:
    pop rbx
    ret

; rdi = connection: owe a delayed ACK, due TCP_DELACK_NS from now unless
; one is already queued (which then fires earlier, still within the bound).
tcp_dack_arm:
    push rbx
    mov rbx, rdi
    or word [rbx + TC_FLAGS], TCF_DACK
    cmp dword [rbx + TC_DACK + HTIMER_INDEX], HTIMER_NONE
    jne .out
    call time_now_ns
    add rax, TCP_DELACK_NS
    mov [rbx + TC_DACK + HTIMER_DEADLINE], rax
    inc qword [tcp_tie]
    mov rax, [tcp_tie]
    mov [rbx + TC_DACK + HTIMER_TIE], rax
    mov rdi, tcp_dack_heap
    lea rsi, [rbx + TC_DACK]
    call htimer_insert
    call tcp_sync_dack
.out:
    pop rbx
    ret

tcp_sync_rto:
    mov rdi, tcp_rto_heap
    mov rsi, tcp_rto_timer
    mov rdx, tcp_rto_armed
    jmp tcp_timer_sync

tcp_sync_dack:
    mov rdi, tcp_dack_heap
    mov rsi, tcp_dack_timer
    mov rdx, tcp_dack_armed
    jmp tcp_timer_sync

; rdi = TCP heap, rsi = its per-CPU TIMER, rdx = armed-deadline variable (ns).
; Arms the per-CPU TK_WAIT_EVENT timer at the heap minimum when nothing
; earlier is armed; its expiry completes the net owner WAIT, whose task
; runs tcp_tick.  A TIMER no longer queued (fired, or never armed) arms
; afresh.  Runs with IRQs disabled: the TIMER lives on this CPU's heap
; (the net owner task is pinned to the BSP), so the armed deadline and the
; TIMER's queue state change together.  O(log TIMER_CAP).
tcp_timer_sync:
    push rbx
    push r12
    push r13
    pushfq
    sub rsp, 8
    cli
    mov r12, rsi
    mov r13, rdx
    cmp dword [r12 + HTIMER_INDEX], HTIMER_NONE
    jne .check
    mov qword [r13], -1             ; not queued: fired or never armed
.check:
    call htimer_min
    test rax, rax
    jz .out
    mov rbx, [rax + HTIMER_DEADLINE]
    mov rax, [r13]
    cmp rax, -1
    je .arm
    cmp rax, rbx
    jbe .out
    mov rdi, r12
    call timer_cancel
.arm:
    mov rdi, rbx
    call time_ns_to_tsc             ; platform timers are keyed in TSC ticks
    mov rdi, r12
    mov rsi, rax
    mov edx, TK_WAIT_EVENT
    mov rcx, [tcp_owner_wait]
    call timer_arm
    test eax, eax
    jz .armed
    mov rbx, -1                     ; per-CPU heap full: retry next sync
.armed:
    mov [r13], rbx
.out:
    add rsp, 8
    popfq
    pop r13
    pop r12
    pop rbx
    ret

; Run every expired TCP deadline, each under its connection's lock.  Called
; from net_poll on every pass; with nothing due it costs two heap-minimum
; reads and the two timer syncs.
tcp_tick:
    push rbx
    push r12
    push r13
    push r14
    push r15
    cmp byte [tcp_ready], 0
    je .out
.rto:
    call time_now_ns
    mov r12, rax
    mov rdi, tcp_rto_heap
    call htimer_min
    test rax, rax
    jz .dack
    cmp [rax + HTIMER_DEADLINE], r12
    ja .dack
    mov rbx, rax
    mov rdi, tcp_rto_heap
    mov rsi, rbx
    call htimer_remove
    lea r15, [rbx - TC_TMR]
    movzx r13d, word [r15 + TC_ID]
    mov edi, r13d
    call tcp_idx_lock
    mov r14, rax
    mov rdi, r15
    call tcp_note_app
    mov rdi, r15
    mov rsi, r12
    call tcp_conn_timer
    mov edi, r13d
    mov rsi, r14
    call tcp_idx_unlock
    jmp .rto
.dack:
    call time_now_ns
    mov r12, rax
    mov rdi, tcp_dack_heap
    call htimer_min
    test rax, rax
    jz .sync
    cmp [rax + HTIMER_DEADLINE], r12
    ja .sync
    mov rbx, rax
    mov rdi, tcp_dack_heap
    mov rsi, rbx
    call htimer_remove
    lea r15, [rbx - TC_DACK]
    test word [r15 + TC_FLAGS], TCF_DACK
    jz .dack
    movzx r13d, word [r15 + TC_ID]
    mov edi, r13d
    call tcp_idx_lock
    mov r14, rax
    mov rdi, r15
    call tcp_send_ack
    mov edi, r13d
    mov rsi, r14
    call tcp_idx_unlock
    jmp .dack
.sync:
    call tcp_sync_rto
    call tcp_sync_dack
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = connection whose timer entry was just removed, rsi = now.  Applies
; TIME_WAIT and idle expiry, the RACK reordering timer and the RTO, then
; re-queues the entry unless the connection was freed.
tcp_conn_timer:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    cmp byte [r12 + TC_STATE], NET_TCP_TIME_WAIT
    jne .idle
    mov rax, r13
    sub rax, [r12 + TC_TW_START]
    mov rdx, TCP_TIMEWAIT_NS
    cmp rax, rdx
    jb .resched
    mov rdi, r12
    call tcp_conn_free
    jmp .out
.idle:
    mov rdi, r12
    call tcp_idle_bounded
    test eax, eax
    jz .rack
    mov rax, r13
    sub rax, [r12 + TC_LAST_RX]
    mov rdx, TCP_IDLE_NS
    cmp rax, rdx
    jb .rack
    cmp byte [r12 + TC_STATE], NET_TCP_SYN_SENT
    je .idle_free
    mov rdi, r12
    call tcp_send_rst
.idle_free:
    mov rdi, r12
    call tcp_conn_free
    jmp .out
.rack:
    mov rax, [r12 + TC_RACK_DL]
    test rax, rax
    jz .rto
    cmp rax, r13
    ja .rto
    mov qword [r12 + TC_RACK_DL], 0
    mov rdi, r12
    call tcp_rack_detect
    test eax, eax
    jz .rto
    mov rdi, r12
    call tcp_on_loss
.rto:
    mov rdi, r12
    call tcp_rto_needed
    test eax, eax
    jz .resched
    mov rax, r13
    sub rax, [r12 + TC_RTO_START]
    cmp rax, [r12 + TC_RTO]
    jb .resched
    mov rdi, r12
    mov rsi, r13
    call tcp_rto_fire
    test eax, eax
    jnz .out
.resched:
    mov rdi, r12
    call tcp_timer_schedule
.out:
    pop r13
    pop r12
    pop rbx
    ret

; rdi = connection, rsi = now: the retransmission timer expired (RFC 6298
; section 5.4-5.6).  -> eax 1 when the retry budget is spent and the record
; was freed, else 0.
tcp_rto_fire:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    inc byte [r12 + TC_RETRIES]
    mov eax, TCP_DATA_RETRIES
    mov cl, [r12 + TC_STATE]
    cmp cl, NET_TCP_SYN_SENT
    je .syn_budget
    cmp cl, NET_TCP_SYN_RCVD
    jne .budget
.syn_budget:
    mov eax, TCP_SYN_RETRIES
.budget:
    cmp [r12 + TC_RETRIES], al
    jbe .backoff
    cmp byte [r12 + TC_STATE], NET_TCP_SYN_SENT
    je .give_up
    mov rdi, r12
    call tcp_send_rst
.give_up:
    mov rdi, r12
    call tcp_conn_free
    mov eax, 1
    jmp .out
.backoff:
    mov rax, [r12 + TC_RTO]
    shl rax, 1
    mov rdx, TCP_RTO_MAX
    cmp rax, rdx
    jbe .rto_ok
    mov rax, rdx
.rto_ok:
    mov [r12 + TC_RTO], rax
    mov [r12 + TC_RTO_START], r13
    mov cl, [r12 + TC_STATE]
    cmp cl, NET_TCP_SYN_SENT
    je .syn
    cmp cl, NET_TCP_SYN_RCVD
    je .synack
    ; Back to SND.UNA: forget the scoreboard (RFC 2018 section 8) and the
    ; in-flight descriptors; the resent segments carry SDF_RETX.
    mov eax, [r12 + TC_SND_UNA]
    mov [r12 + TC_SND_NXT], eax
    mov dword [r12 + TC_SEG_CNT], 0
    mov dword [r12 + TC_SEG_HEAD], 0
    mov byte [r12 + TC_DUPACK], 0
    mov qword [r12 + TC_RACK_DL], 0
    cmp dword [r12 + TC_PEER_WND], 0
    je .probe
    ; RFC 5681 section 3.1 eq. (4) and RFC 9438 section 4.8: ssthresh from
    ; the loss response, then slow start from one segment.
    test word [r12 + TC_FLAGS], TCF_RECOVERY
    jnz .one_seg
    mov rdi, r12
    call tcp_cc_loss
.one_seg:
    and word [r12 + TC_FLAGS], not TCF_RECOVERY
    mov eax, [r12 + TC_MSS]
    mov [r12 + TC_CWND], eax
    mov rdi, r12
    call tcp_output
    jmp .done
.probe:
    ; Zero window: one byte beyond it probes for the update.
    mov rdi, r12
    call tcp_send_probe
    jmp .done
.syn:
    or word [r12 + TC_FLAGS], TCF_SYN_RETX
    test word [r12 + TC_FLAGS], TCF_QUEUED
    jz .syn_send
    mov edi, [r12 + TC_REMOTE_IP]   ; still waiting for the neighbour
    call arp_request
    jmp .done
.syn_send:
    mov rdi, r12
    call tcp_send_syn
    jmp .done
.synack:
    or word [r12 + TC_FLAGS], TCF_SYN_RETX
    mov rdi, r12
    call tcp_send_syn
.done:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------ RTT and CC --
; rdi = connection, rsi = RTT sample R in ns (RFC 6298 section 2.2-2.4):
; SRTT, RTTVAR and RTO, clamped to [TCP_RTO_MIN, TCP_RTO_MAX]; also the
; minimum RTT RACK's reordering window is derived from.
tcp_rtt_sample:
    test rsi, rsi
    jnz .r_ok
    mov esi, 1
.r_ok:
    mov rax, [rdi + TC_SRTT]
    test rax, rax
    jnz .smooth
    mov [rdi + TC_SRTT], rsi
    mov rax, rsi
    shr rax, 1
    mov [rdi + TC_RTTVAR], rax
    jmp .rto
.smooth:
    mov rdx, rax
    sub rdx, rsi
    jae .abs
    neg rdx
.abs:
    mov rcx, [rdi + TC_RTTVAR]
    mov r8, rcx
    shr r8, 2
    sub rcx, r8
    shr rdx, 2
    add rcx, rdx
    mov [rdi + TC_RTTVAR], rcx      ; 3/4 RTTVAR + 1/4 |SRTT - R|
    mov rdx, rax
    shr rdx, 3
    sub rax, rdx
    mov rdx, rsi
    shr rdx, 3
    add rax, rdx
    mov [rdi + TC_SRTT], rax        ; 7/8 SRTT + 1/8 R
.rto:
    mov rax, [rdi + TC_RTTVAR]
    shl rax, 2
    cmp rax, TCP_RTO_G
    jae .k_ok
    mov eax, TCP_RTO_G
.k_ok:
    add rax, [rdi + TC_SRTT]
    cmp rax, TCP_RTO_MIN
    jae .min_ok
    mov eax, TCP_RTO_MIN
.min_ok:
    mov rdx, TCP_RTO_MAX
    cmp rax, rdx
    jbe .max_ok
    mov rax, rdx
.max_ok:
    mov [rdi + TC_RTO], rax
    mov rax, [rdi + TC_MIN_RTT]
    test rax, rax
    jz .min_set
    cmp rsi, rax
    jae .out
.min_set:
    mov [rdi + TC_MIN_RTT], rsi
.out:
    ret

; rdi = connection
tcp_cc_init:
    push rbx
    mov rbx, rdi
    mov eax, [rbx + TC_MSS]
    test eax, eax
    jnz .mss_ok
    mov eax, TCP_MSS_V4
.mss_ok:
    imul eax, TCP_CWND_INIT_MSS
    mov [rbx + TC_CWND], eax
    mov dword [rbx + TC_SSTHRESH], 65535
    mov dword [rbx + TC_CUBIC_WMAX], 0
    mov dword [rbx + TC_CUBIC_K], 0
    mov byte [rbx + TC_DUPACK], 0
    call time_now_ns
    mov [rbx + TC_CC_EPOCH], rax
    pop rbx
    ret

; rdi = unsigned 64-bit value -> rax = floor(cube root), by bisection.
tcp_icbrt:
    push rbx
    push r12
    test rdi, rdi
    jz .zero
    xor ebx, ebx                     ; lo
    mov r12d, 1 shl 21               ; hi (covers the largest K in ms)
.loop:
    cmp rbx, r12
    jae .found
    mov rax, rbx
    add rax, r12
    inc rax
    shr rax, 1                       ; mid = (lo + hi + 1) / 2
    mov rcx, rax
    imul rcx, rax
    imul rcx, rax
    cmp rcx, rdi
    jbe .raise
    mov r12, rax
    dec r12
    jmp .loop
.raise:
    mov rbx, rax
    jmp .loop
.found:
    mov rax, rbx
    pop r12
    pop rbx
    ret
.zero:
    xor eax, eax
    pop r12
    pop rbx
    ret

; rdi = connection, esi = newly acknowledged bytes.  Slow start below
; ssthresh, else the CUBIC window W(t) = C (t - K)^3 + Wmax with C = 0.4 and
; t in ms since the epoch (RFC 9438 section 4.2), with a Reno-friendly
; minimum of one MSS per window.
tcp_cc_ack:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    test r13d, r13d
    jz .done
    mov eax, [r12 + TC_CWND]
    test eax, eax
    jnz .have_cwnd
    call tcp_cc_init
    mov eax, [r12 + TC_CWND]
.have_cwnd:
    cmp eax, [r12 + TC_SSTHRESH]
    jae .congestion_avoidance
    add eax, r13d
    cmp eax, 65535
    jbe .store
    mov eax, 65535
    jmp .store
.congestion_avoidance:
    mov r14d, eax                    ; current cwnd
    mov ebx, [r12 + TC_CUBIC_WMAX]
    test ebx, ebx
    jnz .wmax_ok
    mov ebx, r14d
.wmax_ok:
    call time_now_ns
    sub rax, [r12 + TC_CC_EPOCH]
    jns .t_ns
    xor eax, eax
.t_ns:
    xor edx, edx
    mov ecx, TCP_MS
    div rcx                          ; t in milliseconds
    mov r15, rax
    mov edx, [r12 + TC_CUBIC_K]
    sub rax, rdx
    jns .positive
    xor eax, eax
.positive:
    cmp rax, 60000
    jbe .delta_ok
    mov eax, 60000
.delta_ok:
    ; delta^3 * 2 / (5 * 10^9), in MSS units.
    mov rcx, rax
    imul rcx, rax
    imul rcx, rax
    mov rax, 2
    mul rcx
    mov rcx, 5000000000
    div rcx
    add rax, rbx                     ; target MSS
    mov ebx, [r12 + TC_MSS]
    test ebx, ebx
    jnz .mss_ok
    mov ebx, TCP_MSS_V4
.mss_ok:
    imul rax, rbx                    ; target bytes
    cmp rax, r14
    jbe .reno_region
    sub rax, r14
    mov ecx, r13d
    mul rcx
    div r14
    test rax, rax
    jnz .inc_ok
    mov eax, 1
.inc_ok:
    add r14d, eax
    jmp .cap
.reno_region:
    mov eax, [r12 + TC_MSS]
    imul eax, r13d
    xor edx, edx
    div r14d
    test eax, eax
    jnz .reno_inc
    mov eax, 1
.reno_inc:
    add r14d, eax
.cap:
    cmp r14d, 65535
    jbe .store14
    mov r14d, 65535
.store14:
    mov eax, r14d
.store:
    mov [r12 + TC_CWND], eax
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = connection: CUBIC multiplicative decrease (beta 0.7, 2 MSS floor),
; new epoch and K = cbrt(Wmax (1 - beta) / C) in ms; the recovery point is
; SND.NXT.
tcp_cc_loss:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov eax, [r12 + TC_CWND]
    test eax, eax
    jnz .have
    call tcp_cc_init
    mov eax, [r12 + TC_CWND]
.have:
    mov ebx, [r12 + TC_MSS]
    test ebx, ebx
    jnz .mss
    mov ebx, TCP_MSS_V4
.mss:
    mov ecx, eax
    xor edx, edx
    div ebx
    mov [r12 + TC_CUBIC_WMAX], eax   ; Wmax in segments
    mov eax, ecx
    imul eax, TCP_CUBIC_BETA_NUM
    xor edx, edx
    mov ecx, TCP_CUBIC_BETA_DEN
    div ecx
    mov ecx, ebx
    shl ecx, 1                       ; 2 MSS floor
    cmp eax, ecx
    jae .floor_ok
    mov eax, ecx
.floor_ok:
    mov [r12 + TC_CWND], eax
    mov [r12 + TC_SSTHRESH], eax
    call time_now_ns
    mov [r12 + TC_CC_EPOCH], rax
    ; K_ms = cbrt(Wmax * 0.75) seconds, scaled to milliseconds.
    mov edi, [r12 + TC_CUBIC_WMAX]
    imul rdi, 750000000
    call tcp_icbrt
    mov [r12 + TC_CUBIC_K], eax
    mov byte [r12 + TC_DUPACK], 0
    mov eax, [r12 + TC_SND_NXT]
    mov [r12 + TC_RECOVERY], eax
    pop r13
    pop r12
    pop rbx
    ret

; rdi = connection: descriptors marked lost were found; enter recovery once
; per window of data (the CUBIC decrease with recovery point SND.MAX) and
; retransmit them.
tcp_on_loss:
    push rbx
    mov rbx, rdi
    test word [rbx + TC_FLAGS], TCF_RECOVERY
    jnz .retx
    call tcp_cc_loss
    mov eax, [rbx + TC_SND_MAX]
    mov [rbx + TC_RECOVERY], eax
    or word [rbx + TC_FLAGS], TCF_RECOVERY
.retx:
    mov rdi, rbx
    call tcp_retransmit_lost
    pop rbx
    ret

; ------------------------------------------------------------ scoreboard --
; rdi = connection, esi = index relative to the head -> rax descriptor.
; Clobbers rdx.
tcp_desc:
    mov eax, [rdi + TC_SEG_HEAD]
    add eax, esi
    and eax, TCP_SEG_SLOTS - 1
    imul eax, SD_SIZE
    mov rdx, [rdi + TC_TX]
    lea rax, [rdx + TCP_TX_DESC + rax]
    ret

; rdi = connection, rsi = descriptor newly acknowledged or SACKed, rdx =
; now: RFC 8985 section 6.1 RACK update.  A retransmitted segment whose
; apparent RTT is below the minimum RTT may be acknowledging the original
; transmission and is ignored.
tcp_rack_update:
    mov rax, rdx
    sub rax, [rsi + SD_TS]
    test byte [rsi + SD_FLAGS], SDF_RETX
    jz .use
    cmp rax, [rdi + TC_MIN_RTT]
    jb .out
.use:
    mov rcx, [rsi + SD_TS]
    mov r8d, [rsi + SD_SEQ]
    add r8d, [rsi + SD_LEN]
    cmp rcx, [rdi + TC_RACK_TS]
    ja .take
    jb .out
    mov r9d, r8d
    sub r9d, [rdi + TC_RACK_END]
    jle .out
.take:
    mov [rdi + TC_RACK_TS], rcx
    mov [rdi + TC_RACK_END], r8d
    mov [rdi + TC_RACK_RTT], rax
.out:
    ret

; rdi = connection -> eax 1 when RACK (RFC 8985 section 6.2) marked a
; descriptor lost: one sent before the most recently delivered segment and
; outstanding for longer than RACK.rtt + reo_wnd, with reo_wnd = min_RTT / 4.
; Arms the reordering timer for the latest one not yet due.
; O(TCP_SEG_SLOTS).
tcp_rack_detect:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    xor r15d, r15d                  ; lost found
    xor r14d, r14d                  ; latest remaining time
    cmp qword [r12 + TC_RACK_TS], 0
    je .done
    call time_now_ns
    mov r13, rax
    xor ebx, ebx
.scan:
    cmp ebx, [r12 + TC_SEG_CNT]
    jae .arm
    mov rdi, r12
    mov esi, ebx
    call tcp_desc
    test byte [rax + SD_FLAGS], SDF_SACKED or SDF_LOST
    jnz .next
    mov rcx, [rax + SD_TS]
    cmp rcx, [r12 + TC_RACK_TS]
    jb .sent_before
    ja .next
    mov edx, [rax + SD_SEQ]
    add edx, [rax + SD_LEN]
    sub edx, [r12 + TC_RACK_END]
    jns .next
.sent_before:
    mov rdx, [r12 + TC_MIN_RTT]
    shr rdx, 2
    add rdx, rcx
    add rdx, [r12 + TC_RACK_RTT]
    sub rdx, r13                    ; remaining = ts + rtt + reo - now
    jg .wait
    or byte [rax + SD_FLAGS], SDF_LOST
    mov r15d, 1
    jmp .next
.wait:
    cmp rdx, r14
    jbe .next
    mov r14, rdx
.next:
    inc ebx
    jmp .scan
.arm:
    test r14, r14
    jz .done
    add r14, r13
    mov [r12 + TC_RACK_DL], r14
.done:
    mov eax, r15d
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = connection: resend every descriptor marked lost and not SACKed from
; the send ring; each becomes a retransmission sent now.
tcp_retransmit_lost:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rdi
    call time_now_ns
    mov r14, rax
    xor ebx, ebx
.scan:
    cmp ebx, [r12 + TC_SEG_CNT]
    jae .done
    mov rdi, r12
    mov esi, ebx
    call tcp_desc
    mov r13, rax
    mov al, [r13 + SD_FLAGS]
    test al, SDF_LOST
    jz .next
    test al, SDF_SACKED
    jnz .next
    and al, not SDF_LOST
    or al, SDF_RETX
    mov [r13 + SD_FLAGS], al
    mov [r13 + SD_TS], r14
    mov r8d, [r13 + SD_SEQ]
    sub r8d, [r12 + TC_SND_UNA]
    add r8d, [r12 + TC_TX_HEAD]
    and r8d, NET_TCP_SND_BUF - 1
    mov rdi, r12
    mov esi, [r13 + SD_SEQ]
    mov edx, TCP_ACK
    mov ecx, [r13 + SD_LEN]
    call tcp_emit
.next:
    inc ebx
    jmp .scan
.done:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = connection, esi = sequence, edx = length: record a sent data segment
; (the caller checked a free descriptor).  Sequence space below SND.MAX was
; sent before, so the segment is a retransmission.
tcp_seg_push:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13d, esi
    mov ebx, edx
    call time_now_ns
    mov rcx, rax
    mov rdi, r12
    mov esi, [r12 + TC_SEG_CNT]
    call tcp_desc
    mov [rax + SD_TS], rcx
    mov [rax + SD_SEQ], r13d
    mov [rax + SD_LEN], ebx
    xor edx, edx
    mov ecx, r13d
    sub ecx, [r12 + TC_SND_MAX]
    jns .fresh
    mov dl, SDF_RETX
.fresh:
    mov [rax + SD_FLAGS], dl
    inc dword [r12 + TC_SEG_CNT]
    pop r13
    pop r12
    pop rbx
    ret

; rdi = connection: send what min(peer window, cwnd), the descriptors and
; the send ring allow, then our FIN once every queued byte is sent.
; States that may send: ESTABLISHED, CLOSE_WAIT, FIN_WAIT, LAST_ACK.
tcp_output:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov al, [r12 + TC_STATE]
    cmp al, NET_TCP_ESTABLISHED
    je .loop
    cmp al, NET_TCP_CLOSE_WAIT
    je .loop
    cmp al, NET_TCP_FIN_WAIT
    je .loop
    cmp al, NET_TCP_LAST_ACK
    jne .out
.loop:
    mov r13d, [r12 + TC_SND_NXT]
    sub r13d, [r12 + TC_SND_UNA]    ; flight
    mov eax, [r12 + TC_TX_LEN]
    sub eax, r13d                   ; unsent (negative once FIN is out)
    jle .fin
    cmp dword [r12 + TC_SEG_CNT], TCP_SEG_SLOTS
    jae .out
    mov r14d, eax
    mov ecx, [r12 + TC_PEER_WND]
    cmp ecx, [r12 + TC_CWND]
    jbe .wnd
    mov ecx, [r12 + TC_CWND]
.wnd:
    cmp r13d, ecx
    jae .out
    sub ecx, r13d                   ; usable window
    mov ebx, r14d
    cmp ebx, [r12 + TC_MSS]
    jbe .mss_ok
    mov ebx, [r12 + TC_MSS]
.mss_ok:
    cmp ebx, ecx
    jbe .len_ok
    mov ebx, ecx
.len_ok:
    mov r15d, TCP_ACK
    cmp ebx, r14d
    jne .flags
    or r15d, TCP_PSH
.flags:
    test r13d, r13d
    jnz .timer_running
    call time_now_ns
    mov [r12 + TC_RTO_START], rax
.timer_running:
    mov rdi, r12
    mov esi, [r12 + TC_SND_NXT]
    mov edx, ebx
    call tcp_seg_push
    mov r8d, [r12 + TC_TX_HEAD]
    add r8d, r13d
    and r8d, NET_TCP_SND_BUF - 1
    mov rdi, r12
    mov esi, [r12 + TC_SND_NXT]
    mov edx, r15d
    mov ecx, ebx
    call tcp_emit
    add [r12 + TC_SND_NXT], ebx
    call tcp_advance_max
    jmp .loop
.fin:
    test word [r12 + TC_FLAGS], TCF_FIN_QUEUED
    jz .out
    mov eax, [r12 + TC_SND_NXT]
    cmp eax, [r12 + TC_FIN_SEQ]
    jne .out
    test r13d, r13d
    jnz .fin_send
    call time_now_ns
    mov [r12 + TC_RTO_START], rax
.fin_send:
    mov rdi, r12
    mov esi, [r12 + TC_FIN_SEQ]
    mov edx, TCP_ACK or TCP_FIN
    xor ecx, ecx
    xor r8d, r8d
    call tcp_emit
    inc dword [r12 + TC_SND_NXT]
    call tcp_advance_max
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; r12 = connection: SND.MAX = max(SND.MAX, SND.NXT).
tcp_advance_max:
    mov eax, [r12 + TC_SND_NXT]
    mov edx, eax
    sub edx, [r12 + TC_SND_MAX]
    jle .out
    mov [r12 + TC_SND_MAX], eax
.out:
    ret

; rdi = connection: zero-window probe, one byte at SND.NXT regardless of the
; window (RFC 9293 section 3.8.6.1).
tcp_send_probe:
    push r12
    mov r12, rdi
    mov eax, [r12 + TC_SND_NXT]
    sub eax, [r12 + TC_SND_UNA]
    cmp eax, [r12 + TC_TX_LEN]
    jae .out
    cmp dword [r12 + TC_SEG_CNT], TCP_SEG_SLOTS
    jae .out
    mov rdi, r12
    mov esi, [r12 + TC_SND_NXT]
    mov edx, 1
    call tcp_seg_push
    mov r8d, [r12 + TC_SND_NXT]
    sub r8d, [r12 + TC_SND_UNA]
    add r8d, [r12 + TC_TX_HEAD]
    and r8d, NET_TCP_SND_BUF - 1
    mov rdi, r12
    mov esi, [r12 + TC_SND_NXT]
    mov edx, TCP_ACK
    mov ecx, 1
    call tcp_emit
    inc dword [r12 + TC_SND_NXT]
    call tcp_advance_max
.out:
    pop r12
    ret

; ----------------------------------------------------------------- input --
; rdi = TCP segment, esi = length; the IPv4 header fields are in rx_ip_src
; and rx_ip_dst.  Verifies the checksum, keys the segment and runs it.
tcp_receive:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13d, esi
    cmp r13d, 20
    jb .ret
    cmp byte [net_rx_csum_valid], 0
    jne .verified
    mov edi, [rx_ip_src]
    mov esi, [rx_ip_dst]
    mov edx, IP_PROTO_TCP
    mov ecx, r13d
    call inet_pseudo4
    mov rdi, r12
    mov esi, r13d
    mov edx, eax
    call inet_sum
    cmp eax, 0xFFFF
    jne .ret
.verified:
    mov rdi, r12
    mov esi, r13d
    call tcp_parse
    test eax, eax
    jnz .ret
    mov byte [tcp_seg_key + 4], 4
    mov eax, [rx_ip_src]
    mov [tcp_seg_key + 8], eax
    call tcp_input
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; rdi = TCP segment, esi = length; ip6_rx_src / ip6_rx_dst hold the
; addresses.
tcp6_receive:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13d, esi
    cmp r13d, 20
    jb .ret
    cmp byte [net_rx_csum_valid], 0
    jne .verified
    mov rdi, ip6_rx_src
    mov rsi, ip6_rx_dst
    mov edx, IP_PROTO_TCP
    mov ecx, r13d
    call inet_pseudo6
    mov rdi, r12
    mov esi, r13d
    mov edx, eax
    call inet_sum
    cmp eax, 0xFFFF
    jne .ret
.verified:
    mov rdi, r12
    mov esi, r13d
    call tcp_parse
    test eax, eax
    jnz .ret
    mov byte [tcp_seg_key + 4], 6
    mov rax, [ip6_rx_src]
    mov [tcp_seg_key + 8], rax
    mov rax, [ip6_rx_src + 8]
    mov [tcp_seg_key + 16], rax
    call tcp_input
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; rdi = segment, esi = length -> eax 0 parsed into the tcp_seg_* / tcp_rx_*
; globals (ports in the key, address left to the caller), -1 malformed.
; Options: MSS, window scale and SACK-permitted (used on SYNs) and up to
; TCP_SACK_MAX SACK blocks.  O(option bytes).
tcp_parse:
    push rbx
    push r12
    push r13
    movzx eax, byte [rdi + 12]
    shr eax, 4
    shl eax, 2
    cmp eax, 20
    jb .bad
    cmp eax, esi
    ja .bad
    lea rdx, [rdi + rax]
    mov [tcp_payload], rdx
    mov ecx, esi
    sub ecx, eax
    mov [tcp_payload_len], ecx
    lea r13, [rdi + rax]            ; options end
    xor eax, eax
    mov [tcp_seg_key], rax
    mov [tcp_seg_key + 8], rax
    mov [tcp_seg_key + 16], rax
    movzx eax, word [rdi + 2]
    rol ax, 8
    mov [tcp_seg_key + TC_LOCAL_PORT], ax
    movzx eax, word [rdi]
    rol ax, 8
    mov [tcp_seg_key + TC_REMOTE_PORT], ax
    mov eax, [rdi + 4]
    bswap eax
    mov [tcp_rx_seq], eax
    mov eax, [rdi + 8]
    bswap eax
    mov [tcp_rx_ack], eax
    movzx eax, word [rdi + 14]
    rol ax, 8
    mov [tcp_seg_window], eax
    mov al, [rdi + 13]
    mov [tcp_seg_flags], al
    mov dword [tcp_opt_mss], TCP_MSS_MIN
    mov dword [tcp_opt_ws], -1
    mov dword [tcp_opt_sack], 0
    mov dword [tcp_sack_n], 0
    lea r12, [rdi + 20]
.opt:
    cmp r12, r13
    jae .ok
    movzx eax, byte [r12]
    test eax, eax
    jz .ok                          ; end of options
    cmp eax, 1
    jne .kind
    inc r12
    jmp .opt
.kind:
    lea rdx, [r12 + 1]
    cmp rdx, r13
    jae .ok
    movzx ebx, byte [r12 + 1]
    cmp ebx, 2
    jb .ok
    lea rdx, [r12 + rbx]
    cmp rdx, r13
    ja .ok
    cmp eax, 2
    jne .not_mss
    cmp ebx, 4
    jne .next
    movzx ecx, word [r12 + 2]
    rol cx, 8
    mov [tcp_opt_mss], ecx
    jmp .next
.not_mss:
    cmp eax, 3
    jne .not_ws
    cmp ebx, 3
    jne .next
    movzx ecx, byte [r12 + 2]
    cmp ecx, 14                     ; RFC 7323 section 2.3
    jbe .ws_ok
    mov ecx, 14
.ws_ok:
    mov [tcp_opt_ws], ecx
    jmp .next
.not_ws:
    cmp eax, 4
    jne .not_sackok
    mov dword [tcp_opt_sack], 1
    jmp .next
.not_sackok:
    cmp eax, 5
    jne .next
    lea ecx, [rbx - 2]
    shr ecx, 3                      ; blocks
    lea rsi, [r12 + 2]
.blk:
    test ecx, ecx
    jz .next
    mov edx, [tcp_sack_n]
    cmp edx, TCP_SACK_MAX
    jae .next
    mov eax, [rsi]
    bswap eax
    mov [tcp_sack_blk + rdx * 8], eax
    mov eax, [rsi + 4]
    bswap eax
    mov [tcp_sack_blk + rdx * 8 + 4], eax
    inc dword [tcp_sack_n]
    add rsi, 8
    dec ecx
    jmp .blk
.next:
    add r12, rbx
    jmp .opt
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, -1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; Run the parsed segment against its connection (RFC 9293 section 3.10.7).
tcp_input:
    push rbx
    push r12
    sub rsp, 8
    cmp byte [tcp_ready], 0
    je .out
    call time_now_ns
    mov [tcp_now], rax
    mov rdi, tcp_seg_key
    call tcp_lookup
    test rax, rax
    jnz .known
    mov al, [tcp_seg_flags]
    test al, TCP_RST
    jnz .out
    and al, TCP_SYN or TCP_ACK
    cmp al, TCP_SYN
    jne .unknown
    call tcp_passive_open
    jmp .out
.unknown:
    call tcp_reset_reply
    jmp .out
.known:
    mov r12, rax
    movzx ebx, word [r12 + TC_ID]
    mov edi, ebx
    call tcp_idx_lock
    mov [rsp], rax
    mov rdi, r12
    call tcp_note_app
    cmp byte [r12 + TC_STATE], NET_TCP_SYN_SENT
    jne .sync
    call tcp_input_syn_sent
    jmp .after
.sync:
    call tcp_input_sync
.after:
    test eax, eax
    jnz .unlock                     ; record freed
    mov rdi, r12
    call tcp_output
    test word [r12 + TC_FLAGS], TCF_ACK_NOW
    jz .sched
    mov rdi, r12
    call tcp_send_ack
.sched:
    mov rdi, r12
    call tcp_timer_schedule
.unlock:
    mov edi, ebx
    mov rsi, [rsp]
    call tcp_idx_unlock
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; -> eax listener index for tcp_seg_key's local port, -1 none.
tcp_listener_of_seg:
    movzx edx, word [tcp_seg_key + TC_LOCAL_PORT]
    test edx, edx
    jz .none
    xor eax, eax
.scan:
    cmp eax, TCP_LISTEN_MAX
    jae .none
    cmp [tcp_listen_ports + rax * 2], dx
    je .out
    inc eax
    jmp .scan
.none:
    mov eax, -1
.out:
    ret

; r12 = connection: send MSS from the segment's MSS option, clamped to
; [TCP_MSS_MIN, link MSS]; window scale and SACK-permitted negotiation from
; its options (RFC 7323 section 2.2, RFC 2018 section 2).
tcp_syn_options:
    mov eax, [tcp_opt_mss]
    cmp eax, TCP_MSS_MIN
    jae .mss_low
    mov eax, TCP_MSS_MIN
.mss_low:
    mov ecx, TCP_MSS_V4
    cmp byte [r12 + TC_IPVER], 6
    jne .mss_cap
    mov ecx, TCP_MSS_V6
.mss_cap:
    cmp eax, ecx
    jbe .mss_ok
    mov eax, ecx
.mss_ok:
    mov [r12 + TC_MSS], eax
    mov eax, [tcp_opt_ws]
    cmp eax, -1
    je .sack
    mov [r12 + TC_PEER_WS], al
    or word [r12 + TC_FLAGS], TCF_WS_OK
.sack:
    cmp dword [tcp_opt_sack], 0
    je .out
    or word [r12 + TC_FLAGS], TCF_SACK_OK
.out:
    ret

; SYN for a port without a connection: admit a SYN_RCVD record on a
; registered listener and answer SYN-ACK.  No listener, the cap or no memory
; answers RST; admission failures count in tcp_admit_fail (NTST_ADMIT_FAIL).
tcp_passive_open:
    push rbx
    push r12
    sub rsp, 8
    call tcp_listener_of_seg
    cmp eax, -1
    je .refuse
    mov ebx, eax
    mov rdi, tcp_seg_key
    call tcp_conn_admit
    test rax, rax
    jz .refuse
    mov r12, rax
    mov rdi, r12
    call tcp_rx_attach
    test eax, eax
    jnz .no_buffer
    mov byte [r12 + TC_STATE], NET_TCP_SYN_RCVD
    or word [r12 + TC_FLAGS], TCF_PASSIVE
    mov [r12 + TC_LISTEN], bl
    mov eax, [rx_src_mac]
    mov [r12 + TC_REMOTE_MAC], eax
    mov ax, [rx_src_mac + 4]
    mov [r12 + TC_REMOTE_MAC + 4], ax
    mov eax, [tcp_rx_seq]
    mov [r12 + TC_IRS], eax
    mov [r12 + TC_SND_WL1], eax
    inc eax
    mov [r12 + TC_RCV_NXT], eax
    mov [r12 + TC_RCV_ADV], eax
    call tcp_syn_options
    mov rdi, r12
    call tcp_isn_for
    mov [r12 + TC_ISS], eax
    mov [r12 + TC_SND_UNA], eax
    inc eax
    mov [r12 + TC_SND_NXT], eax
    mov [r12 + TC_SND_MAX], eax
    mov eax, [tcp_seg_window]       ; a SYN's window is never scaled
    mov [r12 + TC_PEER_WND], eax
    mov rdi, r12
    call tcp_cc_init
    mov qword [r12 + TC_RTO], TCP_RTO_INIT
    mov rax, [tcp_now]
    mov [r12 + TC_RTO_START], rax
    mov [r12 + TC_LAST_RX], rax
    mov rdi, r12
    call tcp_send_syn
    mov rdi, r12
    call tcp_timer_schedule
    jmp .out
.no_buffer:
    inc dword [tcp_admit_fail]
    mov rdi, r12
    call tcp_conn_free
.refuse:
    call tcp_reset_reply
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; r12 = SYN_SENT connection -> eax 1 when the record was freed.
; RFC 9293 section 3.10.7.3.
tcp_input_syn_sent:
    push rbx
    mov al, [tcp_seg_flags]
    test al, TCP_ACK
    jz .no_ack
    mov ecx, [tcp_rx_ack]
    cmp ecx, [r12 + TC_SND_NXT]
    je .ack_ok
    test al, TCP_RST
    jnz .keep
    call tcp_reset_reply
    jmp .keep
.no_ack:
    test al, TCP_RST
    jnz .keep                       ; RST without an acceptable ACK
    jmp .keep                       ; simultaneous open is not supported
.ack_ok:
    test al, TCP_RST
    jz .syn
    mov rdi, r12
    call tcp_conn_free
    mov eax, 1
    pop rbx
    ret
.syn:
    test al, TCP_SYN
    jz .keep
    mov eax, [tcp_rx_seq]
    mov [r12 + TC_IRS], eax
    mov [r12 + TC_SND_WL1], eax
    inc eax
    mov [r12 + TC_RCV_NXT], eax
    mov [r12 + TC_RCV_ADV], eax
    call tcp_syn_options
    mov eax, [tcp_rx_ack]
    mov [r12 + TC_SND_UNA], eax
    mov [r12 + TC_SND_WL2], eax
    mov eax, [tcp_seg_window]       ; a SYN's window is never scaled
    mov [r12 + TC_PEER_WND], eax
    mov rdi, r12
    call tcp_cc_init
    test word [r12 + TC_FLAGS], TCF_SYN_RETX
    jnz .no_sample
    mov rsi, [tcp_now]
    sub rsi, [r12 + TC_RTO_START]
    mov rdi, r12
    call tcp_rtt_sample
.no_sample:
    mov byte [r12 + TC_RETRIES], 0
    mov byte [r12 + TC_STATE], NET_TCP_ESTABLISHED
    mov rax, [tcp_now]
    mov [r12 + TC_LAST_RX], rax
    mov [r12 + TC_RTO_START], rax
    or word [r12 + TC_FLAGS], TCF_ACK_NOW
.keep:
    xor eax, eax
    pop rbx
    ret

; r12 = connection in a synchronized state (or SYN_RCVD) -> eax 1 when the
; record was freed.  RFC 9293 section 3.10.7.4 with the RFC 5961 RST and
; SYN rules.
tcp_input_sync:
    push rbx
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r15b, [tcp_seg_flags]
    mov r13d, [tcp_payload_len]     ; original payload length (FIN position)
    mov ebx, r13d
    test r15b, TCP_SYN
    jz .no_syn_len
    inc ebx
.no_syn_len:
    test r15b, TCP_FIN
    jz .no_fin_len
    inc ebx
.no_fin_len:
    mov rdi, r12
    call tcp_rcv_space
    mov r14d, eax                   ; RCV.WND
    mov ecx, [tcp_rx_seq]
    sub ecx, [r12 + TC_RCV_NXT]     ; off
    test r15b, TCP_RST
    jz .accept_test
    ; RFC 5961 section 3.2: reset only on an exact RCV.NXT match; inside the
    ; window answer a challenge ACK.
    test ecx, ecx
    jnz .rst_window
    mov rdi, r12
    call tcp_conn_free
    mov eax, 1
    jmp .out
.rst_window:
    js .keep
    mov eax, r14d
    test eax, eax
    jnz .rst_cmp
    inc eax
.rst_cmp:
    cmp ecx, eax
    jae .keep
    or word [r12 + TC_FLAGS], TCF_ACK_NOW
    jmp .keep
.accept_test:
    test ebx, ebx
    jnz .accept_len
    test r14d, r14d
    jnz .accept_wnd0
    test ecx, ecx
    jz .acceptable
    jmp .unacceptable
.accept_wnd0:
    test ecx, ecx
    js .unacceptable
    cmp ecx, r14d
    jb .acceptable
    jmp .unacceptable
.accept_len:
    test r14d, r14d
    jz .zero_window
    test ecx, ecx
    js .tail_test
    cmp ecx, r14d
    jb .acceptable
.tail_test:
    lea eax, [rcx + rbx - 1]        ; last byte offset
    test eax, eax
    js .unacceptable
    cmp eax, r14d
    jb .acceptable
    jmp .unacceptable
.zero_window:
    ; Closed window: keep processing the ACK of a segment at RCV.NXT but
    ; drop its payload and FIN.
    test ecx, ecx
    jnz .unacceptable
    mov dword [tcp_payload_len], 0
    xor r13d, r13d
    and r15b, not (TCP_FIN or TCP_SYN)
    or word [r12 + TC_FLAGS], TCF_ACK_NOW
    jmp .acceptable
.unacceptable:
    cmp byte [r12 + TC_STATE], NET_TCP_SYN_RCVD
    jne .challenge
    mov al, r15b
    and al, TCP_SYN or TCP_ACK
    cmp al, TCP_SYN
    jne .challenge
    mov eax, [tcp_rx_seq]
    cmp eax, [r12 + TC_IRS]
    jne .challenge
    mov rdi, r12                    ; the peer retransmitted its SYN
    call tcp_send_syn
    jmp .keep
.challenge:
    or word [r12 + TC_FLAGS], TCF_ACK_NOW
    cmp byte [r12 + TC_STATE], NET_TCP_TIME_WAIT
    jne .keep
    test r15b, TCP_FIN
    jz .keep
    mov rax, [tcp_now]              ; retransmitted FIN restarts 2 MSL
    mov [r12 + TC_TW_START], rax
    jmp .keep
.acceptable:
    mov rax, [tcp_now]
    mov [r12 + TC_LAST_RX], rax
    test r15b, TCP_SYN
    jz .syn_ok
    or word [r12 + TC_FLAGS], TCF_ACK_NOW ; RFC 5961 section 4.2 challenge
    jmp .keep
.syn_ok:
    test r15b, TCP_ACK
    jz .keep
    cmp byte [r12 + TC_STATE], NET_TCP_SYN_RCVD
    jne .ack
    mov eax, [tcp_rx_ack]
    cmp eax, [r12 + TC_SND_NXT]
    je .handshake
    call tcp_reset_reply
    jmp .keep
.handshake:
    mov [r12 + TC_SND_UNA], eax
    mov [r12 + TC_SND_WL2], eax
    mov eax, [tcp_rx_seq]
    mov [r12 + TC_SND_WL1], eax
    mov rdi, r12
    call tcp_peer_window
    mov [r12 + TC_PEER_WND], eax
    test word [r12 + TC_FLAGS], TCF_SYN_RETX
    jnz .hs_no_sample
    mov rsi, [tcp_now]
    sub rsi, [r12 + TC_RTO_START]
    mov rdi, r12
    call tcp_rtt_sample
.hs_no_sample:
    mov byte [r12 + TC_RETRIES], 0
    mov rax, [tcp_now]
    mov [r12 + TC_RTO_START], rax
    mov byte [r12 + TC_STATE], NET_TCP_ESTABLISHED
    movzx eax, byte [r12 + TC_LISTEN]
    shl eax, 4
    lea rsi, [tcp_listen_q + rax]
    mov rdi, r12
    call tcp_q_append
    jmp .data
.ack:
    call tcp_process_ack
    cmp eax, 1
    je .out                         ; freed (LAST_ACK done)
    test eax, eax
    jnz .keep                       ; ACK of unsent data: dropped
.data:
    cmp dword [tcp_payload_len], 0
    je .fin
    test word [r12 + TC_FLAGS], TCF_FIN_RCVD
    jnz .after_fin
    mov al, [r12 + TC_STATE]
    cmp al, NET_TCP_ESTABLISHED
    je .take
    cmp al, NET_TCP_FIN_WAIT
    jne .after_fin
.take:
    call tcp_rx_data
    jmp .fin
.after_fin:
    or word [r12 + TC_FLAGS], TCF_ACK_NOW ; data past the peer's FIN
.fin:
    test r15b, TCP_FIN
    jz .fin_check
    test word [r12 + TC_FLAGS], TCF_FIN_SEEN or TCF_FIN_RCVD
    jnz .fin_check
    mov eax, [tcp_rx_seq]
    add eax, r13d
    mov [r12 + TC_PEER_FIN], eax
    or word [r12 + TC_FLAGS], TCF_FIN_SEEN
    or word [r12 + TC_FLAGS], TCF_ACK_NOW
.fin_check:
    call tcp_fin_check
.keep:
    xor eax, eax
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop rbx
    ret

; rdi = connection -> eax the current segment's window in bytes, scaled
; when both ends negotiated window scaling.
tcp_peer_window:
    mov eax, [tcp_seg_window]
    test word [rdi + TC_FLAGS], TCF_WS_OK
    jz .out
    mov cl, [rdi + TC_PEER_WS]
    shl eax, cl
.out:
    ret

; r12 = connection: the peer's FIN is consumed once RCV.NXT reaches it.
; ESTABLISHED becomes CLOSE_WAIT (our FIN waits for the application's
; close); FIN_WAIT becomes TIME_WAIT once our own FIN is acknowledged.
tcp_fin_check:
    mov ax, [r12 + TC_FLAGS]
    test ax, TCF_FIN_SEEN
    jz .out
    test ax, TCF_FIN_RCVD
    jnz .out
    mov eax, [r12 + TC_RCV_NXT]
    cmp eax, [r12 + TC_PEER_FIN]
    jne .out
    inc dword [r12 + TC_RCV_NXT]
    or word [r12 + TC_FLAGS], TCF_FIN_RCVD or TCF_ACK_NOW
    mov al, [r12 + TC_STATE]
    cmp al, NET_TCP_ESTABLISHED
    jne .fin_wait
    mov byte [r12 + TC_STATE], NET_TCP_CLOSE_WAIT
    ret
.fin_wait:
    cmp al, NET_TCP_FIN_WAIT
    jne .out
    call tcp_fin_acked
    test eax, eax
    jz .out
    jmp tcp_enter_time_wait
.out:
    ret

; r12 = connection -> eax 1 when our FIN is queued and acknowledged.
tcp_fin_acked:
    xor eax, eax
    test word [r12 + TC_FLAGS], TCF_FIN_QUEUED
    jz .out
    mov ecx, [r12 + TC_FIN_SEQ]
    inc ecx
    cmp ecx, [r12 + TC_SND_UNA]
    jne .out
    inc eax
.out:
    ret

; r12 = connection: TIME_WAIT for 2 MSL from now.  Every sent byte is
; acknowledged, so the send block goes now; the receive block goes too unless
; the application still has bytes to read.
tcp_enter_time_wait:
    sub rsp, 8
    mov byte [r12 + TC_STATE], NET_TCP_TIME_WAIT
    mov rax, [tcp_now]
    mov [r12 + TC_TW_START], rax
    mov rdi, [r12 + TC_TX]
    mov qword [r12 + TC_TX], 0
    mov dword [r12 + TC_TX_LEN], 0
    mov dword [r12 + TC_SEG_CNT], 0
    call tlsf_free
    cmp dword [r12 + TC_APP_LEN], 0
    jne .out
    mov rdi, [r12 + TC_RX]
    mov qword [r12 + TC_RX], 0
    call tlsf_free
.out:
    add rsp, 8
    ret

; r12 = connection, the segment's ACK bit set -> eax 0 continue, 1 record
; freed (LAST_ACK completed), 2 drop the segment (ACK of unsent data).
; Window update (SND.WL1/WL2), SACK scoreboard, cumulative ACK, duplicate
; ACKs, RACK and the FIN-acknowledged transitions.
tcp_process_ack:
    push rbx
    push r13
    push r14
    push r15
    sub rsp, 8
    mov ebx, [tcp_rx_ack]
    mov eax, ebx
    sub eax, [r12 + TC_SND_MAX]
    jle .in_range
    or word [r12 + TC_FLAGS], TCF_ACK_NOW
    mov eax, 2
    jmp .out
.in_range:
    mov byte [r12 + TC_RETRIES], 0  ; the peer is alive
    xor r15d, r15d                  ; window changed
    xor r14d, r14d                  ; scoreboard changed
    mov eax, ebx
    sub eax, [r12 + TC_SND_UNA]
    js .sack                        ; old ACK: no window update
    mov eax, [tcp_rx_seq]
    sub eax, [r12 + TC_SND_WL1]
    jg .wnd_update
    jl .sack
    mov eax, ebx
    sub eax, [r12 + TC_SND_WL2]
    js .sack
.wnd_update:
    mov rdi, r12
    call tcp_peer_window
    cmp eax, [r12 + TC_PEER_WND]
    setne r15b
    mov [r12 + TC_PEER_WND], eax
    mov eax, [tcp_rx_seq]
    mov [r12 + TC_SND_WL1], eax
    mov [r12 + TC_SND_WL2], ebx
.sack:
    cmp dword [tcp_sack_n], 0
    je .cumulative
    test word [r12 + TC_FLAGS], TCF_SACK_OK
    jz .cumulative
    cmp dword [r12 + TC_SEG_CNT], 0
    je .cumulative
    call tcp_sack_mark
    or r14d, eax
.cumulative:
    mov eax, ebx
    sub eax, [r12 + TC_SND_UNA]
    jle .not_new
    mov esi, ebx
    call tcp_ack_advance
    mov r14d, 1
    mov byte [r12 + TC_DUPACK], 0
    test word [r12 + TC_FLAGS], TCF_RECOVERY
    jz .fin_acked
    mov eax, ebx
    sub eax, [r12 + TC_RECOVERY]
    js .fin_acked
    and word [r12 + TC_FLAGS], not TCF_RECOVERY
.fin_acked:
    call tcp_fin_acked
    test eax, eax
    jz .rack
    mov al, [r12 + TC_STATE]
    cmp al, NET_TCP_LAST_ACK
    jne .fin_wait
    mov rdi, r12
    call tcp_conn_free
    mov eax, 1
    jmp .out
.fin_wait:
    cmp al, NET_TCP_FIN_WAIT
    jne .rack
    test word [r12 + TC_FLAGS], TCF_FIN_RCVD
    jz .rack                        ; FIN-WAIT-2
    call tcp_enter_time_wait
    jmp .rack
.not_new:
    ; RFC 5681 section 2 duplicate ACK: SND.UNA, no data, no SYN/FIN, the
    ; window unchanged and data outstanding.  The third marks the first
    ; outstanding segment lost (section 3.2 fast retransmit).
    jne .rack
    cmp dword [tcp_payload_len], 0
    jne .rack
    test byte [tcp_seg_flags], TCP_SYN or TCP_FIN
    jnz .rack
    test r15d, r15d
    jnz .rack
    cmp dword [r12 + TC_SEG_CNT], 0
    je .rack
    inc byte [r12 + TC_DUPACK]
    cmp byte [r12 + TC_DUPACK], 3
    jne .rack
    mov rdi, r12
    xor esi, esi
    call tcp_desc
    test byte [rax + SD_FLAGS], SDF_SACKED
    jnz .rack
    or byte [rax + SD_FLAGS], SDF_LOST
    mov rdi, r12
    call tcp_on_loss
.rack:
    test r14d, r14d
    jz .done
    cmp dword [r12 + TC_SEG_CNT], 0
    je .done
    mov rdi, r12
    call tcp_rack_detect
    test eax, eax
    jz .done
    mov rdi, r12
    call tcp_on_loss
.done:
    xor eax, eax
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop rbx
    ret

; r12 = connection, esi = new cumulative ACK (SND.UNA < ack <= SND.MAX):
; release acknowledged ring bytes and descriptors, take the RTT sample from
; the newest fully acknowledged first transmission (Karn), update RACK and
; grow cwnd.
tcp_ack_advance:
    push rbx
    push r13
    push r14
    push r15
    push rbp
    mov r13d, esi
    mov r15, [tcp_now]
    xor ebp, ebp                    ; sample source timestamp
    ; data bytes acknowledged: ack clipped to the end of queued data
    mov eax, [r12 + TC_TX_LEN]
    mov ecx, r13d
    sub ecx, [r12 + TC_SND_UNA]
    cmp ecx, eax
    jbe .data_ok
    mov ecx, eax
.data_ok:
    mov r14d, ecx
    sub [r12 + TC_TX_LEN], ecx
    add ecx, [r12 + TC_TX_HEAD]
    and ecx, NET_TCP_SND_BUF - 1
    mov [r12 + TC_TX_HEAD], ecx
.desc:
    cmp dword [r12 + TC_SEG_CNT], 0
    je .descs_done
    mov rdi, r12
    xor esi, esi
    call tcp_desc
    mov rbx, rax
    mov ecx, [rbx + SD_SEQ]
    add ecx, [rbx + SD_LEN]
    mov edx, ecx
    sub edx, r13d
    jg .partial
    test byte [rbx + SD_FLAGS], SDF_SACKED
    jnz .pop
    mov rdi, r12
    mov rsi, rbx
    mov rdx, r15
    call tcp_rack_update
    test byte [rbx + SD_FLAGS], SDF_RETX
    jnz .pop
    mov rax, [rbx + SD_TS]
    cmp rax, rbp
    jbe .pop
    mov rbp, rax
.pop:
    mov eax, [r12 + TC_SEG_HEAD]
    inc eax
    and eax, TCP_SEG_SLOTS - 1
    mov [r12 + TC_SEG_HEAD], eax
    dec dword [r12 + TC_SEG_CNT]
    jmp .desc
.partial:
    mov eax, r13d
    sub eax, [rbx + SD_SEQ]
    jle .descs_done
    sub [rbx + SD_LEN], eax
    mov [rbx + SD_SEQ], r13d
.descs_done:
    test rbp, rbp
    jz .no_sample
    mov rsi, r15
    sub rsi, rbp
    mov rdi, r12
    call tcp_rtt_sample
.no_sample:
    mov [r12 + TC_SND_UNA], r13d
    mov eax, [r12 + TC_SND_NXT]
    sub eax, r13d
    jns .nxt_ok
    mov [r12 + TC_SND_NXT], r13d    ; ACK beyond a go-back-N rewind
.nxt_ok:
    mov [r12 + TC_RTO_START], r15   ; RFC 6298 section 5.3
    test r14d, r14d
    jz .out
    mov rdi, r12
    mov esi, r14d
    call tcp_cc_ack
.out:
    pop rbp
    pop r15
    pop r14
    pop r13
    pop rbx
    ret

; r12 = connection with descriptors: mark the ones wholly inside a received
; SACK block (between SND.UNA and SND.MAX) -> eax 1 when any became SACKed.
; O(blocks * TCP_SEG_SLOTS).
tcp_sack_mark:
    push rbx
    push r13
    push r14
    push r15
    push rbp
    xor ebp, ebp
    mov r15, [tcp_now]
    xor r13d, r13d                  ; block index
.block:
    cmp r13d, [tcp_sack_n]
    jae .done
    mov r14d, [tcp_sack_blk + r13 * 8]       ; start
    mov eax, [tcp_sack_blk + r13 * 8 + 4]    ; end
    mov ecx, eax
    sub ecx, r14d
    jle .next_block
    mov ecx, r14d
    sub ecx, [r12 + TC_SND_UNA]
    js .next_block
    mov ecx, eax
    sub ecx, [r12 + TC_SND_MAX]
    jg .next_block
    mov [tcp_sack_end], eax
    xor ebx, ebx
.desc:
    cmp ebx, [r12 + TC_SEG_CNT]
    jae .next_block
    mov rdi, r12
    mov esi, ebx
    call tcp_desc
    test byte [rax + SD_FLAGS], SDF_SACKED
    jnz .next_desc
    mov ecx, [rax + SD_SEQ]
    sub ecx, r14d
    js .next_desc
    mov ecx, [rax + SD_SEQ]
    add ecx, [rax + SD_LEN]
    sub ecx, [tcp_sack_end]
    jg .next_desc
    mov cl, [rax + SD_FLAGS]
    and cl, not SDF_LOST
    or cl, SDF_SACKED
    mov [rax + SD_FLAGS], cl
    mov ebp, 1
    mov rdi, r12
    mov rsi, rax
    mov rdx, r15
    call tcp_rack_update
.next_desc:
    inc ebx
    jmp .desc
.next_block:
    inc r13d
    jmp .block
.done:
    mov eax, ebp
    pop rbp
    pop r15
    pop r14
    pop r13
    pop rbx
    ret

; r12 = ESTABLISHED or FIN_WAIT connection, segment payload acceptable.
; Trims the payload to [RCV.NXT, RCV.NXT + RCV.WND), writes it at its ring
; position, then either advances RCV.NXT (merging the gap tree's lowest
; ranges) or records the out-of-order range.  O(len + log g) amortised.
tcp_rx_data:
    push rbx
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rsi, [tcp_payload]
    mov ebx, [tcp_payload_len]
    mov r13d, [tcp_rx_seq]
    sub r13d, [r12 + TC_RCV_NXT]    ; offset from RCV.NXT
    jns .left_ok
    neg r13d                        ; bytes already received
    cmp r13d, ebx
    jae .dup
    add rsi, r13
    sub ebx, r13d
    xor r13d, r13d
.left_ok:
    mov rdi, r12
    call tcp_rcv_space
    cmp r13d, eax
    jae .dup
    sub eax, r13d
    cmp ebx, eax
    jbe .len_ok
    mov ebx, eax
.len_ok:
    ; ring position = RX_HEAD + APP_LEN + off (mod RCV_BUF)
    mov ecx, [r12 + TC_RX_HEAD]
    add ecx, [r12 + TC_APP_LEN]
    add ecx, r13d
    and ecx, NET_TCP_RCV_BUF - 1
    mov rdi, [r12 + TC_RX]
    lea rdi, [rdi + TCP_RX_RING + rcx]
    mov edx, NET_TCP_RCV_BUF
    sub edx, ecx
    cmp edx, ebx
    jbe .first
    mov edx, ebx
.first:
    mov ecx, edx
    rep movsb
    mov ecx, ebx
    sub ecx, edx
    mov rdi, [r12 + TC_RX]
    add rdi, TCP_RX_RING
    rep movsb
    test r13d, r13d
    jnz .out_of_order
    mov r14d, [r12 + TC_RCV_NXT]    ; old RCV.NXT
    add [r12 + TC_RCV_NXT], ebx
    cmp dword [r12 + TC_GAPS + SG_COUNT], 0
    je .in_order
.merge:
    lea rdi, [r12 + TC_GAPS]
    call seq_gaps_first
    test rax, rax
    jz .merged
    mov ecx, [rax + SGN_START]
    sub ecx, [r12 + TC_RCV_NXT]
    jg .merged
    mov ecx, [rax + SGN_END]
    mov edx, ecx
    sub edx, [r12 + TC_RCV_NXT]
    jle .drop_low
    mov [r12 + TC_RCV_NXT], ecx
.drop_low:
    lea rdi, [r12 + TC_GAPS]
    mov esi, [r12 + TC_RCV_NXT]
    call seq_gaps_remove_below
    jmp .merge
.merged:
    lea rdi, [r12 + TC_GAPS]
    mov esi, [r12 + TC_RCV_NXT]
    call seq_gaps_remove_below
    or word [r12 + TC_FLAGS], TCF_ACK_NOW ; a hole was filled
    jmp .deliver
.in_order:
    cmp ebx, [r12 + TC_MSS]
    jb .delay
    inc byte [r12 + TC_ACK_SEGS]
    cmp byte [r12 + TC_ACK_SEGS], 2
    jb .delay
    or word [r12 + TC_FLAGS], TCF_ACK_NOW
    jmp .deliver
.delay:
    mov rdi, r12
    call tcp_dack_arm
.deliver:
    mov eax, [r12 + TC_RCV_NXT]
    sub eax, r14d
    add [r12 + TC_APP_LEN], eax
    jmp .out
.out_of_order:
    mov edx, [r12 + TC_RCV_NXT]
    lea edx, [rdx + r13]
    lea ecx, [rdx + rbx]
    lea rdi, [r12 + TC_GAPS]
    mov esi, [r12 + TC_RCV_NXT]
    call seq_gaps_insert            ; SG_ENOMEM: the peer retransmits
    or word [r12 + TC_FLAGS], TCF_ACK_NOW
    jmp .out
.dup:
    or word [r12 + TC_FLAGS], TCF_ACK_NOW
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop rbx
    ret

; ------------------------------------------------------------------- API --
; edi = local port (1..65535) -> eax 0 listening, -1 bad port or no free
; listener entry.  Registering a port twice is idempotent.  O(TCP_LISTEN_MAX).
net_tcp_listen:
    test edi, edi
    jz .fail
    cmp edi, 0xFFFF
    ja .fail
    xor ecx, ecx
    mov edx, -1
.scan:
    cmp ecx, TCP_LISTEN_MAX
    jae .place
    movzx eax, word [tcp_listen_ports + rcx * 2]
    cmp eax, edi
    je .ok
    test eax, eax
    jnz .next
    cmp edx, -1
    jne .next
    mov edx, ecx
.next:
    inc ecx
    jmp .scan
.place:
    cmp edx, -1
    je .fail
    mov [tcp_listen_ports + rdx * 2], di
    shl edx, 4
    mov qword [tcp_listen_q + rdx], 0
    mov qword [tcp_listen_q + rdx + 8], 0
.ok:
    xor eax, eax
    ret
.fail:
    mov eax, -1
    ret

; edi = listening port -> eax id of the oldest passive connection on that
; port whose handshake completed and that was not accepted before, now
; accepted; -1 when there is none.  The connection may already be in
; CLOSE_WAIT when the peer's data and FIN arrived with the handshake.  O(1)
; after the O(TCP_LISTEN_MAX) port match.
net_tcp_accept:
    test edi, edi
    jz .none
    xor eax, eax
.scan:
    cmp eax, TCP_LISTEN_MAX
    jae .none
    cmp [tcp_listen_ports + rax * 2], di
    je .found
    inc eax
    jmp .scan
.found:
    shl eax, 4
    mov rdi, [tcp_listen_q + rax]
    test rdi, rdi
    jz .none
    push rdi
    call tcp_q_unlink
    pop rdi
    or word [rdi + TC_FLAGS], TCF_ACCEPTED
    mov eax, [rdi + TC_ID]
    ret
.none:
    mov eax, -1
    ret

; edi = remote IPv4 (host order), esi = port, edx = NET_TCP_OPEN_* -> eax
; id, NET_TCP_EFAIL or NET_TCP_ENOMEM.  Admits a SYN_SENT record and sends
; the SYN, or requests the neighbour and sends it from tcp_arp_ready.  Net
; owner task only.
net_tcp_connect:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 40
    mov ebx, edi
    mov r13d, esi
    mov r14d, edx
    cmp byte [tcp_ready], 0
    je .efail
    cmp dword [tcp_live_count], NET_TCP_MAX_CONNS
    jae .cap
    xor eax, eax
    mov [rsp], rax
    mov [rsp + 8], rax
    mov [rsp + 16], rax
    mov [rsp + TC_REMOTE_PORT], r13w
    mov byte [rsp + TC_IPVER], 4
    mov [rsp + TC_REMOTE_IP], ebx
    mov rdi, rsp
    call tcp_ephemeral_port
    test eax, eax
    jz .efail
    mov rdi, rsp
    call tcp_conn_admit
    test rax, rax
    jz .enomem
    mov r12, rax
    mov rdi, r12
    call tcp_rx_attach
    test eax, eax
    jnz .no_buffer
    mov byte [r12 + TC_STATE], NET_TCP_SYN_SENT
    cmp r14d, NET_TCP_OPEN_APP
    jne .owner_set
    or word [r12 + TC_FLAGS], TCF_APP
.owner_set:
    mov dword [r12 + TC_MSS], TCP_MSS_V4
    mov dword [r12 + TC_PEER_WND], TCP_MSS_V4
    mov rdi, r12
    call tcp_isn_for
    mov [r12 + TC_ISS], eax
    mov [r12 + TC_SND_UNA], eax
    inc eax
    mov [r12 + TC_SND_NXT], eax
    mov [r12 + TC_SND_MAX], eax
    mov rdi, r12
    call tcp_cc_init
    mov qword [r12 + TC_RTO], TCP_RTO_INIT
    call time_now_ns
    mov [r12 + TC_RTO_START], rax
    mov [r12 + TC_LAST_RX], rax
    mov edi, ebx
    call arp_lookup
    test rax, rax
    jz .wait_arp
    mov ecx, [rax]
    mov [r12 + TC_REMOTE_MAC], ecx
    mov cx, [rax + 4]
    mov [r12 + TC_REMOTE_MAC + 4], cx
    mov rdi, r12
    call tcp_send_syn
    jmp .scheduled
.wait_arp:
    mov rdi, r12
    mov rsi, tcp_arp_q
    call tcp_q_append
    mov edi, ebx
    call arp_request
.scheduled:
    mov rdi, r12
    call tcp_timer_schedule
    mov eax, [r12 + TC_ID]
    jmp .out
.no_buffer:
    inc dword [tcp_admit_fail]
    mov rdi, r12
    call tcp_conn_free
    jmp .enomem
.cap:
    inc dword [tcp_admit_fail]
.enomem:
    mov eax, NET_TCP_ENOMEM
    jmp .out
.efail:
    mov eax, NET_TCP_EFAIL
.out:
    add rsp, 40
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = peer IPv4, rsi = peer MAC: send the SYN of every active open that
; waited for this neighbour.  O(connections waiting for ARP).
tcp_arp_ready:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r13d, edi
    mov r14, rsi
    mov rbx, [tcp_arp_q]
.loop:
    test rbx, rbx
    jz .done
    mov r12, rbx
    mov rbx, [rbx + TC_Q_NEXT]
    cmp [r12 + TC_REMOTE_IP], r13d
    jne .loop
    movzx edi, word [r12 + TC_ID]
    call tcp_idx_lock
    mov [rsp], rax
    mov eax, [r14]
    mov [r12 + TC_REMOTE_MAC], eax
    mov ax, [r14 + 4]
    mov [r12 + TC_REMOTE_MAC + 4], ax
    mov rdi, r12
    call tcp_q_unlink
    call time_now_ns
    mov [r12 + TC_RTO_START], rax
    mov rdi, r12
    call tcp_send_syn
    mov rdi, r12
    call tcp_timer_schedule
    movzx edi, word [r12 + TC_ID]
    mov rsi, [rsp]
    call tcp_idx_unlock
    jmp .loop
.done:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = id -> eax state, NET_TCP_FREE for a stale or malformed id.  Takes
; the connection lock itself (any task).
net_tcp_state:
    push rbx
    push r12
    push r13
    movzx ebx, di
    mov r13d, edi
    mov edi, ebx
    call tcp_idx_lock
    mov r12, rax
    mov edi, r13d
    call tcp_rec_from_id
    test rax, rax
    jz .stale
    movzx r13d, byte [rax + TC_STATE]
    jmp .unlock
.stale:
    mov r13d, NET_TCP_FREE
.unlock:
    mov edi, ebx
    mov rsi, r12
    call tcp_idx_unlock
    mov eax, r13d
    pop r13
    pop r12
    pop rbx
    ret

; edi = id -> rax record that may queue data (ESTABLISHED or CLOSE_WAIT,
; not closed by the application), else 0.  Clobbers rcx.
tcp_sendable:
    call tcp_rec_from_id
    test rax, rax
    jz .out
    test word [rax + TC_FLAGS], TCF_FIN_QUEUED
    jnz .no
    cmp byte [rax + TC_STATE], NET_TCP_ESTABLISHED
    je .out
    cmp byte [rax + TC_STATE], NET_TCP_CLOSE_WAIT
    je .out
.no:
    xor eax, eax
.out:
    ret

; edi = id, its lock held -> eax free send-ring bytes, -1 when the
; connection cannot send.
net_tcp_send_space:
    call tcp_sendable
    test rax, rax
    jz .bad
    mov ecx, [rax + TC_TX_LEN]
    mov eax, NET_TCP_SND_BUF
    sub eax, ecx
    ret
.bad:
    mov eax, -1
    ret

; edi = id, its lock held -> rax pointer to the contiguous free send-ring
; space at the tail of the queued data, edx its length (up to the ring
; wrap).  rax 0 with edx 0 when the ring is full or its block cannot be
; allocated yet (retry after the next kick or acknowledgment); rax 0 with
; edx -1 when the connection cannot send.  The span is borrowed until
; net_tcp_commit or the lock's release.  O(1).
net_tcp_reserve:
    push rbx
    call tcp_sendable
    test rax, rax
    jz .bad
    mov rbx, rax
    cmp qword [rbx + TC_TX], 0
    jne .have_tx
    mov edi, TCP_TX_BLOCK
    call tlsf_alloc
    test rax, rax
    jz .none                        ; no memory now; the caller retries
    mov [rbx + TC_TX], rax
.have_tx:
    mov edx, NET_TCP_SND_BUF
    sub edx, [rbx + TC_TX_LEN]
    jz .none
    mov ecx, [rbx + TC_TX_HEAD]
    add ecx, [rbx + TC_TX_LEN]
    and ecx, NET_TCP_SND_BUF - 1
    mov eax, NET_TCP_SND_BUF
    sub eax, ecx
    cmp edx, eax
    jbe .len
    mov edx, eax
.len:
    mov rax, [rbx + TC_TX]
    lea rax, [rax + TCP_TX_RING + rcx]
    pop rbx
    ret
.none:
    xor eax, eax
    xor edx, edx
    pop rbx
    ret
.bad:
    xor eax, eax
    mov edx, -1
    pop rbx
    ret

; edi = id, its lock held, esi = n -> eax 0 after queueing the first n bytes
; of the span last returned by net_tcp_reserve (retained until
; acknowledged) and kicking the net owner task, which runs the transmit
; path; -1 when the connection cannot send or n exceeds the free space.
; n = 0 is a no-op.
net_tcp_commit:
    push rbx
    push r12
    sub rsp, 8
    mov r12d, esi
    call tcp_sendable
    test rax, rax
    jz .bad
    mov rbx, rax
    test r12d, r12d
    jz .ok
    cmp qword [rbx + TC_TX], 0
    je .bad
    mov eax, NET_TCP_SND_BUF
    sub eax, [rbx + TC_TX_LEN]
    cmp r12d, eax
    ja .bad
    add [rbx + TC_TX_LEN], r12d
    mov rdi, rbx
    call tcp_kick
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, -1
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; edi = id, rsi = data, edx = length -> eax bytes accepted (copied into the
; send ring through net_tcp_reserve/net_tcp_commit under one hold of the
; connection lock, retained until acknowledged), -1 when the connection
; cannot send.  Any task, lock not held.  For callers that own a
; contiguous source buffer.  O(bytes).
net_tcp_send:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r15d, edi
    mov r13, rsi
    mov r14d, edx
    movzx edi, di
    call tcp_idx_lock
    mov [rsp], rax
    xor ebx, ebx                    ; bytes accepted
.span:
    cmp ebx, r14d
    jae .done
    mov edi, r15d
    call net_tcp_reserve
    test rax, rax
    jnz .copy
    test ebx, ebx
    jnz .done
    cmp edx, -1
    jne .done
    mov ebx, -1                     ; cannot send at all
    jmp .done
.copy:
    mov ecx, r14d
    sub ecx, ebx
    cmp ecx, edx
    jbe .n
    mov ecx, edx
.n:
    mov ebp, ecx
    mov rdi, rax
    lea rsi, [r13 + rbx]
    rep movsb
    mov edi, r15d
    mov esi, ebp
    call net_tcp_commit
    add ebx, ebp
    jmp .span
.done:
    movzx edi, r15w
    mov rsi, [rsp]
    call tcp_idx_unlock
    mov eax, ebx
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; edi = id, its lock held -> rax pointer to the oldest in-order received
; bytes, edx their contiguous length (up to the ring wrap), ecx all
; readable bytes (> edx when the data wraps); rax 0, edx 0, ecx 0 when none
; or the id is stale.  The span is borrowed until net_tcp_consume or the
; lock's release.  O(1).  Clobbers rsi.
net_tcp_peek:
    call tcp_rec_from_id
    test rax, rax
    jz .none
    cmp qword [rax + TC_RX], 0
    je .none
    mov edx, [rax + TC_APP_LEN]
    test edx, edx
    jz .none
    mov ecx, [rax + TC_RX_HEAD]
    mov esi, NET_TCP_RCV_BUF
    sub esi, ecx
    mov rax, [rax + TC_RX]
    lea rax, [rax + TCP_RX_RING + rcx]
    mov ecx, edx
    cmp edx, esi
    jbe .out
    mov edx, esi
.out:
    ret
.none:
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
    ret

; edi = id, its lock held, esi = n -> eax 0 after releasing the n oldest
; received bytes, -1 when the id is stale or fewer than n bytes are
; readable.  Releasing bytes kicks the net owner task, which advertises the
; reopened window once it reaches the receiver SWS threshold
; (tcp_kick_run).
net_tcp_consume:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, esi
    call tcp_rec_from_id
    test rax, rax
    jz .bad
    mov r12, rax
    test ebx, ebx
    jz .ok
    cmp qword [r12 + TC_RX], 0
    je .bad
    cmp ebx, [r12 + TC_APP_LEN]
    ja .bad
    mov eax, [r12 + TC_RX_HEAD]
    add eax, ebx
    and eax, NET_TCP_RCV_BUF - 1
    mov [r12 + TC_RX_HEAD], eax
    sub [r12 + TC_APP_LEN], ebx
    test word [r12 + TC_FLAGS], TCF_FIN_RCVD
    jnz .ok
    mov rdi, r12
    call tcp_kick
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, -1
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; edi = id, rsi = destination, edx = capacity -> eax bytes copied (0 when
; none or the id is stale) through net_tcp_peek/net_tcp_consume under one
; hold of the connection lock.  Any task, lock not held.  For callers that
; own the destination buffer (TLS record receive, DNS).  O(bytes).
net_tcp_read:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r15d, edi
    mov r13, rsi
    mov r14d, edx
    movzx edi, di
    call tcp_idx_lock
    mov [rsp], rax
    xor ebx, ebx
.span:
    cmp ebx, r14d
    jae .done
    mov edi, r15d
    call net_tcp_peek
    test rax, rax
    jz .done
    mov ecx, r14d
    sub ecx, ebx
    cmp ecx, edx
    jbe .n
    mov ecx, edx
.n:
    mov ebp, ecx
    mov rsi, rax
    lea rdi, [r13 + rbx]
    rep movsb
    mov edi, r15d
    mov esi, ebp
    call net_tcp_consume
    add ebx, ebp
    jmp .span
.done:
    movzx edi, r15w
    mov rsi, [rsp]
    call tcp_idx_unlock
    mov eax, ebx
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = connection: RST where the peer can still receive one, then free.
tcp_abort:
    push rbx
    mov rbx, rdi
    cmp byte [rbx + TC_STATE], NET_TCP_TIME_WAIT
    je .free
    cmp byte [rbx + TC_STATE], NET_TCP_SYN_SENT
    jne .rst
    test word [rbx + TC_FLAGS], TCF_QUEUED
    jnz .free                       ; SYN never sent: no neighbour yet
.rst:
    mov rdi, rbx
    call tcp_send_rst
.free:
    mov rdi, rbx
    call tcp_conn_free
    pop rbx
    ret

; edi = id, esi = NET_TCP_CLOSE_* -> eax NET_TCP_CLOSED / NET_TCP_CLOSING
; / NET_TCP_E_ID (contract in tcp.inc).  Net owner task; takes the
; connection lock.  Graceful close of ESTABLISHED or
; CLOSE_WAIT queues our FIN at the end of the queued data; tcp_output sends
; it after the last byte.  An id below NET_TCP_MAX_CONNS has generation 0
; and a negative one has the sign bit set: neither can name a connection.
net_tcp_close:
    test edi, edi
    js .bad_id
    cmp edi, NET_TCP_MAX_CONNS
    jae .valid_id
.bad_id:
    mov eax, NET_TCP_E_ID
    ret
.valid_id:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12d, esi
    mov r13d, edi
    movzx edi, di
    call tcp_idx_lock
    mov r14, rax
    mov edi, r13d
    call tcp_rec_from_id
    test rax, rax
    jz .closed
    mov rbx, rax
    test r12d, NET_TCP_CLOSE_ABORT
    jnz .abort
    mov al, [rbx + TC_STATE]
    cmp al, NET_TCP_ESTABLISHED
    je .fin_wait
    cmp al, NET_TCP_CLOSE_WAIT
    je .last_ack
    cmp al, NET_TCP_FIN_WAIT
    je .closing
    cmp al, NET_TCP_LAST_ACK
    je .closing
    cmp al, NET_TCP_TIME_WAIT
    je .closed
.abort:
    mov rdi, rbx
    call tcp_abort
    jmp .closed
.fin_wait:
    mov byte [rbx + TC_STATE], NET_TCP_FIN_WAIT
    jmp .queue_fin
.last_ack:
    mov byte [rbx + TC_STATE], NET_TCP_LAST_ACK
.queue_fin:
    or word [rbx + TC_FLAGS], TCF_FIN_QUEUED
    mov eax, [rbx + TC_SND_UNA]
    add eax, [rbx + TC_TX_LEN]
    mov [rbx + TC_FIN_SEQ], eax
    mov rdi, rbx
    call tcp_output
    mov rdi, rbx
    call tcp_timer_schedule
.closing:
    mov eax, NET_TCP_CLOSING
    jmp .out
.closed:
    xor eax, eax
.out:
    mov ebx, eax
    movzx edi, r13w
    mov rsi, r14
    call tcp_idx_unlock
    mov eax, ebx
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = connection, rsi = NET_TCP_LIST_SIZE record, rdx = now.
tcp_snapshot:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, r12
    xor eax, eax
    mov ecx, NET_TCP_LIST_SIZE / 8
    rep stosq
    mov eax, [rbx + TC_ID]
    mov [r12 + NTLS_ID], eax
    movzx eax, byte [rbx + TC_STATE]
    mov [r12 + NTLS_STATE], eax
    movzx eax, byte [rbx + TC_IPVER]
    mov [r12 + NTLS_IPVER], eax
    movzx eax, word [rbx + TC_LOCAL_PORT]
    mov [r12 + NTLS_LOCAL_PORT], eax
    movzx eax, word [rbx + TC_REMOTE_PORT]
    mov [r12 + NTLS_REMOTE_PORT], eax
    cmp byte [rbx + TC_IPVER], 6
    je .v6
    mov eax, [rbx + TC_REMOTE_IP]
    mov [r12 + NTLS_REMOTE_IP], eax
    jmp .counts
.v6:
    mov rax, [rbx + TC_REMOTE_IP6]
    mov [r12 + NTLS_REMOTE_IP6], rax
    mov rax, [rbx + TC_REMOTE_IP6 + 8]
    mov [r12 + NTLS_REMOTE_IP6 + 8], rax
.counts:
    mov eax, [rbx + TC_SND_NXT]
    sub eax, [rbx + TC_SND_UNA]
    mov [r12 + NTLS_UNACK], eax
    mov eax, [rbx + TC_APP_LEN]
    mov [r12 + NTLS_APP_LEN], eax
    mov rax, r13
    sub rax, [rbx + TC_LAST_RX]
    jns .age
    xor eax, eax
.age:
    xor edx, edx
    mov ecx, TCP_MS
    div rcx
    mov ecx, 0xFFFFFFFF
    cmp rax, rcx
    jbe .age_ok
    mov rax, rcx
.age_ok:
    mov [r12 + NTLS_AGE_MS], eax
    pop r13
    pop r12
    pop rbx
    ret

; rdi = record array, esi = capacity -> eax records written, one per live
; connection in admission order.  O(min(cap, n)).
net_tcp_list:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    xor r14d, r14d
    call time_now_ns
    mov r15, rax
    mov rbx, [tcp_live_head]
.loop:
    test rbx, rbx
    jz .done
    cmp r14d, r13d
    jae .done
    mov eax, r14d
    imul eax, NET_TCP_LIST_SIZE
    lea rsi, [r12 + rax]
    mov rdi, rbx
    mov rdx, r15
    call tcp_snapshot
    inc r14d
    mov rbx, [rbx + TC_LIVE_NEXT]
    jmp .loop
.done:
    mov eax, r14d
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret


; rdi = 80-byte stats record -> eax 0.  One pass over the live list, O(n).
net_tcp_stats:
    push rbx
    push r12
    mov r12, rdi
    xor eax, eax
    mov ecx, NET_TCP_STATS_SIZE / 8
    rep stosq
    mov dword [r12 + NTST_CAP], NET_TCP_MAX_CONNS
    mov eax, [tcp_live_count]
    mov [r12 + NTST_LIVE], eax
    mov ecx, NET_TCP_MAX_CONNS
    sub ecx, eax
    mov [r12 + NTST_FREE], ecx
    imul rax, rax, TCP_CONN_SIZE
    add rax, TT_BYTES
    mov [r12 + NTST_TABLE_BYTES], rax
    mov dword [r12 + NTST_RCV_BUF], NET_TCP_RCV_BUF
    mov dword [r12 + NTST_SND_BUF], NET_TCP_SND_BUF
    mov dword [r12 + NTST_RECORD_SIZE], TCP_CONN_SIZE
    mov eax, [tcp_admit_fail]
    mov [r12 + NTST_ADMIT_FAIL], eax
    mov rbx, [tcp_live_head]
.loop:
    test rbx, rbx
    jz .done
    movzx eax, byte [rbx + TC_STATE]
    cmp eax, NET_TCP_SYN_SENT
    je .syn
    cmp eax, NET_TCP_SYN_RCVD
    je .syn
    cmp eax, NET_TCP_ESTABLISHED
    je .estab
    cmp eax, NET_TCP_FIN_WAIT
    je .fin
    cmp eax, NET_TCP_TIME_WAIT
    je .tw
    inc dword [r12 + NTST_CLOSE_WAIT]
    jmp .acc
.syn:
    inc dword [r12 + NTST_SYN]
    jmp .acc
.estab:
    inc dword [r12 + NTST_ESTAB]
    jmp .acc
.fin:
    inc dword [r12 + NTST_FIN]
    jmp .acc
.tw:
    inc dword [r12 + NTST_TIMEWAIT]
.acc:
    mov eax, [rbx + TC_APP_LEN]
    add [r12 + NTST_APP_BYTES], eax
    mov eax, [rbx + TC_SND_NXT]
    sub eax, [rbx + TC_SND_UNA]
    add [r12 + NTST_UNACK], eax
    cmp qword [rbx + TC_RX], 0
    je .no_rx
    add qword [r12 + NTST_BUF_BYTES], TCP_RX_BLOCK
.no_rx:
    cmp qword [rbx + TC_TX], 0
    je .next
    add qword [r12 + NTST_BUF_BYTES], TCP_TX_BLOCK
.next:
    mov rbx, [rbx + TC_LIVE_NEXT]
    jmp .loop
.done:
    mov rax, [r12 + NTST_BUF_BYTES]
    add rax, [r12 + NTST_TABLE_BYTES]
    mov [r12 + NTST_TOTAL_BYTES], rax
    xor eax, eax
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------- path MTU ----
; rdi = 24-byte key, esi = new send MSS -> eax the MSS now in use, 0 when
; no connection matched or its MSS was already at most that.  A smaller MSS
; goes back to SND.UNA so the outstanding data is resent in segments that
; fit; the reduction is not a congestion signal (Linux
; tcp_simple_retransmit behaves the same way).
tcp_pmtu_apply:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, esi
    call tcp_lookup
    test rax, rax
    jz .none
    mov r12, rax
    cmp ebx, [r12 + TC_MSS]
    jae .none
    movzx edi, word [r12 + TC_ID]
    call tcp_idx_lock
    mov [rsp], rax
    mov [r12 + TC_MSS], ebx
    mov al, [r12 + TC_STATE]
    cmp al, NET_TCP_SYN_SENT
    je .done
    cmp al, NET_TCP_SYN_RCVD
    je .done
    mov eax, [r12 + TC_SND_UNA]
    mov [r12 + TC_SND_NXT], eax
    mov dword [r12 + TC_SEG_CNT], 0
    mov dword [r12 + TC_SEG_HEAD], 0
    mov rdi, r12
    call tcp_output
    mov rdi, r12
    call tcp_timer_schedule
.done:
    movzx edi, word [r12 + TC_ID]
    mov rsi, [rsp]
    call tcp_idx_unlock
    mov eax, ebx
    jmp .out
.none:
    xor eax, eax
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; ICMP "fragmentation needed" (RFC 1191) for one of our IPv4 segments:
; edi = remote IPv4 (host order), esi = local port, edx = remote port,
; ecx = next-hop MTU -> eax new MSS (MTU - 40, at least TCP_MSS_MIN) or 0.
tcp_pmtu4:
    sub rsp, 24
    xor eax, eax
    mov [rsp], rax
    mov [rsp + 8], rax
    mov [rsp + 16], rax
    mov [rsp + TC_LOCAL_PORT], si
    mov [rsp + TC_REMOTE_PORT], dx
    mov byte [rsp + TC_IPVER], 4
    mov [rsp + TC_REMOTE_IP], edi
    lea esi, [rcx - 40]
    cmp esi, TCP_MSS_MIN
    jge .mss
    mov esi, TCP_MSS_MIN
.mss:
    mov rdi, rsp
    call tcp_pmtu_apply
    add rsp, 24
    ret

; ICMPv6 Packet Too Big (RFC 8201): rdi = remote IPv6 address, esi = local
; port, edx = remote port, ecx = MTU -> eax new MSS (MTU - 60, at least
; TCP_MSS_V6_MIN) or 0.
tcp_pmtu6:
    sub rsp, 24
    mov rax, [rdi]
    mov [rsp + TC_REMOTE_IP6], rax
    mov rax, [rdi + 8]
    mov [rsp + TC_REMOTE_IP6 + 8], rax
    mov qword [rsp], 0
    mov [rsp + TC_LOCAL_PORT], si
    mov [rsp + TC_REMOTE_PORT], dx
    mov byte [rsp + TC_IPVER], 6
    lea esi, [rcx - 60]
    cmp esi, TCP_MSS_V6_MIN
    jge .mss
    mov esi, TCP_MSS_V6_MIN
.mss:
    mov rdi, rsp
    call tcp_pmtu_apply
    add rsp, 24
    ret

if defined BOOT_DIAGNOSTICS
; ------------------------------------------------------------ self-tests --
; rdi = 24-byte key out, esi = n: IPv4 key 40000 -> 11.0.0.0 + n port 80.
tcp_test_key:
    xor eax, eax
    mov [rdi], rax
    mov [rdi + 8], rax
    mov [rdi + 16], rax
    mov word [rdi + TC_LOCAL_PORT], 40000
    mov word [rdi + TC_REMOTE_PORT], 80
    mov byte [rdi + TC_IPVER], 4
    lea eax, [rsi + 0x0B000000]
    mov [rdi + TC_REMOTE_IP], eax
    ret

; esi = n -> rax ESTABLISHED record with a receive ring: RCV.NXT 1000,
; ISS 5000 (SND.UNA = SND.NXT = 5001), SACK permitted; 0 on failure.
tcp_test_arm:
    push rbx
    sub rsp, 32
    mov rdi, rsp
    call tcp_test_key
    mov rdi, rsp
    call tcp_conn_admit
    test rax, rax
    jz .out
    mov rbx, rax
    mov rdi, rbx
    call tcp_rx_attach
    test eax, eax
    jnz .fail
    mov byte [rbx + TC_STATE], NET_TCP_ESTABLISHED
    or word [rbx + TC_FLAGS], TCF_SACK_OK
    mov dword [rbx + TC_RCV_NXT], 1000
    mov dword [rbx + TC_RCV_ADV], 1000
    mov dword [rbx + TC_IRS], 999
    mov dword [rbx + TC_ISS], 5000
    mov dword [rbx + TC_SND_UNA], 5001
    mov dword [rbx + TC_SND_NXT], 5001
    mov dword [rbx + TC_SND_MAX], 5001
    mov dword [rbx + TC_MSS], TCP_MSS_V4
    mov dword [rbx + TC_PEER_WND], 65535
    mov rdi, rbx
    call tcp_cc_init
    mov qword [rbx + TC_RTO], TCP_RTO_INIT
    call time_now_ns
    mov [rbx + TC_RTO_START], rax
    mov [rbx + TC_LAST_RX], rax
    mov rax, rbx
    jmp .out
.fail:
    mov rdi, rbx
    call tcp_conn_free
    xor eax, eax
.out:
    add rsp, 32
    pop rbx
    ret

; Inject one segment from the peer of connection rdi: esi = seq, edx = ack,
; ecx = flags, r8 = payload, r9d = length.  Window 65535, no options.
tcp_test_seg:
    sub rsp, 8
    mov rax, [rdi + TC_KEY]
    mov [tcp_seg_key], rax
    mov rax, [rdi + TC_KEY + 8]
    mov [tcp_seg_key + 8], rax
    mov rax, [rdi + TC_KEY + 16]
    mov [tcp_seg_key + 16], rax
    mov [tcp_rx_seq], esi
    mov [tcp_rx_ack], edx
    mov [tcp_seg_flags], cl
    mov [tcp_payload], r8
    mov [tcp_payload_len], r9d
    mov dword [tcp_seg_window], 65535
    mov dword [tcp_opt_mss], TCP_MSS_V4
    mov dword [tcp_opt_ws], -1
    mov dword [tcp_opt_sack], 1
    mov dword [tcp_sack_n], 0
    call tcp_input
    add rsp, 8
    ret

; Free every live record (test teardown).
tcp_test_free_all:
    push rbx
.loop:
    mov rdi, [tcp_live_head]
    test rdi, rdi
    jz .done
    call tcp_conn_free
    jmp .loop
.done:
    pop rbx
    ret

; Table and protocol boot test.  Runs with egress closed, never touches the
; device and leaves no connection behind.  0 = pass, N = failed check N.
net_tcp_self_test:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 704                    ; [rsp] stats, +80 key, +128 data,
                                    ; +192 eight list records
    cmp dword [tcp_live_count], 0
    jne .f1_1

    ; 1: admission up to NET_TCP_MAX_CONNS, ENOMEM beyond it.
    mov r13d, [tcp_admit_fail]
    xor ebx, ebx
.fill:
    lea rdi, [rsp + 80]
    mov esi, ebx
    call tcp_test_key
    lea rdi, [rsp + 80]
    call tcp_conn_admit
    test rax, rax
    jz .f1_2
    mov byte [rax + TC_STATE], NET_TCP_ESTABLISHED
    inc ebx
    cmp ebx, NET_TCP_MAX_CONNS
    jb .fill
    lea rdi, [rsp + 80]
    mov esi, ebx
    call tcp_test_key
    lea rdi, [rsp + 80]
    call tcp_conn_admit
    test rax, rax
    jnz .f1_3
    mov edi, 0x0A000003
    mov esi, 1234
    mov edx, NET_TCP_OPEN_NET
    call net_tcp_connect
    cmp eax, NET_TCP_ENOMEM
    jne .f1_4
    mov eax, [tcp_admit_fail]
    sub eax, r13d
    cmp eax, 2
    jne .f1_5
    lea rdi, [rsp]
    call net_tcp_stats
    cmp dword [rsp + NTST_CAP], NET_TCP_MAX_CONNS
    jne .f1_7
    cmp dword [rsp + NTST_LIVE], NET_TCP_MAX_CONNS
    jne .f1_8
    cmp dword [rsp + NTST_FREE], 0
    jne .f1_9
    cmp dword [rsp + NTST_ESTAB], NET_TCP_MAX_CONNS
    jne .f1_10
    cmp dword [rsp + NTST_RECORD_SIZE], TCP_CONN_SIZE
    jne .f1_11
    lea rdi, [rsp + 192]
    mov esi, 8
    call net_tcp_list
    cmp eax, 8
    jne .f1_12
    mov rax, [tcp_live_head]
    mov eax, [rax + TC_ID]
    cmp [rsp + 192 + NTLS_ID], eax
    jne .f1_13
    cmp dword [rsp + 192 + NTLS_STATE], NET_TCP_ESTABLISHED
    jne .f1_14
    cmp dword [rsp + 192 + 7 * NET_TCP_LIST_SIZE + NTLS_REMOTE_IP], 0x0B000007
    jne .f1_15

    ; 2: lookups find their records before and after an in-place rebuild.
    xor r14d, r14d
.rebuild_pass:
    xor ebx, ebx
.probe:
    lea rdi, [rsp + 80]
    mov esi, ebx
    call tcp_test_key
    lea rdi, [rsp + 80]
    call tcp_lookup
    test rax, rax
    jz .fail2
    lea ecx, [rbx + 0x0B000000]
    cmp [rax + TC_REMOTE_IP], ecx
    jne .fail2
    add ebx, 4099
    cmp ebx, NET_TCP_MAX_CONNS
    jb .probe
    lea rdi, [rsp + 80]
    mov esi, NET_TCP_MAX_CONNS + 7
    call tcp_test_key
    lea rdi, [rsp + 80]
    call tcp_lookup
    test rax, rax
    jnz .fail2
    test r14d, r14d
    jnz .rebuilt
    inc r14d
    call tcp_map_rebuild
    cmp dword [tcp_map + MC_COUNT], NET_TCP_MAX_CONNS
    jne .fail2
    cmp dword [tcp_map + MC_TOMB], 0
    jne .fail2
    jmp .rebuild_pass
.rebuilt:

    ; 3: a freed id goes stale; its index comes back with a new generation.
    mov r12, [tcp_live_head]
    mov r12, [r12 + TC_LIVE_NEXT]
    mov r13d, [r12 + TC_ID]
    mov edi, r13d
    mov esi, NET_TCP_CLOSE_ABORT
    call net_tcp_close
    test eax, eax
    jnz .fail3
    mov edi, r13d
    call net_tcp_state
    test eax, eax
    jnz .fail3
    mov edi, r13d
    lea rsi, [rsp + 128]
    mov edx, 4
    call net_tcp_send
    cmp eax, -1
    jne .fail3
    mov edi, r13d
    lea rsi, [rsp + 128]
    mov edx, 4
    call net_tcp_read
    test eax, eax
    jnz .fail3
    lea rdi, [rsp + 80]
    mov esi, 1                      ; the freed key
    call tcp_test_key
    lea rdi, [rsp + 80]
    call tcp_conn_admit
    test rax, rax
    jz .fail3
    mov ecx, [rax + TC_ID]
    cmp cx, r13w
    jne .fail3                      ; same index, LIFO free list
    cmp ecx, r13d
    je .fail3                       ; new generation
    call tcp_test_free_all
    cmp dword [tcp_live_count], 0
    jne .fail3
    cmp dword [tcp_map + MC_COUNT], 0
    jne .fail3

    ; 4: reassembly, then data and FIN in one segment: CLOSE_WAIT with the
    ; data readable and no FIN of ours until the application closes.
    mov esi, 1
    call tcp_test_arm
    test rax, rax
    jz .fail4
    mov r12, rax
    mov r13d, [r12 + TC_ID]
    mov dword [rsp + 128], 'abcd'
    mov dword [rsp + 132], 'efgh'
    mov dword [rsp + 136], 'ijxy'
    mov byte [rsp + 140], 'z'
    mov rdi, r12
    mov esi, 1005
    mov edx, 5001
    mov ecx, TCP_ACK
    lea r8, [rsp + 128 + 5]
    mov r9d, 5
    call tcp_test_seg
    cmp dword [r12 + TC_GAPS + SG_COUNT], 1
    jne .fail4
    cmp dword [r12 + TC_APP_LEN], 0
    jne .fail4
    mov rdi, r12
    mov esi, 1000
    mov edx, 5001
    mov ecx, TCP_ACK
    lea r8, [rsp + 128]
    mov r9d, 5
    call tcp_test_seg
    cmp dword [r12 + TC_RCV_NXT], 1010
    jne .fail4
    cmp dword [r12 + TC_GAPS + SG_COUNT], 0
    jne .fail4
    mov edi, r13d
    lea rsi, [rsp + 160]
    mov edx, 16
    call net_tcp_read
    cmp eax, 10
    jne .fail4
    mov rax, [rsp + 128]
    cmp [rsp + 160], rax
    jne .fail4
    mov ax, [rsp + 136]
    cmp [rsp + 168], ax
    jne .fail4
    mov rdi, r12
    mov esi, 1010
    mov edx, 5001
    mov ecx, TCP_ACK or TCP_PSH or TCP_FIN
    lea r8, [rsp + 128 + 10]
    mov r9d, 3
    call tcp_test_seg
    mov edi, r13d
    call net_tcp_state
    cmp eax, NET_TCP_CLOSE_WAIT
    jne .fail4
    cmp dword [r12 + TC_RCV_NXT], 1014
    jne .fail4
    cmp dword [r12 + TC_SND_NXT], 5001
    jne .fail4                      ; no FIN of ours yet
    mov edi, r13d
    lea rsi, [rsp + 160]
    mov edx, 16
    call net_tcp_read
    cmp eax, 3
    jne .fail4
    cmp word [rsp + 160], 'xy'
    jne .fail4
    mov edi, r13d
    lea rsi, [rsp + 128]
    mov edx, 5
    call net_tcp_send
    cmp eax, 5
    jne .fail4
    call tcp_kick_run               ; the owner task's transmit pass
    cmp dword [r12 + TC_SND_NXT], 5006
    jne .fail4
    mov edi, r13d
    mov esi, NET_TCP_CLOSE_GRACEFUL
    call net_tcp_close
    cmp eax, NET_TCP_CLOSING
    jne .fail4
    cmp byte [r12 + TC_STATE], NET_TCP_LAST_ACK
    jne .fail4
    cmp dword [r12 + TC_SND_NXT], 5007
    jne .fail4                      ; FIN after the reply
    mov rdi, r12
    mov esi, 1014
    mov edx, 5007
    mov ecx, TCP_ACK
    xor r8d, r8d
    xor r9d, r9d
    call tcp_test_seg
    mov edi, r13d
    call net_tcp_state
    test eax, eax
    jnz .fail4                      ; LAST_ACK completed: freed

    ; 5: our close first: FIN_WAIT keeps bytes readable, FIN-WAIT-2 waits
    ; for the peer's FIN, TIME_WAIT expires after 2 MSL.
    mov esi, 2
    call tcp_test_arm
    test rax, rax
    jz .fail5
    mov r12, rax
    mov r13d, [r12 + TC_ID]
    mov rdi, r12
    mov esi, 1000
    mov edx, 5001
    mov ecx, TCP_ACK
    lea r8, [rsp + 128]
    mov r9d, 5
    call tcp_test_seg
    mov edi, r13d
    mov esi, NET_TCP_CLOSE_GRACEFUL
    call net_tcp_close
    cmp eax, NET_TCP_CLOSING
    jne .fail5
    mov edi, r13d
    mov esi, NET_TCP_CLOSE_GRACEFUL
    call net_tcp_close
    cmp eax, NET_TCP_CLOSING
    jne .fail5
    mov edi, r13d
    lea rsi, [rsp + 160]
    mov edx, 16
    call net_tcp_read
    cmp eax, 5
    jne .fail5
    mov rdi, r12
    mov esi, 1005
    mov edx, 5002
    mov ecx, TCP_ACK
    xor r8d, r8d
    xor r9d, r9d
    call tcp_test_seg
    cmp byte [r12 + TC_STATE], NET_TCP_FIN_WAIT
    jne .fail5
    mov rdi, r12
    mov esi, 1005
    mov edx, 5002
    mov ecx, TCP_ACK or TCP_FIN
    xor r8d, r8d
    xor r9d, r9d
    call tcp_test_seg
    mov edi, r13d
    call net_tcp_state
    cmp eax, NET_TCP_TIME_WAIT
    jne .fail5
    mov edi, r13d
    xor esi, esi
    call net_tcp_close
    test eax, eax
    jnz .fail5
    cmp byte [r12 + TC_STATE], NET_TCP_TIME_WAIT
    jne .fail5
    mov rax, TCP_TIMEWAIT_NS + TCP_MS
    sub [r12 + TC_TW_START], rax
    mov rdi, r12
    call tcp_timer_schedule
    call tcp_tick
    mov edi, r13d
    call net_tcp_state
    test eax, eax
    jnz .fail5

    ; 6: an idle ESTABLISHED connection is kept (no idle timeout in
    ; RFC 9293); once it is in CLOSE_WAIT and its owner never services it,
    ; it is reset and freed after the idle bound.
    mov esi, 3
    call tcp_test_arm
    test rax, rax
    jz .fail6
    mov r12, rax
    mov r13d, [r12 + TC_ID]
    mov rax, TCP_IDLE_NS + TCP_MS
    sub [r12 + TC_LAST_RX], rax
    mov rdi, r12
    call tcp_timer_schedule
    call tcp_tick
    mov edi, r13d
    call net_tcp_state
    cmp eax, NET_TCP_ESTABLISHED
    jne .fail6
    mov byte [r12 + TC_STATE], NET_TCP_CLOSE_WAIT
    mov rdi, r12
    call tcp_timer_schedule
    call tcp_tick
    mov edi, r13d
    call net_tcp_state
    test eax, eax
    jnz .fail6

    ; 7: an active open gives up after its SYN retry budget.
    mov esi, 4
    call tcp_test_arm
    test rax, rax
    jz .fail7
    mov r12, rax
    mov r13d, [r12 + TC_ID]
    mov byte [r12 + TC_STATE], NET_TCP_SYN_SENT
    mov byte [r12 + TC_RETRIES], TCP_SYN_RETRIES
    mov rax, TCP_RTO_INIT + TCP_MS
    sub [r12 + TC_RTO_START], rax
    mov rdi, r12
    call tcp_timer_schedule
    call tcp_tick
    mov edi, r13d
    call net_tcp_state
    test eax, eax
    jnz .fail7

    ; 8: passive open whose handshake ACK carries data and FIN: accepted in
    ; CLOSE_WAIT with the data readable and our FIN still unsent.
    mov edi, 7
    call net_tcp_listen
    test eax, eax
    jnz .fail8
    lea rdi, [rsp + 80]
    xor esi, esi
    call tcp_test_key
    mov word [rsp + 80 + TC_LOCAL_PORT], 7
    mov word [rsp + 80 + TC_REMOTE_PORT], 33000
    mov rdi, rsp
    add rdi, 80                     ; pseudo record: the key is its head
    mov esi, 7000
    xor edx, edx
    mov ecx, TCP_SYN
    xor r8d, r8d
    xor r9d, r9d
    call tcp_test_seg
    lea rdi, [rsp + 80]
    call tcp_lookup
    test rax, rax
    jz .fail8
    mov r12, rax
    cmp byte [r12 + TC_STATE], NET_TCP_SYN_RCVD
    jne .fail8
    mov edi, 7
    call net_tcp_accept
    cmp eax, -1
    jne .fail8
    mov dword [rsp + 128], 'ping'
    mov edx, [r12 + TC_SND_NXT]
    mov rdi, r12
    mov esi, 7001
    mov ecx, TCP_ACK or TCP_PSH or TCP_FIN
    lea r8, [rsp + 128]
    mov r9d, 4
    call tcp_test_seg
    mov edi, 7
    call net_tcp_accept
    cmp eax, [r12 + TC_ID]
    jne .fail8
    mov r13d, eax
    cmp byte [r12 + TC_STATE], NET_TCP_CLOSE_WAIT
    jne .fail8
    mov eax, [r12 + TC_ISS]
    inc eax
    cmp [r12 + TC_SND_NXT], eax
    jne .fail8
    mov edi, r13d
    lea rsi, [rsp + 160]
    mov edx, 16
    call net_tcp_read
    cmp eax, 4
    jne .fail8
    cmp dword [rsp + 160], 'ping'
    jne .fail8
    mov edi, 7
    call net_tcp_accept
    cmp eax, -1
    jne .fail8
    mov edi, r13d
    mov esi, NET_TCP_CLOSE_ABORT
    call net_tcp_close

    ; 9: malformed ids are rejected; closing a stale id stays harmless.
    xor edi, edi
    mov esi, NET_TCP_CLOSE_GRACEFUL
    call net_tcp_close
    cmp eax, NET_TCP_E_ID
    jne .fail9
    mov edi, -1
    mov esi, NET_TCP_CLOSE_ABORT
    call net_tcp_close
    cmp eax, NET_TCP_E_ID
    jne .fail9
    mov edi, r13d
    mov esi, NET_TCP_CLOSE_ABORT
    call net_tcp_close
    test eax, eax
    jnz .fail9

    call tcp_test_free_all
    cmp dword [tcp_live_count], 0
    jne .fail9
    xor eax, eax
    jmp .done
.f1_1:
    mov eax, 0x101
    jmp .fail
.f1_2:
    mov eax, 0x102
    jmp .fail
.f1_3:
    mov eax, 0x103
    jmp .fail
.f1_4:
    mov eax, 0x104
    jmp .fail
.f1_5:
    mov eax, 0x105
    jmp .fail
.f1_7:
    mov eax, 0x107
    jmp .fail
.f1_8:
    mov eax, 0x108
    jmp .fail
.f1_9:
    mov eax, 0x109
    jmp .fail
.f1_10:
    mov eax, 0x10A
    jmp .fail
.f1_11:
    mov eax, 0x10B
    jmp .fail
.f1_12:
    mov eax, 0x10C
    jmp .fail
.f1_13:
    mov eax, 0x10D
    jmp .fail
.f1_14:
    mov eax, 0x10E
    jmp .fail
.f1_15:
    mov eax, 0x10F
    jmp .fail
.fail2:
    mov eax, 2
    jmp .fail
.fail3:
    mov eax, 3
    jmp .fail
.fail4:
    mov eax, 4
    jmp .fail
.fail5:
    mov eax, 5
    jmp .fail
.fail6:
    mov eax, 6
    jmp .fail
.fail7:
    mov eax, 7
    jmp .fail
.fail8:
    mov eax, 8
    jmp .fail
.fail9:
    mov eax, 9
.fail:
    mov ebx, eax
    call tcp_test_free_all
    mov eax, ebx
.done:
    add rsp, 704
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Internal self-test: CUBIC growth, loss reduction, and integer cube root.
tcp_cc_self_test:
    push rbx
    push r12
    sub rsp, 8
    mov rdi, 27
    call tcp_icbrt
    cmp eax, 3
    jne .fail1
    mov rdi, 1000
    call tcp_icbrt
    cmp eax, 10
    jne .fail1
    mov r12, tcp_cc_test_conn
    mov rdi, r12
    mov ecx, TCP_CONN_SIZE / 8
    xor eax, eax
    rep stosq
    mov dword [r12 + TC_MSS], 1000
    mov rdi, r12
    call tcp_cc_init
    mov dword [r12 + TC_SSTHRESH], 5000
    mov dword [r12 + TC_CWND], 4000
    mov rdi, r12
    mov esi, 1000
    call tcp_cc_ack
    cmp dword [r12 + TC_CWND], 4000
    jbe .fail2
    mov dword [r12 + TC_CWND], 20000
    mov dword [r12 + TC_SSTHRESH], 20000
    mov dword [r12 + TC_CUBIC_WMAX], 20
    mov rdi, r12
    call tcp_cc_loss
    cmp dword [r12 + TC_CWND], 14000
    jne .fail3
    cmp dword [r12 + TC_SSTHRESH], 14000
    jne .fail3
    cmp dword [r12 + TC_CUBIC_K], 0
    je .fail3
    ; RFC 6298: the first sample sets SRTT = R, RTTVAR = R / 2 and RTO =
    ; max(SRTT + 4 RTTVAR, TCP_RTO_MIN).
    mov rdi, r12
    mov esi, 100 * TCP_MS
    call tcp_rtt_sample
    cmp qword [r12 + TC_SRTT], 100 * TCP_MS
    jne .fail4
    cmp qword [r12 + TC_RTTVAR], 50 * TCP_MS
    jne .fail4
    cmp qword [r12 + TC_RTO], 300 * TCP_MS
    jne .fail4
    mov rdi, r12
    mov esi, 1 * TCP_MS
    call tcp_rtt_sample
    cmp qword [r12 + TC_RTO], TCP_RTO_MIN
    jb .fail4
    cmp qword [r12 + TC_MIN_RTT], 1 * TCP_MS
    jne .fail4
    xor eax, eax
    jmp .done
.fail1:
    mov eax, 1
    jmp .done
.fail2:
    mov eax, 2
    jmp .done
.fail3:
    mov eax, 3
    jmp .done
.fail4:
    mov eax, 4
.done:
    add rsp, 8
    pop r12
    pop rbx
    ret

; Boot self-tests, called by net_init once the device is up and TCP is
; initialised: CUBIC and RTT arithmetic, then the table and protocol test
; with the device quiesced so no frame can escape before DHCP.
tcp_boot_checks:
    push rbx
    mov rsi, msg_net_cc
    call serial_print
    call tcp_cc_self_test
    mov ebx, eax
    test ebx, ebx
    jnz .cc_fail
    mov rsi, msg_pass
    call serial_print
    jmp .cc_ok
.cc_fail:
    mov rsi, msg_fail
    call serial_print
    mov eax, ebx
    call serial_hex32
    mov al, 10
    call serial_putc
.cc_ok:
    call net_quiesce
    call net_tcp_self_test
    mov ebx, eax
    call net_resume
    test ebx, ebx
    jz .scale_pass
    mov rsi, msg_tcp_scale
    call serial_print
    mov rsi, msg_fail
    call serial_print
    mov eax, ebx
    call serial_hex32
    mov al, 10
    call serial_putc
    jmp .scale_ok
.scale_pass:
    mov rsi, msg_tcp_scale_pass
    call serial_print
.scale_ok:
    pop rbx
    ret
end if

section '.rodata'
if defined BOOT_DIAGNOSTICS
msg_net_cc:     db "net cc self-test ", 0
msg_tcp_scale:  db "net: tcp scale self-test ", 0
msg_tcp_scale_pass: db "net: tcp scale self-test PASS", 10, 0
msg_pass:       db "PASS", 10, 0
msg_fail:       db "FAIL ", 0
end if

; Owner: the BSP workspace task (see the file header).
section '.data' writeable align 64
slab_cache tcp_rec_cache, TCP_CONN_SIZE, 16

section '.bss' writeable align 16
tcp_map:        rb MC_SIZE          ; slot map over tcp_tables + TT_CTRL
tcp_rto_heap:   rb HT_CTX_SIZE      ; connection-timer heap
tcp_dack_heap:  rb HT_CTX_SIZE      ; delayed-ACK heap
tcp_rto_timer:  rb TMR_SIZE         ; per-CPU TIMER at tcp_rto_heap's minimum
tcp_dack_timer: rb TMR_SIZE
tcp_seg_key:    rb TCP_KEY_BYTES    ; key of the segment being processed
tcp_payload:    rq 1
tcp_now:        rq 1                ; time_now_ns at segment arrival
tcp_tie:        rq 1                ; heap tie sequence
tcp_rto_armed:  rq 1                ; deadline the TIMER is armed at, -1 none
tcp_dack_armed: rq 1
tcp_tables:     rq 1                ; TT_BYTES index tables (tcp_init)
tcp_owner_wait: rq 1                ; net owner task's WAIT (tcp_init)
tcp_kick_lock:  rq 1                ; ticket lock: the kick list and TC_KICK_*
tcp_kick_head:  rq 1                ; connections kicked by net_tcp_commit /
tcp_kick_tail:  rq 1                ; net_tcp_consume, served by tcp_kick_run
tcp_live_head:  rq 1                ; live list, admission order
tcp_live_tail:  rq 1
tcp_arp_q:      rq 2                ; {head, tail}: active opens awaiting ARP
tcp_listen_q:   rq 2 * TCP_LISTEN_MAX ; {head, tail} accept queue per listener
tcp_payload_len: rd 1
tcp_rx_seq:     rd 1
tcp_rx_ack:     rd 1
tcp_seg_window: rd 1
tcp_opt_mss:    rd 1
tcp_opt_ws:     rd 1                ; -1 when the option is absent
tcp_opt_sack:   rd 1
tcp_sack_n:     rd 1
tcp_sack_end:   rd 1
tcp_sack_blk:   rd 2 * TCP_SACK_MAX ; received SACK blocks, host order
tcp_port_counter: rd 1
tcp_live_count: rd 1
tcp_id_free:    rd 1                ; id free-list head index
tcp_admit_fail: rd 1                ; admissions refused (NTST_ADMIT_FAIL)
tcp_listen_ports: rw TCP_LISTEN_MAX ; 0 = free entry
tcp_seg_flags:  rb 1
tcp_ready:      rb 1
tcp_app_event:  rb 1                ; an application-held connection changed
                align 16
tcp_hash_key:   rb 16               ; one rng_bytes draw: these three adjacent
net_isn_key:    rb NET_ID_KEY_BYTES
net_port_key:   rb NET_ID_KEY_BYTES
tcp_rst_rec:    rb TCP_CONN_SIZE    ; addressing scratch for tcp_reset_reply
if defined BOOT_DIAGNOSTICS
tcp_cc_test_conn: rb TCP_CONN_SIZE
end if
