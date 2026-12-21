/*
 * FineTuneHALDriver.c
 * Zero-Privacy-Dot Output-Only CoreAudio HAL AudioServerPlugIn for FineTune (Dual-Engine v1.9.7).
 *
 * Key Design Properties:
 *   1. Strict Output-Only Device (ZERO Input Streams) -> macOS never classifies this
 *      device as a microphone -> ZERO Orange Dot, ZERO Microphone TCC permission.
 *   2. Per-Client Interception via kAudioServerPlugInIOOperationProcessOutput ->
 *      isolates each client PID's raw Float32 stereo PCM stream before mixing ->
 *      ZERO AudioHardwareCreateProcessTap -> ZERO Purple Dot, ZERO Audio Recording TCC.
 *   3. WriteMix Gapless Fallback -> supports >32 concurrent clients AND automatically
 *      handles any out-of-process host cycle where only WriteMix is invoked.
 *   4. Seatbelt-Compatible 3-Tier Shared Memory Auto-Attach -> works inside macOS 26/27
 *      com.apple.audio.Core-Audio-Driver-Service.helper sandbox (/private/tmp mmap,
 *      /Library/Preferences/Audio mmap, and ^AudioIO POSIX SHM) with full active-client
 *      backfill and CoreAudio custom-property ('ftdg') telemetry handshake.
 *   5. Native F10/F11/F12 Media Keys -> exposes kAudioVolumeControlClassID &
 *      kAudioMuteControlClassID -> ZERO Accessibility TCC permission required.
 *
 * License: GPL-3.0
 */

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "../FineTune/Audio/HALBackend/FineTuneSHM.h"

#ifndef O_NOFOLLOW
#define O_NOFOLLOW 0
#endif

/* Static Object ID Tree (Output-Only: no input stream or input controls exist!) */
enum {
    kObjectID_PlugIn               = kAudioObjectPlugInObject, /* 1 */
    kObjectID_Device               = 2,
    kObjectID_Stream_Output        = 3,
    kObjectID_Volume_Output_Master = 4,
    kObjectID_Mute_Output_Master   = 5
};

enum {
    kChangeAction_SetSampleRate = 1
};

static const Float64 kSupportedSampleRates[] = {
    44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0
};
static const UInt32 kNumSupportedSampleRates =
    (UInt32)(sizeof(kSupportedSampleRates) / sizeof(Float64));

static const UInt32  kZeroTimestampPeriodFrames = 4096;
static const Float32 kVolumeMinDB               = -64.0f;
static const Float32 kVolumeMaxDB               = 0.0f;

/* Driver State */
static pthread_mutex_t           gStateMutex       = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t           gIOMutex          = PTHREAD_MUTEX_INITIALIZER;
static UInt32                    gRefCount         = 0;
static AudioServerPlugInHostRef  gHost             = NULL;

static Float64                   gSampleRate       = 48000.0;
static Float64                   gPendingRate      = 48000.0;
static UInt64                    gIORunningCount   = 0;
static Boolean                   gStreamActive     = true;

static Float32                   gMasterVolScalar  = 1.0f;
static Boolean                   gMasterMuted      = false;

/* Monotonic ZeroTimeStamp anchor */
static Float64                   gHostTicksPerFrame = 0.0;
static UInt64                    gAnchorHostTime    = 0;
static UInt64                    gTimestampCount    = 0;
static Float64                   gPreviousTicks     = 0.0;
static UInt64                    gClockSeed         = 1;

/* Shared Memory Mapping (atomic pointer read lock-free on RT thread, mutated under gStateMutex) */
static int                       gShmFd            = -1;
static uint32_t                  gShmBackend       = FT_SHM_BACKEND_NONE;
static ino_t                     gShmInode         = 0;
static _Atomic(FineTuneSHM*)     gShm              = NULL;
static int                       gTmpOpenErrno     = 0;
static int                       gPrefsOpenErrno   = 0;
static int                       gPosixOpenErrno   = 0;

static dispatch_queue_t          gMonitorQueue     = NULL;
static dispatch_source_t         gMonitorTimer     = NULL;

/* Real-time IO cycle counters (accessed exclusively on CoreAudio's device IO thread) */
static uint32_t                  gCycleSlottedCount   = 0;
static uint32_t                  gCycleUnslottedCount = 0;

/* Fast lookup table: client_id -> slot index (0..FT_MAX_CLIENTS-1) */
typedef struct {
    bool     in_use;
    bool     io_running;
    UInt32   client_id;
    pid_t    pid;
    uint32_t generation;
    char     bundle_id[FT_BUNDLE_ID_MAX];
} LocalClientEntry;

static LocalClientEntry gLocalClients[FT_MAX_CLIENTS];

/*==================================================================================================
 * Helpers: Clock, CFString +1 Ownership & Seatbelt-Compatible Shared Memory
 *==================================================================================================*/

static inline uint64_t ft_driver_now_ns(void) {
#ifdef __APPLE__
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
#endif
}

static inline CFStringRef ft_retained_cfstr(CFStringRef str) {
    if (str != NULL) {
        CFRetain(str);
    }
    return str;
}

static void ft_recalc_ticks_per_frame(void) {
    struct mach_timebase_info tb;
    mach_timebase_info(&tb);
    Float64 hostClockFreq = ((Float64)tb.denom / (Float64)tb.numer) * 1000000000.0;
    gHostTicksPerFrame = hostClockFreq / gSampleRate;
}

static bool ft_is_valid_rate(Float64 rate) {
    for (UInt32 i = 0; i < kNumSupportedSampleRates; ++i) {
        if (fabs(rate - kSupportedSampleRates[i]) < 0.5) return true;
    }
    return false;
}

static Float32 ft_scalar_to_db(Float32 s) {
    if (s <= 0.0001f) return kVolumeMinDB;
    if (s >= 1.0f)    return kVolumeMaxDB;
    /* Quadratic curve matching macOS Control Center feel */
    return kVolumeMinDB + (s * s) * (kVolumeMaxDB - kVolumeMinDB);
}

static Float32 ft_db_to_scalar(Float32 db) {
    if (db <= kVolumeMinDB) return 0.0f;
    if (db >= kVolumeMaxDB) return 1.0f;
    Float32 norm = (db - kVolumeMinDB) / (kVolumeMaxDB - kVolumeMinDB);
    return sqrtf(norm);
}

static uint32_t ft_count_active_local_clients_locked(void) {
    uint32_t count = 0;
    for (UInt32 i = 0; i < FT_MAX_CLIENTS; ++i) {
        if (gLocalClients[i].in_use) {
            ++count;
        }
    }
    return count;
}

/*
 * Backfills all currently registered CoreAudio clients (including clients whose AddDeviceClient
 * and StartIO occurred BEFORE FineTune.app launched or mapped shared memory) into FineTuneSHM.
 * Must be called with gStateMutex held.
 */
static void ft_driver_sync_clients_to_shm_locked(FineTuneSHM* shm) {
    if (shm == NULL) return;

    uint32_t activeCount = 0;
    for (UInt32 i = 0; i < FT_MAX_CLIENTS; ++i) {
        FTClientSlot* slot = &shm->slots[i];
        if (!gLocalClients[i].in_use) {
            continue;
        }
        ++activeCount;

        uint32_t curState = atomic_load_explicit(&slot->state, memory_order_acquire);
        uint32_t curClient = atomic_load_explicit(&slot->client_id, memory_order_relaxed);
        int32_t  curPid = atomic_load_explicit(&slot->pid, memory_order_relaxed);

        if (curState == 0u ||
            curClient != gLocalClients[i].client_id ||
            curPid != (int32_t)gLocalClients[i].pid) {
            atomic_store_explicit(&slot->state, 0u, memory_order_release);

            memcpy(slot->bundle_id, gLocalClients[i].bundle_id, FT_BUNDLE_ID_MAX);
            slot->bundle_id[FT_BUNDLE_ID_MAX - 1] = '\0';
            memset(slot->pcm, 0, sizeof(slot->pcm));
            slot->expected_sample_time = 0;

            uint32_t gen = gLocalClients[i].generation;
            if (gen == 0u) {
                gen = atomic_load_explicit(&slot->generation, memory_order_relaxed) + 1u;
                if (gen == 0u) gen = 1u;
                gLocalClients[i].generation = gen;
            }

            atomic_store_explicit(&slot->client_id, gLocalClients[i].client_id, memory_order_relaxed);
            atomic_store_explicit(&slot->pid, (int32_t)gLocalClients[i].pid, memory_order_relaxed);
            atomic_store_explicit(&slot->write_seq, 0ULL, memory_order_relaxed);
            atomic_store_explicit(&slot->last_host_time_ns, 0ULL, memory_order_relaxed);
            atomic_store_explicit(&slot->driver_peak, 0.0f, memory_order_relaxed);
            atomic_store_explicit(&slot->generation, gen, memory_order_release);
            atomic_store_explicit(&slot->state, gLocalClients[i].io_running ? 2u : 1u, memory_order_release);
        } else if (gLocalClients[i].io_running && curState == 1u) {
            atomic_store_explicit(&slot->state, 2u, memory_order_release);
        }
    }

    atomic_store_explicit(&shm->active_clients, activeCount, memory_order_relaxed);
    atomic_store_explicit(&shm->overflow_slot.state, 1u, memory_order_release);
}

