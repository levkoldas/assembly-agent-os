/* peer_probe.h - QEMU probe side of a tests/peer.h network peer.
 *
 * pp_boot launches the peer program (which owns the namespace, the tap and
 * the relay), boots the guest with its virtio-net attached to the peer's
 * relay socket through -netdev stream, and waits for the guest's DHCP lease
 * and workspace.  Every wait is clamped to the probe's overall deadline set
 * by pp_init; on any failure qp_fail kills QEMU and an atexit handler kills
 * the peer, so a failing probe leaves nothing running. */
#ifndef PEER_PROBE_H
#define PEER_PROBE_H

#include "qemu_probe.h"

#include <stddef.h>

struct pp_profile {
    char name[64];
    unsigned loss_ppm, reorder_ppm, window;
};

/* who prefixes failure messages; seconds is the overall probe deadline. */
void pp_init(const char *who, double seconds);
/* Clamp a wait of want seconds to the overall deadline; fails once it has
 * passed. */
double pp_budget(double want, const char *what);
double pp_deadline(void);

/* Start peer_prog with relay seed, boot the guest (qp_prepare name) on its
 * link, fill *profile from the peer's ready line and return the serial
 * console after "$ ok" (not capturing).  *guest receives the guest. */
struct qp_serial *pp_boot(const char *name, const char *peer_prog, unsigned long long seed,
                          struct pp_profile *profile, struct qp_guest **guest);
/* Send one control line (printf format, newline appended). */
void pp_cmd(const char *fmt, ...);
/* Next peer line (newline stripped) within timeout seconds, clamped to the
 * deadline.  With drain, the guest console is read and discarded while
 * waiting so guest output never blocks on a full serial socket. */
void pp_line(char *line, size_t cap, double timeout, const char *what, struct qp_serial *drain);
/* After qp_stop: close the peer's input and require a clean exit within
 * 5 s. */
void pp_finish(void);

#endif
