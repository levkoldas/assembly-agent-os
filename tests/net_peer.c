/* net_peer.c - kernel-TCP far end behind an unimpaired link (see peer.h).
 *
 * Relays every frame unchanged.  It backs probes whose subject is not loss
 * recovery, such as connection admission, so that their results do not
 * depend on retransmission. */
#include "peer.h"

int main(int argc, char **argv)
{
    static const struct peer_profile profile = {
        .name = "net_peer", .loss_ppm = 0, .reorder_ppm = 0, .window = 0};
    return peer_main(argc, argv, &profile);
}
