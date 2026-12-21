/*
 * FineTuneSHMBridge.c
 * Implements Seatbelt-compatible file/POSIX shared memory setup and the real-time
 * lock-free SPMC Hermite cubic adaptive resampler (ASRC) for clock-drift compensation.
 */

#define _DARWIN_C_SOURCE
#define _POSIX_C_SOURCE 200809L

#include "FineTuneSHM.h"
#include "FineTuneSHMBridge.h"

#include <fcntl.h>
#include <math.h>
#include <string.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <errno.h>

#ifndef O_NOFOLLOW
#define O_NOFOLLOW 0
#endif

struct FTShmHandle {
    int          fd;
    uint32_t     backend_id;
    FineTuneSHM* shm;
};

uint64_t ft_monotonic_ns(void) {
#ifdef __APPLE__
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#else
    struct timespec ts;
#ifdef CLOCK_MONOTONIC_RAW
    if (clock_gettime(CLOCK_MONOTONIC_RAW, &ts) == 0) {
        return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
    }
#endif
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
#endif
}

static void ft_init_shm_header(FineTuneSHM* shm, uint32_t backend_id) {
    memset(shm, 0, sizeof(FineTuneSHM));
    shm->version     = FT_SHM_VERSION;
    shm->struct_size = (uint32_t)sizeof(FineTuneSHM);
    shm->max_clients = FT_MAX_CLIENTS;
    shm->ring_frames = FT_RING_FRAMES;
    shm->channels    = FT_CHANNELS;

    atomic_init(&shm->host_pid, 0);
    atomic_init(&shm->active_backend, backend_id);
    atomic_init(&shm->host_heartbeat_ns, 0);
    atomic_init(&shm->driver_heartbeat_ns, 0);
    atomic_init(&shm->driver_sample_rate, 48000.0);
    atomic_init(&shm->master_volume_scalar, 1.0f);
    atomic_init(&shm->master_muted, 0);
    atomic_init(&shm->active_clients, 0);
    atomic_init(&shm->volume_change_seq, 1);
    atomic_init(&shm->start_io_calls, 0);
    atomic_init(&shm->process_output_calls, 0);
    atomic_init(&shm->write_mix_calls, 0);
    atomic_init(&shm->dropped_overflow_frames, 0);
    atomic_init(&shm->overflow_slot.state, 1u);

    atomic_thread_fence(memory_order_release);
    shm->magic = FT_SHM_MAGIC;
}

static const char* ft_backend_file_path(uint32_t backend_id) {
    switch (backend_id) {
        case FT_SHM_BACKEND_TMP_FILE:
            return FT_SHM_TMP_PATH;
        case FT_SHM_BACKEND_PREFS_FILE:
            return FT_SHM_PREFS_PATH;
        default:
            return NULL;
    }
}

static int ft_open_and_size_file(const char* path, bool* out_newly_sized) {
    *out_newly_sized = false;

    /*
     * CRITICAL FOR macOS STICKY-BIT /private/tmp & CROSS-UID ACCESS:
     * Always attempt O_RDWR WITHOUT O_CREAT first! On modern XNU, passing O_CREAT
     * on an already-existing file in a sticky directory owned by another UID fails
     * with EACCES, whereas O_RDWR succeeds whenever mode is 0666.
     */
    int fd = open(path, O_RDWR | O_NOFOLLOW);
    if (fd < 0 && errno == ENOENT) {
        mode_t old_mask = umask(0);
        fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW, 0666);
        umask(old_mask);
    }
    if (fd < 0) {
        return -1;
    }

    /* Best-effort explicit 0666 so _coreaudiod (UID 202) always has write permission */
    (void)fchmod(fd, 0666);

    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        return -1;
    }

    if ((size_t)st.st_size != sizeof(FineTuneSHM)) {
        /*
         * Resize in-place (preserving inode!) whenever possible so an already-mapped
         * driver in Core-Audio-Driver-Service.helper never ends up on an unlinked inode.
         */
        if (ftruncate(fd, (off_t)sizeof(FineTuneSHM)) != 0) {
            close(fd);
            return -1;
        }
        *out_newly_sized = true;
    }

    return fd;
}