typedef struct {
    FineTuneSHM* ptr;
    int          fd;
} FTRetiredShmCtx;

static void ft_retired_shm_cleanup_f(void* rawCtx) {
    FTRetiredShmCtx* ctx = (FTRetiredShmCtx*)rawCtx;
    if (ctx == NULL) return;
    if (ctx->ptr != NULL) {
        munmap(ctx->ptr, sizeof(FineTuneSHM));
    }
    if (ctx->fd >= 0) {
        close(ctx->fd);
    }
    free(ctx);
}

static void ft_driver_retire_shm_locked(void) {
    FineTuneSHM* oldPtr = atomic_exchange_explicit(&gShm, NULL, memory_order_acq_rel);
    int oldFd = gShmFd;
    gShmFd      = -1;
    gShmBackend = FT_SHM_BACKEND_NONE;
    gShmInode   = 0;

    if (oldPtr != NULL || oldFd >= 0) {
        FTRetiredShmCtx* ctx = (FTRetiredShmCtx*)calloc(1, sizeof(FTRetiredShmCtx));
        if (ctx != NULL) {
            ctx->ptr = oldPtr;
            ctx->fd  = oldFd;
            /* Defer munmap by 2.0s so any in-flight real-time DoIOOperation completes safely */
            dispatch_after_f(
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0),
                ctx,
                ft_retired_shm_cleanup_f
            );
        }
    }
}

static FineTuneSHM* ft_try_map_valid_host_fd(int fd, ino_t* out_inode) {
    struct stat st;
    if (fstat(fd, &st) != 0 || (size_t)st.st_size != sizeof(FineTuneSHM)) {
        return NULL;
    }

    void* ptr = mmap(NULL, sizeof(FineTuneSHM), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (ptr == MAP_FAILED) {
        return NULL;
    }

    FineTuneSHM* candidate = (FineTuneSHM*)ptr;
    if (candidate->magic != FT_SHM_MAGIC ||
        candidate->version != FT_SHM_VERSION ||
        candidate->struct_size != (uint32_t)sizeof(FineTuneSHM)) {
        munmap(ptr, sizeof(FineTuneSHM));
        return NULL;
    }

    if (out_inode != NULL) {
        *out_inode = st.st_ino;
    }
    return candidate;
}

/*
 * Attaches to the Host-created shared memory segment from inside Core-Audio-Driver-Service.helper.
 * Probes 3 ordered Seatbelt-compatible backends WITHOUT O_CREAT so _coreaudiod never creates
 * a cross-UID sticky-directory blocker:
 *   1. /private/tmp/finetune_hal_v3.shm
 *   2. /Library/Preferences/Audio/finetune_hal_v3.shm
 *   3. shm_open("AudioIO_FineTune_v3", O_RDWR, 0)
 * Must be called with gStateMutex held (never on the real-time IO thread).
 */
static void ft_driver_ensure_shm_locked(void) {
    FineTuneSHM* current = atomic_load_explicit(&gShm, memory_order_relaxed);
    if (current != NULL) {
        bool valid = (current->magic == FT_SHM_MAGIC && current->version == FT_SHM_VERSION);
        if (valid && (gShmBackend == FT_SHM_BACKEND_TMP_FILE || gShmBackend == FT_SHM_BACKEND_PREFS_FILE)) {
            const char* activePath = (gShmBackend == FT_SHM_BACKEND_TMP_FILE) ? FT_SHM_TMP_PATH : FT_SHM_PREFS_PATH;
            struct stat pathSt;
            if (stat(activePath, &pathSt) != 0 || pathSt.st_ino != gShmInode || (size_t)pathSt.st_size != sizeof(FineTuneSHM)) {
                valid = false;
            }
        }
        if (valid) {
            ft_driver_sync_clients_to_shm_locked(current);
            return;
        }
        ft_driver_retire_shm_locked();
    }

    FineTuneSHM* mapped = NULL;
    int mappedFd = -1;
    uint32_t mappedBackend = FT_SHM_BACKEND_NONE;
    ino_t mappedInode = 0;

    /* Tier 1: /private/tmp/finetune_hal_v3.shm */
    int fd1 = open(FT_SHM_TMP_PATH, O_RDWR | O_NOFOLLOW);
    if (fd1 >= 0) {
        gTmpOpenErrno = 0;
        mapped = ft_try_map_valid_host_fd(fd1, &mappedInode);
        if (mapped != NULL) {
            mappedFd = fd1;
            mappedBackend = FT_SHM_BACKEND_TMP_FILE;
        } else {
            close(fd1);
        }
    } else {
        gTmpOpenErrno = errno;
    }

    /* Tier 2: /Library/Preferences/Audio/finetune_hal_v3.shm */
    if (mapped == NULL) {
        int fd2 = open(FT_SHM_PREFS_PATH, O_RDWR | O_NOFOLLOW);
        if (fd2 >= 0) {
            gPrefsOpenErrno = 0;
            mapped = ft_try_map_valid_host_fd(fd2, &mappedInode);
            if (mapped != NULL) {
                mappedFd = fd2;
                mappedBackend = FT_SHM_BACKEND_PREFS_FILE;
            } else {
                close(fd2);
            }
        } else {
            gPrefsOpenErrno = errno;
        }
    }

    /* Tier 3: Seatbelt ^AudioIO POSIX shared memory */
    if (mapped == NULL) {
        int fd3 = shm_open(FT_SHM_POSIX_NAME, O_RDWR, 0);
        if (fd3 >= 0) {
            gPosixOpenErrno = 0;
            mapped = ft_try_map_valid_host_fd(fd3, &mappedInode);
            if (mapped != NULL) {
                mappedFd = fd3;
                mappedBackend = FT_SHM_BACKEND_POSIX_AUDIOIO;
            } else {
                close(fd3);
            }
        } else {
            gPosixOpenErrno = errno;
        }
    }

    if (mapped == NULL) {
        return;
    }

    gShmFd      = mappedFd;
    gShmBackend = mappedBackend;
    gShmInode   = mappedInode;

    atomic_store_explicit(&mapped->active_backend, mappedBackend, memory_order_relaxed);
    atomic_store_explicit(&mapped->driver_sample_rate, gSampleRate, memory_order_relaxed);
    atomic_store_explicit(&mapped->master_volume_scalar, gMasterVolScalar, memory_order_relaxed);
    atomic_store_explicit(&mapped->master_muted, gMasterMuted ? 1u : 0u, memory_order_relaxed);
    atomic_store_explicit(&mapped->driver_heartbeat_ns, ft_driver_now_ns(), memory_order_relaxed);

    ft_driver_sync_clients_to_shm_locked(mapped);
    atomic_store_explicit(&gShm, mapped, memory_order_release);
}

static void ft_driver_monitor_tick_f(void* ctx) {
    (void)ctx;
    pthread_mutex_lock(&gStateMutex);
    ft_driver_ensure_shm_locked();
    pthread_mutex_unlock(&gStateMutex);
}

static void ft_driver_request_rate_change_f(void* ctx) {
    (void)ctx;
    if (gHost != NULL) {
        gHost->RequestDeviceConfigurationChange(gHost, kObjectID_Device, kChangeAction_SetSampleRate, NULL);
    }
}

static void ft_driver_start_background_monitor_once(void) {
    if (gMonitorTimer != NULL) return;
    gMonitorQueue = dispatch_queue_create("com.finetune.hal.shm-monitor", DISPATCH_QUEUE_SERIAL);
    if (gMonitorQueue == NULL) return;

    gMonitorTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gMonitorQueue);
    if (gMonitorTimer == NULL) return;

    dispatch_source_set_timer(
        gMonitorTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(500 * NSEC_PER_MSEC)),
        1 * NSEC_PER_SEC,
        250 * NSEC_PER_MSEC
    );
    dispatch_source_set_event_handler_f(gMonitorTimer, ft_driver_monitor_tick_f);
    dispatch_resume(gMonitorTimer);
}

/*==================================================================================================
 * Forward Declarations (23 COM Interface Functions)
 *==================================================================================================*/

