/* peer.h - impairing network peer for the guest TCP stack.
 *
 * The far end of the guest's TCP connections is the Linux kernel's own TCP
 * implementation (SACK, RACK-TLP, window scaling, CUBIC), not QEMU's slirp,
 * whose BSD-derived TCP parses only the MSS option and so can neither use
 * the guest's SACK blocks nor exercise the guest's SACK-based recovery.
 *
 * A peer program creates an unprivileged user + network namespace, a tap
 * device aa0 (PEER_MAC, 10.0.2.2/24) inside it, and listens on a Unix
 * stream socket that QEMU joins with
 *     -netdev stream,id=net0,server=off,addr.type=unix,addr.path=<path>
 * (frames are a big-endian u32 length followed by one Ethernet frame).  The
 * peer relays every frame between QEMU and the tap.  It answers the guest's
 * DHCP itself (lease 10.0.2.15/24, router and DNS server 10.0.2.2) and
 * applies the program's impairment profile to TCP segments in both
 * directions: seeded loss, and seeded reordering windows.  SYN and RST
 * segments are never impaired, so handshakes and aborts are deterministic;
 * every other TCP segment, data or pure ACK, is eligible.  Non-TCP frames
 * pass unchanged.
 *
 * A UDP socket on 10.0.2.2:53 in the namespace answers DNS: A 10.0.2.2 for
 * peer.test, NOERROR without records for peer.test's other types, NXDOMAIN
 * for every other name.  It logs each query's ID and source port.
 *
 * The host endpoints run in the same namespace on kernel sockets, driven by
 * line commands on stdin; replies are lines on stdout:
 *   (startup)                   -> "ready <name> loss_ppm=L reorder_ppm=R window=W"
 *   "serve <port> <bytes> <seed>" -> "listening <port>"; accepts one
 *       connection, sends <bytes> of the peer_gen stream for <seed>, shuts
 *       down its send side, waits for the guest's FIN, then
 *       -> "served <bytes-sent> <sha256-hex>"
 *   "sink <port> <bytes> <seed>"  -> "listening <port>"; accepts one
 *       connection, reads to end of stream, compares each byte with the
 *       peer_gen stream for <seed>, then
 *       -> "received <bytes> <sha256-hex> match" or "... mismatch@<offset>"
 *   "stats" -> "stats <g2h-seen> <g2h-dropped> <g2h-reordered>
 *       <h2g-seen> <h2g-dropped> <h2g-reordered> <progress>"
 *       where seen counts impairment-eligible segments and progress is the
 *       active endpoint's bytes acknowledged by the guest (serve) or bytes
 *       received (sink).
 *   "dns" -> "dns <n>", then n lines in arrival order
 *       "query <id> <source-port> <qtype> <rcode> <name>"; rcode 1 marks a
 *       malformed query that was not answered.
 *   "conns open <n> <window> <seconds>" starts a holder process in the
 *       namespace that opens n kernel TCP connections to the guest's echo
 *       port 10.0.2.15:7 with non-blocking connects, at most <window> of
 *       them connecting or awaiting their echo at a time; each sends a
 *       2-byte token (big-endian 2 * index + round) and waits for it back.
 *       It stops launching at the first failed connection and ends at
 *       <seconds>.  Connections stay open.
 *       -> "conns opened <echoed> <closed> <silent> <first-closed>
 *          <first-silent> <ms> <why>": closed counts connections refused,
 *          reset or ended by the guest (why: the first one's error, or -),
 *          silent those still unanswered at the deadline (first: -1 none).
 *   "conns echo <seconds>" -> sends round 1 on every echoed connection;
 *       -> "conns echoed ..." in the same format.
 *   "conns close" -> closes them all; -> "conns closed <n>".
 * The peer exits 0 when QEMU disconnects or stdin closes, and exits 1 with a
 * message on stderr on any setup or I/O failure, including a host that does
 * not permit unprivileged user namespaces.
 *
 * peer_gen: the byte stream of splitmix64 outputs, each stored little-endian,
 * from state <seed>.  apps/net_cmds.asm generates the same stream. */
#ifndef PEER_H
#define PEER_H

#include <stddef.h>
#include <stdint.h>

/* Impairment profile.  Probabilities are in parts per million and are drawn
 * per eligible segment from a per-direction splitmix64 stream seeded from
 * the command-line seed, so a run's decisions depend only on the seed and
 * the segment order.  A reordering window holds `window` consecutive
 * eligible segments and releases them in a seeded non-identity order; a
 * window that does not fill within PEER_HOLD_MS is released reversed. */
struct peer_profile {
    const char *name;
    uint32_t loss_ppm;
    uint32_t reorder_ppm;
    uint32_t window; /* 0, or 2..PEER_WINDOW_MAX when reorder_ppm > 0 */
};

#define PEER_WINDOW_MAX 4
#define PEER_HOLD_MS 20

/* Seed of the stream the guest's transfer-send command sends. */
#define PEER_GUEST_SEED 0x7472616e73666572ULL /* "transfer" */

uint64_t peer_splitmix64(uint64_t *state);
/* Fill len bytes (a multiple of 8) of the peer_gen stream. */
void peer_gen(uint64_t *state, uint8_t *out, size_t len);

/* Usage: <program> <unix-socket-path> <seed>.  Returns the exit status. */
int peer_main(int argc, char **argv, const struct peer_profile *profile);

#endif
