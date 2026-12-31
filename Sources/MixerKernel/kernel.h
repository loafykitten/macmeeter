#ifndef MIXER_KERNEL_PRIVATE_H
#define MIXER_KERNEL_PRIVATE_H

#include "MixerKernel.h"
#include <stdatomic.h>

#define MM_HISTORY 65536u    // frames kept per capture, a power of two
#define MM_MAX_TAPS 256u     // longest resampling filter
#define MM_PHASES 256u       // filter positions between two samples
#define MM_MAX_BLOCK 1024u   // frames mixed at once; longer callbacks loop
#define MM_WINDOW 4096u      // history copied at once to resample from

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
    /// MM_HISTORY frames, both channels of each packed together. Atomic, because a reader that is held up can still
    /// be copying a frame when the writer comes round to replace it. It then finds out from `reserved` and drops it.
    _Atomic uint64_t *frames;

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

    // A send asks for the first frame captured after some moment, and the writer answers. The latest question wins,
    // and its answer does for all the earlier ones.
    _Alignas(128) _Atomic uint64_t mark_wanted;
    _Atomic uint64_t mark_time;
    _Atomic uint64_t mark_position;

    // Writer only.
    _Alignas(128) double next_sample_time;
    uint64_t last_callback;
    double latest;
    double lateness;

    _Alignas(128) _Atomic float peak;
    _Atomic uint64_t callbacks;
    _Atomic uint64_t signal_callbacks;
    _Atomic uint64_t last_signal_time;
    _Atomic uint64_t gaps;
    _Atomic int32_t holds;
};

bool mm_capture_clock(const mm_capture *capture, mm_clock *clock);

/// Copy `count` frames of history from `first`. False if any had been replaced by the time the copy was done.
bool mm_capture_copy(const mm_capture *capture, uint64_t first, float *left, float *right, uint32_t count);

/// Ask for the first frame captured after `time`. The answer comes with the block that holds it, whatever the capture's
/// clock does until then.
void mm_capture_mark(mm_capture *capture, uint64_t time);
/// Whether the answer is there. It can be for a later moment, if another send has asked since.
bool mm_capture_marked(const mm_capture *capture, uint64_t time, uint64_t *position);

// MARK: Filter

typedef struct {
    uint32_t taps;
    /// MM_PHASES + 1 rows of `taps` coefficients.
    const float *rows;
} mm_filter;

/// Shared and never freed. Control thread only.
const mm_filter *mm_filter_for(double input_rate, double output_rate);

// MARK: Send

/// Working space for one output's sends, which take turns with it.
typedef struct {
    float window[2][MM_WINDOW];
    float block[2][MM_MAX_BLOCK];
} mm_scratch;

/// Add this send's next frames to the mix. `time` is when the first frame plays, and `ahead` is how many
/// seconds after `now` the whole callback ends.
void mm_send_mix(mm_send *send, float *left, float *right, uint32_t frames, uint64_t time, uint64_t now,
                 double ahead, mm_scratch *scratch);

/// Stop, and never go back to anything captured before the next `mm_send_mix`. It starts again from there.
void mm_send_restart(mm_send *send);

// MARK: Limiter

#define MM_LOOKAHEAD 48u
#define MM_LIMITER_DEQUE 64u // power of two > MM_LOOKAHEAD + 1

typedef struct {
    float history[2][MM_LOOKAHEAD + MM_MAX_BLOCK];
    float envelope[MM_LOOKAHEAD + 1];
    uint64_t min_pos[MM_LIMITER_DEQUE];
    float min_val[MM_LIMITER_DEQUE];
    uint64_t sample;
    uint32_t min_head;
    uint32_t min_tail;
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