void* FineTuneHAL_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID);
static HRESULT  FineTuneHAL_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface);
static ULONG    FineTuneHAL_AddRef(void* inDriver);
static ULONG    FineTuneHAL_Release(void* inDriver);
static OSStatus FineTuneHAL_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus FineTuneHAL_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID);
static OSStatus FineTuneHAL_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus FineTuneHAL_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus FineTuneHAL_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus FineTuneHAL_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static OSStatus FineTuneHAL_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static Boolean  FineTuneHAL_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress);
static OSStatus FineTuneHAL_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable);
static OSStatus FineTuneHAL_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize);
static OSStatus FineTuneHAL_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData);
static OSStatus FineTuneHAL_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData);
static OSStatus FineTuneHAL_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus FineTuneHAL_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus FineTuneHAL_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed);
static OSStatus FineTuneHAL_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace);
static OSStatus FineTuneHAL_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
static OSStatus FineTuneHAL_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer);
static OSStatus FineTuneHAL_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);

static AudioServerPlugInDriverInterface gDriverInterface = {
    NULL,
    FineTuneHAL_QueryInterface,
    FineTuneHAL_AddRef,
    FineTuneHAL_Release,
    FineTuneHAL_Initialize,
    FineTuneHAL_CreateDevice,
    FineTuneHAL_DestroyDevice,
    FineTuneHAL_AddDeviceClient,
    FineTuneHAL_RemoveDeviceClient,
    FineTuneHAL_PerformDeviceConfigurationChange,
    FineTuneHAL_AbortDeviceConfigurationChange,
    FineTuneHAL_HasProperty,
    FineTuneHAL_IsPropertySettable,
    FineTuneHAL_GetPropertyDataSize,
    FineTuneHAL_GetPropertyData,
    FineTuneHAL_SetPropertyData,
    FineTuneHAL_StartIO,
    FineTuneHAL_StopIO,
    FineTuneHAL_GetZeroTimeStamp,
    FineTuneHAL_WillDoIOOperation,
    FineTuneHAL_BeginIOOperation,
    FineTuneHAL_DoIOOperation,
    FineTuneHAL_EndIOOperation
};

static AudioServerPlugInDriverInterface* gDriverInterfacePtr = &gDriverInterface;
static AudioServerPlugInDriverRef        gDriverRef          = &gDriverInterfacePtr;

/*==================================================================================================
 * Factory & IUnknown Lifecycle
 *==================================================================================================*/

__attribute__((visibility("default")))
void* FineTuneHAL_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return gDriverRef;
    }
    return NULL;
}

static HRESULT FineTuneHAL_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    if (inDriver != gDriverRef || outInterface == NULL) {
        return kAudioHardwareBadObjectError;
    }
    CFUUIDRef reqUUID = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (reqUUID == NULL) return kAudioHardwareIllegalOperationError;

    HRESULT res = E_NOINTERFACE;
    if (CFEqual(reqUUID, IUnknownUUID) || CFEqual(reqUUID, kAudioServerPlugInDriverInterfaceUUID)) {
        pthread_mutex_lock(&gStateMutex);
        if (gRefCount < UINT32_MAX) ++gRefCount;
        pthread_mutex_unlock(&gStateMutex);
        *outInterface = gDriverRef;
        res = S_OK;
    }
    CFRelease(reqUUID);
    return res;
}

static ULONG FineTuneHAL_AddRef(void* inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    if (gRefCount < UINT32_MAX) ++gRefCount;
    ULONG rc = gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return rc;
}

static ULONG FineTuneHAL_Release(void* inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    if (gRefCount > 0) --gRefCount;
    ULONG rc = gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return rc;
}

static OSStatus FineTuneHAL_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    gHost = inHost;
    ft_recalc_ticks_per_frame();
    memset(gLocalClients, 0, sizeof(gLocalClients));
    ft_driver_ensure_shm_locked();
    ft_driver_start_background_monitor_once();
    pthread_mutex_unlock(&gStateMutex);
    return 0;
}

static OSStatus FineTuneHAL_CreateDevice(AudioServerPlugInDriverRef inDriver,
                                         CFDictionaryRef inDescription,
                                         const AudioServerPlugInClientInfo* inClientInfo,
                                         AudioObjectID* outDeviceObjectID) {
    (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus FineTuneHAL_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDeviceObjectID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    return kAudioHardwareUnsupportedOperationError;
}

/*==================================================================================================
 * Per-Client Registration (Maps CoreAudio ClientID -> PID + BundleID Slot)
 *==================================================================================================*/

static OSStatus FineTuneHAL_AddDeviceClient(AudioServerPlugInDriverRef inDriver,
                                            AudioObjectID inDeviceObjectID,
                                            const AudioServerPlugInClientInfo* inClientInfo) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    if (inClientInfo == NULL) return 0;

    pthread_mutex_lock(&gStateMutex);
    ft_driver_ensure_shm_locked();

    /* Check if client_id already registered */
    int targetIdx = -1;
    for (UInt32 i = 0; i < FT_MAX_CLIENTS; ++i) {
        if (gLocalClients[i].in_use && gLocalClients[i].client_id == inClientInfo->mClientID) {
            targetIdx = (int)i;
            break;
        }
    }
    if (targetIdx < 0) {
        for (UInt32 i = 0; i < FT_MAX_CLIENTS; ++i) {
            if (!gLocalClients[i].in_use) {
                targetIdx = (int)i;
                break;
            }
        }
    }

    if (targetIdx >= 0) {
        uint32_t nextGen = gLocalClients[targetIdx].generation + 1u;
        if (nextGen == 0u) nextGen = 1u;

        gLocalClients[targetIdx].in_use     = true;
        gLocalClients[targetIdx].io_running = false;
        gLocalClients[targetIdx].client_id  = inClientInfo->mClientID;
        gLocalClients[targetIdx].pid        = inClientInfo->mProcessID;
        gLocalClients[targetIdx].generation = nextGen;
        memset(gLocalClients[targetIdx].bundle_id, 0, FT_BUNDLE_ID_MAX);
        if (inClientInfo->mBundleID != NULL) {
            CFStringGetCString(inClientInfo->mBundleID,
                               gLocalClients[targetIdx].bundle_id,
                               FT_BUNDLE_ID_MAX,
                               kCFStringEncodingUTF8);
        }

        FineTuneSHM* shm = atomic_load_explicit(&gShm, memory_order_relaxed);
        if (shm != NULL) {
            FTClientSlot* slot = &shm->slots[targetIdx];
            atomic_store_explicit(&slot->state, 0u, memory_order_release);

            memcpy(slot->bundle_id, gLocalClients[targetIdx].bundle_id, FT_BUNDLE_ID_MAX);
            memset(slot->pcm, 0, sizeof(slot->pcm));
            slot->expected_sample_time = 0;

            uint32_t shmGen = atomic_load_explicit(&slot->generation, memory_order_relaxed) + 1u;
            if (shmGen > nextGen) {
                nextGen = shmGen;
                gLocalClients[targetIdx].generation = nextGen;
            }

            atomic_store_explicit(&slot->client_id, inClientInfo->mClientID, memory_order_relaxed);
            atomic_store_explicit(&slot->pid, (int32_t)inClientInfo->mProcessID, memory_order_relaxed);
            atomic_store_explicit(&slot->write_seq, 0ULL, memory_order_relaxed);
            atomic_store_explicit(&slot->last_host_time_ns, 0ULL, memory_order_relaxed);
            atomic_store_explicit(&slot->driver_peak, 0.0f, memory_order_relaxed);
            atomic_store_explicit(&slot->generation, nextGen, memory_order_release);
            atomic_store_explicit(&slot->state, 1u, memory_order_release);
            atomic_store_explicit(&shm->active_clients, ft_count_active_local_clients_locked(), memory_order_relaxed);
        }
    }

    pthread_mutex_unlock(&gStateMutex);
    return 0;
}

static OSStatus FineTuneHAL_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver,
                                               AudioObjectID inDeviceObjectID,
                                               const AudioServerPlugInClientInfo* inClientInfo) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    if (inClientInfo == NULL) return 0;

    pthread_mutex_lock(&gStateMutex);
    FineTuneSHM* shm = atomic_load_explicit(&gShm, memory_order_relaxed);
    for (UInt32 i = 0; i < FT_MAX_CLIENTS; ++i) {
        if (gLocalClients[i].in_use && gLocalClients[i].client_id == inClientInfo->mClientID) {
            gLocalClients[i].in_use     = false;
            gLocalClients[i].io_running = false;
            gLocalClients[i].client_id  = 0;
            gLocalClients[i].pid        = 0;
            memset(gLocalClients[i].bundle_id, 0, FT_BUNDLE_ID_MAX);

            if (shm != NULL) {
                FTClientSlot* slot = &shm->slots[i];
                atomic_store_explicit(&slot->state, 0u, memory_order_release);
                atomic_store_explicit(&slot->driver_peak, 0.0f, memory_order_relaxed);
                atomic_store_explicit(&shm->active_clients, ft_count_active_local_clients_locked(), memory_order_relaxed);
            }
            break;
        }
    }
    pthread_mutex_unlock(&gStateMutex);
    return 0;
}

