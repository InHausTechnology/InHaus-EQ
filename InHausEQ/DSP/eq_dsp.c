//
//  eq_dsp.c
//  InHausEQ
//
//  Coefficients: RBJ Audio EQ Cookbook (peaking, low shelf, high shelf, Q form).
//  Filters: transposed direct form II, double-precision state.
//
//  Threading:
//  - One UI thread calls the eq_set_* functions.
//  - One audio thread calls eq_process.
//  - The writer and reader each own one slot. An atomic exchange trades
//    either private slot for the mailbox. Unread edits may be coalesced.
//  - Only the audio thread touches live filter banks during playback.
//

#include "eq_dsp.h"

#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define EQ_SLOTS 3
#define EQ_PENDING 4 /* flag above the two slot-index bits */
#define EQ_MASTER_TAU 0.030    /* seconds */
#define EQ_SCOPE_SIZE 65536    /* analyzer ring buffer, power of two, 2 x largest FFT */

typedef struct {
    double b0, b1, b2, a1, a2;
} Biquad;

typedef struct {
    Biquad bq[EQ_MAX_BANDS];
    EQBand band[EQ_MAX_BANDS];   /* what bq was built from; gain 0 when inactive */
    int    active[EQ_MAX_BANDS]; /* 0 = pass straight through */
    int    count;
    double preampLin;
} CoeffSlot;

typedef struct {
    CoeffSlot coeff;
    double z[EQ_MAX_BANDS][2][2];
} FilterBank;

struct EQEngine {
    /* UI-thread state */
    double fs;
    EQBand bands[EQ_MAX_BANDS];
    int    bandCount;
    float  preampDB;

    /* Shared */
    CoeffSlot     slot[EQ_SLOTS];
    atomic_int    mailbox;
    int writerSlot, readerSlot;
    _Atomic float masterTarget;  /* linear */
    _Atomic float inputGain;     /* linear */
    _Atomic double smoothCoef;   /* written only while stopped */

    /* Audio-thread state */
    FilterBank bank[2];
    int current, fadeLeft, fadeLength, started;
    double masterCurrent;
    double limitGain, release;
    int hold, holdLength;

    /* The UI can lag far enough for the writer to wrap during a read. */
    _Atomic float scope[2][EQ_SCOPE_SIZE];
    atomic_uint scopePos;                 /* total samples written */

    /* Analyzer scratch (UI thread only). Twiddles are built once for the largest size;
       smaller FFTs step through them. The window is rebuilt when the size changes. */
    double fftRe[EQ_SPECTRUM_FFT_MAX];
    double fftIm[EQ_SPECTRUM_FFT_MAX];
    double window[EQ_SPECTRUM_FFT_MAX];
    double cosTable[EQ_SPECTRUM_FFT_MAX / 2];
    double sinTable[EQ_SPECTRUM_FFT_MAX / 2];
    int    windowSize;
};

/* ------------------------------------------------------------------ */
/* Helpers                                                             */
/* ------------------------------------------------------------------ */

