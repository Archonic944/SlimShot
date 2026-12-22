#import "sysaudio.h"

#import <CoreAudio/AudioHardware.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <Foundation/Foundation.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <unistd.h>

// Lock-free SPSC ring buffer (~11s of live audio at 48kHz stereo; arbitrary-length silence is written directly by writer thread!)
#define RING_FRAMES_CAP (1 << 19)
#define RING_FRAMES_MASK (RING_FRAMES_CAP - 1)

typedef struct {
    uint64_t atRingFrame;
    uint64_t silentFrames;
} SilenceGap;

#define MAX_GAPS 256

struct SlimAudioRecorder {
    AudioObjectID tapID;
    AudioObjectID aggDeviceID;
    AudioDeviceIOProcID ioProcID;
    int sampleRate;
    uint32_t channels;
    bool nonInterleaved;
    bool isFloat;
    uint32_t bitsPerChannel;

    float *ringLR;
    atomic_uint_fast64_t writeFrames;
    atomic_uint_fast64_t readFrames;
    atomic_bool running;

    // Exact gap queue so even 10+ minutes of silence never overflows RING_FRAMES_CAP!
    SilenceGap gaps[MAX_GAPS];
    atomic_uint_fast32_t gapWriteIdx;
    uint32_t gapReadIdx;

    uint64_t startHostTime;
    double startUnixSec;
    uint64_t nextExpectedTimelineFrame;
    atomic_bool hasFirstCallback;
    double ticksToFrames;

    FILE *outFile;
    pthread_t writerThread;
    uint64_t totalWrittenFrames;
    float peakAmplitude;
};

static double now_unix_sec(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec * 1e-6;
}

static double host_ticks_per_second(void) {
    mach_timebase_info_data_t info;
    mach_timebase_info(&info);
    return 1e9 * (double)info.denom / (double)info.numer;
}

static inline void record_silence_gap(SlimAudioRecorder *r, uint64_t silentFrames) {
    if (silentFrames == 0) return;
    uint32_t gi = atomic_load_explicit(&r->gapWriteIdx, memory_order_relaxed);
    if (gi < MAX_GAPS) {
        uint64_t curRingW = atomic_load_explicit(&r->writeFrames, memory_order_relaxed);
        r->gaps[gi].atRingFrame = curRingW;
        r->gaps[gi].silentFrames = silentFrames;
        atomic_store_explicit(&r->gapWriteIdx, gi + 1, memory_order_release);
    }
}

static inline void ring_push_stereo(SlimAudioRecorder *r, const float *lr, uint32_t frames) {
    uint64_t w = atomic_load_explicit(&r->writeFrames, memory_order_relaxed);
    uint64_t rd = atomic_load_explicit(&r->readFrames, memory_order_acquire);
    uint64_t avail = RING_FRAMES_CAP - (w - rd);
    if (frames > avail) frames = (uint32_t)avail;
    if (frames == 0) return;

    uint32_t idx = (uint32_t)(w & RING_FRAMES_MASK);
    uint32_t first = RING_FRAMES_CAP - idx;
    if (first >= frames) {
        memcpy(r->ringLR + (size_t)idx * 2, lr, (size_t)frames * 2 * sizeof(float));
    } else {
        memcpy(r->ringLR + (size_t)idx * 2, lr, (size_t)first * 2 * sizeof(float));
        memcpy(r->ringLR, lr + (size_t)first * 2, (size_t)(frames - first) * 2 * sizeof(float));
    }
    atomic_store_explicit(&r->writeFrames, w + frames, memory_order_release);
}

