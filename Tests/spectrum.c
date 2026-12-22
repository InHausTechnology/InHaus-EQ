// clang -O2 -IInHausEQ/DSP Tests/spectrum.c InHausEQ/DSP/eq_dsp.c -o /tmp/inh-spectrum
#include "eq_dsp.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>

enum { bins = 160, frames = 48000 };
static float input[frames], left[frames], right[frames];

static int band(double hz) {
    return (int)round(log(hz / 20.) / log(1000.) * (bins - 1));
}

int main(void) {
    assert(eq_selftest() == 7);
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000};
    for (int i = 0; i < 6; i++) {
        const double fs = rates[i];
        EQEngine *e = eq_create(fs);
        float spectrum[bins];
        assert(eq_spectrum(e, 1, 20, 20000, spectrum, bins));
        for (int j = 0; j < bins; j++) assert(spectrum[j] == -120);
        for (int j = 0; j < frames; j++) {
            const double t = 2 * M_PI * j / fs;
            input[j] = .2 * (sin(48*t) + sin(72*t));
        }
        eq_process(e, input, input, 1, left, right, 1, frames);
        assert(eq_spectrum(e, 1, 20, 20000, spectrum, bins));
        float separation = fminf(spectrum[band(48)], spectrum[band(72)]) - spectrum[band(60)];
        // A fresh 2 kHz burst should register before 35 ms of samples have arrived.
        int burst = (int)(fs * .034);
        for (int j = 0; j < burst; j++) input[j] = .2 * sin(2*M_PI*2000*j/fs);
        eq_process(e, input, input, 1, left, right, 1, burst);
        assert(eq_spectrum(e, 1, 20, 20000, spectrum, bins));
        for (int j = 0; j < bins; j++) assert(isfinite(spectrum[j]));
        printf("%.0f Hz: bass valley %.1f dB, burst %.1f dBFS\n", fs, separation, spectrum[band(2000)]);
        assert(separation > 10 && spectrum[band(2000)] > -18);
        eq_set_sample_rate(e, 48000);
        assert(eq_scope_position(e) == 0);
        for (int post = 0; post <= 1; ++post) {
            assert(eq_spectrum(e, post, 20, 20000, spectrum, bins));
            for (int j = 0; j < bins; ++j) assert(spectrum[j] == -120);
        }
        eq_destroy(e);
    }
}