/*==================================================================================================
 * Configuration Change (Sample Rate Switch)
 *==================================================================================================*/

static OSStatus FineTuneHAL_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                             AudioObjectID inDeviceObjectID,
                                                             UInt64 inChangeAction,
                                                             void* inChangeInfo) {
    (void)inChangeInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }

    if (inChangeAction == kChangeAction_SetSampleRate) {
        pthread_mutex_lock(&gStateMutex);
        pthread_mutex_lock(&gIOMutex);
        if (ft_is_valid_rate(gPendingRate)) {
            gSampleRate = gPendingRate;
            ft_recalc_ticks_per_frame();
            gAnchorHostTime = mach_absolute_time();
            gTimestampCount = 0;
            gPreviousTicks  = 0.0;
            ++gClockSeed;
            FineTuneSHM* shm = atomic_load_explicit(&gShm, memory_order_relaxed);
            if (shm != NULL) {
                atomic_store_explicit(&shm->driver_sample_rate, gSampleRate, memory_order_release);
            }
        }
        pthread_mutex_unlock(&gIOMutex);
        pthread_mutex_unlock(&gStateMutex);
    }
    return 0;
}

static OSStatus FineTuneHAL_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                           AudioObjectID inDeviceObjectID,
                                                           UInt64 inChangeAction,
                                                           void* inChangeInfo) {
    (void)inChangeAction; (void)inChangeInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return 0;
}

/*==================================================================================================
 * Property Queries (Strict Output-Only Device Tree + 'ftdg' XPC Diagnostics)
 *==================================================================================================*/

static Boolean FineTuneHAL_HasProperty(AudioServerPlugInDriverRef inDriver,
                                       AudioObjectID inObjectID,
                                       pid_t inClientProcessID,
                                       const AudioObjectPropertyAddress* inAddress) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL) return false;

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyBoxList:
                case kAudioPlugInPropertyTranslateUIDToBox:
                case kAudioPlugInPropertyDeviceList:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                case kAudioPlugInPropertyResourceBundle:
                    return true;
            }
            break;

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioObjectPropertyCustomPropertyInfoList:
                case FT_DIAG_PROP_SELECTOR:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyRelatedDevices:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioObjectPropertyControlList:
                case kAudioDevicePropertyNominalSampleRate:
                case kAudioDevicePropertyAvailableNominalSampleRates:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                case kAudioDevicePropertyStreams:
                    return true;

                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                    return true;

                case kAudioDevicePropertyPreferredChannelsForStereo:
                case kAudioDevicePropertyPreferredChannelLayout:
                    /* Output-only stereo layout (0 input channels) */
                    return (inAddress->mScope == kAudioObjectPropertyScopeOutput ||
                            inAddress->mScope == kAudioObjectPropertyScopeGlobal);
            }
            break;

        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    return true;
            }
            break;

        case kObjectID_Volume_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                case kAudioLevelControlPropertyScalarValue:
                case kAudioLevelControlPropertyDecibelValue:
                case kAudioLevelControlPropertyDecibelRange:
                case kAudioLevelControlPropertyConvertScalarToDecibels:
                case kAudioLevelControlPropertyConvertDecibelsToScalar:
                    return true;
            }
            break;

        case kObjectID_Mute_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                case kAudioBooleanControlPropertyValue:
                    return true;
            }
            break;
    }
    return false;
}

static inline bool ft_is_valid_object(AudioObjectID inObjectID) {
    return (inObjectID == kObjectID_PlugIn ||
            inObjectID == kObjectID_Device ||
            inObjectID == kObjectID_Stream_Output ||
            inObjectID == kObjectID_Volume_Output_Master ||
            inObjectID == kObjectID_Mute_Output_Master);
}

static OSStatus FineTuneHAL_IsPropertySettable(AudioServerPlugInDriverRef inDriver,
                                               AudioObjectID inObjectID,
                                               pid_t inClientProcessID,
                                               const AudioObjectPropertyAddress* inAddress,
                                               Boolean* outIsSettable) {
    if (inDriver != gDriverRef || !ft_is_valid_object(inObjectID)) {
        return kAudioHardwareBadObjectError;
    }
    if (inAddress == NULL || outIsSettable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!FineTuneHAL_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    *outIsSettable = false;
    if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        *outIsSettable = true;
    } else if (inObjectID == kObjectID_Stream_Output &&
               (inAddress->mSelector == kAudioStreamPropertyIsActive ||
                inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
                inAddress->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        *outIsSettable = true;
    } else if (inObjectID == kObjectID_Volume_Output_Master &&
               (inAddress->mSelector == kAudioLevelControlPropertyScalarValue ||
                inAddress->mSelector == kAudioLevelControlPropertyDecibelValue)) {
        *outIsSettable = true;
    } else if (inObjectID == kObjectID_Mute_Output_Master &&
               inAddress->mSelector == kAudioBooleanControlPropertyValue) {
        *outIsSettable = true;
    }
    return 0;
}

static OSStatus FineTuneHAL_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver,
                                                AudioObjectID inObjectID,
                                                pid_t inClientProcessID,
                                                const AudioObjectPropertyAddress* inAddress,
                                                UInt32 inQualifierDataSize,
                                                const void* inQualifierData,
                                                UInt32* outDataSize) {
    (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef || !ft_is_valid_object(inObjectID)) {
        return kAudioHardwareBadObjectError;
    }
    if (inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!FineTuneHAL_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyOwner:
                case kAudioPlugInPropertyTranslateUIDToBox:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                    *outDataSize = sizeof(AudioObjectID); return 0;
                case kAudioPlugInPropertyBoxList:
                    *outDataSize = 0; return 0;
                case kAudioObjectPropertyManufacturer:
                case kAudioPlugInPropertyResourceBundle:
                    *outDataSize = sizeof(CFStringRef); return 0;
            }
            break;

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyOwner:
                case kAudioDevicePropertyRelatedDevices:
                    *outDataSize = sizeof(AudioObjectID); return 0;
                case kAudioObjectPropertyCustomPropertyInfoList:
                    *outDataSize = sizeof(AudioServerPlugInCustomPropertyInfo); return 0;
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                case FT_DIAG_PROP_SELECTOR:
                    *outDataSize = sizeof(CFStringRef); return 0;
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioDevicePropertyNominalSampleRate:
                    *outDataSize = sizeof(Float64); return 0;
                case kAudioDevicePropertyAvailableNominalSampleRates:
                    *outDataSize = kNumSupportedSampleRates * sizeof(AudioValueRange); return 0;
                case kAudioDevicePropertyPreferredChannelsForStereo:
                    *outDataSize = 2 * sizeof(UInt32); return 0;
                case kAudioDevicePropertyPreferredChannelLayout:
                    *outDataSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                                            FT_CHANNELS * sizeof(AudioChannelDescription));
                    return 0;
                case kAudioDevicePropertyStreams:
                    /* CRITICAL: Input scope MUST return 0 bytes so macOS sees 0 microphones! */
                    *outDataSize = (inAddress->mScope == kAudioObjectPropertyScopeInput)
                        ? 0 : sizeof(AudioObjectID);
                    return 0;
                case kAudioObjectPropertyControlList:
                    *outDataSize = (inAddress->mScope == kAudioObjectPropertyScopeInput)
                        ? 0 : (2 * sizeof(AudioObjectID));
                    return 0;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = (inAddress->mScope == kAudioObjectPropertyScopeInput)
                        ? 0 : (3 * sizeof(AudioObjectID));
                    return 0;
            }
            break;

        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyOwner:
                    *outDataSize = sizeof(AudioObjectID); return 0;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0; return 0;
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    *outDataSize = sizeof(AudioStreamBasicDescription); return 0;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    *outDataSize = kNumSupportedSampleRates * sizeof(AudioStreamRangedDescription);
                    return 0;
            }
            break;

        case kObjectID_Volume_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyOwner:
                    *outDataSize = sizeof(AudioObjectID); return 0;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0; return 0;
                case kAudioControlPropertyScope:
                    *outDataSize = sizeof(AudioObjectPropertyScope); return 0;
                case kAudioControlPropertyElement:
                    *outDataSize = sizeof(AudioObjectPropertyElement); return 0;
                case kAudioLevelControlPropertyScalarValue:
                case kAudioLevelControlPropertyDecibelValue:
                case kAudioLevelControlPropertyConvertScalarToDecibels:
                case kAudioLevelControlPropertyConvertDecibelsToScalar:
                    *outDataSize = sizeof(Float32); return 0;
                case kAudioLevelControlPropertyDecibelRange:
                    *outDataSize = sizeof(AudioValueRange); return 0;
            }
            break;

        case kObjectID_Mute_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyOwner:
                    *outDataSize = sizeof(AudioObjectID); return 0;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0; return 0;
                case kAudioControlPropertyScope:
                    *outDataSize = sizeof(AudioObjectPropertyScope); return 0;
                case kAudioControlPropertyElement:
                    *outDataSize = sizeof(AudioObjectPropertyElement); return 0;
                case kAudioBooleanControlPropertyValue:
                    *outDataSize = sizeof(UInt32); return 0;
            }
            break;
    }
    return kAudioHardwareUnknownPropertyError;
}