static OSStatus tap_io_proc(AudioObjectID inDevice,
                            const AudioTimeStamp *inNow,
                            const AudioBufferList *inInputData,
                            const AudioTimeStamp *inInputTime,
                            AudioBufferList *outOutputData,
                            const AudioTimeStamp *inOutputTime,
                            void *inClientData) {
    (void)inDevice; (void)inNow; (void)outOutputData; (void)inOutputTime;
    SlimAudioRecorder *r = (SlimAudioRecorder *)inClientData;
    if (!r || !atomic_load_explicit(&r->running, memory_order_relaxed) || !inInputData || inInputData->mNumberBuffers == 0) {
        return noErr;
    }

    if (inInputTime && (inInputTime->mFlags & kAudioTimeStampHostTimeValid) && inInputTime->mHostTime >= r->startHostTime) {
        uint64_t elapsedTicks = inInputTime->mHostTime - r->startHostTime;
        uint64_t actualFramePos = (uint64_t)(elapsedTicks * r->ticksToFrames + 0.5);
        if (!atomic_exchange_explicit(&r->hasFirstCallback, true, memory_order_relaxed)) {
            if (actualFramePos > 0 && actualFramePos < (uint64_t)r->sampleRate * 3600ULL) {
                record_silence_gap(r, actualFramePos);
                r->nextExpectedTimelineFrame = actualFramePos;
            }
        } else if (actualFramePos > r->nextExpectedTimelineFrame + (uint64_t)(r->sampleRate / 20)) {
            uint64_t gap = actualFramePos - r->nextExpectedTimelineFrame;
            if (gap < (uint64_t)r->sampleRate * 3600ULL) {
                record_silence_gap(r, gap);
                r->nextExpectedTimelineFrame = actualFramePos;
            }
        }
    }

    const AudioBuffer *b0 = &inInputData->mBuffers[0];
    if (!b0->mData || b0->mDataByteSize == 0) return noErr;

    if (r->isFloat && r->bitsPerChannel == 32) {
        if (!r->nonInterleaved && b0->mNumberChannels == 2) {
            uint32_t frames = b0->mDataByteSize / (2 * sizeof(float));
            ring_push_stereo(r, (const float *)b0->mData, frames);
            r->nextExpectedTimelineFrame += frames;
        } else if (r->nonInterleaved && inInputData->mNumberBuffers >= 2) {
            const float *L = (const float *)inInputData->mBuffers[0].mData;
            const float *R = (const float *)inInputData->mBuffers[1].mData;
            uint32_t frames = b0->mDataByteSize / sizeof(float);
            float tmp[512 * 2];
            uint32_t pos = 0;
            while (pos < frames) {
                uint32_t n = (frames - pos > 512) ? 512 : (frames - pos);
                for (uint32_t i = 0; i < n; i++) {
                    tmp[i * 2] = L[pos + i];
                    tmp[i * 2 + 1] = R ? R[pos + i] : L[pos + i];
                }
                ring_push_stereo(r, tmp, n);
                pos += n;
            }
            r->nextExpectedTimelineFrame += frames;
        } else if (b0->mNumberChannels == 1) {
            const float *M = (const float *)b0->mData;
            uint32_t frames = b0->mDataByteSize / sizeof(float);
            float tmp[512 * 2];
            uint32_t pos = 0;
            while (pos < frames) {
                uint32_t n = (frames - pos > 512) ? 512 : (frames - pos);
                for (uint32_t i = 0; i < n; i++) {
                    tmp[i * 2] = M[pos + i];
                    tmp[i * 2 + 1] = M[pos + i];
                }
                ring_push_stereo(r, tmp, n);
                pos += n;
            }
            r->nextExpectedTimelineFrame += frames;
        }
    }
    return noErr;
}

static void write_zero_frames(FILE *fp, uint64_t frames) {
    static const float zeros[2048 * 2] = {0};
    while (frames > 0) {
        uint64_t chunk = (frames > 2048) ? 2048 : frames;
        fwrite(zeros, sizeof(float) * 2, (size_t)chunk, fp);
        frames -= chunk;
    }
}

