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
    /// Times the gain has been set to 0. A mute can come and go between two callbacks.
    _Atomic uint32_t mutes;

    // Audio thread only.
    _Alignas(128) uint64_t position;
    double fraction;
    double delay;       // capture frames between the capture's clock and this read position
    double correction;  // integral part of the drift correction, in capture frames per second
    double extra;       // safety added after dropouts, in capture frames
    uint64_t starved_at;
    uint64_t waiting_after;  // frames the capture had written when this send last stopped
    uint64_t played;         // everything before this has been played or passed over, and must not come back
    // Nothing captured before this moment may be heard, because the send was off or muted then. The capture says which
    // frame that is.
    uint64_t opened_time;
    uint64_t opened_at;
    bool marked;
    uint32_t mutes_seen;
    // While it fades out: the first frame that may have been captured after it was muted.
    uint64_t muted_from;
    bool closing;
    // When this callback began, and what had been captured by then and by the one before. One callback can ask for
    // several blocks.
    uint64_t now;
    uint64_t written;
    uint64_t written_before;
    float gain;
    float fade;
    bool open;               // on, and not silenced
    bool opening;            // turned up, but not open yet
    uint64_t turned_up;      // when the callback that saw it began
    bool waiting;            // for the capture to write something more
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
    if (gain == 0) atomic_fetch_add_explicit(&send->mutes, 1, memory_order_relaxed);
    atomic_store_explicit(&send->target, gain, memory_order_release);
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

typedef float mm_float4 __attribute__((ext_vector_type(4)));

static inline mm_float4 load4(const float *values) {
    mm_float4 vector;
    memcpy(&vector, values, sizeof vector);
    return vector;
}

static inline float sum4(mm_float4 v) {
    return (v.x + v.y) + (v.z + v.w);
}

#define FP_SHIFT 40
#define FP_PHASE_SHIFT 32
#define FP_SCALE 1099511627776.0         // 2^40
#define FP_BLEND_SCALE (1.0f / 4294967296.0f)

/// Both channels at one position between samples, unrolled by 16 taps with 4 independent accumulators per channel.
static inline void interpolate_one(const mm_filter *filter, const float *left, const float *right,
                                   uint32_t phase, float blend, float *out_left, float *out_right) {
    const uint32_t taps = filter->taps;
    const float *row = filter->rows + (size_t)phase * taps;
    const float *next = row + taps;
    mm_float4 sl0 = 0, sl1 = 0, sl2 = 0, sl3 = 0;
    mm_float4 sr0 = 0, sr1 = 0, sr2 = 0, sr3 = 0;
    uint32_t tap = 0;
    for (; tap + 16 <= taps; tap += 16) {
        mm_float4 low0 = load4(row + tap);
        mm_float4 w0 = low0 + (load4(next + tap) - low0) * blend;
        sl0 += load4(left + tap) * w0;
        sr0 += load4(right + tap) * w0;

        mm_float4 low1 = load4(row + tap + 4);
        mm_float4 w1 = low1 + (load4(next + tap + 4) - low1) * blend;
        sl1 += load4(left + tap + 4) * w1;
        sr1 += load4(right + tap + 4) * w1;

        mm_float4 low2 = load4(row + tap + 8);
        mm_float4 w2 = low2 + (load4(next + tap + 8) - low2) * blend;
        sl2 += load4(left + tap + 8) * w2;
        sr2 += load4(right + tap + 8) * w2;

        mm_float4 low3 = load4(row + tap + 12);
        mm_float4 w3 = low3 + (load4(next + tap + 12) - low3) * blend;
        sl3 += load4(left + tap + 12) * w3;
        sr3 += load4(right + tap + 12) * w3;
    }
    if (tap < taps) {
        mm_float4 low0 = load4(row + tap);
        mm_float4 w0 = low0 + (load4(next + tap) - low0) * blend;
        sl0 += load4(left + tap) * w0;
        sr0 += load4(right + tap) * w0;

        mm_float4 low1 = load4(row + tap + 4);
        mm_float4 w1 = low1 + (load4(next + tap + 4) - low1) * blend;
        sl1 += load4(left + tap + 4) * w1;
        sr1 += load4(right + tap + 4) * w1;
    }
    *out_left = sum4((sl0 + sl1) + (sl2 + sl3));
    *out_right = sum4((sr0 + sr1) + (sr2 + sr3));
}

