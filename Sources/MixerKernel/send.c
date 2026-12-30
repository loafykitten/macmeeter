#include "kernel.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define FADE_FRAMES 128u          // fade in after a start, and out before a dropout
#define RAMP_SECONDS 0.010        // time for a gain change from 0 to 1
#define MAX_CORRECTION 0.005      // most the resampler may bend the rate to follow a clock
#define RESYNC_SECONDS 0.040      // further out than this, jump instead of bending
#define SPARE_SECONDS 0.002       // room for a callback that runs late
#define MAX_EXTRA_SECONDS 0.100   // most delay added after repeated dropouts

// A critically damped loop at 0.1 Hz. Slow enough that a frame of jitter bends the pitch by 26 ppm.
#define LOOP_RATE (2 * M_PI * 0.1)

struct mm_send {
    mm_capture *capture;
    const mm_filter *filter;
    double output_rate;
    double nominal;   // capture frames per output frame
    _Atomic float target;

    // Audio thread only.
    _Alignas(128) uint64_t position;
    double fraction;
    double delay;       // capture frames between the capture's clock and this read position
    double correction;  // integral part of the drift correction, in capture frames per second
    double extra;       // safety added after dropouts, in capture frames
    uint64_t starved_at;
    uint64_t starved_after;  // frames the capture had written when this send ran out
    uint64_t played;         // everything before this has been played or passed over, and must not come back
    float gain;
    float fade;
    bool running;
    mm_clock clock;

    // Written by the audio thread, read anywhere.
    _Alignas(128) _Atomic float current_gain;
    _Atomic uint64_t dropouts;
    _Atomic uint64_t starts;
    _Atomic double reported_delay;
    _Atomic double drift;
    _Atomic bool reported_running;
};

mm_send *mm_send_create(mm_capture *capture, double output_rate) {
    if (!(output_rate >= 1000 && output_rate <= 1000000)) return NULL;
    const mm_filter *filter = mm_filter_for(capture->rate, output_rate);
    mm_send *send = NULL;
    if (!filter || posix_memalign((void **)&send, 128, sizeof *send) != 0) return NULL;
    memset(send, 0, sizeof *send);
    send->capture = capture;
    send->filter = filter;
    send->output_rate = output_rate;
    send->nominal = capture->rate / output_rate;
    return send;
}

void mm_send_free(mm_send *send) { free(send); }

void mm_send_set_gain(mm_send *send, float gain) {
    if (!(gain >= 0)) gain = 0;
    atomic_store_explicit(&send->target, gain, memory_order_relaxed);
}

bool mm_send_is_silent(const mm_send *send) {
    return atomic_load_explicit(&send->target, memory_order_relaxed) == 0 &&
        atomic_load_explicit(&send->current_gain, memory_order_relaxed) == 0;
}

mm_send_stats mm_send_get_stats(const mm_send *send) {
    return (mm_send_stats){
        .dropouts = atomic_load_explicit(&send->dropouts, memory_order_relaxed),
        .starts = atomic_load_explicit(&send->starts, memory_order_relaxed),
        .delay = atomic_load_explicit(&send->reported_delay, memory_order_relaxed),
        .drift_ppm = atomic_load_explicit(&send->drift, memory_order_relaxed),
        .running = atomic_load_explicit(&send->reported_running, memory_order_relaxed),
    };
}

typedef float mm_float8 __attribute__((ext_vector_type(8)));

static inline mm_float8 load8(const float *values) {
    mm_float8 vector;
    memcpy(&vector, values, sizeof vector);
    return vector;
}

static inline float sum8(mm_float8 v) {
    __typeof__(v.lo) a = v.lo + v.hi;
    __typeof__(a.lo) b = a.lo + a.hi;
    return b.x + b.y;
}