static void drain_ring_segment(SlimAudioRecorder *r, uint64_t rd, uint64_t count) {
    if (count == 0) return;
    uint32_t idx = (uint32_t)(rd & RING_FRAMES_MASK);
    uint32_t first = RING_FRAMES_CAP - idx;
    float localPeak = r->peakAmplitude;
    if ((uint64_t)first >= count) {
        const float *p = r->ringLR + (size_t)idx * 2;
        for (size_t i = 0; i < (size_t)count * 2; i += 8) {
            float a = fabsf(p[i]);
            if (a > localPeak) localPeak = a;
        }
        fwrite(p, sizeof(float) * 2, (size_t)count, r->outFile);
    } else {
        const float *p1 = r->ringLR + (size_t)idx * 2;
        const float *p2 = r->ringLR;
        for (size_t i = 0; i < (size_t)first * 2; i += 8) {
            float a = fabsf(p1[i]);
            if (a > localPeak) localPeak = a;
        }
        for (size_t i = 0; i < (size_t)(count - first) * 2; i += 8) {
            float a = fabsf(p2[i]);
            if (a > localPeak) localPeak = a;
        }
        fwrite(p1, sizeof(float) * 2, (size_t)first, r->outFile);
        fwrite(p2, sizeof(float) * 2, (size_t)(count - first), r->outFile);
    }
    r->peakAmplitude = localPeak;
    r->totalWrittenFrames += count;
}

static void *writer_thread_fn(void *arg) {
    SlimAudioRecorder *r = (SlimAudioRecorder *)arg;
    struct timespec sleep_ts = {0, 12 * 1000 * 1000};

    while (1) {
        uint64_t rd = atomic_load_explicit(&r->readFrames, memory_order_relaxed);
        uint64_t wr = atomic_load_explicit(&r->writeFrames, memory_order_acquire);
        uint32_t gw = atomic_load_explicit(&r->gapWriteIdx, memory_order_acquire);

        bool didWork = false;
        while (r->gapReadIdx < gw && r->gaps[r->gapReadIdx].atRingFrame <= wr) {
            uint64_t targetRing = r->gaps[r->gapReadIdx].atRingFrame;
            if (targetRing > rd) {
                uint64_t seg = targetRing - rd;
                drain_ring_segment(r, rd, seg);
                rd += seg;
                atomic_store_explicit(&r->readFrames, rd, memory_order_release);
            }
            uint64_t sil = r->gaps[r->gapReadIdx].silentFrames;
            write_zero_frames(r->outFile, sil);
            r->totalWrittenFrames += sil;
            r->gapReadIdx++;
            didWork = true;
        }

        if (wr > rd) {
            uint64_t count = wr - rd;
            drain_ring_segment(r, rd, count);
            rd += count;
            atomic_store_explicit(&r->readFrames, rd, memory_order_release);
            didWork = true;
        }

        if (!didWork) {
            if (!atomic_load_explicit(&r->running, memory_order_acquire)) {
                break;
            }
            nanosleep(&sleep_ts, NULL);
        }
    }
    return NULL;
}

