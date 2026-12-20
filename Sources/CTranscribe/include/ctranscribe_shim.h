/*
 * ctranscribe_shim.h - the small C surface Swift uses to drive transcribe.cpp.
 *
 * Nothing here links libtranscribe at build time. ctr_library_load() dlopens
 * libtranscribe.dylib (and, through its @loader_path references, the ggml
 * dylibs) from a folder at run time and looks up every function it needs, so
 * the app still starts on a Mac where the engine cannot load (macOS 10.15,
 * missing files) and falls back to Apple's on-device speech.
 *
 * Threading: ctr_library_load / ctr_probe are thread-safe. A ctr_session must
 * be used by one thread at a time (the Swift engine keeps it on a serial queue),
 * except ctr_set_abort(), which may be called from any thread.
 */

#ifndef CTRANSCRIBE_SHIM_H
#define CTRANSCRIBE_SHIM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Status codes. Values equal transcribe_status in transcribe.h (checked by a
 * static assert in shim.c); only the ones Swift branches on are named here. */
#define CTR_OK                     0
#define CTR_ERR_INVALID_ARG        1
#define CTR_ERR_FILE_NOT_FOUND     3
#define CTR_ERR_GGUF               4
#define CTR_ERR_UNSUPPORTED_ARCH   5
#define CTR_ERR_UNSUPPORTED_VARIANT 6
#define CTR_ERR_OOM                7
#define CTR_ERR_BACKEND            8
#define CTR_ERR_ABORTED            13
#define CTR_ERR_INPUT_TOO_LONG     17
#define CTR_ERR_OUTPUT_TRUNCATED   18
#define CTR_ERR_OUTPUT_REPETITION  19
#define CTR_ERR_UNSUPPORTED_ROLE   20
#define CTR_ERR_INPUT_TOO_SHORT    21
/* Shim-only: the library is not loaded (ctr_library_load failed or was not called). */
#define CTR_ERR_NOT_LOADED        (-1)

/* Role bits (transcribe_role). */
#define CTR_ROLE_ASR     0x1u
#define CTR_ROLE_DIARIZE 0x2u
#define CTR_ROLE_LANGID  0x4u
#define CTR_ROLE_VAD     0x8u
#define CTR_ROLE_TURN    0x10u

/* Log levels (transcribe_log_level). */
#define CTR_LOG_INFO  1
#define CTR_LOG_WARN  2
#define CTR_LOG_ERROR 3
#define CTR_LOG_DEBUG 4
#define CTR_LOG_CONT  5

/* ---- Library ----------------------------------------------------------- */

/* dlopens <dir>/libtranscribe.dylib (RTLD_NOW | RTLD_LOCAL, full path), looks up
 * every function, checks the version and struct sizes against the vendored
 * header and installs the log router (silent until ctr_log_route). Cheap: no
 * compute device is touched. Runs once per process: later calls return the
 * first result. On failure writes a plain reason into err (if given) and
 * returns false. */
bool ctr_library_load(const char *dir, char *err, size_t err_len);

/* True after a successful ctr_library_load. */
bool ctr_library_loaded(void);

/* Runtime version of the loaded library ("0.6.0"), or "" when not loaded. */
const char *ctr_library_version(void);

/* Registers the compute backends found in the library folder (once per
 * process; later calls return the first status). Slow on Apple silicon: Metal
 * device init, ~50 ms normally, but ~3 s on the first run of a new app build
 * (macOS compiles the embedded shaders, then caches them). Call it off the main
 * thread, before the first ctr_open. CTR_OK normally; CTR_ERR_NOT_LOADED before
 * ctr_library_load succeeded. */
int ctr_init_backends(void);

/* Static description of a status code. Works before the library loads. */
const char *ctr_status_string(int status);

/* ---- Logging ----------------------------------------------------------- */

typedef void (*ctr_log_fn)(int level, const char *msg);

/* Routes library and ggml log lines to fn (any thread may call it). NULL
 * silences them (the default). Safe to call at any time. */
void ctr_log_route(ctr_log_fn fn);

/* ---- Metadata-only probe ----------------------------------------------- */

typedef struct {
    char     arch[48];        /* "parakeet", "whisper", "moonshine", ... */
    char     variant[64];     /* "tdt-0.6b-v2", "base.en", ... (may be empty) */
    char     name[128];       /* GGUF general.name (may be empty) */
    char     languages[96];   /* first language codes, comma-separated */
    int      n_languages;     /* 0 = not advertised */
    uint32_t roles;           /* CTR_ROLE_* bits */
    bool     language_detect; /* transcribes any listed language without a hint */
} ctr_model_info;

/* Reads only the file header (no weights, no compute device). Fills *out and
 * returns CTR_OK, or a status code (e.g. CTR_ERR_GGUF, CTR_ERR_UNSUPPORTED_ARCH). */
int ctr_probe(const char *path, ctr_model_info *out);

/* ---- Sessions ---------------------------------------------------------- */

typedef struct ctr_session ctr_session;

/* Loads a model and opens one session on it. cpu_only = false asks for the
 * automatic backend (Metal on Apple silicon) and retries on the CPU when that
 * backend fails (TRANSCRIBE_ERR_BACKEND). n_threads 0 = library default. */
int ctr_open(const char *path, int n_threads, bool cpu_only, ctr_session **out);

/* Transcribes 16 kHz mono float PCM in -1...1. language NULL = the model's
 * default / autodetect. A backend failure mid-run reloads the model on the CPU
 * and retries once. CTR_ERR_ABORTED when ctr_set_abort(s, true) stopped it. */
int ctr_run(ctr_session *s, const float *pcm, int n_samples, const char *language);

/* Clean transcript of the last run ("" when none). Valid until the next run/free. */
const char *ctr_text(const ctr_session *s);

/* Model facts: arch ("parakeet"), variant ("tdt-0.6b-v2") and the backend the
 * model runs on now ("metal", "cpu"). Never NULL. */
const char *ctr_arch(const ctr_session *s);
const char *ctr_variant(const ctr_session *s);
const char *ctr_backend(const ctr_session *s);

/* Sets the abort flag that the library polls between chunks / decode steps.
 * Any thread. The flag stays set until cleared with ctr_set_abort(s, false). */
void ctr_set_abort(ctr_session *s, bool abort);

/* Frees the session and its model. NULL is a no-op. */
void ctr_free(ctr_session *s);

#ifdef __cplusplus
}
#endif

#endif /* CTRANSCRIBE_SHIM_H */
