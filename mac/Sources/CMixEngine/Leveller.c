// See include/Leveller.h.
#include "Leveller.h"
#include <math.h>
#include <stdatomic.h>

#define BLOCK_SECONDS 0.1   // LOUD_BLOCK_FRAMES at 48 kHz

void LevellerSpeed(int speed, double *tau, double *slew) {
    switch (speed) {
    case LEVEL_SLOW: *tau = 6.0; *slew = 1.0; break;
    case LEVEL_FAST: *tau = 1.0; *slew = 6.0; break;
    default:         *tau = 3.0; *slew = 2.0; break;
    }
}

void LevellerRestart(Leveller *lv) {
    lv->primed = false;
    lv->holding = false;
    lv->estMS = 0;
}

static double lufs(double ms) { return -0.691 + 10.0 * log10(ms); }

static float slewTowards(float cur, float want, double maxStep) {
    float d = want - cur;
    if (d > maxStep) d = (float)maxStep;
    if (d < -maxStep) d = (float)-maxStep;
    return cur + d;
}

float LevellerUpdate(Leveller *lv, const LoudnessMeter *meter, bool on, const LevellerParams *p, uint32_t frames) {
    double tau, slew;
    LevellerSpeed(p->speed, &tau, &slew);
    double step = slew * frames / 48000.0;
    uint64_t total = atomic_load_explicit(&meter->blocks, memory_order_acquire);

    if (!on) {
        lv->wasOn = false;
        lv->holding = false;
        lv->nextBlock = total;
        lv->gainDB = slewTowards(lv->gainDB, 0.0f, step);
        return lv->gainDB;
    }
    if (!lv->wasOn) { LevellerRestart(lv); lv->nextBlock = total; lv->wasOn = true; }
    // Fell far behind (should not happen on the audio thread): skip to now.
    if (lv->nextBlock > total || total - lv->nextBlock > LOUD_RING_BLOCKS / 2) lv->nextBlock = total;

    const double gateMS = pow(10.0, (p->gateLUFS + 0.691) / 10.0);
    const double a = BLOCK_SECONDS / tau;
    for (; lv->nextBlock < total; lv->nextBlock++) {
        uint64_t k = lv->nextBlock;
        if (k < 3) continue;
        // Momentary loudness: the 400 ms ending with this block. The gate opens only when
        // every block in it is above the gate, so the edges of pauses never pull the estimate.
        double mom = 0;
        bool open = true;
        for (int j = 0; j < 4; j++) {
            double b = meter->ring[(k - (uint64_t)j) % LOUD_RING_BLOCKS];
            if (!(b >= gateMS)) open = false;
            mom += b;
        }
        mom *= 0.25;
        if (!open || mom <= 0) { lv->holding = true; continue; }
        lv->holding = false;
        if (!lv->primed) { lv->estMS = mom; lv->primed = true; }
        else lv->estMS += a * (mom - lv->estMS);
    }
    if (lv->primed && !lv->holding) {
        double want = p->targetLUFS - lufs(lv->estMS);
        if (want > p->rangeDB) want = p->rangeDB;
        if (want < -p->rangeDB) want = -p->rangeDB;
        lv->gainDB = slewTowards(lv->gainDB, (float)want, step);
    }
    // A range made smaller while holding still applies.
    if (lv->gainDB > p->rangeDB) lv->gainDB = p->rangeDB;
    if (lv->gainDB < -p->rangeDB) lv->gainDB = -p->rangeDB;
    return lv->gainDB;
}
