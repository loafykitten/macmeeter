#include "kernel.h"
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define MM_MASK (MM_HISTORY - 1)
#define MAX_LATE_SECONDS 0.4       // most to allow for callbacks that run late, or
#define MAX_LATE (MM_HISTORY / 3)  // this many frames, to stay well within the history
#define MAX_GAP (MM_HISTORY / 8)  // longest gap to fill, in frames

static double ticks_per_second;

static void read_timebase(void) {
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    ticks_per_second = 1e9 * base.denom / base.numer;
}

double mm_host_ticks_per_second(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, read_timebase);
    return ticks_per_second;
}

mm_capture *mm_capture_create(double sample_rate, mm_channel left, mm_channel right) {
    if (!(sample_rate >= 1000 && sample_rate <= 1000000) || left.stride == 0 || right.stride == 0) return NULL;
    mm_capture *capture = NULL;
    if (posix_memalign((void **)&capture, 128, sizeof *capture) != 0) return NULL;
    memset(capture, 0, sizeof *capture);
    capture->rate = sample_rate;
    capture->left = left;
    capture->right = right;
    capture->next_sample_time = -1;
    atomic_store(&capture->clock_ticks_per_frame, mm_host_ticks_per_second() / sample_rate);
    capture->frames = calloc(MM_HISTORY, sizeof *capture->frames);
    if (!capture->frames) {
        mm_capture_free(capture);
        return NULL;
    }
    return capture;
}

void mm_capture_free(mm_capture *capture) {
    if (!capture) return;
    free(capture->frames);
    free(capture);
}

void mm_capture_hold(mm_capture *capture) { atomic_fetch_add(&capture->holds, 1); }

void mm_capture_release(mm_capture *capture) { atomic_fetch_sub(&capture->holds, 1); }

double mm_capture_sample_rate(const mm_capture *capture) { return capture->rate; }

