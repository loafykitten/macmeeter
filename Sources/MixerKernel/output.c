#include "kernel.h"
#include <mach/mach_time.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define RAMP_SECONDS 0.010
#define RELEASE_SECONDS 0.150
#define STOPPED_SECONDS 0.040  // away longer than this, start again from silence

// MARK: Limiter

uint32_t mm_limiter_delay(void) { return MM_LOOKAHEAD; }

void mm_limiter_init(mm_limiter *limiter, double sample_rate) {
    memset(limiter, 0, sizeof *limiter);
    for (uint32_t i = 0; i <= MM_LOOKAHEAD; i++) limiter->envelope[i] = 1;
    limiter->gain = 1;
    limiter->release = (float)(1 - exp(-1 / (RELEASE_SECONDS * sample_rate)));
}

void mm_limiter_process(mm_limiter *limiter, float *left, float *right, uint32_t frames, float peak) {
    float *channels[2] = { left, right };
    for (int c = 0; c < 2; c++) memcpy(limiter->history[c] + MM_LOOKAHEAD, channels[c], frames * sizeof(float));

    if (peak <= 1 && limiter->engaged == 0) {
        for (int c = 0; c < 2; c++) memcpy(channels[c], limiter->history[c], frames * sizeof(float));
        limiter->min_head = limiter->min_tail = 0;
    } else {
        const uint32_t window = MM_LOOKAHEAD + 1;
        const uint32_t mask = MM_LIMITER_DEQUE - 1;
        uint32_t idx = limiter->index;
        uint32_t head = limiter->min_head;
        uint32_t tail = limiter->min_tail;
        uint64_t sample = limiter->sample;
        uint32_t engaged = limiter->engaged;
        float gain = limiter->gain;
        const float release = limiter->release;
        const float *hist0 = limiter->history[0];
        const float *hist1 = limiter->history[1];
        double sum = 0;
        for (uint32_t k = 0; k < window; k++) sum += limiter->envelope[k];

        for (uint32_t i = 0; i < frames; i++) {
            sample++;
            if (head != tail && limiter->min_pos[head & mask] + window <= sample) head++;

            float level = fmaxf(fabsf(left[i]), fabsf(right[i]));
            if (level > 1) {
                float req = 1 / level;
                while (head != tail && limiter->min_val[(tail - 1) & mask] >= req) tail--;
                limiter->min_pos[tail & mask] = sample;
                limiter->min_val[tail & mask] = req;
                tail++;
            }
            float lowest = head != tail ? limiter->min_val[head & mask] : 1;

            // Drop at once, recover slowly. Averaging over the lookahead turns the drop into a ramp that
            // still reaches the needed gain by the time its peak comes out of the delay.
            float recovered = gain + release * (1 - gain);
            // Close to 1, the next step is too small for a float to hold. Finish there, or it never lets go.
            if (recovered <= gain || recovered > 0.99999f) recovered = 1;
            gain = fminf(lowest, recovered);

            if (++idx == window) idx = 0;
            sum += (double)gain - (double)limiter->envelope[idx];
            limiter->envelope[idx] = gain;

            float smooth = fminf(1, (float)sum / window);
            left[i] = fmaxf(-1, fminf(1, hist0[i] * smooth));
            right[i] = fmaxf(-1, fminf(1, hist1[i] * smooth));
            engaged = gain < 1 ? window : engaged > 0 ? engaged - 1 : 0;
        }
        limiter->index = idx;
        limiter->min_head = head;
        limiter->min_tail = tail;
        limiter->sample = sample;
        limiter->engaged = engaged;
        limiter->gain = gain;
    }
    for (int c = 0; c < 2; c++) {
        memmove(limiter->history[c], limiter->history[c] + frames, MM_LOOKAHEAD * sizeof(float));
    }
}

// MARK: Output

typedef struct {
    uint32_t count;
    mm_send *sends[];
} mm_table;

struct mm_output {
    double rate;
    mm_channel left, right;
    bool mono;
    _Atomic float target;
    _Atomic(mm_table *) table;

    // Audio thread only.
    _Alignas(128) float gain;
    double next_sample_time;
    uint64_t last_callback;
    float mix[2][MM_MAX_BLOCK];
    mm_scratch scratch;
    mm_limiter limiter;

    /// Odd while a callback is using the table.
    _Alignas(128) _Atomic uint64_t turn;
    _Atomic float current_gain;
    _Atomic float peak;
    _Atomic uint64_t callbacks;
    _Atomic uint64_t gaps;
    _Atomic uint64_t overloads;
    _Atomic uint64_t busy_ticks;
    _Atomic uint64_t slowest_ticks;
    _Atomic bool is_limiting;
};