SlimAudioRecorder *slimshot_sysaudio_start(const char *out_raw_pcm_path) {
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            FILE *fp = fopen(out_raw_pcm_path, "wb");
            if (!fp) return NULL;

            NSUUID *tapUUID = [NSUUID UUID];
            CATapDescription *desc = [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[]];
            desc.name = @"SlimShot System Audio";
            desc.UUID = tapUUID;
            desc.privateTap = YES;
            desc.muteBehavior = CATapUnmuted;

            AudioObjectID tapID = kAudioObjectUnknown;
            OSStatus st = AudioHardwareCreateProcessTap(desc, &tapID);
            if (st != noErr || tapID == kAudioObjectUnknown) {
                fclose(fp);
                return NULL;
            }

            CFStringRef tapUIDRef = NULL;
            UInt32 propSize = sizeof(tapUIDRef);
            AudioObjectPropertyAddress uidAddr = {
                kAudioTapPropertyUID,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            NSString *tapUID = desc.UUID.UUIDString;
            if (AudioObjectGetPropertyData(tapID, &uidAddr, 0, NULL, &propSize, &tapUIDRef) == noErr && tapUIDRef) {
                tapUID = (__bridge_transfer NSString *)tapUIDRef;
            }

            NSString *aggUID = [[NSUUID UUID] UUIDString];
            NSDictionary *aggDesc = @{
                @kAudioAggregateDeviceNameKey: @"SlimShot System Tap",
                @kAudioAggregateDeviceUIDKey: aggUID,
                @kAudioAggregateDeviceIsPrivateKey: @YES,
                @kAudioAggregateDeviceTapAutoStartKey: @YES,
                @kAudioAggregateDeviceTapListKey: @[
                    @{
                        @kAudioSubTapUIDKey: tapUID,
                        @kAudioSubTapDriftCompensationKey: @YES
                    }
                ]
            };

            AudioObjectID aggID = kAudioObjectUnknown;
            st = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggDesc, &aggID);
            if (st != noErr || aggID == kAudioObjectUnknown) {
                AudioHardwareDestroyProcessTap(tapID);
                fclose(fp);
                return NULL;
            }

            AudioStreamBasicDescription asbd = {0};
            propSize = sizeof(asbd);
            AudioObjectPropertyAddress fmtAddr = {
                kAudioTapPropertyFormat,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            if (AudioObjectGetPropertyData(tapID, &fmtAddr, 0, NULL, &propSize, &asbd) != noErr || asbd.mSampleRate <= 0) {
                AudioObjectPropertyAddress devFmtAddr = {
                    kAudioDevicePropertyStreamFormat,
                    kAudioObjectPropertyScopeInput,
                    kAudioObjectPropertyElementMain
                };
                propSize = sizeof(asbd);
                AudioObjectGetPropertyData(aggID, &devFmtAddr, 0, NULL, &propSize, &asbd);
            }
            if (asbd.mSampleRate <= 0) asbd.mSampleRate = 48000.0;

            SlimAudioRecorder *r = calloc(1, sizeof(SlimAudioRecorder));
            r->tapID = tapID;
            r->aggDeviceID = aggID;
            r->sampleRate = (int)(asbd.mSampleRate + 0.5);
            r->channels = asbd.mChannelsPerFrame > 0 ? asbd.mChannelsPerFrame : 2;
            r->nonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
            r->isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
            r->bitsPerChannel = asbd.mBitsPerChannel > 0 ? asbd.mBitsPerChannel : 32;
            r->ringLR = calloc((size_t)RING_FRAMES_CAP * 2, sizeof(float));
            r->outFile = fp;
            r->ticksToFrames = (double)r->sampleRate / host_ticks_per_second();
            atomic_store(&r->running, true);

            pthread_create(&r->writerThread, NULL, writer_thread_fn, r);

            AudioDeviceIOProcID procID = NULL;
            st = AudioDeviceCreateIOProcID(aggID, tap_io_proc, r, &procID);
            if (st != noErr || !procID) {
                atomic_store(&r->running, false);
                pthread_join(r->writerThread, NULL);
                AudioHardwareDestroyAggregateDevice(aggID);
                AudioHardwareDestroyProcessTap(tapID);
                fclose(fp);
                free(r->ringLR);
                free(r);
                return NULL;
            }
            r->ioProcID = procID;
            r->startHostTime = mach_absolute_time();
            r->startUnixSec = now_unix_sec();

            st = AudioDeviceStart(aggID, procID);
            if (st != noErr) {
                atomic_store(&r->running, false);
                pthread_join(r->writerThread, NULL);
                AudioDeviceDestroyIOProcID(aggID, procID);
                AudioHardwareDestroyAggregateDevice(aggID);
                AudioHardwareDestroyProcessTap(tapID);
                fclose(fp);
                free(r->ringLR);
                free(r);
                return NULL;
            }
            return r;
        }
    }
    return NULL;
}

