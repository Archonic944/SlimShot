#include "engine.h"

#include <CoreVideo/CoreVideo.h>
#if defined(__aarch64__) || defined(__ARM_NEON)
#include <arm_neon.h>
#define SLIMSHOT_HAS_NEON 1
#else
#define SLIMSHOT_HAS_NEON 0
#endif

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/hwcontext.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#include <x264.h>

static inline void downsample_2x2_plane(const uint8_t *src, int src_stride,
                                        uint8_t *dst, int dst_stride,
                                        int dst_w, int dst_h) {
    for (int y = 0; y < dst_h; y++) {
        const uint8_t *r0 = src + (y * 2) * src_stride;
        const uint8_t *r1 = r0 + src_stride;
        uint8_t *d = dst + y * dst_stride;
        int x = 0;
#if SLIMSHOT_HAS_NEON
        for (; x + 16 <= dst_w; x += 16) {
            uint8x16_t a0 = vld1q_u8(r0 + x * 2);
            uint8x16_t a1 = vld1q_u8(r0 + x * 2 + 16);
            uint8x16_t b0 = vld1q_u8(r1 + x * 2);
            uint8x16_t b1 = vld1q_u8(r1 + x * 2 + 16);
            uint16x8_t sum0 = vaddq_u16(vpaddlq_u8(a0), vpaddlq_u8(b0));
            uint16x8_t sum1 = vaddq_u16(vpaddlq_u8(a1), vpaddlq_u8(b1));
            vst1q_u8(d + x, vcombine_u8(vrshrn_n_u16(sum0, 2), vrshrn_n_u16(sum1, 2)));
        }
#endif
        for (; x < dst_w; x++) {
            int sx = x * 2;
            d[x] = (uint8_t)((r0[sx] + r0[sx + 1] + r1[sx] + r1[sx + 1] + 2) >> 2);
        }
    }
}

static inline void downsample_nv12_uv_2x2(const uint8_t *src_uv, int src_stride,
                                          uint8_t *dst_u, int dst_u_stride,
                                          uint8_t *dst_v, int dst_v_stride,
                                          int uv_dst_w, int uv_dst_h) {
    for (int y = 0; y < uv_dst_h; y++) {
        const uint8_t *r0 = src_uv + (y * 2) * src_stride;
        const uint8_t *r1 = r0 + src_stride;
        uint8_t *du = dst_u + y * dst_u_stride;
        uint8_t *dv = dst_v + y * dst_v_stride;
        int x = 0;
#if SLIMSHOT_HAS_NEON
        for (; x + 8 <= uv_dst_w; x += 8) {
            uint8x16x2_t top = vld2q_u8(r0 + x * 4);
            uint8x16x2_t bot = vld2q_u8(r1 + x * 4);
            uint16x8_t su = vaddq_u16(vpaddlq_u8(top.val[0]), vpaddlq_u8(bot.val[0]));
            uint16x8_t sv = vaddq_u16(vpaddlq_u8(top.val[1]), vpaddlq_u8(bot.val[1]));
            vst1_u8(du + x, vrshrn_n_u16(su, 2));
            vst1_u8(dv + x, vrshrn_n_u16(sv, 2));
        }
#endif
        for (; x < uv_dst_w; x++) {
            int sx = x * 4;
            du[x] = (uint8_t)((r0[sx] + r0[sx + 2] + r1[sx] + r1[sx + 2] + 2) >> 2);
            dv[x] = (uint8_t)((r0[sx + 1] + r0[sx + 3] + r1[sx + 1] + r1[sx + 3] + 2) >> 2);
        }
    }
}

typedef struct {
    int start_pkt;
    int end_pkt;
} GopRange;

typedef struct {
    uint8_t *data;
    int size;
    int64_t pts90k;
    int keyframe;
} OutPkt;

typedef struct {
    OutPkt *pkts;
    int count;
    int cap;
} GopOut;

typedef struct {
    pthread_mutex_t lock;
    int front;
    int back;
} Deque;

static int claim_gops(Deque *dq, int from_back, int max_span, int *out_start, int *out_end) {
    pthread_mutex_lock(&dq->lock);
    int rem = dq->back - dq->front + 1;
    if (rem <= 0) {
        pthread_mutex_unlock(&dq->lock);
        return 0;
    }
    if (from_back) {
        if (rem <= 0) {
            pthread_mutex_unlock(&dq->lock);
            return 0;
        }
        int span = (rem > 6 && max_span > 1) ? 2 : 1;
        *out_start = dq->back - span + 1;
        *out_end = dq->back;
        dq->back -= span;
    } else {
        int span = max_span;
        if (rem <= 10) span = 1;
        else if (rem <= 18 && span > 2) span = 2;
        if (span > rem) span = rem;
        *out_start = dq->front;
        *out_end = dq->front + span - 1;
        dq->front += span;
    }
    pthread_mutex_unlock(&dq->lock);
    return 1;
}

typedef struct {
    AVCodecParameters *vpar;
    AVRational in_tb;
    AVPacket **in_pkts;
    GopRange *gops;
    GopOut *gop_outs;
    Deque *dq;
    int out_w;
    int out_h;
    int half_scale;
    float crf;
    int target_fps;
    double min_frame_dt;
    int is_pcore;
    int use_vt_hwdec;
    AVBufferRef *hw_ctx;
    uint8_t *extradata;
    int extradata_size;
    int save_headers;
} WorkerCtx;