static double clampd(double v, double lo, double hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static const Biquad kPassthrough = { 1.0, 0.0, 0.0, 0.0, 0.0 };

/* Cleans one band. Returns 0 if the band should not run (off, non-finite, or flat). */
static int sanitize_band(const EQBand *in, double fs, EQBand *out) {
    *out = *in;
    if (!in->enabled) return 0;
    if (!isfinite(in->freqHz) || !isfinite(in->gainDB) || !isfinite(in->q)) return 0;
    if (in->type != EQ_PEAK && in->type != EQ_LOWSHELF && in->type != EQ_HIGHSHELF) return 0;
    out->freqHz = (float)clampd(in->freqHz, 10.0, 0.45 * fs);
    out->gainDB = (float)clampd(in->gainDB, -24.0, 24.0);
    out->q      = (float)clampd(in->q, 0.1, 10.0);
    if (fabs(out->gainDB) < 0.001) return 0; /* 0 dB = no change; skip the work */
    return 1;
}

static Biquad make_biquad(const EQBand *b, double fs) {
    const double A     = pow(10.0, (double)b->gainDB / 40.0);
    const double w0    = 2.0 * M_PI * (double)b->freqHz / fs;
    const double cw    = cos(w0);
    const double alpha = sin(w0) / (2.0 * (double)b->q);
    double b0, b1, b2, a0, a1, a2;

    if (b->type == EQ_LOWSHELF) {
        const double sa = 2.0 * sqrt(A) * alpha;
        b0 =        A * ((A + 1.0) - (A - 1.0) * cw + sa);
        b1 =  2.0 * A * ((A - 1.0) - (A + 1.0) * cw);
        b2 =        A * ((A + 1.0) - (A - 1.0) * cw - sa);
        a0 =             (A + 1.0) + (A - 1.0) * cw + sa;
        a1 = -2.0 *     ((A - 1.0) + (A + 1.0) * cw);
        a2 =             (A + 1.0) + (A - 1.0) * cw - sa;
    } else if (b->type == EQ_HIGHSHELF) {
        const double sa = 2.0 * sqrt(A) * alpha;
        b0 =        A * ((A + 1.0) + (A - 1.0) * cw + sa);
        b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cw);
        b2 =        A * ((A + 1.0) + (A - 1.0) * cw - sa);
        a0 =             (A + 1.0) - (A - 1.0) * cw + sa;
        a1 =  2.0 *     ((A - 1.0) - (A + 1.0) * cw);
        a2 =             (A + 1.0) - (A - 1.0) * cw - sa;
    } else { /* EQ_PEAK */
        b0 = 1.0 + alpha * A;
        b1 = -2.0 * cw;
        b2 = 1.0 - alpha * A;
        a0 = 1.0 + alpha / A;
        a1 = -2.0 * cw;
        a2 = 1.0 - alpha / A;
    }

    Biquad q = { b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0 };
    if (!isfinite(q.b0) || !isfinite(q.b1) || !isfinite(q.b2) ||
        !isfinite(q.a1) || !isfinite(q.a2)) {
        return kPassthrough;
    }
    return q;
}

static double preamp_linear(float preampDB) {
    if (!isfinite(preampDB)) return 1.0;
    return pow(10.0, clampd(preampDB, -30.0, 12.0) / 20.0);
}

/* Fills one coefficient slot from the engine's stored bands. UI thread only. */
static void build_slot(const EQEngine *e, CoeffSlot *s) {
    s->count = e->bandCount;
    s->preampLin = preamp_linear(e->preampDB);
    for (int i = 0; i < EQ_MAX_BANDS; i++) {
        EQBand clean;
        if (i < e->bandCount && sanitize_band(&e->bands[i], e->fs, &clean)) {
            s->bq[i] = make_biquad(&clean, e->fs);
            s->active[i] = 1;
            s->band[i] = clean;
        } else {
            s->bq[i] = kPassthrough;
            s->active[i] = 0;
            s->band[i] = i < e->bandCount ? e->bands[i] : (EQBand){0};
            s->band[i].gainDB = 0;
        }
    }
}

static double smoothing_coef(double fs) {
    return 1.0 - exp(-1.0 / (EQ_MASTER_TAU * fs));
}

static void reset_audio(EQEngine *e) {
    memset(e->bank, 0, sizeof(e->bank));
    e->bank[0].coeff = e->slot[0];
    e->current = e->started = e->fadeLeft = e->hold = 0;
    e->fadeLength = (int)fmax(1, round(.015 * e->fs));
    e->holdLength = (int)round(.030 * e->fs);
    e->release = 1 - exp(-1 / (.080 * e->fs));
    e->limitGain = 1;
}

/* ------------------------------------------------------------------ */
/* Lifecycle                                                           */
/* ------------------------------------------------------------------ */

EQEngine *eq_create(double sampleRate) {
    if (!(sampleRate > 0.0) || !isfinite(sampleRate)) sampleRate = 48000.0;
    EQEngine *e = (EQEngine *)calloc(1, sizeof(EQEngine));
    if (!e) return NULL;
    e->fs = sampleRate;
    e->bandCount = 0;
    e->preampDB = 0.0f;
    for (int s = 0; s < EQ_SLOTS; s++) build_slot(e, &e->slot[s]);
    e->writerSlot = 1;
    e->readerSlot = 2;
    atomic_init(&e->mailbox, 0);
    reset_audio(e);
    atomic_init(&e->masterTarget, 1.0f);
    atomic_init(&e->inputGain, 1.0f);
    for (int i = 0; i < EQ_SCOPE_SIZE; ++i) {
        atomic_init(&e->scope[0][i], 0);
        atomic_init(&e->scope[1][i], 0);
    }
    atomic_init(&e->smoothCoef, smoothing_coef(sampleRate));
    e->masterCurrent = 1.0;
    atomic_init(&e->scopePos, 0u);
    for (int k = 0; k < EQ_SPECTRUM_FFT_MAX / 2; k++) {
        e->cosTable[k] = cos(2.0 * M_PI * k / EQ_SPECTRUM_FFT_MAX);
        e->sinTable[k] = sin(2.0 * M_PI * k / EQ_SPECTRUM_FFT_MAX);
    }
    e->windowSize = 0;   /* built on first use */
    return e;
}

