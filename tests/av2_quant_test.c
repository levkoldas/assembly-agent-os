/* av2_quant_test.c - independent reference check for AV2 qlookup/get_q. */
#include <stdint.h>
#include <stdio.h>

extern uint64_t av2_qlookup(uint32_t q);
extern uint64_t av2_maxq(uint32_t bitdepth);
extern uint64_t av2_get_q(uint32_t qindex, int32_t delta, uint32_t bitdepth);

static const int ac[25] = {64, 40, 41, 43, 44, 45, 47, 48, 49, 51, 52, 54,
                           55, 57, 59, 60, 62, 64, 66, 68, 70, 72, 74, 76,
                           78};

static int failures;

static uint64_t ref_qlookup(uint32_t q)
{
    if (q < 25)
        return (uint64_t)ac[q];
    return (uint64_t)ac[((q - 1) % 24) + 1] << ((q - 1) / 24);
}

static int ref_maxq(uint32_t bd)
{
    if (bd == 8)
        return 255;
    if (bd == 10)
        return 303;
    return 0;
}

static int clip3(int lo, int hi, int v)
{
    return v < lo ? lo : (v > hi ? hi : v);
}

int main(void)
{
    uint32_t q;

    for (q = 0; q < 25; q++)
        if (av2_qlookup(q) != (uint64_t)ac[q]) {
            printf("FAIL base q=%u got=%llu\n", q,
                   (unsigned long long)av2_qlookup(q));
            failures++;
        }

    for (q = 25; q <= 400; q++) {
        uint64_t got = av2_qlookup(q);
        uint64_t want = ref_qlookup(q);
        if (got != want) {
            printf("FAIL extend q=%u got=%llu want=%llu\n", q,
                   (unsigned long long)got, (unsigned long long)want);
            failures++;
        }
    }

    /* Extension boundaries and the 10-bit maximum quantizer. */
    if (av2_qlookup(25) != 80 || av2_qlookup(48) != 156 ||
        av2_qlookup(49) != 160 || av2_qlookup(303) != 245760) {
        printf("FAIL pinned extension values\n");
        failures++;
    }

    for (uint32_t bd = 0; bd <= 12; bd++) {
        uint64_t got = av2_maxq(bd);
        uint64_t want = (uint64_t)ref_maxq(bd);
        if (got != want) {
            printf("FAIL maxq bd=%u got=%llu want=%llu\n", bd,
                   (unsigned long long)got, (unsigned long long)want);
            failures++;
        }
    }

    for (int bd = 8; bd <= 10; bd += 2) {
        int maxq = ref_maxq((uint32_t)bd);
        for (int qindex = 0; qindex <= maxq + 40; qindex += 3) {
            for (int delta = -80; delta <= 80; delta += 7) {
                uint64_t got = av2_get_q((uint32_t)qindex, delta,
                                         (uint32_t)bd);
                uint64_t want;
                if (qindex == 0 && delta <= 0)
                    want = 64;
                else
                    want = ref_qlookup((uint32_t)clip3(1, maxq,
                                                       qindex + delta));
                if (got != want) {
                    printf("FAIL get_q bd=%d qi=%d d=%d got=%llu want=%llu\n",
                           bd, qindex, delta, (unsigned long long)got,
                           (unsigned long long)want);
                    failures++;
                }
            }
        }
    }

    /* Zero-on-unsupported-depth is part of the contract. */
    if (av2_get_q(100, 0, 12) != 0 || av2_get_q(100, 0, 0) != 0) {
        printf("FAIL unsupported bit depth accepted\n");
        failures++;
    }

    if (failures) {
        printf("av2_quant_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("av2_quant_test: base 0..24, extension 25..400, get_q grid OK\n");
    return 0;
}