static void make_x264_params(x264_param_t *param, int w, int h, float crf, int fps) {
    // Fast "ultrafast" motion search + High Profile 8x8 DCT + H.264 in-loop Deblocking + Variance AQ:
    // ~2x faster than CABAC superfast while keeping smooth dark UI gradients and crisp text without blockiness!
    x264_param_default_preset(param, "ultrafast", NULL);
    param->b_deblocking_filter = 1;
    param->rc.i_aq_mode = X264_AQ_VARIANCE;
    param->analyse.b_transform_8x8 = 1;
    param->i_width = w;
    param->i_height = h;
    param->i_csp = X264_CSP_I420;
    param->i_threads = 1;
    param->b_sliced_threads = 0;
    param->i_bframe = 0;
    param->rc.i_lookahead = 0;
    param->i_sync_lookahead = 0;
    param->b_vfr_input = 0;
    param->i_fps_num = fps > 0 ? fps : 30;
    param->i_fps_den = 1;
    param->i_keyint_max = fps >= 50 ? 300 : 180;
    param->i_keyint_min = 1;
    param->b_repeat_headers = 0;
    param->b_annexb = 0;
    param->b_aud = 0;
    // Preserve BT.709 color accuracy so macOS QuickTime & browsers match original colors
    param->vui.i_colorprim = 1;
    param->vui.i_transfer = 1;
    param->vui.i_colmatrix = 1;
    param->rc.i_rc_method = X264_RC_CRF;
    param->rc.f_rf_constant = crf;
    param->i_log_level = X264_LOG_NONE;
    x264_param_apply_profile(param, "high");
}

static void push_out_pkt(GopOut *go, const uint8_t *buf, int size, int64_t pts90k, int kf) {
    if (go->count == go->cap) {
        go->cap = go->cap ? go->cap * 2 : 64;
        go->pkts = realloc(go->pkts, sizeof(OutPkt) * go->cap);
    }
    uint8_t *copy = malloc(size);
    if (!copy) return;
    memcpy(copy, buf, size);
    go->pkts[go->count++] = (OutPkt){copy, size, pts90k, kf};
}

typedef struct {
    AVFrame *frame;
    double t_sec;
} PendingFrame;

static void encode_frame_buf(WorkerCtx *ctx, AVFrame *src_frame, double t_sec, AVFrame *sw_frame,
                             x264_t *enc, x264_picture_t *pic_in, x264_picture_t *pic_out,
                             GopOut *go, double *next_keep_t, int *force_idr, int64_t *local_idx) {
    if (ctx->min_frame_dt > 0.0) {
        if (*next_keep_t >= 0.0 && t_sec < *next_keep_t - 0.002) return;
        *next_keep_t = (*next_keep_t < 0.0 ? t_sec : *next_keep_t) + ctx->min_frame_dt;
        if (*next_keep_t < t_sec) *next_keep_t = t_sec + ctx->min_frame_dt;
    }

    CVPixelBufferRef pixbuf = NULL;
    AVFrame tmp_vt = {0};
    AVFrame *f = src_frame;
    if (src_frame->format == AV_PIX_FMT_VIDEOTOOLBOX) {
        pixbuf = (CVPixelBufferRef)src_frame->data[3];
        if (!pixbuf || CVPixelBufferLockBaseAddress(pixbuf, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return;
        OSType pf = CVPixelBufferGetPixelFormatType(pixbuf);
        if (pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
            tmp_vt.format = AV_PIX_FMT_NV12;
            tmp_vt.data[0] = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixbuf, 0);
            tmp_vt.linesize[0] = (int)CVPixelBufferGetBytesPerRowOfPlane(pixbuf, 0);
            tmp_vt.data[1] = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixbuf, 1);
            tmp_vt.linesize[1] = (int)CVPixelBufferGetBytesPerRowOfPlane(pixbuf, 1);
            f = &tmp_vt;
        } else {
            CVPixelBufferUnlockBaseAddress(pixbuf, kCVPixelBufferLock_ReadOnly);
            pixbuf = NULL;
            av_frame_unref(sw_frame);
            if (av_hwframe_transfer_data(sw_frame, src_frame, 0) < 0) return;
            f = sw_frame;
        }
    }
    if (f->format != AV_PIX_FMT_YUV420P && f->format != AV_PIX_FMT_YUVJ420P && f->format != AV_PIX_FMT_NV12) {
        if (pixbuf) CVPixelBufferUnlockBaseAddress(pixbuf, kCVPixelBufferLock_ReadOnly);
        return;
    }

    if (ctx->half_scale) {
        downsample_2x2_plane(f->data[0], f->linesize[0], pic_in->img.plane[0], pic_in->img.i_stride[0], ctx->out_w, ctx->out_h);
        if (f->format == AV_PIX_FMT_NV12) {
            downsample_nv12_uv_2x2(f->data[1], f->linesize[1],
                                   pic_in->img.plane[1], pic_in->img.i_stride[1],
                                   pic_in->img.plane[2], pic_in->img.i_stride[2],
                                   ctx->out_w / 2, ctx->out_h / 2);
        } else {
            downsample_2x2_plane(f->data[1], f->linesize[1], pic_in->img.plane[1], pic_in->img.i_stride[1], ctx->out_w / 2, ctx->out_h / 2);
            downsample_2x2_plane(f->data[2], f->linesize[2], pic_in->img.plane[2], pic_in->img.i_stride[2], ctx->out_w / 2, ctx->out_h / 2);
        }
    } else {
        for (int y = 0; y < ctx->out_h; y++)
            memcpy(pic_in->img.plane[0] + y * pic_in->img.i_stride[0], f->data[0] + y * f->linesize[0], ctx->out_w);
        if (f->format == AV_PIX_FMT_NV12) {
            for (int y = 0; y < ctx->out_h / 2; y++) {
                const uint8_t *ruv = f->data[1] + y * f->linesize[1];
                uint8_t *du = pic_in->img.plane[1] + y * pic_in->img.i_stride[1];
                uint8_t *dv = pic_in->img.plane[2] + y * pic_in->img.i_stride[2];
                for (int x = 0; x < ctx->out_w / 2; x++) { du[x] = ruv[x * 2]; dv[x] = ruv[x * 2 + 1]; }
            }
        } else {
            for (int y = 0; y < ctx->out_h / 2; y++) {
                memcpy(pic_in->img.plane[1] + y * pic_in->img.i_stride[1], f->data[1] + y * f->linesize[1], ctx->out_w / 2);
                memcpy(pic_in->img.plane[2] + y * pic_in->img.i_stride[2], f->data[2] + y * f->linesize[2], ctx->out_w / 2);
            }
        }
    }

    if (pixbuf) CVPixelBufferUnlockBaseAddress(pixbuf, kCVPixelBufferLock_ReadOnly);

    pic_in->i_pts = (*local_idx)++;
    pic_in->i_type = *force_idr ? X264_TYPE_IDR : X264_TYPE_AUTO;
    *force_idr = 0;

    x264_nal_t *nals = NULL;
    int i_nals = 0;
    int frame_size = x264_encoder_encode(enc, &nals, &i_nals, pic_in, pic_out);
    if (frame_size > 0) {
        push_out_pkt(go, nals[0].p_payload, frame_size, (int64_t)(t_sec * 90000.0 + 0.5), pic_out->b_keyframe);
    }
}