void eq_destroy(EQEngine *e) {
    free(e);
}

/* ------------------------------------------------------------------ */
/* UI thread                                                           */
/* ------------------------------------------------------------------ */

int eq_set_bands(EQEngine *e, const EQBand *bands, int count, float preampDB) {
    if (!e) return 0;
    if (!bands || count < 0) count = 0;
    if (count > EQ_MAX_BANDS) count = EQ_MAX_BANDS;

    if (count > 0) memcpy(e->bands, bands, sizeof(EQBand) * (size_t)count);
    e->bandCount = count;
    e->preampDB = preampDB;

    build_slot(e, &e->slot[e->writerSlot]);
    e->writerSlot = atomic_exchange(&e->mailbox, e->writerSlot | EQ_PENDING) & ~EQ_PENDING;
    return 1;
}

void eq_set_sample_rate(EQEngine *e, double sampleRate) {
    if (!e || !(sampleRate > 0.0) || !isfinite(sampleRate)) return;
    e->fs = sampleRate;
    /* The old history belongs to a different stream and possibly a different clock. */
    for (int i = 0; i < EQ_SCOPE_SIZE; ++i) {
        atomic_store_explicit(&e->scope[0][i], 0, memory_order_relaxed);
        atomic_store_explicit(&e->scope[1][i], 0, memory_order_relaxed);
    }
    atomic_store_explicit(&e->scopePos, 0, memory_order_release);
    for (int s = 0; s < EQ_SLOTS; s++) build_slot(e, &e->slot[s]);
    atomic_store(&e->smoothCoef, smoothing_coef(sampleRate));
    reset_audio(e);
    e->masterCurrent = (double)atomic_load(&e->masterTarget);
}

void eq_set_master_gain_db(EQEngine *e, float db) {
    if (!e || isnan(db)) return;
    const double lin = db == -INFINITY ? 0.0 : pow(10.0, clampd(db, -120.0, 18.1) / 20.0);
    atomic_store(&e->masterTarget, (float)lin);
}

void eq_set_input_gain(EQEngine *e, float linear) {
    if (!e) return;
    if (!isfinite(linear)) linear = 1.0f;
    atomic_store(&e->inputGain, (float)clampd(linear, 1.0, 8.0));
}

// Rotate numerator and denominator by exp(jw) before squaring to avoid
// cancellation near DC at high sample rates.
static double magnitude_db(Biquad q, double c, double s) {
    double nr = (q.b0 + q.b2) * c + q.b1, ni = (q.b0 - q.b2) * s;
    double dr = (1 + q.a2) * c + q.a1, di = (1 - q.a2) * s;
    double num = nr * nr + ni * ni, den = dr * dr + di * di;
    return num > 0 && den > 0 ? 10 * log10(num / den) : 0;
}

double eq_response_db(const EQBand *bands, int count, float preampDB,
                      double sampleRate, double freqHz) {
    if (!(sampleRate > 0.0) || !isfinite(sampleRate)) return 0.0;
    if (!bands || count < 0) count = 0;
    if (count > EQ_MAX_BANDS) count = EQ_MAX_BANDS;

    const double f  = clampd(freqHz, 1.0, 0.4999 * sampleRate);
    const double w  = 2.0 * M_PI * f / sampleRate;
    double db = 20.0 * log10(preamp_linear(preampDB));
    for (int i = 0; i < count; i++) {
        EQBand clean;
        if (sanitize_band(&bands[i], sampleRate, &clean))
            db += magnitude_db(make_biquad(&clean, sampleRate), cos(w), sin(w));
    }
    return db;
}