/// Four consecutive output samples sharing the same filter phase, reusing the filter table loads across all four.
static inline void interpolate4_same_phase(const mm_filter *filter, uint32_t phase,
                                           const float *l0, const float *l1, const float *l2, const float *l3,
                                           const float *r0, const float *r1, const float *r2, const float *r3,
                                           float b0, float b1, float b2, float b3,
                                           float out_l[4], float out_r[4]) {
    const uint32_t taps = filter->taps;
    const float *row = filter->rows + (size_t)phase * taps;
    const float *next = row + taps;
    mm_float4 sl0 = 0, sl1 = 0, sl2 = 0, sl3 = 0;
    mm_float4 sr0 = 0, sr1 = 0, sr2 = 0, sr3 = 0;
    for (uint32_t tap = 0; tap < taps; tap += 4) {
        mm_float4 low = load4(row + tap);
        mm_float4 diff = load4(next + tap) - low;
        mm_float4 w = low + diff * b0;
        sl0 += load4(l0 + tap) * w;
        sr0 += load4(r0 + tap) * w;
        w = low + diff * b1;
        sl1 += load4(l1 + tap) * w;
        sr1 += load4(r1 + tap) * w;
        w = low + diff * b2;
        sl2 += load4(l2 + tap) * w;
        sr2 += load4(r2 + tap) * w;
        w = low + diff * b3;
        sl3 += load4(l3 + tap) * w;
        sr3 += load4(r3 + tap) * w;
    }
    out_l[0] = sum4(sl0);
    out_r[0] = sum4(sr0);
    out_l[1] = sum4(sl1);
    out_r[1] = sum4(sr1);
    out_l[2] = sum4(sl2);
    out_r[2] = sum4(sr2);
    out_l[3] = sum4(sl3);
    out_r[3] = sum4(sr3);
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
        send->waiting_after = written;
        send->waiting = true;
    }
    uint64_t passed = ran_dry ? written : send->position;
    if (passed > send->played) send->played = passed;
    send->running = false;
    send->fade = 0;
    atomic_store_explicit(&send->reported_running, false, memory_order_relaxed);
}

void mm_send_restart(mm_send *send) {
    send->open = false;
    send->opening = false;
    send->closing = false;
    send->running = false;
    // It is silent from here on, so there is nothing to fade out.
    send->gain = 0;
    send->fade = 0;
    send->starved_at = 0;
    atomic_store_explicit(&send->reported_running, false, memory_order_relaxed);
}

/// Open a send that has been turned up, and begin with what is captured from this moment on. What came before was meant
/// to stay unheard, and that includes what is still on its way here.
///
/// The moment has to come after it was turned up, but a callback that was held up can see that before it seems to have
/// happened. So wait for the next one. Returns whether it is open.
static bool open_send(mm_send *send, uint64_t now, uint32_t mutes) {
    if (!send->opening || mutes != send->mutes_seen) {
        send->opening = true;
        send->mutes_seen = mutes;
        send->turned_up = now;
        return false;
    }
    if (now == send->turned_up) return false;
    send->opening = false;
    send->open = true;
    send->marked = false;
    send->opened_time = now;
    mm_capture_mark(send->capture, now);
    return true;
}

/// Finish a callback. A send that has faded out closes at once. What is captured from here on counts as muted, even if
/// it is turned up again before the next callback.
static void finish(mm_send *send, float target, uint32_t mutes) {
    if (target == 0 && send->gain == 0) {
        mm_send_restart(send);
        send->mutes_seen = mutes;
    }
    atomic_store_explicit(&send->current_gain, send->gain, memory_order_relaxed);
}

/// Choose where to read from so the capture's next block always lands before it is needed.
static bool start_running(mm_send *send, float target, uint32_t frames, double clock_now, double ahead, uint64_t now,
                          uint64_t written) {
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
    if (start < fmax(fresh, (double)send->opened_at) + send->filter->taps || start < oldest || start < (double)send->played) return false;
    // If the capture is running later than it is known to, this block isn't all there yet.
    if (start + frames * send->nominal + send->filter->taps / 2.0 + 1 > (double)written) return false;
    send->position = (uint64_t)start;
    send->fraction = start - (double)send->position;
    send->correction = 0;
    send->fade = 0;
    // It starts from silence, so there is nothing to fade down from if it was turned down meanwhile.
    if (send->gain > target) send->gain = target;
    send->running = true;
    send->waiting = false;
    mm_count(&send->starts, 1);
    atomic_store_explicit(&send->reported_delay, send->delay / rate, memory_order_relaxed);
    atomic_store_explicit(&send->reported_running, true, memory_order_relaxed);
    return true;
}