static void *worker_fn(void *arg) {
    WorkerCtx *ctx = (WorkerCtx *)arg;
    pthread_set_qos_class_self_np(ctx->is_pcore ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_USER_INITIATED, 0);

    const AVCodec *dec_codec = avcodec_find_decoder(ctx->vpar->codec_id);
    if (!dec_codec) return NULL;
    AVCodecContext *dec = avcodec_alloc_context3(dec_codec);
    avcodec_parameters_to_context(dec, ctx->vpar);
    dec->thread_count = 1;
    if (ctx->use_vt_hwdec && ctx->hw_ctx) {
        dec->hw_device_ctx = av_buffer_ref(ctx->hw_ctx);
    } else {
        if (ctx->target_fps >= 50) {
            dec->skip_frame = AVDISCARD_DEFAULT;
            dec->skip_loop_filter = AVDISCARD_NONREF;
            dec->skip_idct = AVDISCARD_DEFAULT;
        } else {
            dec->skip_frame = AVDISCARD_NONREF;
            dec->skip_loop_filter = AVDISCARD_NONREF;
            dec->skip_idct = AVDISCARD_NONREF;
        }
    }
    if (avcodec_open2(dec, dec_codec, NULL) < 0) {
        avcodec_free_context(&dec);
        return NULL;
    }

    x264_param_t param;
    make_x264_params(&param, ctx->out_w, ctx->out_h, ctx->crf, ctx->target_fps);
    x264_t *enc = x264_encoder_open(&param);
    if (!enc) {
        avcodec_free_context(&dec);
        return NULL;
    }

    if (ctx->save_headers) {
        x264_nal_t *nals = NULL;
        int i_nals = 0;
        x264_encoder_headers(enc, &nals, &i_nals);
        const uint8_t *sps = NULL, *pps = NULL;
        int sps_len = 0, pps_len = 0;
        for (int i = 0; i < i_nals; i++) {
            if (nals[i].i_type == NAL_SPS) { sps = nals[i].p_payload + 4; sps_len = nals[i].i_payload - 4; }
            else if (nals[i].i_type == NAL_PPS) { pps = nals[i].p_payload + 4; pps_len = nals[i].i_payload - 4; }
        }
        if (sps && pps) {
            ctx->extradata_size = 11 + sps_len + pps_len;
            ctx->extradata = av_mallocz(ctx->extradata_size + AV_INPUT_BUFFER_PADDING_SIZE);
            if (ctx->extradata) {
                uint8_t *p = ctx->extradata;
                p[0] = 1; p[1] = sps[1]; p[2] = sps[2]; p[3] = sps[3];
                p[4] = 0xFF; p[5] = 0xE1;
                p[6] = (sps_len >> 8) & 0xFF; p[7] = sps_len & 0xFF;
                memcpy(p + 8, sps, sps_len);
                p += 8 + sps_len;
                p[0] = 1; p[1] = (pps_len >> 8) & 0xFF; p[2] = pps_len & 0xFF;
                memcpy(p + 3, pps, pps_len);
            }
        }
    }

    x264_picture_t pic_in, pic_out;
    x264_picture_alloc(&pic_in, X264_CSP_I420, ctx->out_w, ctx->out_h);
    AVFrame *frame = av_frame_alloc();
    AVFrame *sw_frame = av_frame_alloc();
    double tb_sec = av_q2d(ctx->in_tb);
    int64_t local_idx = 0;

    int max_span = ctx->is_pcore ? 3 : 2;
    int gs, ge;
    while (claim_gops(ctx->dq, ctx->use_vt_hwdec, max_span, &gs, &ge)) {
        GopOut *go = &ctx->gop_outs[gs];
        int force_idr = 1;
        double next_keep_t = -1.0;

        avcodec_flush_buffers(dec);
        int ps = ctx->gops[gs].start_pkt;
        int pe = ctx->gops[ge].end_pkt;
        for (int idx = ps; idx <= pe; idx++) {
            avcodec_send_packet(dec, ctx->in_pkts[idx]);
            while (avcodec_receive_frame(dec, frame) == 0) {
                double t_sec = (frame->best_effort_timestamp != AV_NOPTS_VALUE ? frame->best_effort_timestamp : frame->pts) * tb_sec;
                encode_frame_buf(ctx, frame, t_sec, sw_frame, enc, &pic_in, &pic_out, go, &next_keep_t, &force_idr, &local_idx);
            }
        }
        avcodec_send_packet(dec, NULL);
        while (avcodec_receive_frame(dec, frame) == 0) {
            double t_sec = (frame->best_effort_timestamp != AV_NOPTS_VALUE ? frame->best_effort_timestamp : frame->pts) * tb_sec;
            encode_frame_buf(ctx, frame, t_sec, sw_frame, enc, &pic_in, &pic_out, go, &next_keep_t, &force_idr, &local_idx);
        }
    }

    av_frame_free(&sw_frame);
    av_frame_free(&frame);
    x264_picture_clean(&pic_in);
    x264_encoder_close(enc);
    avcodec_free_context(&dec);
    return NULL;
}