// UI thread only. Scan the combined curve, including the exact centers of
// narrow peaks and the endpoints for shelves. This estimates steady-state
// headroom, not a bound on transients or subsequent volume boosts.
float eq_auto_preamp_db(const EQBand *bands, int count, float requested, double fs) {
    if (!isfinite(fs) || fs <= 0) fs = 48000;
    Biquad filters[EQ_MAX_BANDS];
    double centers[EQ_MAX_BANDS];
    int n = 0;
    for (int i = 0; bands && i < count && i < EQ_MAX_BANDS; ++i) {
        EQBand clean;
        if (!sanitize_band(&bands[i], fs, &clean)) continue;
        centers[n] = clean.freqHz;
        filters[n++] = make_biquad(&clean, fs);
    }
    double peak = 0;
    for (int i = -n; n && i <= 1024; ++i) {
        double hz = i < 0 ? centers[-i - 1] :
                    i == 0 ? 0 : 5 * pow(fs / 10, (i - 1) / 1023.0);
        double w = 2 * M_PI * hz / fs, c = cos(w), s = sin(w), db = 0;
        for (int j = 0; j < n; ++j) db += magnitude_db(filters[j], c, s);
        peak = fmax(peak, db);
    }
    return (float)clampd(fmin(requested, -peak), -30, 0);
}

/* ------------------------------------------------------------------ */
/* Audio thread                                                        */
/* ------------------------------------------------------------------ */

/* True for a small gain move on the same filter, like one step of a slider drag. */
static int small_change(const EQBand *a, const EQBand *b) {
    return a->type == b->type && a->freqHz == b->freqHz && a->q == b->q &&
           fabsf(a->gainDB - b->gainDB) <= 3.0f;
}

static void receive_edit(EQEngine *e) {
    if (e->fadeLeft || !(atomic_load(&e->mailbox) & EQ_PENDING)) return;
    e->readerSlot = atomic_exchange(&e->mailbox, e->readerSlot) & ~EQ_PENDING;
    FilterBank *old = &e->bank[e->current];
    FilterBank *next = &e->bank[1 - e->current];
    next->coeff = e->slot[e->readerSlot];
    // Keep filter history through small gain moves, so low bands stay settled while a
    // slider is dragged. After a larger change (a new profile, a reset) the old history
    // would ring loudly: start that filter and those after it clean, and let them warm
    // up during the crossfade.
    int keep = 1;
    for (int i = 0; i < EQ_MAX_BANDS; ++i) {
        if (!small_change(&old->coeff.band[i], &next->coeff.band[i])) keep = 0;
        if (keep && old->coeff.active[i]) memcpy(next->z[i], old->z[i], sizeof(next->z[i]));
        else memset(next->z[i], 0, sizeof(next->z[i]));
    }
    e->current = 1 - e->current;
    if (e->started) e->fadeLeft = e->fadeLength;
}

static inline double filtered(FilterBank *bank, int ch, double x) {
    for (int b = 0; b < bank->coeff.count; ++b) {
        if (!bank->coeff.active[b]) continue;
        const Biquad *q = &bank->coeff.bq[b];
        double *z = bank->z[b][ch];
        double y = q->b0 * x + z[0];
        z[0] = q->b1 * x - q->a1 * y + z[1];
        z[1] = q->b2 * x - q->a2 * y;
        x = y;
    }
    // Apply the linear preamp here so preamp edits share the filter fade
    // without changing the history of the biquads.
    return x * bank->coeff.preampLin;
}

// Decaying filters otherwise reach denormal numbers in silence, which are very slow on Intel.
static void flush_tiny_state(FilterBank *bank) {
    double *z = &bank->z[0][0][0];
    for (int i = 0; i < EQ_MAX_BANDS * 4; ++i) if (fabs(z[i]) < 1e-30) z[i] = 0;
}

