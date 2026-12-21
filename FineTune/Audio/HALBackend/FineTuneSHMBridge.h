#ifndef FINETUNE_SHM_BRIDGE_H
#define FINETUNE_SHM_BRIDGE_H

/*
 * FineTuneSHMBridge.h
 * Pure C99 Swift-importable bridging header (no <stdatomic.h> or variadic syscalls exposed to Swift).
 * Provides real-time safe lock-free readers, PI-controlled 4-point Hermite cubic ASRC,
 * and Seatbelt-compatible shared memory lifecycle management for FineTune's Swift 6 Dual-Engine Host.
 */

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define FT_BRIDGE_MAX_CLIENTS           32
#define FT_BRIDGE_OVERFLOW_SLOT         32 /* Index 32 addresses overflow_slot */
#define FT_BRIDGE_TOTAL_SLOTS           33

#define FT_BRIDGE_BACKEND_NONE          0u
#define FT_BRIDGE_BACKEND_TMP_FILE      1u
#define FT_BRIDGE_BACKEND_PREFS_FILE    2u
#define FT_BRIDGE_BACKEND_POSIX_AUDIOIO 3u

#define FT_BRIDGE_DIAG_SELECTOR         0x66746467u /* 'ftdg' */

typedef struct FTShmHandle FTShmHandle;

typedef struct {
    uint32_t slot_index;
    uint32_t state;
    uint32_t client_id;
    int32_t  pid;
    uint32_t generation;
    uint64_t write_seq;
    uint64_t last_host_time_ns;
    float    driver_peak;
    char     bundle_id[128];
} FTClientSlotSnapshot;

typedef struct {
    uint32_t backend_id;
    uint32_t active_clients;
    int32_t  host_pid;
    uint64_t host_heartbeat_ns;
    uint64_t driver_heartbeat_ns;
    uint64_t start_io_calls;
    uint64_t process_output_calls;
    uint64_t write_mix_calls;
    double   driver_sample_rate;
} FTShmTelemetry;

/*
 * Per-(Slot, PhysicalOutputDevice) lock-free consumer & Adaptive Resampler (ASRC) state.
 * Stored inside each per-device DSP/render context so multiple output devices can
 * read from the same app's ring buffer concurrently without mutating shared memory.
 */
typedef struct {
    uint32_t bound_generation;
    bool     streaming;
    double   read_pos;           /* Fractional frame cursor matching driver write_seq */
    double   err_ema;            /* Smoothed buffer-fill error in frames */
    double   err_integral;       /* Integral term for crystal clock-drift lock (ppm) */
    float    fade_gain;          /* Click-free micro-fade envelope [0.0, 1.0] */
    double   current_ratio;      /* Diagnostics: effective resampling step ratio */
} FTStreamReaderState;

/* Monotonic clock in nanoseconds (CLOCK_UPTIME_RAW on macOS) */
uint64_t ft_monotonic_ns(void);

/* Open or create specific Seatbelt-compatible backend with explicit 0666 permissions */
FTShmHandle* ft_shm_open_host_backend(int32_t host_pid, uint32_t backend_id);

/* Convenience wrapper: opens Tier 1 (/private/tmp/finetune_hal_v3.shm) */
FTShmHandle* ft_shm_open_host(int32_t host_pid);

/* Unmap and close handle (pass unlink_segment=true only during full driver uninstall or tests) */
void ft_shm_close_host(FTShmHandle* handle, bool unlink_segment);

/* Update host liveness heartbeat */
void ft_shm_touch_heartbeat(FTShmHandle* handle, int32_t host_pid);

/* Query active backend ID and live driver/host telemetry */
uint32_t ft_shm_get_backend_id(const FTShmHandle* handle);
bool     ft_shm_get_telemetry(const FTShmHandle* handle, FTShmTelemetry* out_telemetry);

/* Read global virtual device state (sample rate, F10-F12 master volume & mute) */
double   ft_shm_get_driver_sample_rate(const FTShmHandle* handle);
float    ft_shm_get_master_volume(const FTShmHandle* handle);
bool     ft_shm_get_master_muted(const FTShmHandle* handle);
uint64_t ft_shm_get_volume_change_seq(const FTShmHandle* handle);

/* Snapshot metadata for a slot (0..31 = per-PID slots, 32 = overflow_slot) */
bool ft_shm_get_slot_snapshot(const FTShmHandle* handle,
                              uint32_t slot_index,
                              FTClientSlotSnapshot* out_snapshot);

/*
 * RT-safe lock-free PID matcher: returns a 32-bit bitmask of active slots (0..31)
 * whose atomic `pid` matches any PID in `pids[0..pid_count-1]`.
 * Zero locks, zero allocations, zero syscalls.
 */
uint32_t ft_shm_match_pid_slots(const FTShmHandle* handle,
                                const int32_t* pids,
                                uint32_t pid_count);

/*
 * RT-safe lock-free active-slot bitmask: returns a 64-bit bitmask of slots (0..32)
 * that currently have `state != 0 && write_seq > 0` and `pid != excluded_host_pid`.
 */
uint64_t ft_shm_active_slots_mask(const FTShmHandle* handle,
                                  int32_t excluded_host_pid);

/* Reset consumer ASRC reader state */
void ft_reader_init(FTStreamReaderState* reader);

/*
 * Real-Time Safe Audio Pull + PI-Servo 4-Point Hermite Cubic Resampler:
 * Reads frames from slot `slot_index` at `driver_sample_rate`, compensates for
 * crystal clock drift & sample-rate conversion to `physical_sample_rate`,
 * writes `out_frames` interleaved stereo Float32 samples into `out_stereo_pcm`,
 * and returns true if non-silent audio was rendered.
 *
 * Zero locks, zero heap allocations, zero syscalls.
 */
bool ft_shm_pull_resampled_stereo(const FTShmHandle* handle,
                                  uint32_t slot_index,
                                  FTStreamReaderState* reader,
                                  double physical_sample_rate,
                                  uint32_t target_latency_frames,
                                  float* out_stereo_pcm,
                                  uint32_t out_frames);

#ifdef __cplusplus
}
#endif

#endif /* FINETUNE_SHM_BRIDGE_H */