// Load optional stereo f32le system audio file and resample to 48kHz planar float stereo (out_L, out_R).
// Returns number of 48kHz samples (>0 on success). Caller frees *out_L and *out_R.
static int64_t load_sys_pcm_48k(const char *pcm_path, int in_sr,
                                double pcm_start_unix_sec, double video_birth_unix_sec,
                                double target_video_dur,
                                float **out_L, float **out_R) {
    *out_L = NULL;
    *out_R = NULL;
    if (!pcm_path || in_sr <= 0) return 0;

    FILE *fp = fopen(pcm_path, "rb");
    if (!fp) return 0;
    fseek(fp, 0, SEEK_END);
    long fbytes = ftell(fp);
    fseek(fp, 0, SEEK_SET);
    int64_t in_frames = fbytes / (int64_t)(2 * sizeof(float));
    if (in_frames <= 64) {
        fclose(fp);
        return 0;
    }

    float *raw = malloc((size_t)in_frames * 2 * sizeof(float));
    if (!raw) {
        fclose(fp);
        return 0;
    }
    size_t got = fread(raw, 2 * sizeof(float), (size_t)in_frames, fp);
    fclose(fp);
    in_frames = (int64_t)got;

    double sys_dur = (double)in_frames / (double)in_sr;
    int64_t skip_front_frames = 0;
    int64_t lead_silence_frames = 0;

    // Align audio sample 0 against the .mov file's exact APFS st_birthtimespec wall-clock creation time!
    // (Skip wall-clock alignment only if the .mov was re-exported after audio stopped, e.g. via Floating Thumbnail Trim UI.)
    if (pcm_start_unix_sec > 1e8 && video_birth_unix_sec > 1e8 &&
        video_birth_unix_sec < (pcm_start_unix_sec + sys_dur - 0.08)) {
        double offset_sec = pcm_start_unix_sec - video_birth_unix_sec;
        if (offset_sec < -0.005 && offset_sec > -600.0) {
            // Audio tap started BEFORE video frame 0 -> trim exact pre-roll frames off the front!
            int64_t trim = (int64_t)((-offset_sec) * in_sr + 0.5);
            if (trim < in_frames) {
                skip_front_frames = trim;
            }
        } else if (offset_sec > 0.005 && offset_sec < 10.0) {
            // Audio tap started AFTER video frame 0 -> prepend exact lead-in silence!
            lead_silence_frames = (int64_t)(offset_sec * in_sr + 0.5);
        }
    } else if (target_video_dur > 0.1) {
        double diff = target_video_dur - sys_dur;
        if (diff > 0.005 && diff < 0.55) {
            lead_silence_frames = (int64_t)(diff * in_sr + 0.5);
        }
    }

    float *trimmed_ptr = raw + (size_t)skip_front_frames * 2;
    int64_t rem_frames = in_frames - skip_front_frames;

    if (target_video_dur > 0.1) {
        int64_t max_total = (int64_t)(target_video_dur * in_sr + 0.5);
        if (lead_silence_frames + rem_frames > max_total && max_total > lead_silence_frames) {
            rem_frames = max_total - lead_silence_frames;
        }
    }
    if (rem_frames <= 0) {
        free(raw);
        return 0;
    }

    int64_t total_in = lead_silence_frames + rem_frames;
    float *aligned = calloc((size_t)total_in * 2, sizeof(float));
    if (!aligned) {
        free(raw);
        return 0;
    }
    memcpy(aligned + (size_t)lead_silence_frames * 2, trimmed_ptr, (size_t)rem_frames * 2 * sizeof(float));
    free(raw);

    AVChannelLayout stereo_layout = AV_CHANNEL_LAYOUT_STEREO;
    SwrContext *swr = NULL;
    if (swr_alloc_set_opts2(&swr,
                            &stereo_layout, AV_SAMPLE_FMT_FLTP, 48000,
                            &stereo_layout, AV_SAMPLE_FMT_FLT, in_sr,
                            0, NULL) < 0 || !swr || swr_init(swr) < 0) {
        if (swr) swr_free(&swr);
        free(aligned);
        return 0;
    }

    int64_t out_cap = av_rescale_rnd(total_in + 256, 48000, in_sr, AV_ROUND_UP);
    float *L = calloc((size_t)out_cap, sizeof(float));
    float *R = calloc((size_t)out_cap, sizeof(float));
    if (!L || !R) {
        free(L); free(R); free(aligned); swr_free(&swr);
        return 0;
    }

    uint8_t *out_planes[2] = {(uint8_t *)L, (uint8_t *)R};
    const uint8_t *in_planes[1] = {(const uint8_t *)aligned};
    int conv = swr_convert(swr, out_planes, (int)out_cap, in_planes, (int)total_in);
    int tail = 0;
    if (conv >= 0 && conv < out_cap) {
        uint8_t *tail_planes[2] = {(uint8_t *)(L + conv), (uint8_t *)(R + conv)};
        tail = swr_convert(swr, tail_planes, (int)(out_cap - conv), NULL, 0);
        if (tail < 0) tail = 0;
    }
    swr_free(&swr);
    free(aligned);

    int64_t out_samples = (conv > 0 ? conv : 0) + tail;
    if (out_samples <= 0) {
        free(L); free(R);
        return 0;
    }
    *out_L = L;
    *out_R = R;
    return out_samples;
}

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