void eq_process(EQEngine *e,
                const float *inL, const float *inR, int inStride,
                float *outL, float *outR, int outStride, int frames) {
    if (!e || !inL || !inR || !outL || !outR || frames <= 0) return;
    if (inStride < 1) inStride = 1;
    if (outStride < 1) outStride = 1;

    const float inGain = atomic_load(&e->inputGain);
    const unsigned scopeStart = atomic_load_explicit(&e->scopePos, memory_order_relaxed);
    const unsigned scopeMask = EQ_SCOPE_SIZE - 1;

    receive_edit(e);
    e->started = 1;
    FilterBank *current = &e->bank[e->current];
    FilterBank *previous = &e->bank[1 - e->current];
    const double target = (double)atomic_load(&e->masterTarget);
    // Fade to digital silence in about 25 ms while retaining normal volume smoothing.
    const double coef = atomic_load(&e->smoothCoef) * (target == 0 ? 20.0 : 1.0);
    const int mono = outL == outR;
    double g = e->masterCurrent;
    int bad = 0;

    for (int i = 0; i < frames; i++) {
        const double left = (double)inL[i * inStride] * inGain;
        const double right = (double)inR[i * inStride] * inGain;
        double yl = filtered(current, 0, left);
        double yr = filtered(current, 1, right);
        if (e->fadeLeft) {
            const double t = (double)e->fadeLeft-- / e->fadeLength;
            const double mix = t * t * (3 - 2 * t);
            yl += mix * (filtered(previous, 0, left) - yl);
            yr += mix * (filtered(previous, 1, right) - yr);
        }
        g += (target - g) * coef;
        if (fabs(target - g) < (target == 0 ? 1e-7 : 1e-12)) g = target;
        yl *= g;
        yr *= g;

        // Stereo-linked sample peak limiter. No lookahead or gain reduction
        // until overload. Hold across bass cycles, then release gradually.
        const double peak = fmax(fabs(yl), fabs(yr));
        if (peak > 1 && peak * e->limitGain >= 1) {
            e->limitGain = 1 / peak;
            e->hold = e->holdLength;
        } else if (e->hold) {
            --e->hold;
        } else if (e->limitGain < 1) {
            e->limitGain += (1 - e->limitGain) * e->release;
            if (1 - e->limitGain < 1e-8) e->limitGain = 1;
            if (peak * e->limitGain > 1) {
                e->limitGain = 1 / peak;
                e->hold = e->holdLength;
            }
        }
        yl *= e->limitGain;
        yr *= e->limitGain;
        if (mono) yl = yr = 0.5 * (yl + yr);
        const int finite = isfinite(yl) && isfinite(yr);
        if (!finite) bad = 1;
        outL[i * outStride] = (float)yl;
        outR[i * outStride] = (float)yr;

        const unsigned slot = (scopeStart + (unsigned)i) & scopeMask;
        const double before = 0.5 * ((double)inL[i * inStride] + (double)inR[i * inStride]) * (double)inGain;
        atomic_store_explicit(&e->scope[0][slot], isfinite(before) ? (float)before : 0.0f, memory_order_relaxed);
        atomic_store_explicit(&e->scope[1][slot], finite ? (float)(0.5 * (yl + yr)) : 0.0f, memory_order_relaxed);
    }
    atomic_store_explicit(&e->scopePos, scopeStart + (unsigned)frames, memory_order_release);

    flush_tiny_state(current);
    flush_tiny_state(previous);

    if (bad) {
        /* Something non-finite got in: silence this buffer and start clean. */
        for (int i = 0; i < frames; i++) {
            outL[i * outStride] = 0.0f;
            outR[i * outStride] = 0.0f;
        }
        for (int k = 0; k < 2; ++k) memset(e->bank[k].z, 0, sizeof(e->bank[k].z));
        e->limitGain = 1;
        e->hold = 0;
        g = target;
    }
    e->masterCurrent = isfinite(g) ? g : target;
}

/* ------------------------------------------------------------------ */
/* Spectrum analyzer (UI thread)                                       */
/* ------------------------------------------------------------------ */

unsigned eq_scope_position(const EQEngine *e) {
    return e ? atomic_load_explicit(&((EQEngine *)e)->scopePos, memory_order_acquire) : 0u;
}

double eq_get_sample_rate(const EQEngine *e) {
    return e ? e->fs : 0.0;
}

/* Keep bass bins about 5–6 Hz apart across standard music rates. */
static int spectrum_size(double fs) {
    int n = EQ_SPECTRUM_FFT;
    while (n < EQ_SPECTRUM_FFT_MAX && fs / n > 6.0) n <<= 1;
    return n;
}