static void ft_fill_asbd(AudioStreamBasicDescription* asbd, Float64 rate) {
    memset(asbd, 0, sizeof(AudioStreamBasicDescription));
    asbd->mSampleRate       = rate;
    asbd->mFormatID         = kAudioFormatLinearPCM;
    asbd->mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    asbd->mBytesPerPacket   = FT_CHANNELS * sizeof(Float32);
    asbd->mFramesPerPacket  = 1;
    asbd->mBytesPerFrame    = FT_CHANNELS * sizeof(Float32);
    asbd->mChannelsPerFrame = FT_CHANNELS;
    asbd->mBitsPerChannel   = 32;
}

static OSStatus FineTuneHAL_GetPropertyData(AudioServerPlugInDriverRef inDriver,
                                            AudioObjectID inObjectID,
                                            pid_t inClientProcessID,
                                            const AudioObjectPropertyAddress* inAddress,
                                            UInt32 inQualifierDataSize,
                                            const void* inQualifierData,
                                            UInt32 inDataSize,
                                            UInt32* outDataSize,
                                            void* outData) {
    if (inDriver != gDriverRef || !ft_is_valid_object(inObjectID)) {
        return kAudioHardwareBadObjectError;
    }
    /*
     * CRITICAL FOR macOS HALS_UCRemotePlugIn (out-of-process XPC HAL host):
     * When GetPropertyDataSize returns 0 (e.g. kAudioPlugInPropertyBoxList, 0 input streams,
     * 0 input controls, or 0 owned sub-objects), HALS_UCRemotePlugIn invokes GetPropertyData
     * with inDataSize == 0 and outData == NULL.
     */
    if (inAddress == NULL || outDataSize == NULL || (inDataSize > 0 && outData == NULL)) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!FineTuneHAL_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioPlugInClassID;
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kAudioObjectUnknown;
                    *outDataSize = sizeof(AudioObjectID); return 0;
                case kAudioObjectPropertyManufacturer:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = ft_retained_cfstr(CFSTR("FineTune Open Source"));
                    *outDataSize = sizeof(CFStringRef); return 0;
                case kAudioPlugInPropertyBoxList:
                    *outDataSize = 0; return 0;
                case kAudioPlugInPropertyTranslateUIDToBox:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kAudioObjectUnknown;
                    *outDataSize = sizeof(AudioObjectID); return 0;
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                    if (inDataSize >= sizeof(AudioObjectID)) {
                        ((AudioObjectID*)outData)[0] = kObjectID_Device;
                        *outDataSize = sizeof(AudioObjectID);
                    } else {
                        *outDataSize = 0;
                    }
                    return 0;
                case kAudioPlugInPropertyTranslateUIDToDevice: {
                    if (inDataSize < sizeof(AudioObjectID) ||
                        inQualifierData == NULL ||
                        inQualifierDataSize != sizeof(CFStringRef)) {
                        return kAudioHardwareBadPropertySizeError;
                    }
                    CFStringRef q = *((const CFStringRef*)inQualifierData);
                    if (q != NULL && CFStringCompare(q, CFSTR(FT_DEVICE_UID), 0) == kCFCompareEqualTo) {
                        *((AudioObjectID*)outData) = kObjectID_Device;
                    } else {
                        *((AudioObjectID*)outData) = kAudioObjectUnknown;
                    }
                    *outDataSize = sizeof(AudioObjectID);
                    return 0;
                }
                case kAudioPlugInPropertyResourceBundle:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = ft_retained_cfstr(CFSTR(""));
                    *outDataSize = sizeof(CFStringRef); return 0;
            }
            break;

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioDeviceClassID;
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_PlugIn;
                    *outDataSize = sizeof(AudioObjectID); return 0;
                case kAudioObjectPropertyCustomPropertyInfoList:
                    if (inDataSize >= sizeof(AudioServerPlugInCustomPropertyInfo)) {
                        AudioServerPlugInCustomPropertyInfo* info = (AudioServerPlugInCustomPropertyInfo*)outData;
                        info[0].mSelector          = FT_DIAG_PROP_SELECTOR;
                        info[0].mPropertyDataType  = kAudioServerPlugInCustomPropertyDataTypeCFString;
                        info[0].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
                        *outDataSize = sizeof(AudioServerPlugInCustomPropertyInfo);
                    } else {
                        *outDataSize = 0;
                    }
                    return 0;
                case FT_DIAG_PROP_SELECTOR: {
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    ft_driver_ensure_shm_locked();
                    FineTuneSHM* shm = atomic_load_explicit(&gShm, memory_order_relaxed);
                    uint32_t backend = gShmBackend;
                    uint32_t mapped  = (shm != NULL) ? 1u : 0u;
                    int tmpErr       = gTmpOpenErrno;
                    int prefsErr     = gPrefsOpenErrno;
                    int posixErr     = gPosixOpenErrno;
                    uint32_t clients = ft_count_active_local_clients_locked();
                    unsigned long long ioRun = (unsigned long long)gIORunningCount;
                    unsigned long long pout  = (shm != NULL)
                        ? (unsigned long long)atomic_load_explicit(&shm->process_output_calls, memory_order_relaxed)
                        : 0ULL;
                    unsigned long long wmix  = (shm != NULL)
                        ? (unsigned long long)atomic_load_explicit(&shm->write_mix_calls, memory_order_relaxed)
                        : 0ULL;
                    double sr = gSampleRate;
                    pthread_mutex_unlock(&gStateMutex);

                    CFStringRef diagStr = CFStringCreateWithFormat(
                        NULL,
                        NULL,
                        CFSTR("backend=%u;mapped=%u;tmp_err=%d;prefs_err=%d;posix_err=%d;clients=%u;io=%llu;pout=%llu;wmix=%llu;sr=%.0f"),
                        backend, mapped, tmpErr, prefsErr, posixErr, clients, ioRun, pout, wmix, sr
                    );
                    *((CFStringRef*)outData) = (diagStr != NULL) ? diagStr : ft_retained_cfstr(CFSTR("mapped=0"));
                    *outDataSize = sizeof(CFStringRef);
                    return 0;
                }
                case kAudioObjectPropertyName:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = ft_retained_cfstr(CFSTR(FT_DEVICE_NAME));
                    *outDataSize = sizeof(CFStringRef); return 0;
                case kAudioObjectPropertyManufacturer:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = ft_retained_cfstr(CFSTR("FineTune Open Source"));
                    *outDataSize = sizeof(CFStringRef); return 0;
                case kAudioDevicePropertyDeviceUID:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = ft_retained_cfstr(CFSTR(FT_DEVICE_UID));
                    *outDataSize = sizeof(CFStringRef); return 0;
                case kAudioDevicePropertyModelUID:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *((CFStringRef*)outData) = ft_retained_cfstr(CFSTR(FT_DEVICE_MODEL_UID));
                    *outDataSize = sizeof(CFStringRef); return 0;
                case kAudioDevicePropertyTransportType:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = kAudioDeviceTransportTypeVirtual;
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioDevicePropertyRelatedDevices:
                    if (inDataSize >= sizeof(AudioObjectID)) {
                        ((AudioObjectID*)outData)[0] = kObjectID_Device;
                        *outDataSize = sizeof(AudioObjectID);
                    } else {
                        *outDataSize = 0;
                    }
                    return 0;
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyIsHidden:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 0;
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioDevicePropertyDeviceIsAlive:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 1;
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioDevicePropertyDeviceIsRunning:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *((UInt32*)outData) = (gIORunningCount > 0) ? 1 : 0;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 0 : 1;
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioDevicePropertyZeroTimeStampPeriod:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = kZeroTimestampPeriodFrames;
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioDevicePropertyNominalSampleRate:
                    if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *((Float64*)outData) = gSampleRate;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(Float64); return 0;
                case kAudioDevicePropertyAvailableNominalSampleRates: {
                    UInt32 count = inDataSize / sizeof(AudioValueRange);
                    if (count > kNumSupportedSampleRates) count = kNumSupportedSampleRates;
                    if (count > 0) {
                        AudioValueRange* ranges = (AudioValueRange*)outData;
                        for (UInt32 i = 0; i < count; ++i) {
                            ranges[i].mMinimum = kSupportedSampleRates[i];
                            ranges[i].mMaximum = kSupportedSampleRates[i];
                        }
                    }
                    *outDataSize = count * sizeof(AudioValueRange);
                    return 0;
                }
                case kAudioDevicePropertyPreferredChannelsForStereo:
                    if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    ((UInt32*)outData)[0] = 1;
                    ((UInt32*)outData)[1] = 2;
                    *outDataSize = 2 * sizeof(UInt32); return 0;
                case kAudioDevicePropertyPreferredChannelLayout: {
                    UInt32 aclSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                                              FT_CHANNELS * sizeof(AudioChannelDescription));
                    if (inDataSize < aclSize) return kAudioHardwareBadPropertySizeError;
                    AudioChannelLayout* acl = (AudioChannelLayout*)outData;
                    memset(acl, 0, aclSize);
                    acl->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
                    acl->mNumberChannelDescriptions = FT_CHANNELS;
                    acl->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
                    acl->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
                    *outDataSize = aclSize;
                    return 0;
                }
                case kAudioDevicePropertyStreams:
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                        return 0;
                    }
                    if (inDataSize >= sizeof(AudioObjectID)) {
                        ((AudioObjectID*)outData)[0] = kObjectID_Stream_Output;
                        *outDataSize = sizeof(AudioObjectID);
                    } else {
                        *outDataSize = 0;
                    }
                    return 0;
                case kAudioObjectPropertyControlList: {
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                        return 0;
                    }
                    AudioObjectID ctrls[2] = { kObjectID_Volume_Output_Master, kObjectID_Mute_Output_Master };
                    UInt32 count = inDataSize / sizeof(AudioObjectID);
                    if (count > 2) count = 2;
                    for (UInt32 i = 0; i < count; ++i) ((AudioObjectID*)outData)[i] = ctrls[i];
                    *outDataSize = count * sizeof(AudioObjectID);
                    return 0;
                }
                case kAudioObjectPropertyOwnedObjects: {
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                        return 0;
                    }
                    AudioObjectID owned[3] = {
                        kObjectID_Stream_Output,
                        kObjectID_Volume_Output_Master,
                        kObjectID_Mute_Output_Master
                    };
                    UInt32 count = inDataSize / sizeof(AudioObjectID);
                    if (count > 3) count = 3;
                    for (UInt32 i = 0; i < count; ++i) ((AudioObjectID*)outData)[i] = owned[i];
                    *outDataSize = count * sizeof(AudioObjectID);
                    return 0;
                }
            }
            break;

        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioStreamClassID;
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID); return 0;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0; return 0;
                case kAudioStreamPropertyIsActive:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *((UInt32*)outData) = gStreamActive ? 1 : 0;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioStreamPropertyDirection:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 0; /* 0 = Output stream */
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioStreamPropertyTerminalType:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = kAudioStreamTerminalTypeSpeaker;
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioStreamPropertyStartingChannel:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 1;
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioStreamPropertyLatency:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *((UInt32*)outData) = 0;
                    *outDataSize = sizeof(UInt32); return 0;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    ft_fill_asbd((AudioStreamBasicDescription*)outData, gSampleRate);
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(AudioStreamBasicDescription); return 0;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats: {
                    UInt32 count = inDataSize / sizeof(AudioStreamRangedDescription);
                    if (count > kNumSupportedSampleRates) count = kNumSupportedSampleRates;
                    if (count > 0) {
                        AudioStreamRangedDescription* descs = (AudioStreamRangedDescription*)outData;
                        for (UInt32 i = 0; i < count; ++i) {
                            ft_fill_asbd(&descs[i].mFormat, kSupportedSampleRates[i]);
                            descs[i].mSampleRateRange.mMinimum = kSupportedSampleRates[i];
                            descs[i].mSampleRateRange.mMaximum = kSupportedSampleRates[i];
                        }
                    }
                    *outDataSize = count * sizeof(AudioStreamRangedDescription);
                    return 0;
                }
            }
            break;

        case kObjectID_Volume_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioLevelControlClassID;
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioVolumeControlClassID;
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID); return 0;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0; return 0;
                case kAudioControlPropertyScope:
                    if (inDataSize < sizeof(AudioObjectPropertyScope)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectPropertyScope*)outData) = kAudioObjectPropertyScopeOutput;
                    *outDataSize = sizeof(AudioObjectPropertyScope); return 0;
                case kAudioControlPropertyElement:
                    if (inDataSize < sizeof(AudioObjectPropertyElement)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectPropertyElement*)outData) = kAudioObjectPropertyElementMain;
                    *outDataSize = sizeof(AudioObjectPropertyElement); return 0;
                case kAudioLevelControlPropertyScalarValue:
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *((Float32*)outData) = gMasterVolScalar;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(Float32); return 0;
                case kAudioLevelControlPropertyDecibelValue:
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *((Float32*)outData) = ft_scalar_to_db(gMasterVolScalar);
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(Float32); return 0;
                case kAudioLevelControlPropertyDecibelRange:
                    if (inDataSize < sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
                    ((AudioValueRange*)outData)->mMinimum = kVolumeMinDB;
                    ((AudioValueRange*)outData)->mMaximum = kVolumeMaxDB;
                    *outDataSize = sizeof(AudioValueRange); return 0;
                case kAudioLevelControlPropertyConvertScalarToDecibels: {
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    Float32 s = *((Float32*)outData);
                    if (s < 0.0f) s = 0.0f;
                    if (s > 1.0f) s = 1.0f;
                    *((Float32*)outData) = ft_scalar_to_db(s);
                    *outDataSize = sizeof(Float32); return 0;
                }
                case kAudioLevelControlPropertyConvertDecibelsToScalar: {
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    Float32 db = *((Float32*)outData);
                    *((Float32*)outData) = ft_db_to_scalar(db);
                    *outDataSize = sizeof(Float32); return 0;
                }
            }
            break;

        case kObjectID_Mute_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioBooleanControlClassID;
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioClassID*)outData) = kAudioMuteControlClassID;
                    *outDataSize = sizeof(AudioClassID); return 0;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectID*)outData) = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID); return 0;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0; return 0;
                case kAudioControlPropertyScope:
                    if (inDataSize < sizeof(AudioObjectPropertyScope)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectPropertyScope*)outData) = kAudioObjectPropertyScopeOutput;
                    *outDataSize = sizeof(AudioObjectPropertyScope); return 0;
                case kAudioControlPropertyElement:
                    if (inDataSize < sizeof(AudioObjectPropertyElement)) return kAudioHardwareBadPropertySizeError;
                    *((AudioObjectPropertyElement*)outData) = kAudioObjectPropertyElementMain;
                    *outDataSize = sizeof(AudioObjectPropertyElement); return 0;
                case kAudioBooleanControlPropertyValue:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *((UInt32*)outData) = gMasterMuted ? 1 : 0;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(UInt32); return 0;
            }
            break;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus FineTuneHAL_SetPropertyData(AudioServerPlugInDriverRef inDriver,
                                            AudioObjectID inObjectID,
                                            pid_t inClientProcessID,
                                            const AudioObjectPropertyAddress* inAddress,
                                            UInt32 inQualifierDataSize,
                                            const void* inQualifierData,
                                            UInt32 inDataSize,
                                            const void* inData) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef || !ft_is_valid_object(inObjectID)) {
        return kAudioHardwareBadObjectError;
    }
    if (inAddress == NULL || (inDataSize > 0 && inData == NULL)) {
        return kAudioHardwareIllegalOperationError;
    }

    AudioObjectPropertyAddress changed[2];
    UInt32 numChanged = 0;

    if (inObjectID == kObjectID_Device && inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (inDataSize != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        Float64 req = *((const Float64*)inData);
        if (!ft_is_valid_rate(req)) return kAudioHardwareIllegalOperationError;

        pthread_mutex_lock(&gStateMutex);
        Float64 old = gSampleRate;
        gPendingRate = req;
        pthread_mutex_unlock(&gStateMutex);

        if (fabs(req - old) > 0.5 && gHost != NULL) {
            dispatch_async_f(
                dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0),
                NULL,
                ft_driver_request_rate_change_f
            );
        }
        return 0;
    }

    if (inObjectID == kObjectID_Stream_Output) {
        if (inAddress->mSelector == kAudioStreamPropertyIsActive) {
            if (inDataSize != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            Boolean act = (*((const UInt32*)inData) != 0);
            pthread_mutex_lock(&gStateMutex);
            if (gStreamActive != act) {
                gStreamActive = act;
                changed[0] = (AudioObjectPropertyAddress){
                    kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
                };
                numChanged = 1;
            }
            pthread_mutex_unlock(&gStateMutex);
        } else if (inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
                   inAddress->mSelector == kAudioStreamPropertyPhysicalFormat) {
            if (inDataSize != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            const AudioStreamBasicDescription* asbd = (const AudioStreamBasicDescription*)inData;
            if (asbd->mFormatID != kAudioFormatLinearPCM ||
                asbd->mChannelsPerFrame != FT_CHANNELS ||
                asbd->mBitsPerChannel != 32 ||
                !ft_is_valid_rate(asbd->mSampleRate)) {
                return kAudioDeviceUnsupportedFormatError;
            }
            pthread_mutex_lock(&gStateMutex);
            Float64 old = gSampleRate;
            gPendingRate = asbd->mSampleRate;
            pthread_mutex_unlock(&gStateMutex);
            if (fabs(asbd->mSampleRate - old) > 0.5 && gHost != NULL) {
                dispatch_async_f(
                    dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0),
                    NULL,
                    ft_driver_request_rate_change_f
                );
            }
        } else {
            return kAudioHardwareUnknownPropertyError;
        }
    } else if (inObjectID == kObjectID_Volume_Output_Master) {
        if (inDataSize != sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        Float32 newScalar = 1.0f;
        if (inAddress->mSelector == kAudioLevelControlPropertyScalarValue) {
            newScalar = *((const Float32*)inData);
        } else if (inAddress->mSelector == kAudioLevelControlPropertyDecibelValue) {
            newScalar = ft_db_to_scalar(*((const Float32*)inData));
        } else {
            return kAudioHardwareUnknownPropertyError;
        }
        if (newScalar < 0.0f) newScalar = 0.0f;
        if (newScalar > 1.0f) newScalar = 1.0f;

        pthread_mutex_lock(&gStateMutex);
        ft_driver_ensure_shm_locked();
        FineTuneSHM* shm = atomic_load_explicit(&gShm, memory_order_relaxed);
        if (fabsf(gMasterVolScalar - newScalar) > 1e-5f) {
            gMasterVolScalar = newScalar;
            if (shm != NULL) {
                atomic_store_explicit(&shm->master_volume_scalar, newScalar, memory_order_relaxed);
                atomic_fetch_add_explicit(&shm->volume_change_seq, 1ULL, memory_order_release);
            }
            changed[0] = (AudioObjectPropertyAddress){
                kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
            };
            changed[1] = (AudioObjectPropertyAddress){
                kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
            };
            numChanged = 2;
        }
        pthread_mutex_unlock(&gStateMutex);
    } else if (inObjectID == kObjectID_Mute_Output_Master) {
        if (inAddress->mSelector != kAudioBooleanControlPropertyValue) {
            return kAudioHardwareUnknownPropertyError;
        }
        if (inDataSize != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        Boolean newMute = (*((const UInt32*)inData) != 0);

        pthread_mutex_lock(&gStateMutex);
        ft_driver_ensure_shm_locked();
        FineTuneSHM* shm = atomic_load_explicit(&gShm, memory_order_relaxed);
        if (gMasterMuted != newMute) {
            gMasterMuted = newMute;
            if (shm != NULL) {
                atomic_store_explicit(&shm->master_muted, newMute ? 1u : 0u, memory_order_relaxed);
                atomic_fetch_add_explicit(&shm->volume_change_seq, 1ULL, memory_order_release);
            }
            changed[0] = (AudioObjectPropertyAddress){
                kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
            };
            numChanged = 1;
        }
        pthread_mutex_unlock(&gStateMutex);
    } else {
        return kAudioHardwareUnknownPropertyError;
    }

    if (numChanged > 0 && gHost != NULL) {
        gHost->PropertiesChanged(gHost, inObjectID, numChanged, changed);
    }
    return 0;
}

/*==================================================================================================
 * Real-Time IO Lifecycle & Per-Client Lock-Free Capture
 *==================================================================================================*/

static OSStatus FineTuneHAL_StartIO(AudioServerPlugInDriverRef inDriver,
                                    AudioObjectID inDeviceObjectID,
                                    UInt32 inClientID) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }

    pthread_mutex_lock(&gStateMutex);
    for (UInt32 i = 0; i < FT_MAX_CLIENTS; ++i) {
        if (gLocalClients[i].in_use && gLocalClients[i].client_id == inClientID) {
            gLocalClients[i].io_running = true;
            break;
        }
    }

    ft_driver_ensure_shm_locked();
    FineTuneSHM* shm = atomic_load_explicit(&gShm, memory_order_relaxed);
    if (shm != NULL) {
        atomic_fetch_add_explicit(&shm->start_io_calls, 1ULL, memory_order_relaxed);
    }

    pthread_mutex_lock(&gIOMutex);
    if (gIORunningCount == 0) {
        ft_recalc_ticks_per_frame();
        gAnchorHostTime      = mach_absolute_time();
        gTimestampCount      = 0;
        gPreviousTicks       = 0.0;
        gCycleSlottedCount   = 0;
        gCycleUnslottedCount = 0;
    }
    ++gIORunningCount;
    pthread_mutex_unlock(&gIOMutex);
    pthread_mutex_unlock(&gStateMutex);
    return 0;
}