int slimshot_transcode(const char *in_path,
                       const char *out_path,
                       int target_fps,
                       float crf,
                       const char *sys_pcm_f32_stereo_path,
                       int sys_pcm_sample_rate,
                       double sys_pcm_start_unix_sec,
                       SlimShotStats *out_stats) {
    av_log_set_level(AV_LOG_ERROR);
    double t0 = now_sec();

    struct stat st_in;
    if (stat(in_path, &st_in) != 0 || st_in.st_size <= 0) return -1;

    AVFormatContext *ifmt = NULL;
    if (avformat_open_input(&ifmt, in_path, NULL, NULL) < 0) return -2;
    if (avformat_find_stream_info(ifmt, NULL) < 0) {
        avformat_close_input(&ifmt);
        return -3;
    }

    int v_idx = -1, a_idx = -1;
    for (unsigned i = 0; i < ifmt->nb_streams; i++) {
        if (ifmt->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_VIDEO && v_idx < 0) v_idx = i;
        else if (ifmt->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_AUDIO && a_idx < 0) a_idx = i;
    }
    if (v_idx < 0) {
        avformat_close_input(&ifmt);
        return -4;
    }

    AVStream *vst = ifmt->streams[v_idx];
    // Fast C+NEON path supports 8-bit H.264 / HEVC YUV420P; fallback to ffmpeg CLI for exotic/10-bit HDR formats
    if ((vst->codecpar->codec_id != AV_CODEC_ID_H264 && vst->codecpar->codec_id != AV_CODEC_ID_HEVC) ||
        (vst->codecpar->format != AV_PIX_FMT_YUV420P && vst->codecpar->format != AV_PIX_FMT_YUVJ420P)) {
        avformat_close_input(&ifmt);
        return -5;
    }

    int pkt_cap = 4096, pkt_cnt = 0;
    AVPacket **v_pkts = malloc(sizeof(AVPacket *) * pkt_cap);
    int apkt_cap = 2048, apkt_cnt = 0;
    AVPacket **a_pkts = malloc(sizeof(AVPacket *) * apkt_cap);
    int gop_cap = 256, gop_cnt = 0;
    GopRange *gops = malloc(sizeof(GopRange) * gop_cap);

    AVPacket *pkt = av_packet_alloc();
    while (av_read_frame(ifmt, pkt) >= 0) {
        if (pkt->stream_index == v_idx) {
            if ((pkt->flags & AV_PKT_FLAG_KEY) || gop_cnt == 0) {
                if (gop_cnt > 0) gops[gop_cnt - 1].end_pkt = pkt_cnt - 1;
                if (gop_cnt == gop_cap) { gop_cap *= 2; gops = realloc(gops, sizeof(GopRange) * gop_cap); }
                gops[gop_cnt++].start_pkt = pkt_cnt;
            }
            if (pkt_cnt == pkt_cap) { pkt_cap *= 2; v_pkts = realloc(v_pkts, sizeof(AVPacket *) * pkt_cap); }
            v_pkts[pkt_cnt++] = av_packet_clone(pkt);
        } else if (pkt->stream_index == a_idx) {
            if (apkt_cnt == apkt_cap) { apkt_cap *= 2; a_pkts = realloc(a_pkts, sizeof(AVPacket *) * apkt_cap); }
            a_pkts[apkt_cnt++] = av_packet_clone(pkt);
        }
        av_packet_unref(pkt);
    }
    av_packet_free(&pkt);
    if (pkt_cnt == 0 || gop_cnt == 0) {
        for (int i = 0; i < pkt_cnt; i++) av_packet_free(&v_pkts[i]);
        for (int i = 0; i < apkt_cnt; i++) av_packet_free(&a_pkts[i]);
        free(v_pkts); free(a_pkts); free(gops);
        avformat_close_input(&ifmt);
        return -6;
    }
    gops[gop_cnt - 1].end_pkt = pkt_cnt - 1;

    int in_w = vst->codecpar->width;
    int in_h = vst->codecpar->height;
    int half_scale = (in_w >= 1600 || in_h >= 1000) ? 1 : 0;
    int out_w = half_scale ? ((in_w / 2) & ~1) : (in_w & ~1);
    int out_h = half_scale ? ((in_h / 2) & ~1) : (in_h & ~1);
    if (out_w < 2 || out_h < 2) {
        for (int i = 0; i < pkt_cnt; i++) av_packet_free(&v_pkts[i]);
        for (int i = 0; i < apkt_cnt; i++) av_packet_free(&a_pkts[i]);
        free(v_pkts); free(a_pkts); free(gops);
        avformat_close_input(&ifmt);
        return -7;
    }

    // Detect CPU core topology dynamically (Apple Silicon P/E cores or Intel logical cores)
    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    int cpu_threads = (ncpu >= 2 && ncpu <= 32) ? (int)ncpu : ((ncpu > 32) ? 32 : 4);
    int pcore_count = 0;
    size_t sz_p = sizeof(pcore_count);
    if (sysctlbyname("hw.perflevel0.logicalcpu", &pcore_count, &sz_p, NULL, 0) != 0 || pcore_count <= 0) {
        pcore_count = (cpu_threads + 1) / 2;
    }
    int vt_threads = (gop_cnt >= 12) ? 6 : ((gop_cnt >= 4) ? 2 : 0);
    int n_threads = cpu_threads + vt_threads;

    AVBufferRef *hw_ctx = NULL;
    if (vt_threads > 0) {
        if (av_hwdevice_ctx_create(&hw_ctx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) < 0) {
            vt_threads = 0;
            n_threads = cpu_threads;
        }
    }

    GopOut *gop_outs = calloc(gop_cnt, sizeof(GopOut));
    Deque dq = {.front = 0, .back = gop_cnt - 1};
    pthread_mutex_init(&dq.lock, NULL);

    pthread_t *threads = malloc(sizeof(pthread_t) * n_threads);
    WorkerCtx *ctxs = calloc(n_threads, sizeof(WorkerCtx));
    int eff_fps = (target_fps >= 50) ? 60 : 30;
    double min_dt = (eff_fps >= 50) ? (1.0 / 62.0) : (1.0 / 34.0);

    for (int i = 0; i < n_threads; i++) {
        int is_vt = (i >= cpu_threads);
        ctxs[i] = (WorkerCtx){
            .vpar = vst->codecpar,
            .in_tb = vst->time_base,
            .in_pkts = v_pkts,
            .gops = gops,
            .gop_outs = gop_outs,
            .dq = &dq,
            .out_w = out_w,
            .out_h = out_h,
            .half_scale = half_scale,
            .crf = crf,
            .target_fps = eff_fps,
            .min_frame_dt = min_dt,
            .is_pcore = (i < pcore_count),
            .use_vt_hwdec = is_vt,
            .hw_ctx = hw_ctx,
            .save_headers = (i == 0)
        };
        pthread_create(&threads[i], NULL, worker_fn, &ctxs[i]);
    }
    for (int i = 0; i < n_threads; i++) pthread_join(threads[i], NULL);
    pthread_mutex_destroy(&dq.lock);
    if (hw_ctx) av_buffer_unref(&hw_ctx);

    // Estimate output video duration from last decoded GOP packet for tight system-audio alignment
    double approx_video_dur = 0.0;
    for (int g = gop_cnt - 1; g >= 0; g--) {
        if (gop_outs[g].count > 0) {
            approx_video_dur = gop_outs[g].pkts[gop_outs[g].count - 1].pts90k / 90000.0 + (1.0 / eff_fps);
            break;
        }
    }

    double video_birth_unix = (double)st_in.st_birthtimespec.tv_sec + (double)st_in.st_birthtimespec.tv_nsec * 1e-9;
    float *sys_L = NULL, *sys_R = NULL;
    int64_t sys_samples_48k = load_sys_pcm_48k(sys_pcm_f32_stereo_path, sys_pcm_sample_rate,
                                               sys_pcm_start_unix_sec, video_birth_unix,
                                               approx_video_dur, &sys_L, &sys_R);
    int has_sys_audio = (sys_samples_48k > 0 && sys_L && sys_R);

    // If system audio is present, encode 48kHz stereo AAC (and mix in Microphone audio if .mov also has an audio track!).
    // Otherwise, passthrough existing AAC or transcode existing Mic track.
    int passthrough_aac = (!has_sys_audio && a_idx >= 0 && apkt_cnt > 0 && ifmt->streams[a_idx]->codecpar->codec_id == AV_CODEC_ID_AAC);
    int transcode_aud = (!has_sys_audio && a_idx >= 0 && apkt_cnt > 0 && !passthrough_aac);
    AVCodecContext *adec = NULL, *aenc = NULL;
    SwrContext *swr = NULL;

    if (has_sys_audio) {
        const AVCodec *ec = avcodec_find_encoder(AV_CODEC_ID_AAC);
        if (ec) {
            aenc = avcodec_alloc_context3(ec);
            aenc->sample_rate = 48000;
            av_channel_layout_default(&aenc->ch_layout, 2);
            aenc->sample_fmt = AV_SAMPLE_FMT_FLTP;
            aenc->bit_rate = 160000;
            aenc->time_base = (AVRational){1, 48000};
            aenc->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
            if (avcodec_open2(aenc, ec, NULL) < 0) {
                avcodec_free_context(&aenc);
                has_sys_audio = 0;
            }
        } else {
            has_sys_audio = 0;
        }

        // If .mov ALSO has a Microphone track, decode & mix Mic into (sys_L, sys_R)!
        if (has_sys_audio && a_idx >= 0 && apkt_cnt > 0) {
            AVStream *ist = ifmt->streams[a_idx];
            const AVCodec *dc = avcodec_find_decoder(ist->codecpar->codec_id);
            if (dc) {
                AVCodecContext *mdec = avcodec_alloc_context3(dc);
                avcodec_parameters_to_context(mdec, ist->codecpar);
                if (avcodec_open2(mdec, dc, NULL) == 0) {
                    AVChannelLayout stereo_l = AV_CHANNEL_LAYOUT_STEREO;
                    SwrContext *mswr = NULL;
                    AVChannelLayout in_l = {0};
                    if (mdec->ch_layout.nb_channels > 0) av_channel_layout_copy(&in_l, &mdec->ch_layout);
                    else av_channel_layout_default(&in_l, ist->codecpar->ch_layout.nb_channels > 0 ? ist->codecpar->ch_layout.nb_channels : 1);
                    if (swr_alloc_set_opts2(&mswr, &stereo_l, AV_SAMPLE_FMT_FLTP, 48000,
                                            &in_l, mdec->sample_fmt, mdec->sample_rate > 0 ? mdec->sample_rate : 48000,
                                            0, NULL) == 0 && mswr && swr_init(mswr) == 0) {
                        AVFrame *mf = av_frame_alloc();
                        float *tmpL = malloc(8192 * sizeof(float));
                        float *tmpR = malloc(8192 * sizeof(float));
                        int64_t mix_pos = 0;
                        for (int i = 0; i <= apkt_cnt; i++) {
                            avcodec_send_packet(mdec, (i < apkt_cnt) ? a_pkts[i] : NULL);
                            while (avcodec_receive_frame(mdec, mf) == 0) {
                                uint8_t *outs[2] = {(uint8_t *)tmpL, (uint8_t *)tmpR};
                                int got = swr_convert(mswr, outs, 8192, (const uint8_t **)mf->extended_data, mf->nb_samples);
                                for (int s = 0; s < got && (mix_pos + s) < sys_samples_48k; s++) {
                                    float vL = sys_L[mix_pos + s] * 0.85f + tmpL[s];
                                    float vR = sys_R[mix_pos + s] * 0.85f + tmpR[s];
                                    if (vL > 1.0f) vL = 1.0f; else if (vL < -1.0f) vL = -1.0f;
                                    if (vR > 1.0f) vR = 1.0f; else if (vR < -1.0f) vR = -1.0f;
                                    sys_L[mix_pos + s] = vL;
                                    sys_R[mix_pos + s] = vR;
                                }
                                if (got > 0) mix_pos += got;
                            }
                        }
                        free(tmpL); free(tmpR);
                        av_frame_free(&mf);
                    }
                    if (mswr) swr_free(&mswr);
                    av_channel_layout_uninit(&in_l);
                }
                avcodec_free_context(&mdec);
            }
        }
    } else if (transcode_aud) {
        AVStream *ist = ifmt->streams[a_idx];
        const AVCodec *dc = avcodec_find_decoder(ist->codecpar->codec_id);
        const AVCodec *ec = avcodec_find_encoder(AV_CODEC_ID_AAC);
        if (dc && ec) {
            adec = avcodec_alloc_context3(dc);
            avcodec_parameters_to_context(adec, ist->codecpar);
            if (avcodec_open2(adec, dc, NULL) == 0) {
                aenc = avcodec_alloc_context3(ec);
                aenc->sample_rate = adec->sample_rate > 0 ? adec->sample_rate : 48000;
                if (adec->ch_layout.nb_channels > 0) av_channel_layout_copy(&aenc->ch_layout, &adec->ch_layout);
                else av_channel_layout_default(&aenc->ch_layout, 2);
                aenc->sample_fmt = AV_SAMPLE_FMT_FLTP;
                aenc->bit_rate = 128000;
                aenc->time_base = (AVRational){1, aenc->sample_rate};
                aenc->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
                if (avcodec_open2(aenc, ec, NULL) == 0) {
                    swr_alloc_set_opts2(&swr, &aenc->ch_layout, aenc->sample_fmt, aenc->sample_rate,
                                        &adec->ch_layout, adec->sample_fmt, adec->sample_rate, 0, NULL);
                    if (!swr || swr_init(swr) < 0) {
                        free(sys_L);
    free(sys_R);
    if (swr) swr_free(&swr);
                        avcodec_free_context(&aenc);
                        avcodec_free_context(&adec);
                        transcode_aud = 0;
                    }
                } else {
                    avcodec_free_context(&aenc);
                    avcodec_free_context(&adec);
                    transcode_aud = 0;
                }
            } else {
                avcodec_free_context(&adec);
                transcode_aud = 0;
            }
        } else {
            transcode_aud = 0;
        }
    }

    AVFormatContext *ofmt = NULL;
    if (avformat_alloc_output_context2(&ofmt, NULL, "mp4", out_path) < 0 || !ofmt) {
        if (ctxs[0].extradata) av_free(ctxs[0].extradata);
        goto fail_cleanup;
    }

    AVStream *ovst = avformat_new_stream(ofmt, NULL);
    ovst->codecpar->codec_type = AVMEDIA_TYPE_VIDEO;
    ovst->codecpar->codec_id = AV_CODEC_ID_H264;
    ovst->codecpar->width = out_w;
    ovst->codecpar->height = out_h;
    ovst->codecpar->format = AV_PIX_FMT_YUV420P;
    ovst->codecpar->color_primaries = AVCOL_PRI_BT709;
    ovst->codecpar->color_trc = AVCOL_TRC_BT709;
    ovst->codecpar->color_space = AVCOL_SPC_BT709;
    ovst->time_base = (AVRational){1, 90000};
    ovst->avg_frame_rate = (AVRational){eff_fps, 1};
    ovst->r_frame_rate = (AVRational){eff_fps, 1};
    if (ctxs[0].extradata) {
        ovst->codecpar->extradata = ctxs[0].extradata; // transferred ownership to ovst->codecpar
        ovst->codecpar->extradata_size = ctxs[0].extradata_size;
        ctxs[0].extradata = NULL;
    }

    AVStream *oast = NULL;
    if (passthrough_aac) {
        oast = avformat_new_stream(ofmt, NULL);
        avcodec_parameters_copy(oast->codecpar, ifmt->streams[a_idx]->codecpar);
        oast->codecpar->codec_tag = 0;
        oast->time_base = ifmt->streams[a_idx]->time_base;
    } else if ((has_sys_audio || transcode_aud) && aenc) {
        oast = avformat_new_stream(ofmt, NULL);
        avcodec_parameters_from_context(oast->codecpar, aenc);
        oast->time_base = aenc->time_base;
    }

    if (avio_open(&ofmt->pb, out_path, AVIO_FLAG_WRITE) < 0) {
        avformat_free_context(ofmt);
        goto fail_cleanup;
    }

    AVDictionary *mux_opts = NULL;
    av_dict_set(&mux_opts, "movflags", "+faststart", 0);
    av_dict_set_int(&mux_opts, "video_track_timescale", 90000, 0);
    if (avformat_write_header(ofmt, &mux_opts) < 0) {
        av_dict_free(&mux_opts);
        avio_closep(&ofmt->pb);
        avformat_free_context(ofmt);
        goto fail_cleanup;
    }
    av_dict_free(&mux_opts);

    int total_frames = 0;
    int64_t last_pts = -1;
    int64_t dur90k = 90000 / eff_fps;
    // CRITICAL: NEVER drop an already-encoded packet here (every P-frame in a GOP is referenced by the next P-frame!).
    // Simply ensure strictly monotonic 90kHz PTS across GOP boundaries (minimum 1500 ticks = 1/60s step).
    for (int g = 0; g < gop_cnt; g++) {
        for (int j = 0; j < gop_outs[g].count; j++) {
            OutPkt *op = &gop_outs[g].pkts[j];
            int64_t pts = op->pts90k;
            if (last_pts >= 0 && pts < last_pts + dur90k) {
                pts = last_pts + dur90k;
            }
            last_pts = pts;

            AVPacket *wp = av_packet_alloc();
            if (av_new_packet(wp, op->size) == 0) {
                memcpy(wp->data, op->data, op->size);
                wp->pts = av_rescale_q(pts, (AVRational){1, 90000}, ovst->time_base);
                wp->dts = wp->pts;
                wp->duration = av_rescale_q(dur90k, (AVRational){1, 90000}, ovst->time_base);
                wp->stream_index = ovst->index;
                if (op->keyframe) wp->flags |= AV_PKT_FLAG_KEY;
                av_interleaved_write_frame(ofmt, wp);
                total_frames++;
            }
            av_packet_free(&wp);
            free(op->data);
            op->data = NULL;
        }
        free(gop_outs[g].pkts);
        gop_outs[g].pkts = NULL;
    }

    if (has_sys_audio && oast && aenc) {
        AVFrame *of = av_frame_alloc();
        AVPacket *ep = av_packet_alloc();
        int frame_sz = aenc->frame_size > 0 ? aenc->frame_size : 1024;
        int64_t pos = 0;
        while (pos < sys_samples_48k) {
            int chunk = (int)((sys_samples_48k - pos > frame_sz) ? frame_sz : (sys_samples_48k - pos));
            av_frame_unref(of);
            of->format = aenc->sample_fmt;
            av_channel_layout_copy(&of->ch_layout, &aenc->ch_layout);
            of->sample_rate = 48000;
            of->nb_samples = chunk;
            if (av_frame_get_buffer(of, 0) == 0) {
                memcpy(of->extended_data[0], sys_L + pos, (size_t)chunk * sizeof(float));
                memcpy(of->extended_data[1], sys_R + pos, (size_t)chunk * sizeof(float));
                of->pts = pos;
                avcodec_send_frame(aenc, of);
                while (avcodec_receive_packet(aenc, ep) == 0) {
                    av_packet_rescale_ts(ep, aenc->time_base, oast->time_base);
                    ep->stream_index = oast->index;
                    av_interleaved_write_frame(ofmt, ep);
                    av_packet_unref(ep);
                }
            }
            pos += chunk;
        }
        avcodec_send_frame(aenc, NULL);
        while (avcodec_receive_packet(aenc, ep) == 0) {
            av_packet_rescale_ts(ep, aenc->time_base, oast->time_base);
            ep->stream_index = oast->index;
            av_interleaved_write_frame(ofmt, ep);
            av_packet_unref(ep);
        }
        av_packet_free(&ep);
        av_frame_free(&of);
    } else if (passthrough_aac && oast) {
        for (int i = 0; i < apkt_cnt; i++) {
            AVPacket *ap = av_packet_clone(a_pkts[i]);
            av_packet_rescale_ts(ap, ifmt->streams[a_idx]->time_base, oast->time_base);
            ap->stream_index = oast->index;
            ap->pos = -1;
            av_interleaved_write_frame(ofmt, ap);
            av_packet_free(&ap);
        }
    } else if (transcode_aud && oast && adec && aenc && swr) {
        AVFrame *af = av_frame_alloc();
        AVFrame *of = av_frame_alloc();
        AVPacket *ep = av_packet_alloc();
        int frame_sz = aenc->frame_size > 0 ? aenc->frame_size : 1024;
        int64_t next_apts = 0;

        for (int i = 0; i <= apkt_cnt; i++) {
            avcodec_send_packet(adec, (i < apkt_cnt) ? a_pkts[i] : NULL);
            while (avcodec_receive_frame(adec, af) == 0) {
                swr_convert(swr, NULL, 0, (const uint8_t **)af->extended_data, af->nb_samples);
                while (swr_get_out_samples(swr, 0) >= frame_sz) {
                    av_frame_unref(of);
                    of->format = aenc->sample_fmt;
                    av_channel_layout_copy(&of->ch_layout, &aenc->ch_layout);
                    of->sample_rate = aenc->sample_rate;
                    of->nb_samples = frame_sz;
                    av_frame_get_buffer(of, 0);
                    int got = swr_convert(swr, of->extended_data, frame_sz, NULL, 0);
                    if (got > 0) {
                        of->nb_samples = got;
                        of->pts = next_apts;
                        next_apts += got;
                        avcodec_send_frame(aenc, of);
                        while (avcodec_receive_packet(aenc, ep) == 0) {
                            av_packet_rescale_ts(ep, aenc->time_base, oast->time_base);
                            ep->stream_index = oast->index;
                            av_interleaved_write_frame(ofmt, ep);
                            av_packet_unref(ep);
                        }
                    }
                }
            }
        }
        avcodec_send_frame(aenc, NULL);
        while (avcodec_receive_packet(aenc, ep) == 0) {
            av_packet_rescale_ts(ep, aenc->time_base, oast->time_base);
            ep->stream_index = oast->index;
            av_interleaved_write_frame(ofmt, ep);
            av_packet_unref(ep);
        }
        av_packet_free(&ep);
        av_frame_free(&of);
        av_frame_free(&af);
    }

    av_write_trailer(ofmt);
    avio_closep(&ofmt->pb);
    avformat_free_context(ofmt);

    free(sys_L);
    free(sys_R);
    if (swr) swr_free(&swr);
    if (aenc) avcodec_free_context(&aenc);
    if (adec) avcodec_free_context(&adec);
    for (int i = 0; i < pkt_cnt; i++) av_packet_free(&v_pkts[i]);
    for (int i = 0; i < apkt_cnt; i++) av_packet_free(&a_pkts[i]);
    free(v_pkts); free(a_pkts); free(gops); free(gop_outs); free(threads); free(ctxs);
    avformat_close_input(&ifmt);

    struct stat st_out;
    int64_t out_bytes = (stat(out_path, &st_out) == 0) ? st_out.st_size : 0;
    if (out_stats) {
        out_stats->elapsed_sec = now_sec() - t0;
        out_stats->input_bytes = st_in.st_size;
        out_stats->output_bytes = out_bytes;
        out_stats->out_width = out_w;
        out_stats->out_height = out_h;
        out_stats->out_frames = total_frames;
    }
    return (out_bytes > 0 && total_frames > 0) ? 0 : -8;

fail_cleanup:
    free(sys_L);
    free(sys_R);
    if (swr) swr_free(&swr);
    if (aenc) avcodec_free_context(&aenc);
    if (adec) avcodec_free_context(&adec);
    for (int g = 0; g < gop_cnt; g++) {
        for (int j = 0; j < gop_outs[g].count; j++) free(gop_outs[g].pkts[j].data);
        free(gop_outs[g].pkts);
    }
    for (int i = 0; i < pkt_cnt; i++) av_packet_free(&v_pkts[i]);
    for (int i = 0; i < apkt_cnt; i++) av_packet_free(&a_pkts[i]);
    free(v_pkts); free(a_pkts); free(gops); free(gop_outs); free(threads); free(ctxs);
    avformat_close_input(&ifmt);
    return -9;
}
