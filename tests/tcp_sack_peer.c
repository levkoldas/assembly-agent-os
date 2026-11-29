/* tcp_sack_peer.c - kernel-TCP far end behind a reordering, lossy link
 * (see peer.h).
 *
 * Drops 2% of the impairment-eligible TCP segments in each direction and
 * starts a 3-segment reordering window at 1/8 of the remaining segments.
 * Reordered and missing data both leave holes above the cumulative ACK, so
 * the guest's SACK blocks steer the kernel's SACK-based recovery, the
 * kernel's SACK blocks steer the guest's, and reordering that is not loss
 * must not trigger spurious retransmission storms on either side. */
#include "peer.h"

int main(int argc, char **argv)
{
    static const struct peer_profile profile = {
        .name = "tcp_sack_peer", .loss_ppm = 20000, .reorder_ppm = 125000, .window = 3};
    return peer_main(argc, argv, &profile);
}
