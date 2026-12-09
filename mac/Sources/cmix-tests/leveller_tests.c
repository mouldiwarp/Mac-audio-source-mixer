// Auto level tests (spec/features/plugins-and-balance.md §3, Acceptance 5-7).
#include "Leveller.h"
#include <math.h>
#include <stdio.h>
#include <string.h>

extern int failures;
#define CHECK(c, ...) do { printf((c) ? "ok   " : "FAIL "); printf(__VA_ARGS__); printf("\n"); if (!(c)) failures++; } while (0)

#define CHUNK 256

typedef struct {
    LoudnessMeter meter;
    Leveller lev;
    double phase;
    float maxStep, maxAbs;   // largest gain change per chunk, largest |gain|
} Sim;

static void simInit(Sim *s) { memset(s, 0, sizeof *s); LoudnessReset(&s->meter); }

// Runs `seconds` of a 1 kHz sine at `amp` (0 = silence) through meter + leveller.
static float simRun(Sim *s, double amp, double seconds, bool on, const LevellerParams *p) {
    float l[CHUNK], r[CHUNK];
    int chunks = (int)(seconds * 48000 / CHUNK);
    float g = s->lev.gainDB;
    for (int c = 0; c < chunks; c++) {
        for (int i = 0; i < CHUNK; i++) {
            l[i] = r[i] = (float)(amp * sin(s->phase));
            s->phase += 2 * M_PI * 1000 / 48000;
        }
        LoudnessProcess(&s->meter, l, r, CHUNK);
        float ng = LevellerUpdate(&s->lev, &s->meter, on, p, CHUNK);
        if (fabsf(ng - g) > s->maxStep) s->maxStep = fabsf(ng - g);
        if (fabsf(ng) > s->maxAbs) s->maxAbs = fabsf(ng);
        g = ng;
    }
    return g;
}

void runLevellerTests(void) {
    printf("-- auto level\n");
    LevellerParams p = { -20, -50, 12, LEVEL_NORMAL };
    // A 1 kHz sine at 0.1 peak reads -20.0 LUFS (loudness tests); 10 dB lower is 0.0316.
    Sim a, b;
    simInit(&a); simInit(&b);
    float ga = simRun(&a, 0.1, 15, true, &p), gb = simRun(&b, 0.0316, 15, true, &p);
    double la = -20.0 + ga, lb = -30.0 + gb;
    CHECK(fabs(la + 20) < 1 && fabs(lb + 20) < 1, "10 dB apart, levelled after 15 s: %.2f and %.2f LUFS (target -20)", la, lb);
    CHECK(fabs(la - lb) < 1, "strips within 1 LU of each other (%.2f)", fabs(la - lb));

    float held = simRun(&b, 0, 10, true, &p);
    CHECK(fabsf(held - gb) < 0.01f, "10 s of silence: gain held (%+.2f -> %+.2f dB)", gb, held);
    CHECK(b.lev.holding, "silence reports hold");
    held = simRun(&b, 0.001, 10, true, &p);   // about -60 LUFS, below the -50 gate
    CHECK(fabsf(held - gb) < 0.01f, "noise below the gate: gain held (%+.2f dB)", held);
    float back = simRun(&b, 0.0316, 2, true, &p);
    CHECK(fabsf(back - gb) < 0.5f, "signal returns at the same level: gain stays (%+.2f dB)", back);

    Sim c; simInit(&c);
    float gc = simRun(&c, 0.00562, 20, true, &p);   // about -45 LUFS: wants +25 dB
    CHECK(c.maxAbs <= 12.0f + 1e-4f && fabsf(gc - 12) < 0.01f, "gain limited to the range: %+.2f dB (max %.2f)", gc, c.maxAbs);
    double tau, slew;
    LevellerSpeed(LEVEL_NORMAL, &tau, &slew);
    float allowed = (float)(slew * CHUNK / 48000);
    CHECK(c.maxStep <= allowed * 1.001f, "slew within %.0f dB/s (largest step %.4f dB per %d frames)", slew, c.maxStep, CHUNK);
    CHECK(gc > 11.9f, "reached +12 dB in 20 s at 2 dB/s");

    LevellerParams fast = p; fast.speed = LEVEL_FAST;
    Sim d; simInit(&d);
    float gd = simRun(&d, 0.0316, 3, true, &fast);
    CHECK(fabsf(gd - 10) < 1, "fast speed levels within 3 s (%+.2f dB, want +10)", gd);

    float off = simRun(&c, 0.00562, 7, false, &p);
    CHECK(fabsf(off) < 0.01f, "switched off: gain returns to 0 dB (%+.2f)", off);
}
