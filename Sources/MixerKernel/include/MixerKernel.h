#ifndef MIXER_KERNEL_H
#define MIXER_KERNEL_H

#include <CoreAudio/CoreAudioTypes.h>
#include <CoreAudio/AudioHardware.h>
#include <stdbool.h>
#include <stdint.h>

// The real-time half of the mixer.
//
//   source callback -> mm_capture -> (bounded history) -> mm_send -> mm_output -> device callback
//
// A capture has one writer and any number of sends reading it, each at its own pace. Every device runs
// on its own clock, so each send resamples adaptively to follow the capture's clock. Nothing called from
// an audio callback allocates, locks, logs or blocks. Create, configure and free from a control thread.

#ifdef __cplusplus
extern "C" {
#endif

/// Where one channel lives inside an AudioBufferList.
typedef struct {
    uint32_t buffer;
    uint32_t offset;
    uint32_t stride;
} mm_channel;

typedef struct mm_capture mm_capture;
typedef struct mm_send mm_send;
typedef struct mm_output mm_output;

double mm_host_ticks_per_second(void);

// MARK: Capture

/// Use the same channel for left and right to capture a mono input.
mm_capture *_Nullable mm_capture_create(double sample_rate, mm_channel left, mm_channel right);
void mm_capture_free(mm_capture *_Nullable capture);
double mm_capture_sample_rate(const mm_capture *_Nonnull capture);

/// Audio thread only. `now` is when the callback ran, in host ticks.
void mm_capture_process(mm_capture *_Nonnull capture, const AudioBufferList *_Nonnull input,
                        const AudioTimeStamp *_Nonnull input_time, uint64_t now);

/// Drop whatever arrives until every hold has been released. For when the device may have put another input in place
/// of the one being captured. Any thread.
void mm_capture_hold(mm_capture *_Nonnull capture);
void mm_capture_release(mm_capture *_Nonnull capture);

/// An AudioDeviceIOProc whose client data is an `mm_capture`.
OSStatus mm_capture_ioproc(AudioObjectID device, const AudioTimeStamp *_Nonnull now,
                           const AudioBufferList *_Nonnull input, const AudioTimeStamp *_Nonnull input_time,
                           AudioBufferList *_Nonnull output, const AudioTimeStamp *_Nonnull output_time,
                           void *_Nullable client);

typedef struct {
    uint64_t callbacks;
    uint64_t frames;
    /// Callbacks that carried any sample other than zero. Silence alone cannot prove capture works.
    uint64_t signal_callbacks;
    /// Host time of the last callback with signal, or 0.
    uint64_t last_signal_time;
    uint64_t gaps;
} mm_capture_stats;

mm_capture_stats mm_capture_get_stats(const mm_capture *_Nonnull capture);

/// The highest level since the last call. One reader only.
float mm_capture_take_peak(mm_capture *_Nonnull capture);

/// Copy recent history for analysis. Returns false if the range is not held any more, or not yet.
bool mm_capture_read(const mm_capture *_Nonnull capture, uint64_t from, float *_Nonnull left,
                     float *_Nonnull right, uint32_t frames);

// MARK: Send

/// The capture must outlive the send.
mm_send *_Nullable mm_send_create(mm_capture *_Nonnull capture, double output_rate);
/// Only once no output uses it.
void mm_send_free(mm_send *_Nullable send);
void mm_send_set_gain(mm_send *_Nonnull send, float gain);
/// True once a send whose gain is 0 has finished fading out.
bool mm_send_is_silent(const mm_send *_Nonnull send);

typedef struct {
    /// Times the source fell behind while it was still running.
    uint64_t dropouts;
    /// Times the read position was set, including the first.
    uint64_t starts;
    /// Delay between the capture's clock and this output's, in seconds.
    double delay;
    /// Correction applied for clock drift, in parts per million.
    double drift_ppm;
    bool running;
} mm_send_stats;

mm_send_stats mm_send_get_stats(const mm_send *_Nonnull send);

// MARK: Output

/// `mono` sends the average of both channels to `left`.
mm_output *_Nullable mm_output_create(double sample_rate, mm_channel left, mm_channel right, bool mono);
/// Only after its device has stopped calling it.
void mm_output_free(mm_output *_Nullable output);
double mm_output_sample_rate(const mm_output *_Nonnull output);
void mm_output_set_gain(mm_output *_Nonnull output, float gain);
bool mm_output_is_silent(const mm_output *_Nonnull output);

/// Replace the sends mixed into this output, and return once the audio thread has let go of the old set.
/// Returns false and changes nothing if out of memory.
bool mm_output_set_sends(mm_output *_Nonnull output, mm_send *_Nonnull const *_Nullable sends, uint32_t count);

/// Audio thread only.
void mm_output_process(mm_output *_Nonnull output, AudioBufferList *_Nonnull data,
                       const AudioTimeStamp *_Nonnull output_time, uint64_t now);

/// An AudioDeviceIOProc whose client data is an `mm_output`.
OSStatus mm_output_ioproc(AudioObjectID device, const AudioTimeStamp *_Nonnull now,
                          const AudioBufferList *_Nonnull input, const AudioTimeStamp *_Nonnull input_time,
                          AudioBufferList *_Nonnull output, const AudioTimeStamp *_Nonnull output_time,
                          void *_Nullable client);

typedef struct {
    uint64_t callbacks;
    /// Times the device skipped ahead, stopped or started over between callbacks.
    uint64_t gaps;
    /// Callbacks where the mix went over full scale and had to be limited.
    uint64_t overloads;
    /// Host ticks spent mixing, in total and in the slowest callback.
    uint64_t busy_ticks;
    uint64_t slowest_ticks;
    /// Whether the limiter is working now. It should let go soon after an overload ends.
    bool is_limiting;
} mm_output_stats;

mm_output_stats mm_output_get_stats(const mm_output *_Nonnull output);

/// The highest level after the master gain since the last call. Over 1 means the limiter was needed.
float mm_output_take_peak(mm_output *_Nonnull output);

/// Frames of delay the limiter adds.
uint32_t mm_limiter_delay(void);

#ifdef __cplusplus
}
#endif

#endif