mm_output *mm_output_create(double sample_rate, mm_channel left, mm_channel right, bool mono) {
    if (!(sample_rate >= 1000 && sample_rate <= 1000000) || left.stride == 0 || right.stride == 0) return NULL;
    mm_output *output = NULL;
    if (posix_memalign((void **)&output, 128, sizeof *output) != 0) return NULL;
    // It is worked out once. Do that here, and not on the audio thread.
    (void)mm_host_ticks_per_second();
    memset(output, 0, sizeof *output);
    output->rate = sample_rate;
    output->left = left;
    output->right = right;
    output->mono = mono;
    mm_limiter_init(&output->limiter, sample_rate);
    return output;
}

void mm_output_free(mm_output *output) {
    if (!output) return;
    free(atomic_load(&output->table));
    free(output);
}

double mm_output_sample_rate(const mm_output *output) { return output->rate; }

void mm_output_set_gain(mm_output *output, float gain) {
    if (!(gain >= 0)) gain = 0;
    atomic_store_explicit(&output->target, gain, memory_order_relaxed);
}

bool mm_output_is_silent(const mm_output *output) {
    return atomic_load_explicit(&output->target, memory_order_relaxed) == 0 &&
        atomic_load_explicit(&output->current_gain, memory_order_relaxed) == 0;
}

bool mm_output_set_sends(mm_output *output, mm_send *const *sends, uint32_t count) {
    mm_table *table = NULL;
    if (count > 0) {
        table = malloc(sizeof *table + count * sizeof(mm_send *));
        if (!table) return false;
        table->count = count;
        memcpy(table->sends, sends, count * sizeof(mm_send *));
    }
    mm_table *old = atomic_exchange_explicit(&output->table, table, memory_order_seq_cst);
    // A callback that starts from here on sees the new table. Wait out one that is part way through.
    uint64_t turn = atomic_load_explicit(&output->turn, memory_order_seq_cst);
    while ((turn & 1) && atomic_load_explicit(&output->turn, memory_order_acquire) == turn) usleep(50);
    free(old);
    return true;
}

static float *place(AudioBufferList *list, mm_channel channel, uint32_t *frames) {
    if (channel.buffer >= list->mNumberBuffers || channel.offset >= channel.stride) return NULL;
    AudioBuffer *buffer = &list->mBuffers[channel.buffer];
    // Another number of channels means that the device has changed. It will be opened again.
    if (!buffer->mData || buffer->mNumberChannels != channel.stride) return NULL;
    uint32_t available = buffer->mDataByteSize / (uint32_t)sizeof(float) / channel.stride;
    if (available < *frames) *frames = available;
    return (float *)buffer->mData + channel.offset;
}

/// Notice when the device skipped or stopped. After a stop, forget what was still waiting to be played: the mix it came
/// from may be gone.
static void follow_device(mm_output *output, const mm_table *table, const AudioTimeStamp *time, uint32_t frames,
                          uint64_t now, double ticks_per_frame) {
    bool is_first = output->last_callback == 0;
    double idle = (double)(int64_t)(now - output->last_callback) / ticks_per_frame;
    output->last_callback = now;
    if (time->mFlags & kAudioTimeStampSampleTimeValid) {
        if (!is_first && fabs(time->mSampleTime - output->next_sample_time) >= 1) mm_count(&output->gaps, 1);
        output->next_sample_time = time->mSampleTime + frames;
    }
    if (is_first || idle <= frames + STOPPED_SECONDS * output->rate) return;
    mm_limiter_init(&output->limiter, output->rate);
    for (uint32_t i = 0; table && i < table->count; i++) mm_send_restart(table->sends[i]);
    // Nothing is playing, so there is nothing to fade down from.
    float target = atomic_load_explicit(&output->target, memory_order_relaxed);
    if (output->gain > target) output->gain = target;
}