static OSStatus FineTuneHAL_StopIO(AudioServerPlugInDriverRef inDriver,
                                   AudioObjectID inDeviceObjectID,
                                   UInt32 inClientID) {
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }

    pthread_mutex_lock(&gStateMutex);
    FineTuneSHM* shm = atomic_load_explicit(&gShm, memory_order_relaxed);
    for (UInt32 i = 0; i < FT_MAX_CLIENTS; ++i) {
        if (gLocalClients[i].in_use && gLocalClients[i].client_id == inClientID) {
            gLocalClients[i].io_running = false;
            if (shm != NULL) {
                atomic_store_explicit(&shm->slots[i].driver_peak, 0.0f, memory_order_relaxed);
                atomic_store_explicit(&shm->slots[i].state, 1u, memory_order_release);
            }
            break;
        }
    }

    pthread_mutex_lock(&gIOMutex);
    if (gIORunningCount > 0) --gIORunningCount;
    pthread_mutex_unlock(&gIOMutex);
    pthread_mutex_unlock(&gStateMutex);
    return 0;
}

static OSStatus FineTuneHAL_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver,
                                             AudioObjectID inDeviceObjectID,
                                             UInt32 inClientID,
                                             Float64* outSampleTime,
                                             UInt64* outHostTime,
                                             UInt64* outSeed) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }

    pthread_mutex_lock(&gIOMutex);
    UInt64  nowHostTime     = mach_absolute_time();
    Float64 ticksPerPeriod  = gHostTicksPerFrame * (Float64)kZeroTimestampPeriodFrames;
    Float64 nextTickOffset  = gPreviousTicks + ticksPerPeriod;
    UInt64  nextHostTime    = gAnchorHostTime + (UInt64)nextTickOffset;

    if (nextHostTime <= nowHostTime) {
        while (gAnchorHostTime + (UInt64)(gPreviousTicks + ticksPerPeriod) <= nowHostTime) {
            ++gTimestampCount;
            gPreviousTicks += ticksPerPeriod;
        }
    }

    *outSampleTime = (Float64)(gTimestampCount * kZeroTimestampPeriodFrames);
    *outHostTime   = gAnchorHostTime + (UInt64)gPreviousTicks;
    *outSeed       = gClockSeed;
    pthread_mutex_unlock(&gIOMutex);
    return 0;
}