/* In-place iterative radix-2 FFT of length n (a power of two, <= EQ_SPECTRUM_FFT_MAX).
   cosT/sinT hold the twiddles for EQ_SPECTRUM_FFT_MAX. */
static void fft_inplace(double *re, double *im, int n, const double *cosT, const double *sinT) {
    for (int i = 1, j = 0; i < n; i++) {
        int bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            double t = re[i]; re[i] = re[j]; re[j] = t;
            t = im[i]; im[i] = im[j]; im[j] = t;
        }
    }
    for (int len = 2; len <= n; len <<= 1) {
        const int half = len >> 1;
        const int step = EQ_SPECTRUM_FFT_MAX / len;
        for (int i = 0; i < n; i += len) {
            for (int k = 0; k < half; k++) {
                const double wr = cosT[k * step];
                const double wi = -sinT[k * step];
                const int a = i + k, b = a + half;
                const double vr = re[b] * wr - im[b] * wi;
                const double vi = re[b] * wi + im[b] * wr;
                re[b] = re[a] - vr;
                im[b] = im[a] - vi;
                re[a] += vr;
                im[a] += vi;
            }
        }
    }
}

static void spectrum_pass(EQEngine *e, int which, unsigned pos, int n,
                          double fs, double minHz, double ratio, float *outDB, int points,
                          int bass) {
    /* Both passes end at the same sample and share a periodic Hann table. */
    const int stride = e->windowSize / n;
    const unsigned start = pos - (unsigned)n;
    const unsigned mask = EQ_SCOPE_SIZE - 1;
    for (int i = 0; i < n; i++) {
        e->fftRe[i] = (double)e->scope[which][(start + (unsigned)i) & mask] * e->window[i * stride];
        e->fftIm[i] = 0.0;
    }
    fft_inplace(e->fftRe, e->fftIm, n, e->cosTable, e->sinTable);

    /* Amplitude per bin, scaled so a full-scale sine reads 1.0 (Hann sum = n/2). */
    const double scale = 2.0 / (n * 0.5);
    const double binHz = fs / n;
    const int lastBin = n / 2 - 1;
    const double halfStep = sqrt(ratio);

    for (int p = 0; p < points; p++) {
        const double center = minHz * pow(ratio, p);
        if (bass && center >= 400.0) break;
        if (!bass && center <= 180.0) continue;
        const double lo = center / halfStep, hi = center * halfStep;
        int kLo = (int)ceil(lo / binHz), kHi = (int)floor(hi / binHz);
        if (kLo < 1) kLo = 1;
        if (kHi > lastBin) kHi = lastBin;

        double amp = 0.0;
        if (kLo <= kHi) {
            for (int k = kLo; k <= kHi; k++) {   /* several bins in this band: take the loudest */
                const double m = sqrt(e->fftRe[k] * e->fftRe[k] + e->fftIm[k] * e->fftIm[k]);
                if (m > amp) amp = m;
            }
        } else {                                  /* band narrower than a bin: interpolate */
            double kf = center / binHz;
            if (kf < 1.0) kf = 1.0;
            if (kf > lastBin) kf = lastBin;
            const int k0 = (int)kf;
            const int k1 = k0 < lastBin ? k0 + 1 : k0;
            const double t = kf - k0;
            const double m0 = sqrt(e->fftRe[k0] * e->fftRe[k0] + e->fftIm[k0] * e->fftIm[k0]);
            const double m1 = sqrt(e->fftRe[k1] * e->fftRe[k1] + e->fftIm[k1] * e->fftIm[k1]);
            amp = m0 + (m1 - m0) * t;
        }
        double db = 20.0 * log10(amp * scale + 1e-12);
        if (!isfinite(db) || db < -120.0) db = -120.0;
        if (!bass && center < 400.0) {
            /* Crossfade in power, so a transient in one window stays visible. */
            const double t = (center - 180.0) / 220.0;
            db = 10.0 * log10((1.0 - t) * pow(10.0, outDB[p] / 10.0) + t * pow(10.0, db / 10.0));
        }
        outDB[p] = (float)db;
    }
}

