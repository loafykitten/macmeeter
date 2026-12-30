#ifndef MIXER_KERNEL_PRIVATE_H
#define MIXER_KERNEL_PRIVATE_H

#include "MixerKernel.h"
#include <stdatomic.h>

#define MM_HISTORY 65536u    // frames kept per capture, a power of two
#define MM_MAX_TAPS 256u     // longest resampling filter
#define MM_PHASES 256u       // filter positions between two samples
#define MM_MAX_BLOCK 1024u   // frames mixed at once; longer callbacks loop

// MARK: Clock

/// Maps a capture's frame positions to host time.
typedef struct {
    uint64_t position;
    uint64_t host_time;
    double ticks_per_frame;
    /// Frames per callback, and the longest recent wait between a block ending and arriving.
    double block;
    double lateness;
} mm_clock;

struct mm_capture {
    double rate;
    mm_channel left, right;
    // Each channel holds MM_HISTORY frames, then repeats the first MM_MAX_TAPS, so any filter window is contiguous.
    float *samples[2];

    /// Frames ready to read, and frames written once the callback in progress ends. History older than
    /// `reserved - MM_HISTORY` may already be changing, so readers check it again after they copy.
    _Alignas(128) _Atomic uint64_t written;
    _Atomic uint64_t reserved;
    /// The first frame since the source last stopped. Nothing before it belongs to what plays now.
    _Atomic uint64_t fresh_from;
    // A sequence lock. The writer never waits. A reader that loses the race keeps its last copy.
    _Atomic uint32_t sequence;
    _Atomic uint64_t clock_position;
    _Atomic uint64_t clock_host_time;
    _Atomic double clock_ticks_per_frame;
    _Atomic double clock_block;
    _Atomic double clock_lateness;

    // Writer only.
    _Alignas(128) double next_sample_time;
    uint64_t last_callback;
    double lateness;

    _Alignas(128) _Atomic float peak;
    _Atomic uint64_t callbacks;
    _Atomic uint64_t signal_callbacks;
    _Atomic uint64_t last_signal_time;
    _Atomic uint64_t gaps;
};

bool mm_capture_clock(const mm_capture *capture, mm_clock *clock);

/// Whether frames from `first` on were still intact after a reader finished with them.
static inline bool mm_capture_kept(const mm_capture *capture, uint64_t first) {
    atomic_thread_fence(memory_order_acquire);
    return atomic_load_explicit(&capture->reserved, memory_order_relaxed) - first <= MM_HISTORY;
}

// MARK: Filter

typedef struct {
    uint32_t taps;
    /// MM_PHASES + 1 rows of `taps` coefficients.
    const float *rows;
} mm_filter;

/// Shared and never freed. Control thread only.
const mm_filter *mm_filter_for(double input_rate, double output_rate);

// MARK: Send

/// Add this send's next frames to the mix. `time` is when the first frame plays, and `ahead` is how many
/// seconds after `now` the whole callback ends.
void mm_send_mix(mm_send *send, float *left, float *right, uint32_t frames, uint64_t time, uint64_t now,
                 double ahead);

// MARK: Limiter

#define MM_LOOKAHEAD 48u

typedef struct {
    float history[2][MM_LOOKAHEAD + MM_MAX_BLOCK];
    float required[MM_LOOKAHEAD + 1];
    float envelope[MM_LOOKAHEAD + 1];
    uint32_t index;
    uint32_t engaged;
    float gain;
    float release;
} mm_limiter;

void mm_limiter_init(mm_limiter *limiter, double sample_rate);
/// Limit both channels to full scale in place, delayed by MM_LOOKAHEAD. Exact below full scale.
void mm_limiter_process(mm_limiter *limiter, float *left, float *right, uint32_t frames, float peak);

// MARK: Helpers

static inline void mm_raise_peak(_Atomic float *peak, float value) {
    // The reader swaps in 0. Losing one race costs one meter reading.
    if (value > atomic_load_explicit(peak, memory_order_relaxed)) {
        atomic_store_explicit(peak, value, memory_order_relaxed);
    }
}

static inline void mm_count(_Atomic uint64_t *counter, uint64_t amount) {
    // One writer each, so a plain load and store is enough.
    atomic_store_explicit(counter, atomic_load_explicit(counter, memory_order_relaxed) + amount,
                          memory_order_relaxed);
}

#endif
