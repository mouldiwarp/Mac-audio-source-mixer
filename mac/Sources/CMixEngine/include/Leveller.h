// Leveller: continuous loudness levelling of one strip, with a gate
// (spec/features/plugins-and-balance.md §3, "Auto level").
//
// It reads the strip's pre-fader LoudnessMeter (100 ms K-weighted blocks) and
// returns a gain in dB that brings the strip towards a common target. While the
// momentary loudness is below the gate, the estimate and the gain hold, so
// pauses and background noise are never turned up. Audio thread only; no
// allocation or locking.
#ifndef LEVELLER_H
#define LEVELLER_H

#include "Loudness.h"
#include <stdbool.h>
#include <stdint.h>

enum { LEVEL_SLOW, LEVEL_NORMAL, LEVEL_FAST };

typedef struct {
    float targetLUFS;   // -30 .. -12
    float gateLUFS;     // -70 .. -20
    float rangeDB;      // 3 .. 24 (gain limited to +/- range)
    int speed;          // LEVEL_SLOW / NORMAL / FAST
} LevellerParams;

typedef struct {
    bool wasOn;
    bool primed;        // the estimate holds real loudness
    bool holding;       // the last block was below the gate
    double estMS;       // running mean-square estimate (open-gate blocks only)
    float gainDB;       // current gain
    uint64_t nextBlock; // next meter block to read
} Leveller;

// Forget the estimate (new source, or levelling switched on). The gain is kept
// and moves from where it is.
void LevellerRestart(Leveller *lv);

// Advances by `frames` 48 kHz frames, after the meter has processed them.
// on = false: the gain returns to 0 dB at the slew rate. Returns the gain (dB).
float LevellerUpdate(Leveller *lv, const LoudnessMeter *meter, bool on, const LevellerParams *p, uint32_t frames);

// Time constant (s) and slew (dB/s) for a speed.
void LevellerSpeed(int speed, double *tauSeconds, double *slewDBPerSecond);

#endif
