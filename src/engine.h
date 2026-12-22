#ifndef SLIMSHOT_ENGINE_H
#define SLIMSHOT_ENGINE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    double elapsed_sec;
    int64_t input_bytes;
    int64_t output_bytes;
    int out_width;
    int out_height;
    int out_frames;
} SlimShotStats;

int slimshot_transcode(const char *in_path,
                       const char *out_path,
                       int target_fps,
                       float crf,
                       const char *sys_pcm_f32_stereo_path,
                       int sys_pcm_sample_rate,
                       double sys_pcm_start_unix_sec,
                       SlimShotStats *out_stats);

#ifdef __cplusplus
}
#endif

#endif