int eq_spectrum(EQEngine *e, int post, double minHz, double maxHz, float *outDB, int points) {
    if (!e || !outDB || points <= 0) return 0;
    const int which = post ? 1 : 0;
    const double fs = e->fs;
    if (!(minHz > 0.0) || !(maxHz > minHz) || !(fs > 0.0)) return 0;

    const int n = spectrum_size(fs);
    if (e->windowSize != n) {
        for (int i = 0; i < n; i++) {
            e->window[i] = 0.5 - 0.5 * cos(2.0 * M_PI * i / n);   /* periodic Hann */
        }
        e->windowSize = n;
    }

    const double ratio = pow(maxHz / minHz, 1.0 / (points > 1 ? points - 1 : 1));
    const unsigned pos = atomic_load_explicit(&e->scopePos, memory_order_acquire);
    if (minHz < 400.0) spectrum_pass(e, which, pos, n, fs, minHz, ratio, outDB, points, 1);
    if (maxHz >= 180.0) spectrum_pass(e, which, pos, n / 4, fs, minHz, ratio, outDB, points, 0);
    return 1;
}

/* ------------------------------------------------------------------ */
/* Self-test                                                           */
/* ------------------------------------------------------------------ */

static void fill_sine(float *buf, int n, double freq, double fs, double amp) {
    for (int i = 0; i < n; i++) buf[i] = (float)(amp * sin(2.0 * M_PI * freq * i / fs));
}

static double rms(const float *buf, int from, int to) {
    double sum = 0.0;
    for (int i = from; i < to; i++) sum += (double)buf[i] * (double)buf[i];
    return sqrt(sum / (double)(to - from));
}

static int report(const char *name, int ok, double value) {
    printf("eq_selftest: %-34s %s (%.4f)\n", name, ok ? "PASS" : "FAIL", value);
    return ok ? 1 : 0;
}

