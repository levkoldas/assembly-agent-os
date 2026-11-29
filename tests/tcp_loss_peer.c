/* tcp_loss_peer.c - kernel-TCP far end behind a lossy link (see peer.h).
 *
 * Drops 2% of the impairment-eligible TCP segments in each direction, with
 * no reordering: the guest's retransmission, RACK and duplicate-ACK paths
 * recover segments it sent, and its out-of-order reassembly and SACK
 * generation drive the kernel's recovery of segments the guest missed. */
#include "peer.h"

int main(int argc, char **argv)
{
    static const struct peer_profile profile = {
        .name = "tcp_loss_peer", .loss_ppm = 20000, .reorder_ppm = 0, .window = 0};
    return peer_main(argc, argv, &profile);
}