static OSStatus FineTuneHAL_WillDoIOOperation(AudioServerPlugInDriverRef inDriver,
                                              AudioObjectID inDeviceObjectID,
                                              UInt32 inClientID,
                                              UInt32 inOperationID,
                                              Boolean* outWillDo,
                                              Boolean* outWillDoInPlace) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }

    Boolean willDo = false;
    switch (inOperationID) {
        case kAudioServerPlugInIOOperationProcessOutput:
        case kAudioServerPlugInIOOperationWriteMix:
            willDo = true;
            break;
        default:
            willDo = false;
            break;
    }

    if (outWillDo != NULL)        *outWillDo = willDo;
    if (outWillDoInPlace != NULL) *outWillDoInPlace = true;
    return 0;
}

static OSStatus FineTuneHAL_BeginIOOperation(AudioServerPlugInDriverRef inDriver,
                                             AudioObjectID inDeviceObjectID,
                                             UInt32 inClientID,
                                             UInt32 inOperationID,
                                             UInt32 inIOBufferFrameSize,
                                             const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return 0;
}

/*
 * Lock-free SPMC slot writer (Real-Time Safe: zero locks, zero heap, zero ObjC).
 */
static inline void ft_rt_write_slot(FTClientSlot* slot,
                                    const float* src,
                                    UInt32 frames,
                                    uint64_t cycleSampleTime,
                                    uint64_t nowNs) {
    uint64_t w_seq = atomic_load_explicit(&slot->write_seq, memory_order_relaxed);

    /* Detect genuine stream start or pause/resume discontinuity -> pre-zero pre-roll window */
    if (w_seq == 0 || (cycleSampleTime != 0 && slot->expected_sample_time != 0 && cycleSampleTime != slot->expected_sample_time)) {
        uint64_t preStart = (w_seq >= FT_PRE_ROLL_FRAMES) ? (w_seq - FT_PRE_ROLL_FRAMES) : 0ULL;
        for (uint64_t f = preStart; f < w_seq; ++f) {
            uint32_t idx = ((uint32_t)f) & FT_RING_MASK;
            slot->pcm[idx * 2u]      = 0.0f;
            slot->pcm[idx * 2u + 1u] = 0.0f;
        }
    }
    slot->expected_sample_time = (cycleSampleTime != 0) ? (cycleSampleTime + frames) : 0ULL;

    /* Copy stereo frames & compute raw pre-DSP peak */
    float peak = 0.0f;
    uint32_t startIdx = ((uint32_t)w_seq) & FT_RING_MASK;
    uint32_t firstFrames = FT_RING_FRAMES - startIdx;
    if (firstFrames >= frames) {
        firstFrames = frames;
    }
    uint32_t secondFrames = frames - firstFrames;

    memcpy(&slot->pcm[startIdx * 2u], src, (size_t)firstFrames * 2u * sizeof(float));
    if (secondFrames > 0) {
        memcpy(&slot->pcm[0], &src[firstFrames * 2u], (size_t)secondFrames * 2u * sizeof(float));
    }

    const UInt32 totalSamples = frames * 2u;
    for (UInt32 s = 0; s < totalSamples; ++s) {
        float a = fabsf(src[s]);
        if (a > peak) peak = a;
    }

    atomic_store_explicit(&slot->driver_peak, peak, memory_order_relaxed);
    atomic_store_explicit(&slot->last_host_time_ns, nowNs, memory_order_relaxed);
    atomic_store_explicit(&slot->state, 2u, memory_order_relaxed);
    atomic_store_explicit(&slot->write_seq, w_seq + frames, memory_order_release);
}

