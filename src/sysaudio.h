#ifndef SLIMSHOT_SYSAUDIO_H
#define SLIMSHOT_SYSAUDIO_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SlimAudioRecorder SlimAudioRecorder;

SlimAudioRecorder *slimshot_sysaudio_start(const char *out_raw_pcm_path);

void slimshot_sysaudio_stop(SlimAudioRecorder *rec,
                            int *out_sample_rate,
                            double *out_duration_sec,
                            double *out_start_unix_sec,
                            float *out_peak_amplitude);

bool slimshot_sysaudio_preflight(void);

bool slimshot_is_screencapture_running(void);

// Single 12-microsecond sysctl scan returning PIDs of /usr/sbin/screencapture and screencaptureui (0 if not running).
void slimshot_get_screencapture_pids(int *out_sc_pid, int *out_ui_pid);

#ifdef __cplusplus
}
#endif

#endif