static int ft_open_and_size_posix_shm(const char* name, bool* out_newly_sized) {
    *out_newly_sized = false;

    int fd = shm_open(name, O_RDWR, 0);
    if (fd < 0 && errno == ENOENT) {
        mode_t old_mask = umask(0);
        fd = shm_open(name, O_CREAT | O_RDWR, 0666);
        umask(old_mask);
    }
    if (fd < 0) {
        return -1;
    }

    (void)fchmod(fd, 0666);

    struct stat st;
    if (fstat(fd, &st) != 0) {
        close(fd);
        return -1;
    }

    if (st.st_size == 0) {
        if (ftruncate(fd, (off_t)sizeof(FineTuneSHM)) != 0) {
            if (fstat(fd, &st) != 0 || (size_t)st.st_size < sizeof(FineTuneSHM)) {
                close(fd);
                return -1;
            }
        } else {
            *out_newly_sized = true;
        }
    } else if ((size_t)st.st_size != sizeof(FineTuneSHM)) {
        close(fd);
        (void)shm_unlink(name);
        mode_t old_mask = umask(0);
        fd = shm_open(name, O_CREAT | O_RDWR, 0666);
        umask(old_mask);
        if (fd < 0) return -1;
        (void)fchmod(fd, 0666);
        if (ftruncate(fd, (off_t)sizeof(FineTuneSHM)) != 0) {
            close(fd);
            return -1;
        }
        *out_newly_sized = true;
    }

    return fd;
}