/// Both channels at one position between samples.
static inline void interpolate(const mm_filter *filter, const float *left, const float *right, double fraction,
                               float *out_left, float *out_right) {
    double scaled = fraction * MM_PHASES;
    uint32_t phase = (uint32_t)scaled;
    float blend = (float)(scaled - phase);
    const float *row = filter->rows + (size_t)phase * filter->taps;
    const float *next = row + filter->taps;
    mm_float8 sum_left = 0, sum_right = 0;
    for (uint32_t tap = 0; tap < filter->taps; tap += 8) {
        mm_float8 low = load8(row + tap);
        mm_float8 weight = low + (load8(next + tap) - low) * blend;
        sum_left += load8(left + tap) * weight;
        sum_right += load8(right + tap) * weight;
    }
    *out_left = sum8(sum_left);
    *out_right = sum8(sum_right);
}

static inline float approach(float value, float target, float step) {
    if (value < target) {
        value += step;
        return value > target ? target : value;
    }
    value -= step;
    return value < target ? target : value;
}

/// `written` is how much had been captured. When a send runs dry it passes over the little it couldn't use yet, or
/// that would turn up as a blip once the source returns.
static void stop_running(mm_send *send, uint64_t now, uint64_t written, bool ran_dry) {
    if (send->running) {
        send->starved_at = now;
        send->starved_after = written;
    }
    uint64_t passed = ran_dry ? written : send->position;
    if (passed > send->played) send->played = passed;
    send->running = false;
    send->fade = 0;
    atomic_store_explicit(&send->reported_running, false, memory_order_relaxed);
}

/// Choose where to read from so the capture's next block always lands before it is needed.
static bool start_running(mm_send *send, double clock_now, double ahead, uint64_t now, uint64_t written) {
    const mm_clock *clock = &send->clock;
    double rate = send->capture->rate;
    if (send->starved_at != 0) {
        double waited = (double)(now - send->starved_at) / mm_host_ticks_per_second();
        // The source kept running, so that was a dropout and not an app going quiet. Leave more room.
        if (waited < 0.25) {
            mm_count(&send->dropouts, 1);
            double limit = MAX_EXTRA_SECONDS * rate;
            send->extra += clock->block / 2 + 16;
            if (send->extra > limit) send->extra = limit;
        }
        send->starved_at = 0;
    }
    double lateness = clock->lateness > 0 ? clock->lateness : 0;
    send->delay = ahead * rate + clock->block + lateness + send->filter->taps / 2.0 + 1 + SPARE_SECONDS * rate +
        send->extra;
    double start = clock_now - send->delay;
    double oldest = (double)written - MM_HISTORY + MM_HISTORY / 4 + MM_MAX_TAPS;
    // Wait until the whole filter window lies in audio from since the source last started.
    double fresh = (double)atomic_load_explicit(&send->capture->fresh_from, memory_order_relaxed);
    if (start < fresh + send->filter->taps || start < oldest || start < (double)send->played) return false;
    send->position = (uint64_t)start;
    send->fraction = start - (double)send->position;
    send->correction = 0;
    send->fade = 0;
    send->running = true;
    mm_count(&send->starts, 1);
    atomic_store_explicit(&send->reported_delay, send->delay / rate, memory_order_relaxed);
    atomic_store_explicit(&send->reported_running, true, memory_order_relaxed);
    return true;
}