/// Say which history is about to be replaced, before replacing it.
static void reserve(mm_capture *capture, uint64_t end) {
    atomic_store_explicit(&capture->reserved, end, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
}

static inline uint64_t pack(float left, float right) {
    float pair[2] = { left, right };
    uint64_t frame;
    memcpy(&frame, pair, sizeof frame);
    return frame;
}

static inline float usable(float sample) {
    // False for NaN and infinity too.
    return fabsf(sample) <= 64.0f ? sample : 0;
}

/// Add frames to history, replacing anything that isn't a usable sample. With no input, add silence.
/// Returns the highest level.
static float store(mm_capture *capture, uint64_t position, const float *left, const float *right, uint32_t frames) {
    float peak = 0;
    for (uint32_t i = 0; i < frames; i++) {
        float l = left ? usable(left[(size_t)i * capture->left.stride]) : 0;
        float r = right ? usable(right[(size_t)i * capture->right.stride]) : 0;
        peak = fmaxf(peak, fmaxf(fabsf(l), fabsf(r)));
        atomic_store_explicit(&capture->frames[(position + i) & MM_MASK], pack(l, r), memory_order_relaxed);
    }
    return peak;
}

static inline void copy_frames(const _Atomic uint64_t *src, float *left, float *right, uint32_t count) {
    for (uint32_t i = 0; i < count; i++) {
        uint64_t frame = atomic_load_explicit(&src[i], memory_order_relaxed);
        float pair[2];
        memcpy(pair, &frame, sizeof pair);
        left[i] = pair[0];
        right[i] = pair[1];
    }
}

bool mm_capture_copy(const mm_capture *capture, uint64_t first, float *left, float *right, uint32_t count) {
    uint32_t start = (uint32_t)(first & MM_MASK);
    uint32_t first_part = MM_HISTORY - start;
    if (first_part > count) first_part = count;
    copy_frames(capture->frames + start, left, right, first_part);
    if (count > first_part) {
        copy_frames(capture->frames, left + first_part, right + first_part, count - first_part);
    }
    atomic_thread_fence(memory_order_acquire);
    return atomic_load_explicit(&capture->reserved, memory_order_relaxed) - first <= MM_HISTORY;
}

static const float *locate(const AudioBufferList *list, mm_channel channel, uint32_t *frames) {
    if (channel.buffer >= list->mNumberBuffers) return NULL;
    const AudioBuffer *buffer = &list->mBuffers[channel.buffer];
    // Another number of channels means that the device has changed, and the one to read may be somewhere else now.
    if (!buffer->mData || channel.offset >= channel.stride || buffer->mNumberChannels != channel.stride) return NULL;
    uint32_t available = buffer->mDataByteSize / (uint32_t)sizeof(float) / channel.stride;
    if (available < *frames) *frames = available;
    return (const float *)buffer->mData + channel.offset;
}

void mm_capture_mark(mm_capture *capture, uint64_t time) {
    uint64_t wanted = atomic_load_explicit(&capture->mark_wanted, memory_order_relaxed);
    while (wanted < time && !atomic_compare_exchange_weak(&capture->mark_wanted, &wanted, time)) {}
}

bool mm_capture_marked(const mm_capture *capture, uint64_t time, uint64_t *position) {
    if (atomic_load_explicit(&capture->mark_time, memory_order_acquire) < time) return false;
    // This may already be the answer to a later question. It is further on then, which is on the safe side.
    *position = atomic_load_explicit(&capture->mark_position, memory_order_relaxed);
    return true;
}

/// Answer if this block, which begins at `position`, goes on after the moment in question. Every block before it was
/// delivered before anyone asked, or ended too early.
static void answer_mark(mm_capture *capture, uint64_t position, uint64_t host_time, double ticks_per_frame,
                        uint32_t frames) {
    uint64_t wanted = atomic_load(&capture->mark_wanted);
    if (wanted == atomic_load_explicit(&capture->mark_time, memory_order_relaxed)) return;
    double before = ceil((double)(int64_t)(wanted - host_time) / ticks_per_frame);
    if (before >= frames) return;
    if (before > 0) position += (uint64_t)before;
    atomic_store_explicit(&capture->mark_position, position, memory_order_relaxed);
    atomic_store_explicit(&capture->mark_time, wanted, memory_order_release);
}

void mm_capture_process(mm_capture *capture, const AudioBufferList *input, const AudioTimeStamp *time, uint64_t now) {
    mm_count(&capture->callbacks, 1);
    if (atomic_load(&capture->holds) > 0) return;
    uint32_t frames = MM_HISTORY / 4;
    const float *left = locate(input, capture->left, &frames);
    const float *right = locate(input, capture->right, &frames);
    if (!left || !right || frames == 0) return;

    uint64_t written = atomic_load_explicit(&capture->written, memory_order_relaxed);
    double ticks_per_frame = mm_host_ticks_per_second() / capture->rate;
    if ((time->mFlags & kAudioTimeStampRateScalarValid) && time->mRateScalar > 0.9 && time->mRateScalar < 1.1) {
        ticks_per_frame *= time->mRateScalar;
    }

    double missing = 0;
    if (time->mFlags & kAudioTimeStampSampleTimeValid) {
        if (capture->next_sample_time >= 0) missing = time->mSampleTime - capture->next_sample_time;
        capture->next_sample_time = time->mSampleTime + frames;
    }
    double idle = capture->last_callback == 0 ? 0 : (double)(int64_t)(now - capture->last_callback) / ticks_per_frame;
    capture->last_callback = now;
    if (missing < 0 || missing > MAX_GAP || idle > MAX_GAP + frames) {
        // The source stopped and came back, or its clock was reset. Keep the two stretches of audio apart.
        mm_count(&capture->gaps, 1);
        atomic_store_explicit(&capture->fresh_from, written, memory_order_relaxed);
        capture->latest = capture->lateness = 0;
    } else if (missing >= 1) {
        // Fill a short gap with silence, so later audio keeps its place on the clock.
        mm_count(&capture->gaps, 1);
        reserve(capture, written + (uint32_t)missing);
        store(capture, written, NULL, NULL, (uint32_t)missing);
        written += (uint32_t)missing;
    }

    reserve(capture, written + frames);
    float peak = store(capture, written, left, right, frames);
    mm_raise_peak(&capture->peak, peak);
    if (peak > 0) {
        mm_count(&capture->signal_callbacks, 1);
        atomic_store_explicit(&capture->last_signal_time, now, memory_order_relaxed);
    }

    uint64_t host_time = (time->mFlags & kAudioTimeStampHostTimeValid)
        ? time->mHostTime
        : now - (uint64_t)(frames * ticks_per_frame);
    answer_mark(capture, written, host_time, ticks_per_frame, frames);
    double lateness = ((double)(int64_t)(now - host_time)) / ticks_per_frame - frames;
    lateness = fmin(fmax(0, lateness), fmin(MAX_LATE_SECONDS * capture->rate, MAX_LATE));
    // Allow for the second latest callback of the last few seconds. A single one, as after a stall, says nothing about
    // those to come, and neither do the blocks it held up, which arrive all at once. A device that is always late soon has
    // two.
    bool is_catching_up = idle < frames / 2.0;
    capture->latest *= 0.999;
    capture->lateness *= 0.999;
    if (lateness > capture->latest && !is_catching_up) {
        capture->lateness = capture->latest;
        capture->latest = lateness;
    } else if (lateness > capture->lateness && !is_catching_up) {
        capture->lateness = lateness;
    }

    uint32_t sequence = atomic_load_explicit(&capture->sequence, memory_order_relaxed);
    atomic_store_explicit(&capture->sequence, sequence + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&capture->clock_position, written, memory_order_relaxed);
    atomic_store_explicit(&capture->clock_host_time, host_time, memory_order_relaxed);
    atomic_store_explicit(&capture->clock_ticks_per_frame, ticks_per_frame, memory_order_relaxed);
    atomic_store_explicit(&capture->clock_block, frames, memory_order_relaxed);
    atomic_store_explicit(&capture->clock_lateness, capture->lateness, memory_order_relaxed);
    atomic_store_explicit(&capture->sequence, sequence + 2, memory_order_release);
    atomic_store_explicit(&capture->written, written + frames, memory_order_release);
}

bool mm_capture_clock(const mm_capture *capture, mm_clock *clock) {
    for (int attempt = 0; attempt < 4; attempt++) {
        uint32_t before = atomic_load_explicit(&capture->sequence, memory_order_acquire);
        if (before == 0) return false;
        if (before & 1) continue;
        mm_clock copy = {
            .position = atomic_load_explicit(&capture->clock_position, memory_order_relaxed),
            .host_time = atomic_load_explicit(&capture->clock_host_time, memory_order_relaxed),
            .ticks_per_frame = atomic_load_explicit(&capture->clock_ticks_per_frame, memory_order_relaxed),
            .block = atomic_load_explicit(&capture->clock_block, memory_order_relaxed),
            .lateness = atomic_load_explicit(&capture->clock_lateness, memory_order_relaxed),
        };
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&capture->sequence, memory_order_relaxed) == before) {
            *clock = copy;
            return true;
        }
    }
    return false;
}

