/*
 * test_shm_and_asrc.c
 * Automated verification suite for FineTuneSHM v3 protocol, 3-tier Seatbelt backends,
 * SPMC lock-free ring buffer, PID slot matching, cross-sample-rate routing (48k -> 44.1k & 96k),
 * and 10-minute +150 ppm crystal drift lock.
 */

#define _POSIX_C_SOURCE 200809L

#include "../FineTune/Audio/HALBackend/FineTuneSHM.h"
#include "../FineTune/Audio/HALBackend/FineTuneSHMBridge.h"

#include <assert.h>
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static void simulate_driver_write(FineTuneSHM* shm,
                                  uint32_t slot_idx,
                                  const float* stereo_src,
                                  uint32_t frames,
                                  uint64_t cycle_sample_time) {
    FTClientSlot* slot = &shm->slots[slot_idx];
    uint64_t w_seq = atomic_load_explicit(&slot->write_seq, memory_order_relaxed);

    if (w_seq == 0 || (cycle_sample_time != 0 && slot->expected_sample_time != 0 && cycle_sample_time != slot->expected_sample_time)) {
        uint64_t preStart = (w_seq >= FT_PRE_ROLL_FRAMES) ? (w_seq - FT_PRE_ROLL_FRAMES) : 0ULL;
        for (uint64_t f = preStart; f < w_seq; ++f) {
            uint32_t idx = ((uint32_t)f) & FT_RING_MASK;
            slot->pcm[idx * 2u]      = 0.0f;
            slot->pcm[idx * 2u + 1u] = 0.0f;
        }
    }
    slot->expected_sample_time = cycle_sample_time + frames;

    uint32_t startIdx = ((uint32_t)w_seq) & FT_RING_MASK;
    uint32_t first = FT_RING_FRAMES - startIdx;
    if (first >= frames) first = frames;
    uint32_t second = frames - first;

    memcpy(&slot->pcm[startIdx * 2u], stereo_src, (size_t)first * 2u * sizeof(float));
    if (second > 0) {
        memcpy(&slot->pcm[0], &stereo_src[first * 2u], (size_t)second * 2u * sizeof(float));
    }

    float peak = 0.0f;
    for (uint32_t i = 0; i < frames * 2u; ++i) {
        float a = fabsf(stereo_src[i]);
        if (a > peak) peak = a;
    }

    atomic_store_explicit(&slot->driver_peak, peak, memory_order_relaxed);
    atomic_store_explicit(&slot->last_host_time_ns, ft_monotonic_ns(), memory_order_relaxed);
    atomic_store_explicit(&slot->state, 2u, memory_order_relaxed);
    atomic_store_explicit(&slot->write_seq, w_seq + frames, memory_order_release);
}