void mm_output_process(mm_output *output, AudioBufferList *data, const AudioTimeStamp *time, uint64_t now) {
    uint64_t began = mach_absolute_time();
    for (uint32_t i = 0; i < data->mNumberBuffers; i++) {
        if (data->mBuffers[i].mData) memset(data->mBuffers[i].mData, 0, data->mBuffers[i].mDataByteSize);
    }
    uint32_t frames = UINT32_MAX;
    float *out_left = place(data, output->left, &frames);
    float *out_right = output->mono ? out_left : place(data, output->right, &frames);
    if (!out_left || !out_right) return;

    atomic_fetch_add_explicit(&output->turn, 1, memory_order_seq_cst);
    const mm_table *table = atomic_load_explicit(&output->table, memory_order_seq_cst);

    uint64_t host_time = (time->mFlags & kAudioTimeStampHostTimeValid) ? time->mHostTime : now;
    double ticks_per_frame = mm_host_ticks_per_second() / output->rate;
    follow_device(output, table, time, frames, now, ticks_per_frame);
    double ahead = (double)(int64_t)(host_time - now) / mm_host_ticks_per_second() + frames / output->rate;
    float target = atomic_load_explicit(&output->target, memory_order_relaxed);
    float step = (float)(1 / (RAMP_SECONDS * output->rate));
    float highest = 0;
    float *left = output->mix[0], *right = output->mix[1];

    for (uint32_t done = 0; done < frames;) {
        uint32_t block = frames - done < MM_MAX_BLOCK ? frames - done : MM_MAX_BLOCK;
        memset(left, 0, block * sizeof(float));
        memset(right, 0, block * sizeof(float));
        uint64_t block_time = host_time + (uint64_t)(done * ticks_per_frame);
        for (uint32_t i = 0; table && i < table->count; i++) {
            mm_send_mix(table->sends[i], left, right, block, block_time, now, ahead, &output->scratch);
        }

        float gain = output->gain;
        float peak = 0;
        if (gain == target) {
            for (uint32_t i = 0; i < block; i++) {
                float l = left[i] * gain;
                float r = right[i] * gain;
                left[i] = l;
                right[i] = r;
                peak = fmaxf(peak, fmaxf(fabsf(l), fabsf(r)));
            }
        } else {
            for (uint32_t i = 0; i < block; i++) {
                if (gain < target) gain = fminf(target, gain + step);
                else if (gain > target) gain = fmaxf(target, gain - step);
                left[i] *= gain;
                right[i] *= gain;
                peak = fmaxf(peak, fmaxf(fabsf(left[i]), fabsf(right[i])));
            }
            output->gain = gain;
        }
        highest = fmaxf(highest, peak);
        mm_limiter_process(&output->limiter, left, right, block, peak);

        if (output->mono) {
            float *out = out_left + (size_t)done * output->left.stride;
            for (uint32_t i = 0; i < block; i++) out[(size_t)i * output->left.stride] = (left[i] + right[i]) / 2;
        } else {
            float *to_left = out_left + (size_t)done * output->left.stride;
            float *to_right = out_right + (size_t)done * output->right.stride;
            for (uint32_t i = 0; i < block; i++) {
                to_left[(size_t)i * output->left.stride] = left[i];
                to_right[(size_t)i * output->right.stride] = right[i];
            }
        }
        done += block;
    }
    atomic_fetch_add_explicit(&output->turn, 1, memory_order_release);

    atomic_store_explicit(&output->current_gain, output->gain, memory_order_relaxed);
    mm_raise_peak(&output->peak, highest);
    mm_count(&output->callbacks, 1);
    atomic_store_explicit(&output->is_limiting, output->limiter.engaged > 0, memory_order_relaxed);
    if (highest > 1) mm_count(&output->overloads, 1);
    uint64_t spent = mach_absolute_time() - began;
    mm_count(&output->busy_ticks, spent);
    if (spent > atomic_load_explicit(&output->slowest_ticks, memory_order_relaxed)) {
        atomic_store_explicit(&output->slowest_ticks, spent, memory_order_relaxed);
    }
}

OSStatus mm_output_ioproc(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *input,
                          const AudioTimeStamp *input_time, AudioBufferList *output,
                          const AudioTimeStamp *output_time, void *client) {
    (void)device, (void)input, (void)input_time;
    if (client && output) {
        uint64_t time = (now->mFlags & kAudioTimeStampHostTimeValid) ? now->mHostTime : mach_absolute_time();
        mm_output_process(client, output, output_time, time);
    }
    return noErr;
}

mm_output_stats mm_output_get_stats(const mm_output *output) {
    return (mm_output_stats){
        .callbacks = atomic_load_explicit(&output->callbacks, memory_order_relaxed),
        .gaps = atomic_load_explicit(&output->gaps, memory_order_relaxed),
        .overloads = atomic_load_explicit(&output->overloads, memory_order_relaxed),
        .busy_ticks = atomic_load_explicit(&output->busy_ticks, memory_order_relaxed),
        .slowest_ticks = atomic_load_explicit(&output->slowest_ticks, memory_order_relaxed),
        .is_limiting = atomic_load_explicit(&output->is_limiting, memory_order_relaxed),
    };
}

float mm_output_take_peak(mm_output *output) {
    return atomic_exchange_explicit(&output->peak, 0, memory_order_relaxed);
}
