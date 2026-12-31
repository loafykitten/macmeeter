#include "kernel.h"
#include <math.h>
#include <pthread.h>
#include <stdlib.h>

// A Kaiser-windowed sinc, tabulated at MM_PHASES positions between samples and interpolated between rows.
// 64 taps keep 20 kHz intact at 48 kHz and put images about 90 dB down.

#define BASE_TAPS 64u
#define KAISER_BETA 9.0

static double bessel_i0(double x) {
    double sum = 1, term = 1;
    for (int k = 1; k < 40; k++) {
        term *= (x / (2 * k)) * (x / (2 * k));
        sum += term;
    }
    return sum;
}

static float *build(uint32_t taps, double cutoff) {
    float *rows = NULL;
    if (posix_memalign((void **)&rows, 128, sizeof(float) * taps * (MM_PHASES + 1)) != 0) return NULL;
    double half = taps / 2.0;
    for (uint32_t phase = 0; phase <= MM_PHASES; phase++) {
        double fraction = (double)phase / MM_PHASES;
        double sum = 0;
        float *row = rows + (size_t)phase * taps;
        double exact[MM_MAX_TAPS];
        for (uint32_t tap = 0; tap < taps; tap++) {
            // Tap `half - 1` sits on the sample before the read position.
            double x = (double)tap - (half - 1) - fraction;
            double t = x / half;
            double window = fabs(t) >= 1 ? 0 : bessel_i0(KAISER_BETA * sqrt(1 - t * t)) / bessel_i0(KAISER_BETA);
            double angle = 2 * M_PI * cutoff * x;
            exact[tap] = 2 * cutoff * (fabs(angle) < 1e-9 ? 1 : sin(angle) / angle) * window;
            sum += exact[tap];
        }
        for (uint32_t tap = 0; tap < taps; tap++) row[tap] = (float)(exact[tap] / sum);
    }
    return rows;
}

typedef struct mm_filter_entry {
    struct mm_filter_entry *next;
    double scale;
    mm_filter filter;
} mm_filter_entry;

const mm_filter *mm_filter_for(double input_rate, double output_rate) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    static mm_filter_entry *entries;

    // Going down in rate, the filter must also remove what the output can't carry.
    double scale = output_rate < input_rate ? output_rate / input_rate : 1;
    uint32_t taps = (uint32_t)ceil(BASE_TAPS / scale / 8) * 8;
    if (taps > MM_MAX_TAPS) taps = MM_MAX_TAPS;

    pthread_mutex_lock(&lock);
    mm_filter_entry *entry = entries;
    while (entry && entry->scale != scale) entry = entry->next;
    if (!entry) {
        entry = malloc(sizeof *entry);
        float *rows = entry ? build(taps, 0.5 * 0.92 * scale) : NULL;
        if (rows) {
            *entry = (mm_filter_entry){ .next = entries, .scale = scale, .filter = { .taps = taps, .rows = rows } };
            entries = entry;
        } else {
            free(entry);
            entry = NULL;
        }
    }
    pthread_mutex_unlock(&lock);
    return entry ? &entry->filter : NULL;
}
