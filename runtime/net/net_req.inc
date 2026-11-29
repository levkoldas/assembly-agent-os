; net_req.inc - application requests served by the net owner task.
;
; The network stack has one owner, the net owner task (system/
; work_dispatch.asm): it alone admits, closes and lists connections and runs
; the resolver.  An application on another task asks it through a request
; record it owns (runtime/net/net.asm):
;
;   net_request(rdi = record) - any task.  The caller has set NRQ_OP and the
;       op's arguments; net_request sets NRQ_STATE = NRQS_QUEUED, appends the
;       record to the request queue under net_req_lock and wakes the owner
;       task.  From then on the record belongs to the stack: the caller
;       must neither write nor reuse it until it reads NRQ_STATE ==
;       NRQS_DONE, which the owner task stores after every result field
;       (x86 store order publishes the results first).  A cancelled command
;       still waits for NRQS_DONE before it lets the record go.
;
; The owner task serves the queue at the start of every net_poll, in
; submission order, and reports each completion as an application event
; (net_take_app_event), so the application's task is woken to observe it.
; Every op completes within one net_poll except NRQ_RESOLVE, which stays
; with the stack until its query ends; the resolver bounds that by the
; query lifetime (dns.inc), so every request reaches NRQS_DONE.
;
; Ops (results are written to NRQ_RESULT, sign-extended):
;   NRQ_TCP_CONNECT  ARG0 = IPv4 host order, ARG1 = port -> connection id
;       (opened NET_TCP_OPEN_APP: its changes are application events), or a
;       negative NET_TCP_E* from net_tcp_connect.
;   NRQ_TCP_CLOSE    ARG0 = id, ARG1 = NET_TCP_CLOSE_* -> net_tcp_close's
;       result.
;   NRQ_TCP_LIST     ARG0 = NET_TCP_LIST_SIZE record array, ARG1 = capacity
;       -> records written (net_tcp_list).
;   NRQ_TCP_STATS    ARG0 = NET_TCP_STATS_SIZE record -> 0 (net_tcp_stats).
;   NRQ_RESOLVE      NRQ_NAME = dotted name, ARG1 = its length, ARG0 =
;       DNS_QTYPE_* -> DNS_DONE with the address at NRQ_ADDR (dns_query_poll
;       format), or a negative DNS_E*.
; The buffers ARG0 names for LIST and STATS are written by the owner task
; and, like the record, belong to the stack until NRQS_DONE.

NRQ_STATE    = 0                    ; u32 NRQS_*
NRQ_OP       = 4                    ; u32 NRQ_*
NRQ_NEXT     = 8                    ; u64 queue link (stack-owned)
NRQ_ARG0     = 16                   ; u64
NRQ_ARG1     = 24                   ; u64
NRQ_RESULT   = 32                   ; i64
NRQ_HANDLE   = 40                   ; u64 resolver handle while in flight
NRQ_ADDR     = 48                   ; 16 bytes: NRQ_RESOLVE address
NRQ_NAME     = 64                   ; NRQ_NAME_MAX bytes: NRQ_RESOLVE name
NRQ_NAME_MAX = 256
NRQ_SIZE     = NRQ_NAME + NRQ_NAME_MAX

NRQS_IDLE    = 0
NRQS_QUEUED  = 1
NRQS_DONE    = 2

NRQ_TCP_CONNECT = 1
NRQ_TCP_CLOSE   = 2
NRQ_TCP_LIST    = 3
NRQ_TCP_STATS   = 4
NRQ_RESOLVE     = 5