void mm_send_mix(mm_send *send, float *left, float *right, uint32_t frames, uint64_t time, uint64_t now,
                 double ahead, mm_scratch *scratch) {
    // Read before the target, so that everything here was captured before any mute that isn't seen yet.
    uint64_t written = atomic_load_explicit(&send->capture->written, memory_order_acquire);
    if (now != send->now) {
        send->now = now;
        send->written_before = send->written;
        send->written = written;
    }
    float target = atomic_load_explicit(&send->target, memory_order_acquire);
    uint32_t mutes = atomic_load_explicit(&send->mutes, memory_order_relaxed);
    // Muted since the last callback, if only for a moment. Fade out all the way before opening again.
    if (send->open && mutes != send->mutes_seen) target = 0;
    if (target == 0 && send->gain == 0) {
        finish(send, target, mutes);
        return;
    }

    mm_capture *capture = send->capture;
    bool has_clock = mm_capture_clock(capture, &send->clock) || send->clock.ticks_per_frame > 0;
    float step = (float)(1 / (RAMP_SECONDS * send->output_rate));
    if (!send->open && !open_send(send, now, mutes)) return;
    if (!send->marked) send->marked = mm_capture_marked(capture, send->opened_time, &send->opened_at);
    if (!has_clock || !send->marked) {
        send->gain = approach(send->gain, target, step * frames);
        finish(send, target, mutes);
        return;
    }

    const mm_clock *clock = &send->clock;
    double rate = capture->rate;
    double clock_now = (double)clock->position + ((double)(int64_t)(time - clock->host_time)) / clock->ticks_per_frame;

    if (target > 0) {
        send->closing = false;
    } else if (!send->closing) {
        // It was muted some time after the last callback, so only what had arrived by then is sure to come from before.
        send->closing = true;
        send->muted_from = send->written_before;
    }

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
    bool delivered = !send->waiting || written != send->waiting_after;
    bool current = delivered && ((double)(int64_t)(now - clock->host_time)) / clock->ticks_per_frame <
        clock->block * 3 + clock->lateness + 0.050 * rate;
    if (!send->running && !(current && start_running(send, target, frames, clock_now, ahead, now, written))) {
        send->gain = approach(send->gain, target, step * frames);
        finish(send, target, mutes);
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
    bool direct = false;
    uint64_t step_fp = (uint64_t)llround(ratio * FP_SCALE);
    if (send->closing) {
        // Fade within what was captured before the mute. With small buffers that is less than a whole ramp.
        double left_to_play = floor(((double)send->muted_from - half - 1 - (double)position - fraction) / ratio);
        if (left_to_play < 1) gain = 0;
        else if (gain > step * left_to_play) step = gain / (float)left_to_play;
    }
    // Resample from a private copy, a window at a time. The history can change at any moment.
    for (uint32_t done = 0; done < ready;) {
        uint32_t count = (uint32_t)((MM_WINDOW - filter->taps - 2) / ratio);
        if (count > ready - done) count = ready - done;
        if (count == 0) count = 1;
        uint64_t pos_fp = (uint64_t)(fraction * FP_SCALE);
        uint32_t span = (uint32_t)((pos_fp + (uint64_t)(count - 1) * step_fp) >> FP_SHIFT) + filter->taps;
        uint64_t base = position;
        if (span > MM_WINDOW ||
            !mm_capture_copy(capture, base - half + 1, scratch->window[0], scratch->window[1], span)) {
            kept = false;
            break;
        }
        const float *win_l = scratch->window[0];
        const float *win_r = scratch->window[1];
        if (done == 0 && count == ready && gain == target && fade == 1.0f && !starved) {
            direct = true;
            uint32_t i = 0;
            while (i + 4 <= count) {
                uint64_t p0_fp = pos_fp;
                uint64_t p1_fp = p0_fp + step_fp;
                uint64_t p2_fp = p1_fp + step_fp;
                uint64_t p3_fp = p2_fp + step_fp;
                uint32_t ph0 = (uint32_t)((p0_fp >> FP_PHASE_SHIFT) & (MM_PHASES - 1));
                uint32_t ph1 = (uint32_t)((p1_fp >> FP_PHASE_SHIFT) & (MM_PHASES - 1));
                uint32_t ph2 = (uint32_t)((p2_fp >> FP_PHASE_SHIFT) & (MM_PHASES - 1));
                uint32_t ph3 = (uint32_t)((p3_fp >> FP_PHASE_SHIFT) & (MM_PHASES - 1));
                if (ph0 == ph1 && ph0 == ph2 && ph0 == ph3) {
                    float ol[4], or_[4];
                    interpolate4_same_phase(
                        filter, ph0,
                        win_l + (size_t)(p0_fp >> FP_SHIFT), win_l + (size_t)(p1_fp >> FP_SHIFT),
                        win_l + (size_t)(p2_fp >> FP_SHIFT), win_l + (size_t)(p3_fp >> FP_SHIFT),
                        win_r + (size_t)(p0_fp >> FP_SHIFT), win_r + (size_t)(p1_fp >> FP_SHIFT),
                        win_r + (size_t)(p2_fp >> FP_SHIFT), win_r + (size_t)(p3_fp >> FP_SHIFT),
                        (float)(uint32_t)p0_fp * FP_BLEND_SCALE, (float)(uint32_t)p1_fp * FP_BLEND_SCALE,
                        (float)(uint32_t)p2_fp * FP_BLEND_SCALE, (float)(uint32_t)p3_fp * FP_BLEND_SCALE,
                        ol, or_
                    );
                    left[i] += ol[0] * gain;
                    right[i] += or_[0] * gain;
                    left[i + 1] += ol[1] * gain;
                    right[i + 1] += or_[1] * gain;
                    left[i + 2] += ol[2] * gain;
                    right[i + 2] += or_[2] * gain;
                    left[i + 3] += ol[3] * gain;
                    right[i + 3] += or_[3] * gain;
                    pos_fp = p3_fp + step_fp;
                    i += 4;
                    continue;
                }
                float l, r;
                interpolate_one(filter, win_l + (size_t)(p0_fp >> FP_SHIFT), win_r + (size_t)(p0_fp >> FP_SHIFT),
                                ph0, (float)(uint32_t)p0_fp * FP_BLEND_SCALE, &l, &r);
                left[i] += l * gain;
                right[i] += r * gain;
                pos_fp = p1_fp;
                i++;
            }
            for (; i < count; i++) {
                size_t offset = (size_t)(pos_fp >> FP_SHIFT);
                uint32_t ph = (uint32_t)((pos_fp >> FP_PHASE_SHIFT) & (MM_PHASES - 1));
                float l, r;
                interpolate_one(filter, win_l + offset, win_r + offset, ph, (float)(uint32_t)pos_fp * FP_BLEND_SCALE,
                                &l, &r);
                left[i] += l * gain;
                right[i] += r * gain;
                pos_fp += step_fp;
            }
        } else {
            for (uint32_t i = done; i < done + count; i++) {
                size_t offset = (size_t)(pos_fp >> FP_SHIFT);
                uint32_t ph = (uint32_t)((pos_fp >> FP_PHASE_SHIFT) & (MM_PHASES - 1));
                float l, r;
                interpolate_one(filter, win_l + offset, win_r + offset, ph, (float)(uint32_t)pos_fp * FP_BLEND_SCALE,
                                &l, &r);
                gain = approach(gain, target, step);
                if (starved && i >= fade_from) {
                    fade = fmaxf(0, fade - 1.0f / (float)(ready - fade_from));
                } else if (fade < 1) {
                    fade = fminf(1, fade + 1.0f / FADE_FRAMES);
                }
                scratch->block[0][i] = l * gain * fade;
                scratch->block[1][i] = r * gain * fade;
                pos_fp += step_fp;
            }
        }
        double advance = fraction + (double)count * ratio;
        uint64_t whole = (uint64_t)advance;
        position += whole;
        fraction = advance - (double)whole;
        done += count;
    }
    if (kept) {
        if (!direct) {
            for (uint32_t i = 0; i < ready; i++) {
                left[i] += scratch->block[0][i];
                right[i] += scratch->block[1][i];
            }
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
    finish(send, target, mutes);
}