static OSStatus FineTuneHAL_DoIOOperation(AudioServerPlugInDriverRef inDriver,
                                          AudioObjectID inDeviceObjectID,
                                          AudioObjectID inStreamObjectID,
                                          UInt32 inClientID,
                                          UInt32 inOperationID,
                                          UInt32 inIOBufferFrameSize,
                                          const AudioServerPlugInIOCycleInfo* inIOCycleInfo,
                                          void* ioMainBuffer,
                                          void* ioSecondaryBuffer) {
    (void)ioSecondaryBuffer;
    if (inDriver != gDriverRef ||
        inDeviceObjectID != kObjectID_Device ||
        inStreamObjectID != kObjectID_Stream_Output ||
        ioMainBuffer == NULL ||
        inIOBufferFrameSize == 0) {
        return kAudioHardwareBadObjectError;
    }

    FineTuneSHM* shm = atomic_load_explicit(&gShm, memory_order_acquire);
    if (shm == NULL || shm->magic != FT_SHM_MAGIC) {
        return 0;
    }

    float* buf = (float*)ioMainBuffer;
    const size_t byteSize = (size_t)inIOBufferFrameSize * FT_CHANNELS * sizeof(float);
    const uint64_t nowNs  = ft_driver_now_ns();
    const uint64_t outSampleTime = (inIOCycleInfo != NULL)
        ? (uint64_t)inIOCycleInfo->mOutputTime.mSampleTime
        : 0ULL;

    atomic_store_explicit(&shm->driver_heartbeat_ns, nowNs, memory_order_relaxed);

    /* Check if FineTune Host heartbeat is alive (within last 3.0 seconds) */
    uint64_t hb = atomic_load_explicit(&shm->host_heartbeat_ns, memory_order_acquire);
    bool hostAlive = (hb > 0 && nowNs >= hb) ? ((nowNs - hb) < 3000000000ULL) : (hb > 0);
    if (!hostAlive) {
        gCycleSlottedCount   = 0;
        gCycleUnslottedCount = 0;
        return 0;
    }

    int32_t hostPid = atomic_load_explicit(&shm->host_pid, memory_order_relaxed);

    if (inOperationID == kAudioServerPlugInIOOperationProcessOutput) {
        atomic_fetch_add_explicit(&shm->process_output_calls, 1ULL, memory_order_relaxed);

        for (UInt32 i = 0; i < FT_MAX_CLIENTS; ++i) {
            if (gLocalClients[i].in_use && gLocalClients[i].client_id == inClientID) {
                ++gCycleSlottedCount;

                /* Loopback safety guard: never capture the FineTune host process itself */
                if (hostPid > 0 && (int32_t)gLocalClients[i].pid == hostPid) {
                    memset(buf, 0, byteSize);
                    return 0;
                }

                /* Self-heal slot identity if SHM was initialized mid-stream */
                if (atomic_load_explicit(&shm->slots[i].pid, memory_order_relaxed) != (int32_t)gLocalClients[i].pid) {
                    atomic_store_explicit(&shm->slots[i].client_id, gLocalClients[i].client_id, memory_order_relaxed);
                    atomic_store_explicit(&shm->slots[i].pid, (int32_t)gLocalClients[i].pid, memory_order_relaxed);
                }

                ft_rt_write_slot(&shm->slots[i], buf, inIOBufferFrameSize, outSampleTime, nowNs);

                /*
                 * Zero out ioMainBuffer so coreaudiod's internal mixer ONLY sums
                 * unslotted (>32) overflow clients into WriteMix.
                 */
                memset(buf, 0, byteSize);
                return 0;
            }
        }

        /* Client not in 0..31 table (>32 simultaneous clients): leave buf intact for WriteMix */
        ++gCycleUnslottedCount;
        return 0;
    }

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        atomic_fetch_add_explicit(&shm->write_mix_calls, 1ULL, memory_order_relaxed);

        if (gCycleSlottedCount == 0) {
            /*
             * WriteMix executed without any slotted ProcessOutput in this IO cycle
             * (e.g. an out-of-process remote plug-in path that sends mixed buffers directly).
             * If exactly 1 non-host client is actively running IO, attribute frames directly
             * to its per-PID slot so per-app EQ/Boost/Routing works seamlessly; otherwise
             * write continuous gapless frames into overflow_slot (#32).
             */
            int soleIdx = -1;
            int activeNonHost = 0;
            for (UInt32 i = 0; i < FT_MAX_CLIENTS; ++i) {
                if (gLocalClients[i].in_use && gLocalClients[i].io_running) {
                    if (hostPid > 0 && (int32_t)gLocalClients[i].pid == hostPid) continue;
                    soleIdx = (int)i;
                    ++activeNonHost;
                }
            }
            if (activeNonHost == 1 && soleIdx >= 0) {
                if (atomic_load_explicit(&shm->slots[soleIdx].pid, memory_order_relaxed) != (int32_t)gLocalClients[soleIdx].pid) {
                    atomic_store_explicit(&shm->slots[soleIdx].client_id, gLocalClients[soleIdx].client_id, memory_order_relaxed);
                    atomic_store_explicit(&shm->slots[soleIdx].pid, (int32_t)gLocalClients[soleIdx].pid, memory_order_relaxed);
                }
                ft_rt_write_slot(&shm->slots[soleIdx], buf, inIOBufferFrameSize, outSampleTime, nowNs);
            } else {
                ft_rt_write_slot(&shm->overflow_slot, buf, inIOBufferFrameSize, outSampleTime, nowNs);
            }
        } else if (gCycleUnslottedCount > 0) {
            /* Continuous gapless write for >32nd overflow clients */
            ft_rt_write_slot(&shm->overflow_slot, buf, inIOBufferFrameSize, outSampleTime, nowNs);
        }

        gCycleSlottedCount   = 0;
        gCycleUnslottedCount = 0;
        return 0;
    }

    return 0;
}

static OSStatus FineTuneHAL_EndIOOperation(AudioServerPlugInDriverRef inDriver,
                                           AudioObjectID inDeviceObjectID,
                                           UInt32 inClientID,
                                           UInt32 inOperationID,
                                           UInt32 inIOBufferFrameSize,
                                           const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) {
        return kAudioHardwareBadObjectError;
    }
    return 0;
}