void mm_send_mix(mm_send *send, float *left, float *right, uint32_t frames, uint64_t time, uint64_t now,
                 double ahead, mm_scratch *scratch) {
    float target = atomic_load_explicit(&send->target, memory_order_relaxed);
    if (target == 0 && send->gain == 0) {
        // Nothing to hear. Start from the clock again when there is.
        if (send->position > send->played) send->played = send->position;
        send->running = false;
        send->starved_at = 0;
        atomic_store_explicit(&send->reported_running, false, memory_order_relaxed);
        atomic_store_explicit(&send->current_gain, 0, memory_order_relaxed);
        return;
    }

    mm_capture *capture = send->capture;
    bool has_clock = mm_capture_clock(capture, &send->clock) || send->clock.ticks_per_frame > 0;
    uint64_t written = atomic_load_explicit(&capture->written, memory_order_acquire);
    float step = (float)(1 / (RAMP_SECONDS * send->output_rate));
    if (!has_clock) {
        send->gain = approach(send->gain, target, step * frames);
        atomic_store_explicit(&send->current_gain, send->gain, memory_order_relaxed);
        return;
    }

    const mm_clock *clock = &send->clock;
    double rate = capture->rate;
    double clock_now = (double)clock->position + ((double)(int64_t)(time - clock->host_time)) / clock->ticks_per_frame;

    double ratio = send->nominal;
    if (send->running) {
        double error = clock_now - ((double)send->position + send->fraction) - send->delay;
        if (fabs(error) > RESYNC_SECONDS * rate) {
            stop_running(send, now, written, false);
        } else {
            double seconds = frames / send->output_rate;
            double limit = MAX_CORRECTION * rate;
            send->correction = fmin(fmax(send->correction + LOOP_RATE * LOOP_RATE * error * seconds, -limit), limit);
            double bend = fmin(fmax(send->correction + 2 * LOOP_RATE * error, -limit), limit);
            ratio *= 1 + bend / rate;
            atomic_store_explicit(&send->drift, send->correction / rate * 1e6, memory_order_relaxed);
        }
    }
    // After running out, wait for the source to deliver again instead of replaying what it left behind.
    bool delivered = send->starved_at == 0 || written != send->starved_after;
    bool current = delivered && ((double)(int64_t)(now - clock->host_time)) / clock->ticks_per_frame <
        clock->block * 3 + clock->lateness + 0.050 * rate;
    if (!send->running && !(current && start_running(send, clock_now, ahead, now, written))) {
        send->gain = approach(send->gain, target, step * frames);
        atomic_store_explicit(&send->current_gain, send->gain, memory_order_relaxed);
        return;
    }

    // Count how many output frames the captured audio can cover.
    const mm_filter *filter = send->filter;
    uint32_t half = filter->taps / 2;
    double reach = (double)written - half - 1 - (double)send->position - send->fraction;
    uint32_t ready = reach < 0 ? 0 : (uint32_t)fmin(reach / ratio + 1, frames);
    bool starved = ready < frames;
    uint32_t fade_from = starved && ready > FADE_FRAMES ? ready - FADE_FRAMES : 0;

    uint64_t position = send->position;
    double fraction = send->fraction;
    float gain = send->gain;
    float fade = send->fade;
    bool kept = true;
    // Resample from a private copy, a window at a time. The history can change at any moment.
    for (uint32_t done = 0; done < ready;) {
        uint32_t count = (uint32_t)((MM_WINDOW - filter->taps - 1) / ratio);
        if (count > ready - done) count = ready - done;
        if (count == 0) count = 1;
        uint32_t span = (uint32_t)(fraction + (count - 1) * ratio) + filter->taps;
        uint64_t base = position;
        if (span > MM_WINDOW ||
            !mm_capture_copy(capture, base - half + 1, scratch->window[0], scratch->window[1], span)) {
            kept = false;
            break;
        }
        for (uint32_t i = done; i < done + count; i++) {
            size_t offset = (size_t)(position - base);
            float l, r;
            interpolate(filter, scratch->window[0] + offset, scratch->window[1] + offset, fraction, &l, &r);
            gain = approach(gain, target, step);
            if (starved && i >= fade_from) {
                fade = fmaxf(0, fade - 1.0f / (float)(ready - fade_from));
            } else if (fade < 1) {
                fade = fminf(1, fade + 1.0f / FADE_FRAMES);
            }
            scratch->block[0][i] = l * gain * fade;
            scratch->block[1][i] = r * gain * fade;
            fraction += ratio;
            uint64_t whole = (uint64_t)fraction;
            position += whole;
            fraction -= (double)whole;
        }
        done += count;
    }
    if (kept) {
        for (uint32_t i = 0; i < ready; i++) {
            left[i] += scratch->block[0][i];
            right[i] += scratch->block[1][i];
        }
    } else {
        // This thread was held up so long that the history changed underneath it. Drop the block and start again.
        starved = true;
        fade = 0;
    }
    send->position = position;
    send->fraction = fraction;
    send->gain = gain;
    send->fade = fade;
    if (starved) stop_running(send, now, written, kept);
    atomic_store_explicit(&send->current_gain, gain, memory_order_relaxed);
}
