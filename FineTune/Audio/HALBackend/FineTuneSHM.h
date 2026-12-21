#ifndef FINETUNE_SHM_H
#define FINETUNE_SHM_H

/*
 * FineTuneSHM.h
 * Single-source-of-truth lock-free shared-memory protocol between:
 *   1. FineTuneHAL.driver (runs inside sandboxed _coreaudiod, UID 202)
 *   2. FineTune Host Engine (runs in user space, UID 501+)
 *
 * Zero CoreAudio Input Streams + Zero Process Taps = Zero Purple/Orange Dots.
 * License: GPL-3.0 (compatible with ronitsingh10/FineTune)
 */

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdatomic.h>

#define FT_SHM_NAME             "/finetune_hal_v1"
#define FT_SHM_MAGIC            0x46544841u /* "FTHA" */
#define FT_SHM_VERSION          1u

#define FT_DEVICE_UID           "com.finetune.hal.virtual-output"
#define FT_DEVICE_MODEL_UID     "com.finetune.hal.model.v1"
#define FT_DEVICE_NAME          "FineTune Audio"
#define FT_PLUGIN_BUNDLE_ID     "com.finetune.hal.driver"

#define FT_CHANNELS             2u
#define FT_MAX_CLIENTS          32u
/* Power-of-two ring size per client: 16384 stereo frames (~341 ms @ 48 kHz) */
#define FT_RING_FRAMES          16384u
#define FT_RING_MASK            (FT_RING_FRAMES - 1u)
#define FT_PRE_ROLL_FRAMES      2048u
#define FT_BUNDLE_ID_MAX        128u

/*
 * Per-client audio slot (Single-Producer inside coreaudiod ProcessOutput,
 * Multi-Consumer across N physical output devices in FineTune Swift Host).
 * Producer and metadata fields are aligned to 64-byte cache lines for Apple Silicon.
 */
typedef struct {
    /* Cache line 0: client identity & lifecycle */
    _Alignas(64)
    _Atomic uint32_t state;             /* 0 = free, 1 = allocated, 2 = running IO */
    _Atomic uint32_t client_id;         /* CoreAudio inClientID */
    _Atomic int32_t  pid;               /* Client process pid_t */
    _Atomic uint32_t generation;        /* Incremented every time slot is reassigned */
    char             bundle_id[FT_BUNDLE_ID_MAX];

    /* Cache line 1: real-time producer cursor & metering */
    _Alignas(64)
    _Atomic uint64_t write_seq;         /* Monotonic frame counter written by driver */
    _Atomic uint64_t last_host_time_ns; /* Monotonic nanoseconds of last ProcessOutput */
    _Atomic float    driver_peak;       /* Raw pre-DSP peak level for audible detection */
    uint64_t         expected_sample_time; /* Driver-private continuity tracker */

    /* Interleaved Float32 stereo ring buffer: [L0, R0, L1, R1, ...] */
    _Alignas(64)
    float            pcm[FT_RING_FRAMES * FT_CHANNELS];
} FTClientSlot;

typedef struct {
    _Alignas(64)
    uint32_t         magic;
    uint32_t         version;
    uint32_t         struct_size;
    uint32_t         max_clients;
    uint32_t         ring_frames;
    uint32_t         channels;

    /* Global driver <-> host synchronization */
    _Alignas(64)
    _Atomic int32_t  host_pid;               /* FineTune PID (excluded from capture to prevent loopback) */
    _Atomic uint64_t host_heartbeat_ns;      /* Updated by FineTune Host every ~100 ms */
    _Atomic double   driver_sample_rate;     /* Current nominal sample rate of FineTune Audio (e.g. 48000.0) */
    _Atomic float    master_volume_scalar;   /* Native F10-F12 / Control Center master volume [0.0, 1.0] */
    _Atomic uint32_t master_muted;           /* Native F10 mute toggle (0 or 1) */
    _Atomic uint64_t volume_change_seq;      /* Bumped whenever macOS changes virtual master volume/mute */
    _Atomic uint64_t dropped_overflow_frames;

    /* 32 isolated per-process audio slots */
    FTClientSlot     slots[FT_MAX_CLIENTS];

    /* Fallback slot #33: captures WriteMix residual if >32 clients play simultaneously */
    FTClientSlot     overflow_slot;
} FineTuneSHM;

_Static_assert((FT_RING_FRAMES & (FT_RING_FRAMES - 1u)) == 0, "FT_RING_FRAMES must be a power of two");
_Static_assert(offsetof(FTClientSlot, write_seq) % 64 == 0, "write_seq must be 64-byte aligned");
_Static_assert(offsetof(FTClientSlot, pcm) % 64 == 0, "pcm ring buffer must be 64-byte aligned");

#endif /* FINETUNE_SHM_H */