int eq_selftest(void) {
    const double fs = 48000.0;
    const int n = 48000;
    float *in  = (float *)malloc(sizeof(float) * (size_t)n);
    float *out = (float *)malloc(sizeof(float) * (size_t)n);
    float *out2 = (float *)malloc(sizeof(float) * (size_t)n);
    if (!in || !out || !out2) {
        free(in); free(out); free(out2);
        printf("eq_selftest: out of memory\n");
        return 0;
    }
    int passed = 0;
    const EQBand peak = { EQ_PEAK, 1000.0f, 6.0f, 1.41f, 1 };

    /* a. no bands: output equals input */
    {
        EQEngine *e = eq_create(fs);
        fill_sine(in, n, 1000.0, fs, 1.0);
        eq_process(e, in, in, 1, out, out2, 1, n);
        double worst = 0.0;
        for (int i = 0; i < n; i++) {
            const double d = fabs((double)out[i] - (double)in[i]);
            if (d > worst) worst = d;
        }
        passed += report("a. flat = untouched", worst == 0, worst);
        eq_destroy(e);
    }

    /* b. response of +6 dB peak at 1 kHz */
    {
        const double at1k  = eq_response_db(&peak, 1, 0.0f, fs, 1000.0);
        const double at100 = eq_response_db(&peak, 1, 0.0f, fs, 100.0);
        const int ok = fabs(at1k - 6.0) <= 0.05 && fabs(at100) <= 0.5;
        passed += report("b. curve: +6 dB at 1k, ~0 at 100", ok, at1k);
    }

    /* c. measured gain through the engine */
    {
        EQEngine *e = eq_create(fs);
        eq_set_bands(e, &peak, 1, 0.0f);
        fill_sine(in, n, 1000.0, fs, 0.1);
        eq_process(e, in, in, 1, out, out2, 1, n);
        const double gainDB = 20.0 * log10(rms(out, n / 2, n) / rms(in, n / 2, n));
        passed += report("c. measured gain at 1 kHz", fabs(gainDB - 6.0) <= 0.2, gainDB);
        eq_destroy(e);
    }

    /* d. NaN band is ignored; a NaN input sample doesn't poison later audio */
    {
        EQEngine *e = eq_create(fs);
        EQBand bad = peak;
        bad.q = NAN;
        eq_set_bands(e, &bad, 1, 0.0f);
        fill_sine(in, n, 1000.0, fs, 0.5);
        eq_process(e, in, in, 1, out, out2, 1, n);
        int finite = 1;
        for (int i = 0; i < n; i++) if (!isfinite(out[i]) || !isfinite(out2[i])) finite = 0;

        eq_set_bands(e, &peak, 1, 0.0f);
        in[0] = NAN;
        eq_process(e, in, in, 1, out, out2, 1, 512);       /* poisoned buffer */
        fill_sine(in, n, 1000.0, fs, 0.5);
        eq_process(e, in, in, 1, out, out2, 1, n);         /* must be clean again */
        double peakOut = 0.0;
        for (int i = 0; i < n; i++) {
            if (!isfinite(out[i])) finite = 0;
            if (fabs(out[i]) > peakOut) peakOut = fabs(out[i]);
        }
        passed += report("d. NaN never reaches the output", finite && peakOut > 0.1, peakOut);
        eq_destroy(e);
    }

    /* e. +12 dB master on a loud sine stays within full scale */
    {
        EQEngine *e = eq_create(fs);
        eq_set_master_gain_db(e, 12.0f);
        fill_sine(in, n, 1000.0, fs, 0.5);
        eq_process(e, in, in, 1, out, out2, 1, n);
        double worst = 0.0;
        for (int i = 0; i < n; i++) if (fabs(out[i]) > worst) worst = fabs(out[i]);
        passed += report("e. limiter keeps |out| <= 1.0", worst == 1.0, worst);
        eq_destroy(e);
    }

    /* f. analyzer: a -12 dBFS 1 kHz sine reads about -12 before the EQ and about -6 after +6 dB */
    {
        EQEngine *e = eq_create(fs);
        eq_set_bands(e, &peak, 1, 0.0f);
        fill_sine(in, n, 1000.0, fs, 0.25);
        eq_process(e, in, in, 1, out, out2, 1, n);
        float before[200], after[200];
        eq_spectrum(e, 0, 20.0, 20000.0, before, 200);
        eq_spectrum(e, 1, 20.0, 20000.0, after, 200);
        int peakIndex = 0;
        for (int i = 1; i < 200; i++) if (after[i] > after[peakIndex]) peakIndex = i;
        const double peakHz = 20.0 * pow(1000.0, peakIndex / 199.0);
        float beforePeak = -200.0f;
        for (int i = 0; i < 200; i++) if (before[i] > beforePeak) beforePeak = before[i];
        int ok = fabs(peakHz - 1000.0) < 60.0
              && fabs(after[peakIndex] - (-6.02)) <= 1.0
              && fabs(beforePeak - (-12.04)) <= 1.0
              && after[0] < -80.0f;
        eq_destroy(e);

        /* Same check at 192 kHz (bigger FFT). */
        const double hiFs = 192000.0;
        e = eq_create(hiFs);
        eq_set_bands(e, &peak, 1, 0.0f);
        fill_sine(in, n, 1000.0, hiFs, 0.25);
        eq_process(e, in, in, 1, out, out2, 1, n);
        eq_spectrum(e, 1, 20.0, 20000.0, after, 200);
        int hiIndex = 0;
        for (int i = 1; i < 200; i++) if (after[i] > after[hiIndex]) hiIndex = i;
        const double hiHz = 20.0 * pow(1000.0, hiIndex / 199.0);
        ok = ok && fabs(hiHz - 1000.0) < 60.0
                && fabs(after[hiIndex] - (-6.02)) <= 1.0
                && after[0] < -80.0f;
        eq_destroy(e);
        passed += report("f. analyzer sees the EQ change", ok, after[hiIndex]);
    }

    /* g. mute, rebuild while muted, then restore a half-volume signal */
    {
        EQEngine *e = eq_create(fs);
        for (int i = 0; i < n; i++) in[i] = 0.25f;
        eq_set_master_gain_db(e, -INFINITY);
        eq_process(e, in, in, 1, out, out2, 1, 2048);
        int ok = out[0] > 0 && out[2047] == 0 && out2[2047] == 0;
        eq_set_sample_rate(e, 96000);
        eq_process(e, in, in, 1, out, out2, 1, 512);
        ok = ok && out[0] == 0 && out2[511] == 0;
        eq_set_master_gain_db(e, -6.0206f);
        eq_process(e, in, in, 1, out, out2, 1, n);
        ok = ok && fabs(out[n - 1] - 0.125) < 0.0001;
        passed += report("g. mute, rate change and restore", ok, out[n - 1]);
        eq_destroy(e);
    }

    free(in); free(out); free(out2);
    printf("eq_selftest: %d/7 passed\n", passed);
    return passed;
}