void slimshot_sysaudio_stop(SlimAudioRecorder *r,
                            int *out_sample_rate,
                            double *out_duration_sec,
                            double *out_start_unix_sec,
                            float *out_peak_amplitude) {
    if (!r) return;
    @autoreleasepool {
        uint64_t stopHost = mach_absolute_time();
        AudioDeviceStop(r->aggDeviceID, r->ioProcID);

        if (stopHost > r->startHostTime) {
            uint64_t targetTotalFrames = (uint64_t)((stopHost - r->startHostTime) * r->ticksToFrames + 0.5);
            if (targetTotalFrames > r->nextExpectedTimelineFrame &&
                targetTotalFrames - r->nextExpectedTimelineFrame < (uint64_t)r->sampleRate * 3600ULL) {
                record_silence_gap(r, targetTotalFrames - r->nextExpectedTimelineFrame);
                r->nextExpectedTimelineFrame = targetTotalFrames;
            }
        }

        atomic_store_explicit(&r->running, false, memory_order_release);
        AudioDeviceDestroyIOProcID(r->aggDeviceID, r->ioProcID);
        AudioHardwareDestroyAggregateDevice(r->aggDeviceID);
        AudioHardwareDestroyProcessTap(r->tapID);

        pthread_join(r->writerThread, NULL);
        fflush(r->outFile);
        fclose(r->outFile);

        if (out_sample_rate) *out_sample_rate = r->sampleRate;
        if (out_duration_sec) *out_duration_sec = (r->sampleRate > 0) ? ((double)r->totalWrittenFrames / (double)r->sampleRate) : 0.0;
        if (out_start_unix_sec) *out_start_unix_sec = r->startUnixSec;
        if (out_peak_amplitude) *out_peak_amplitude = r->peakAmplitude;

        free(r->ringLR);
        free(r);
    }
}

bool slimshot_sysaudio_preflight(void) {
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"slimshot_preflight.pcm"];
    SlimAudioRecorder *r = slimshot_sysaudio_start(tmp.UTF8String);
    if (!r) {
        [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
        return false;
    }
    struct timespec ts = {0, 40 * 1000 * 1000};
    nanosleep(&ts, NULL);
    int sr = 0;
    double dur = 0;
    slimshot_sysaudio_stop(r, &sr, &dur, NULL, NULL);
    [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
    return sr > 0;
}

void slimshot_get_screencapture_pids(int *out_sc_pid, int *out_ui_pid) {
    if (out_sc_pid) *out_sc_pid = 0;
    if (out_ui_pid) *out_ui_pid = 0;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_UID, (int)getuid()};
    size_t len = 0;
    if (sysctl(mib, 4, NULL, &len, NULL, 0) != 0 || len == 0) return;
    size_t cap = len + sizeof(struct kinfo_proc) * 8;
    struct kinfo_proc *procs = malloc(cap);
    if (!procs) return;
    if (sysctl(mib, 4, procs, &cap, NULL, 0) == 0) {
        size_t count = cap / sizeof(struct kinfo_proc);
        for (size_t i = 0; i < count; i++) {
            const char *comm = procs[i].kp_proc.p_comm;
            pid_t pid = procs[i].kp_proc.p_pid;
            if (pid > 0) {
                if (strcmp(comm, "screencapture") == 0 && out_sc_pid) *out_sc_pid = (int)pid;
                else if ((strcmp(comm, "screencaptureui") == 0 || strcmp(comm, "Screenshot") == 0) && out_ui_pid && *out_ui_pid == 0) *out_ui_pid = (int)pid;
            }
        }
    }
    free(procs);
}

bool slimshot_is_screencapture_running(void) {
    int sc = 0;
    slimshot_get_screencapture_pids(&sc, NULL);
    return sc > 0;
}