FTShmHandle* ft_shm_open_host_backend(int32_t host_pid, uint32_t backend_id) {
    int fd = -1;
    bool newly_sized = false;

    if (backend_id == FT_SHM_BACKEND_TMP_FILE || backend_id == FT_SHM_BACKEND_PREFS_FILE) {
        const char* path = ft_backend_file_path(backend_id);
        if (!path) return NULL;
        fd = ft_open_and_size_file(path, &newly_sized);
    } else if (backend_id == FT_SHM_BACKEND_POSIX_AUDIOIO) {
        fd = ft_open_and_size_posix_shm(FT_SHM_POSIX_NAME, &newly_sized);
    } else {
        return NULL;
    }

    if (fd < 0) {
        return NULL;
    }

    void* ptr = mmap(NULL, sizeof(FineTuneSHM), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (ptr == MAP_FAILED) {
        close(fd);
        return NULL;
    }

    FineTuneSHM* shm = (FineTuneSHM*)ptr;
    if (newly_sized ||
        shm->magic != FT_SHM_MAGIC ||
        shm->version != FT_SHM_VERSION ||
        shm->struct_size != (uint32_t)sizeof(FineTuneSHM)) {
        ft_init_shm_header(shm, backend_id);
    } else {
        atomic_store_explicit(&shm->active_backend, backend_id, memory_order_relaxed);
        atomic_store_explicit(&shm->overflow_slot.state, 1u, memory_order_release);
    }

    if (host_pid > 0) {
        atomic_store_explicit(&shm->host_pid, host_pid, memory_order_relaxed);
        atomic_store_explicit(&shm->host_heartbeat_ns, ft_monotonic_ns(), memory_order_release);
    }

    FTShmHandle* handle = (FTShmHandle*)calloc(1, sizeof(FTShmHandle));
    if (!handle) {
        munmap(ptr, sizeof(FineTuneSHM));
        close(fd);
        return NULL;
    }
    handle->fd         = fd;
    handle->backend_id = backend_id;
    handle->shm        = shm;
    return handle;
}

FTShmHandle* ft_shm_open_host(int32_t host_pid) {
    return ft_shm_open_host_backend(host_pid, FT_SHM_BACKEND_TMP_FILE);
}

void ft_shm_close_host(FTShmHandle* handle, bool unlink_segment) {
    if (!handle) return;
    uint32_t backend_id = handle->backend_id;
    if (handle->shm) {
        atomic_store_explicit(&handle->shm->host_heartbeat_ns, 0, memory_order_release);
        atomic_store_explicit(&handle->shm->host_pid, 0, memory_order_relaxed);
        munmap(handle->shm, sizeof(FineTuneSHM));
    }
    if (handle->fd >= 0) {
        close(handle->fd);
    }
    if (unlink_segment) {
        if (backend_id == FT_SHM_BACKEND_TMP_FILE || backend_id == FT_SHM_BACKEND_PREFS_FILE) {
            const char* path = ft_backend_file_path(backend_id);
            if (path) (void)unlink(path);
        } else if (backend_id == FT_SHM_BACKEND_POSIX_AUDIOIO) {
            (void)shm_unlink(FT_SHM_POSIX_NAME);
        }
    }
    free(handle);
}

void ft_shm_touch_heartbeat(FTShmHandle* handle, int32_t host_pid) {
    if (!handle || !handle->shm) return;
    atomic_store_explicit(&handle->shm->host_pid, host_pid, memory_order_relaxed);
    atomic_store_explicit(&handle->shm->host_heartbeat_ns, ft_monotonic_ns(), memory_order_release);
}

uint32_t ft_shm_get_backend_id(const FTShmHandle* handle) {
    if (!handle) return FT_SHM_BACKEND_NONE;
    return handle->backend_id;
}

bool ft_shm_get_telemetry(const FTShmHandle* handle, FTShmTelemetry* out_telemetry) {
    if (!handle || !handle->shm || !out_telemetry) return false;
    const FineTuneSHM* shm = handle->shm;
    out_telemetry->backend_id           = handle->backend_id;
    out_telemetry->active_clients       = atomic_load_explicit(&shm->active_clients, memory_order_relaxed);
    out_telemetry->host_pid             = atomic_load_explicit(&shm->host_pid, memory_order_relaxed);
    out_telemetry->host_heartbeat_ns    = atomic_load_explicit(&shm->host_heartbeat_ns, memory_order_acquire);
    out_telemetry->driver_heartbeat_ns  = atomic_load_explicit(&shm->driver_heartbeat_ns, memory_order_acquire);
    out_telemetry->start_io_calls       = atomic_load_explicit(&shm->start_io_calls, memory_order_relaxed);
    out_telemetry->process_output_calls = atomic_load_explicit(&shm->process_output_calls, memory_order_relaxed);
    out_telemetry->write_mix_calls      = atomic_load_explicit(&shm->write_mix_calls, memory_order_relaxed);
    out_telemetry->driver_sample_rate   = ft_shm_get_driver_sample_rate(handle);
    return shm->magic == FT_SHM_MAGIC;
}

double ft_shm_get_driver_sample_rate(const FTShmHandle* handle) {
    if (!handle || !handle->shm) return 48000.0;
    double sr = atomic_load_explicit(&handle->shm->driver_sample_rate, memory_order_relaxed);
    return (sr >= 8000.0 && sr <= 768000.0) ? sr : 48000.0;
}

float ft_shm_get_master_volume(const FTShmHandle* handle) {
    if (!handle || !handle->shm) return 1.0f;
    return atomic_load_explicit(&handle->shm->master_volume_scalar, memory_order_relaxed);
}

bool ft_shm_get_master_muted(const FTShmHandle* handle) {
    if (!handle || !handle->shm) return false;
    return atomic_load_explicit(&handle->shm->master_muted, memory_order_relaxed) != 0;
}

uint64_t ft_shm_get_volume_change_seq(const FTShmHandle* handle) {
    if (!handle || !handle->shm) return 0;
    return atomic_load_explicit(&handle->shm->volume_change_seq, memory_order_acquire);
}

static const FTClientSlot* ft_resolve_slot(const FineTuneSHM* shm, uint32_t slot_index) {
    if (slot_index < FT_MAX_CLIENTS) {
        return &shm->slots[slot_index];
    } else if (slot_index == FT_BRIDGE_OVERFLOW_SLOT) {
        return &shm->overflow_slot;
    }
    return NULL;
}

bool ft_shm_get_slot_snapshot(const FTShmHandle* handle,
                              uint32_t slot_index,
                              FTClientSlotSnapshot* out_snapshot) {
    if (!handle || !handle->shm || !out_snapshot) return false;
    const FTClientSlot* slot = ft_resolve_slot(handle->shm, slot_index);
    if (!slot) return false;

    uint32_t state = atomic_load_explicit(&slot->state, memory_order_acquire);
    out_snapshot->slot_index        = slot_index;
    out_snapshot->state             = state;
    out_snapshot->client_id         = atomic_load_explicit(&slot->client_id, memory_order_relaxed);
    out_snapshot->pid               = atomic_load_explicit(&slot->pid, memory_order_relaxed);
    out_snapshot->generation        = atomic_load_explicit(&slot->generation, memory_order_acquire);
    out_snapshot->write_seq         = atomic_load_explicit(&slot->write_seq, memory_order_acquire);
    out_snapshot->last_host_time_ns = atomic_load_explicit(&slot->last_host_time_ns, memory_order_relaxed);
    out_snapshot->driver_peak       = atomic_load_explicit(&slot->driver_peak, memory_order_relaxed);

    memcpy(out_snapshot->bundle_id, slot->bundle_id, FT_BUNDLE_ID_MAX);
    out_snapshot->bundle_id[FT_BUNDLE_ID_MAX - 1] = '\0';
    return state != 0;
}

uint32_t ft_shm_match_pid_slots(const FTShmHandle* handle,
                                const int32_t* pids,
                                uint32_t pid_count) {
    if (!handle || !handle->shm || !pids || pid_count == 0) return 0u;
    const FineTuneSHM* shm = handle->shm;
    uint32_t mask = 0u;
    for (uint32_t s = 0; s < FT_MAX_CLIENTS; ++s) {
        const FTClientSlot* slot = &shm->slots[s];
        uint32_t st = atomic_load_explicit(&slot->state, memory_order_acquire);
        if (st == 0u) continue;
        int32_t spid = atomic_load_explicit(&slot->pid, memory_order_relaxed);
        if (spid <= 0) continue;
        for (uint32_t i = 0; i < pid_count; ++i) {
            if (pids[i] == spid) {
                mask |= (1u << s);
                break;
            }
        }
    }
    return mask;
}

uint64_t ft_shm_active_slots_mask(const FTShmHandle* handle,
                                  int32_t excluded_host_pid) {
    if (!handle || !handle->shm) return 0ULL;
    const FineTuneSHM* shm = handle->shm;
    uint64_t mask = 0ULL;
    for (uint32_t s = 0; s < FT_MAX_CLIENTS; ++s) {
        const FTClientSlot* slot = &shm->slots[s];
        uint32_t st = atomic_load_explicit(&slot->state, memory_order_acquire);
        if (st == 0u) continue;
        int32_t spid = atomic_load_explicit(&slot->pid, memory_order_relaxed);
        if (excluded_host_pid > 0 && spid == excluded_host_pid) continue;
        uint64_t w_seq = atomic_load_explicit(&slot->write_seq, memory_order_acquire);
        if (w_seq > 0ULL) {
            mask |= (1ULL << s);
        }
    }
    uint32_t ov_st = atomic_load_explicit(&shm->overflow_slot.state, memory_order_acquire);
    uint64_t ov_seq = atomic_load_explicit(&shm->overflow_slot.write_seq, memory_order_acquire);
    if (ov_st != 0u && ov_seq > 0ULL) {
        mask |= (1ULL << FT_BRIDGE_OVERFLOW_SLOT);
    }
    return mask;
}

void ft_reader_init(FTStreamReaderState* reader) {
    if (!reader) return;
    memset(reader, 0, sizeof(FTStreamReaderState));
    reader->current_ratio = 1.0;
}

/* 4-point Catmull-Rom / Hermite cubic interpolation for low-distortion fractional resampling */
static inline float ft_hermite4(float frac, float xm1, float x0, float x1, float x2) {
    const float c  = (x1 - xm1) * 0.5f;
    const float v  = x0 - x1;
    const float w  = c + v;
    const float a  = w + v + (x2 - x0) * 0.5f;
    const float b_neg = w + a;
    return ((((a * frac) - b_neg) * frac + c) * frac + x0);
}

bool ft_shm_pull_resampled_stereo(const FTShmHandle* handle,
                                  uint32_t slot_index,
                                  FTStreamReaderState* reader,
                                  double physical_sample_rate,
                                  uint32_t target_latency_frames,
                                  float* out_stereo_pcm,
                                  uint32_t out_frames) {
    if (!handle || !handle->shm || !reader || !out_stereo_pcm || out_frames == 0) {
        return false;
    }

    const FTClientSlot* slot = ft_resolve_slot(handle->shm, slot_index);
    if (!slot) {
        memset(out_stereo_pcm, 0, (size_t)out_frames * 2u * sizeof(float));
        return false;
    }

    uint32_t state = atomic_load_explicit(&slot->state, memory_order_acquire);
    uint32_t gen   = atomic_load_explicit(&slot->generation, memory_order_acquire);
    uint64_t w_seq = atomic_load_explicit(&slot->write_seq, memory_order_acquire);
    uint64_t last_ns = atomic_load_explicit(&slot->last_host_time_ns, memory_order_relaxed);

    if (state == 0 || w_seq == 0) {
        reader->streaming = false;
        reader->fade_gain = 0.0f;
        memset(out_stereo_pcm, 0, (size_t)out_frames * 2u * sizeof(float));
        return false;
    }

    if (reader->bound_generation != gen) {
        ft_reader_init(reader);
        reader->bound_generation = gen;
    }

    /* 250 ms active producer window safely accommodates up to 4096-frame CoreAudio client IO buffers */
    uint64_t now_ns = ft_monotonic_ns();
    bool producer_active = (now_ns >= last_ns) ? ((now_ns - last_ns) < 250000000ULL) : true;

    double driver_sr = ft_shm_get_driver_sample_rate(handle);
    if (physical_sample_rate < 8000.0) physical_sample_rate = driver_sr;
    double nominal_ratio = driver_sr / physical_sample_rate;

    if (target_latency_frames < 512u) target_latency_frames = 512u;
    if (target_latency_frames > (FT_RING_FRAMES / 2u)) target_latency_frames = FT_RING_FRAMES / 2u;

    if (!reader->streaming) {
        if (!producer_active) {
            memset(out_stereo_pcm, 0, (size_t)out_frames * 2u * sizeof(float));
            return false;
        }
        double start_pos = (w_seq > target_latency_frames)
            ? (double)(w_seq - target_latency_frames)
            : 1.0;
        reader->read_pos     = start_pos;
        reader->err_ema      = 0.0;
        reader->err_integral = 0.0;
        reader->fade_gain    = 0.0f;
        reader->streaming    = true;
    }

    double avail = (double)w_seq - reader->read_pos;

    if (!producer_active && avail <= 2.0) {
        reader->streaming = false;
        reader->fade_gain = 0.0f;
        memset(out_stereo_pcm, 0, (size_t)out_frames * 2u * sizeof(float));
        return false;
    }

    const double max_safe_avail = (double)(FT_RING_FRAMES - 512u);
    if (avail < 2.0 || avail > max_safe_avail) {
        reader->read_pos = (w_seq > target_latency_frames)
            ? (double)(w_seq - target_latency_frames)
            : 1.0;
        reader->err_ema = 0.0;
        reader->fade_gain = 0.0f;
        avail = (double)w_seq - reader->read_pos;
    }

    /*
     * Critically-damped (zeta = 1.0) PI clock-drift servo:
     * Heavy EMA rejects block arrival jitter while zero-offset integrator locks
     * onto steady-state hardware crystal frequency offset (+/- 2500 ppm max).
     */
    double fill_error = avail - (double)target_latency_frames;
    reader->err_ema = 0.99 * reader->err_ema + 0.01 * fill_error;
    reader->err_integral += reader->err_ema * ((double)out_frames / physical_sample_rate);
    if (reader->err_integral > 5000.0)  reader->err_integral = 5000.0;
    if (reader->err_integral < -5000.0) reader->err_integral = -5000.0;

    const double kp = 6.5e-6;
    const double ki = 5.0e-7;
    double trim = kp * reader->err_ema + ki * reader->err_integral;
    if (trim > 0.0025)  trim = 0.0025;
    if (trim < -0.0025) trim = -0.0025;

    double step = nominal_ratio * (1.0 + trim);
    reader->current_ratio = step;

    const float* ring = slot->pcm;
    const float fade_step = (float)(1.0 / (0.0025 * physical_sample_rate));
    double pos = reader->read_pos;
    float  fg  = reader->fade_gain;
    bool   any_energy = false;

    for (uint32_t i = 0; i < out_frames; ++i) {
        if ((double)w_seq - pos < 2.0) {
            fg -= fade_step;
            if (fg < 0.0f) fg = 0.0f;
            uint32_t idx0 = ((uint32_t)pos) & FT_RING_MASK;
            out_stereo_pcm[i * 2u]      = ring[idx0 * 2u] * fg;
            out_stereo_pcm[i * 2u + 1u] = ring[idx0 * 2u + 1u] * fg;
            continue;
        }

        if (fg < 1.0f) {
            fg += fade_step;
            if (fg > 1.0f) fg = 1.0f;
        }

        uint64_t ipos = (uint64_t)pos;
        float    frac = (float)(pos - (double)ipos);

        uint32_t im1 = ((uint32_t)(ipos > 0 ? ipos - 1u : 0u)) & FT_RING_MASK;
        uint32_t i0  = ((uint32_t)ipos) & FT_RING_MASK;
        uint32_t i1  = ((uint32_t)(ipos + 1u)) & FT_RING_MASK;
        uint32_t i2  = ((uint32_t)(ipos + 2u)) & FT_RING_MASK;

        float l = ft_hermite4(frac, ring[im1 * 2u], ring[i0 * 2u], ring[i1 * 2u], ring[i2 * 2u]) * fg;
        float r = ft_hermite4(frac, ring[im1 * 2u + 1u], ring[i0 * 2u + 1u], ring[i1 * 2u + 1u], ring[i2 * 2u + 1u]) * fg;

        out_stereo_pcm[i * 2u]      = l;
        out_stereo_pcm[i * 2u + 1u] = r;

        if (!any_energy && (fabsf(l) > 1e-6f || fabsf(r) > 1e-6f)) {
            any_energy = true;
        }
        pos += step;
    }

    reader->read_pos  = pos;
    reader->fade_gain = fg;
    return any_energy;
}