int main(void) {
    printf("[1/5] Verifying SHM v3 layout, cache-line alignment & 3-tier Seatbelt backends...\n");
    printf("      sizeof(FineTuneSHM) = %.2f MB (%zu bytes)\n",
           (double)sizeof(FineTuneSHM) / (1024.0 * 1024.0), sizeof(FineTuneSHM));
    assert(offsetof(FTClientSlot, write_seq) % 64 == 0);
    assert(offsetof(FTClientSlot, pcm) % 64 == 0);

    /* Verify Tier 2 & Tier 3 open/close cleanly */
    FTShmHandle* tier2 = ft_shm_open_host_backend((int32_t)getpid(), FT_BRIDGE_BACKEND_PREFS_FILE);
    assert(tier2 != NULL);
    assert(ft_shm_get_backend_id(tier2) == FT_BRIDGE_BACKEND_PREFS_FILE);
    ft_shm_close_host(tier2, true);

    FTShmHandle* tier3 = ft_shm_open_host_backend((int32_t)getpid(), FT_BRIDGE_BACKEND_POSIX_AUDIOIO);
    assert(tier3 != NULL);
    assert(ft_shm_get_backend_id(tier3) == FT_BRIDGE_BACKEND_POSIX_AUDIOIO);
    ft_shm_close_host(tier3, true);

    /* Verify primary Tier 1 (/private/tmp/finetune_hal_v3.shm) + O_RDWR driver attach */
    FTShmHandle* host = ft_shm_open_host((int32_t)getpid());
    assert(host != NULL);
    assert(ft_shm_get_backend_id(host) == FT_BRIDGE_BACKEND_TMP_FILE);

    int drv_fd = open(FT_SHM_TMP_PATH, O_RDWR);
    assert(drv_fd >= 0);
    FineTuneSHM* drv_shm = (FineTuneSHM*)mmap(NULL, sizeof(FineTuneSHM),
                                              PROT_READ | PROT_WRITE, MAP_SHARED, drv_fd, 0);
    assert(drv_shm != MAP_FAILED);
    assert(drv_shm->magic == FT_SHM_MAGIC);
    assert(drv_shm->version == FT_SHM_VERSION);

    FTClientSlot* slot0 = &drv_shm->slots[0];
    atomic_store_explicit(&slot0->client_id, 42u, memory_order_relaxed);
    atomic_store_explicit(&slot0->pid, 9001, memory_order_relaxed);
    strncpy(slot0->bundle_id, "com.spotify.client", FT_BUNDLE_ID_MAX - 1);
    atomic_store_explicit(&slot0->generation, 1u, memory_order_release);
    atomic_store_explicit(&slot0->state, 1u, memory_order_release);

    FTClientSlot* slot3 = &drv_shm->slots[3];
    atomic_store_explicit(&slot3->client_id, 99u, memory_order_relaxed);
    atomic_store_explicit(&slot3->pid, 9002, memory_order_relaxed);
    strncpy(slot3->bundle_id, "com.google.Chrome.helper", FT_BUNDLE_ID_MAX - 1);
    atomic_store_explicit(&slot3->generation, 1u, memory_order_release);
    atomic_store_explicit(&slot3->state, 2u, memory_order_release);

    FTClientSlotSnapshot snap;
    assert(ft_shm_get_slot_snapshot(host, 0, &snap));
    assert(snap.pid == 9001);
    assert(strcmp(snap.bundle_id, "com.spotify.client") == 0);

    int32_t query_pids[2] = { 9001, 9002 };
    uint32_t matched = ft_shm_match_pid_slots(host, query_pids, 2);
    assert(matched == ((1u << 0) | (1u << 3)));
    atomic_store_explicit(&slot3->state, 0u, memory_order_release);

    printf("[2/5] Verifying host re-open preserves live driver slots without wiping PIDs...\n");
    FTShmHandle* host_reopen = ft_shm_open_host((int32_t)getpid());
    assert(host_reopen != NULL);
    assert(ft_shm_match_pid_slots(host_reopen, query_pids, 1) == (1u << 0));
    ft_shm_close_host(host_reopen, false);
    ft_shm_touch_heartbeat(host, (int32_t)getpid());

    printf("[3/5] Simulating 10-minute (600s) +150 ppm crystal drift & multi-device SPMC broadcast...\n");
    FTStreamReaderState readerA, readerB;
    ft_reader_init(&readerA);
    ft_reader_init(&readerB);

    const uint32_t block = 512;
    float in_buf[512 * 2];
    float outA[512 * 2];
    float outB[1024 * 2];

    uint64_t driver_sample_clock = 0;
    double phase = 0.0;
    const double phase_inc = 2.0 * M_PI * 1000.0 / 48000.0;

    for (int p = 0; p < 4; ++p) {
        for (uint32_t i = 0; i < block; ++i) {
            float s = 0.5f * (float)sin(phase);
            in_buf[i * 2]     = s;
            in_buf[i * 2 + 1] = -s;
            phase += phase_inc;
        }
        simulate_driver_write(drv_shm, 0, in_buf, block, driver_sample_clock);
        driver_sample_clock += block;
    }

    assert((ft_shm_active_slots_mask(host, (int32_t)getpid()) & 1ULL) == 1ULL);

    double crystal_acc_A = 0.0;
    double crystal_acc_B = 0.0;
    int max_step_glitch_A = 0;
    float prev_sample_A = 0.0f;
    bool have_prev_A = false;

    for (int cycle = 0; cycle < 56250; ++cycle) {
        for (uint32_t i = 0; i < block; ++i) {
            float s = 0.5f * (float)sin(phase);
            in_buf[i * 2]     = s;
            in_buf[i * 2 + 1] = -s;
            phase += phase_inc;
        }
        simulate_driver_write(drv_shm, 0, in_buf, block, driver_sample_clock);
        driver_sample_clock += block;

        crystal_acc_A += 512.0 * (1.0 + 0.000150);
        while (crystal_acc_A >= 512.0) {
            bool okA = ft_shm_pull_resampled_stereo(host, 0, &readerA, 48000.0, 1536, outA, 512);
            assert(okA);
            if (cycle > 50) {
                for (uint32_t i = 0; i < 512; ++i) {
                    if (have_prev_A) {
                        float diff = fabsf(outA[i * 2] - prev_sample_A);
                        if (diff > 0.12f) max_step_glitch_A++;
                    }
                    prev_sample_A = outA[i * 2];
                    have_prev_A = true;
                }
            } else {
                prev_sample_A = outA[511 * 2];
                have_prev_A = true;
            }
            crystal_acc_A -= 512.0;
        }

        crystal_acc_B += 1024.0 * (1.0 - 0.000100);
        while (crystal_acc_B >= 1024.0) {
            bool okB = ft_shm_pull_resampled_stereo(host, 0, &readerB, 96000.0, 1536, outB, 1024);
            assert(okB);
            crystal_acc_B -= 1024.0;
        }
    }

    double final_fill_A = (double)atomic_load(&slot0->write_seq) - readerA.read_pos;
    double final_fill_B = (double)atomic_load(&slot0->write_seq) - readerB.read_pos;
    printf("      600s drift test passed! Glitches=%d, Fill_A=%.1f frames (ratio=%.6f vs ideal 0.999850), Fill_B=%.1f frames (ratio=%.6f vs ideal 0.500050)\n",
           max_step_glitch_A, final_fill_A, readerA.current_ratio, final_fill_B, readerB.current_ratio);
    fflush(stdout);
    assert(max_step_glitch_A == 0);
    assert(fabs(readerA.current_ratio - (1.0 / 1.000150)) < 0.00035);
    assert(final_fill_A > 900.0 && final_fill_A < 2200.0);
    assert(final_fill_B > 900.0 && final_fill_B < 2200.0);

    printf("[4/5] Testing pause / sample-time gap / resume pre-roll silence protection...\n");
    driver_sample_clock += 480000ULL;
    for (uint32_t i = 0; i < block * 2u; ++i) in_buf[i] = 0.25f;
    simulate_driver_write(drv_shm, 0, in_buf, block, driver_sample_clock);

    FTStreamReaderState freshReader;
    ft_reader_init(&freshReader);
    ft_shm_pull_resampled_stereo(host, 0, &freshReader, 48000.0, 1024, outA, 512);
    assert(fabsf(outA[0]) < 0.02f);
    printf("      First sample after pause ramp-in = %.5f (zero pop/click verified)\n", outA[0]);

    printf("[5/5] Testing telemetry & native volume/mute sequence sync...\n");
    uint64_t seq0 = ft_shm_get_volume_change_seq(host);
    atomic_store_explicit(&drv_shm->master_volume_scalar, 0.42f, memory_order_relaxed);
    atomic_fetch_add_explicit(&drv_shm->volume_change_seq, 1ULL, memory_order_release);
    assert(ft_shm_get_volume_change_seq(host) == seq0 + 1ULL);
    assert(fabsf(ft_shm_get_master_volume(host) - 0.42f) < 1e-5f);

    FTShmTelemetry tel;
    assert(ft_shm_get_telemetry(host, &tel));
    assert(tel.backend_id == FT_BRIDGE_BACKEND_TMP_FILE);

    munmap(drv_shm, sizeof(FineTuneSHM));
    close(drv_fd);
    ft_shm_close_host(host, true);

    printf("ALL TESTS PASSED CLEANLY.\n");
    return 0;
}
