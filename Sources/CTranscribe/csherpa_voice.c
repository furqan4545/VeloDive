// VeloDive's voiceprint bridge over sherpa-onnx's speaker-embedding C API (see csherpa_voice.h).
// The function types copy sherpa-onnx v2.0.4's c-api.h; the opaque handles are void pointers.

#include "csherpa_voice.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    const char *model;
    int32_t num_threads;
    int32_t debug;
    const char *provider;
} csv_config;

typedef const void *(*create_fn)(const csv_config *);
typedef int32_t (*dim_fn)(const void *);
typedef const void *(*create_stream_fn)(const void *);
typedef void (*destroy_stream_fn)(const void *);
typedef void (*accept_fn)(const void *, int32_t, const float *, int32_t);
typedef void (*finished_fn)(const void *);
typedef int32_t (*ready_fn)(const void *, const void *);
typedef const float *(*compute_fn)(const void *, const void *);
typedef void (*destroy_embedding_fn)(const float *);

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static void *g_lib;
static const void *g_extractor;
static int g_dim;
static create_fn f_create;
static dim_fn f_dim;
static create_stream_fn f_create_stream;
static destroy_stream_fn f_destroy_stream;
static accept_fn f_accept;
static finished_fn f_finished;
static ready_fn f_ready;
static compute_fn f_compute;
static destroy_embedding_fn f_destroy_embedding;

static void set_err(char *err, int len, const char *msg) {
    if (err && len > 0) snprintf(err, (size_t)len, "%s", msg ? msg : "unknown error");
}

int csv_load(const char *lib_path, const char *model_path, int threads, char *err, int err_len) {
    pthread_mutex_lock(&g_lock);
    if (g_extractor) {
        int d = g_dim;
        pthread_mutex_unlock(&g_lock);
        return d;
    }
    if (!g_lib) {
        g_lib = dlopen(lib_path, RTLD_NOW | RTLD_LOCAL);
        if (!g_lib) {
            set_err(err, err_len, dlerror());
            pthread_mutex_unlock(&g_lock);
            return -1;
        }
    }
    f_create = (create_fn)dlsym(g_lib, "SherpaOnnxCreateSpeakerEmbeddingExtractor");
    f_dim = (dim_fn)dlsym(g_lib, "SherpaOnnxSpeakerEmbeddingExtractorDim");
    f_create_stream = (create_stream_fn)dlsym(g_lib, "SherpaOnnxSpeakerEmbeddingExtractorCreateStream");
    f_destroy_stream = (destroy_stream_fn)dlsym(g_lib, "SherpaOnnxDestroyOnlineStream");
    f_accept = (accept_fn)dlsym(g_lib, "SherpaOnnxOnlineStreamAcceptWaveform");
    f_finished = (finished_fn)dlsym(g_lib, "SherpaOnnxOnlineStreamInputFinished");
    f_ready = (ready_fn)dlsym(g_lib, "SherpaOnnxSpeakerEmbeddingExtractorIsReady");
    f_compute = (compute_fn)dlsym(g_lib, "SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding");
    f_destroy_embedding = (destroy_embedding_fn)dlsym(g_lib, "SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding");
    if (!f_create || !f_dim || !f_create_stream || !f_destroy_stream || !f_accept || !f_finished || !f_ready
        || !f_compute || !f_destroy_embedding) {
        set_err(err, err_len, "a sherpa-onnx speaker-embedding function is missing from the library");
        pthread_mutex_unlock(&g_lock);
        return -2;
    }
    csv_config c;
    c.model = model_path;
    c.num_threads = threads > 0 ? threads : 1;
    c.debug = 0;
    c.provider = "cpu";
    g_extractor = f_create(&c);
    if (!g_extractor) {
        set_err(err, err_len, "the speaker model didn't load");
        pthread_mutex_unlock(&g_lock);
        return -3;
    }
    g_dim = (int)f_dim(g_extractor);
    int d = g_dim;
    pthread_mutex_unlock(&g_lock);
    return d;
}

int csv_embed(const float *pcm, int n_samples, int sample_rate, float *out, int out_cap) {
    pthread_mutex_lock(&g_lock);
    if (!g_extractor || !pcm || n_samples <= 0 || !out || out_cap <= 0) {
        pthread_mutex_unlock(&g_lock);
        return g_extractor ? 0 : -1;
    }
    const void *s = f_create_stream(g_extractor);
    if (!s) {
        pthread_mutex_unlock(&g_lock);
        return 0;
    }
    f_accept(s, sample_rate, pcm, n_samples);
    f_finished(s);
    int n = 0;
    if (f_ready(g_extractor, s)) {
        const float *v = f_compute(g_extractor, s);
        if (v) {
            n = g_dim < out_cap ? g_dim : out_cap;
            memcpy(out, v, sizeof(float) * (size_t)n);
            f_destroy_embedding(v);
        }
    }
    f_destroy_stream(s);
    pthread_mutex_unlock(&g_lock);
    return n;
}