OSStatus mm_capture_ioproc(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *input,
                           const AudioTimeStamp *input_time, AudioBufferList *output,
                           const AudioTimeStamp *output_time, void *client) {
    (void)device, (void)output_time;
    // This device may only be here to provide a clock, so never leave anything in its output.
    for (uint32_t i = 0; output && i < output->mNumberBuffers; i++) {
        if (output->mBuffers[i].mData) memset(output->mBuffers[i].mData, 0, output->mBuffers[i].mDataByteSize);
    }
    if (client && input) {
        uint64_t time = (now->mFlags & kAudioTimeStampHostTimeValid) ? now->mHostTime : mach_absolute_time();
        mm_capture_process(client, input, input_time, time);
    }
    return noErr;
}

mm_capture_stats mm_capture_get_stats(const mm_capture *capture) {
    return (mm_capture_stats){
        .callbacks = atomic_load_explicit(&capture->callbacks, memory_order_relaxed),
        .frames = atomic_load_explicit(&capture->written, memory_order_relaxed),
        .signal_callbacks = atomic_load_explicit(&capture->signal_callbacks, memory_order_relaxed),
        .last_signal_time = atomic_load_explicit(&capture->last_signal_time, memory_order_relaxed),
        .gaps = atomic_load_explicit(&capture->gaps, memory_order_relaxed),
    };
}

float mm_capture_take_peak(mm_capture *capture) {
    return atomic_exchange_explicit(&capture->peak, 0, memory_order_relaxed);
}

bool mm_capture_read(const mm_capture *capture, uint64_t from, float *left, float *right, uint32_t frames) {
    uint64_t written = atomic_load_explicit(&capture->written, memory_order_acquire);
    if (from + frames > written || written - from > MM_HISTORY) return false;
    return mm_capture_copy(capture, from, left, right, frames);
}
