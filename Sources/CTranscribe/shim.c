/*
 * shim.c - run-time binding to transcribe.cpp v0.6.0 (MIT,
 * github.com/handy-computer/transcribe.cpp).
 *
 * libtranscribe is never linked. ctr_library_load() dlopens it by full path and
 * fills a table of function pointers with dlsym. Each pointer is declared with
 * __typeof__(&transcribe_xxx), so the compiler checks every call against the
 * vendored header, while __typeof__ (unevaluated) emits no reference to the real
 * symbol: the binary links and starts on Macs that cannot load the engine.
 */

#include "ctranscribe_shim.h"
#include "transcribe.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* The CTR_ codes Swift sees must equal the library's. */
_Static_assert(CTR_OK == TRANSCRIBE_OK, "status mismatch");
_Static_assert(CTR_ERR_INVALID_ARG == TRANSCRIBE_ERR_INVALID_ARG, "status mismatch");
_Static_assert(CTR_ERR_FILE_NOT_FOUND == TRANSCRIBE_ERR_FILE_NOT_FOUND, "status mismatch");
_Static_assert(CTR_ERR_GGUF == TRANSCRIBE_ERR_GGUF, "status mismatch");
_Static_assert(CTR_ERR_UNSUPPORTED_ARCH == TRANSCRIBE_ERR_UNSUPPORTED_ARCH, "status mismatch");
_Static_assert(CTR_ERR_UNSUPPORTED_VARIANT == TRANSCRIBE_ERR_UNSUPPORTED_VARIANT, "status mismatch");
_Static_assert(CTR_ERR_OOM == TRANSCRIBE_ERR_OOM, "status mismatch");
_Static_assert(CTR_ERR_BACKEND == TRANSCRIBE_ERR_BACKEND, "status mismatch");
_Static_assert(CTR_ERR_ABORTED == TRANSCRIBE_ERR_ABORTED, "status mismatch");
_Static_assert(CTR_ERR_INPUT_TOO_LONG == TRANSCRIBE_ERR_INPUT_TOO_LONG, "status mismatch");
_Static_assert(CTR_ERR_OUTPUT_TRUNCATED == TRANSCRIBE_ERR_OUTPUT_TRUNCATED, "status mismatch");
_Static_assert(CTR_ERR_OUTPUT_REPETITION == TRANSCRIBE_ERR_OUTPUT_REPETITION, "status mismatch");
_Static_assert(CTR_ERR_UNSUPPORTED_ROLE == TRANSCRIBE_ERR_UNSUPPORTED_ROLE, "status mismatch");
_Static_assert(CTR_ERR_INPUT_TOO_SHORT == TRANSCRIBE_ERR_INPUT_TOO_SHORT, "status mismatch");
_Static_assert(CTR_ROLE_ASR == TRANSCRIBE_ROLE_ASR && CTR_ROLE_VAD == TRANSCRIBE_ROLE_VAD, "role mismatch");
_Static_assert(CTR_LOG_ERROR == TRANSCRIBE_LOG_LEVEL_ERROR && CTR_LOG_CONT == TRANSCRIBE_LOG_LEVEL_CONT, "log mismatch");

/* ---- Function table ----------------------------------------------------- */

/* Every library function the shim calls. Add a name here to use it. */
#define CTR_FUNCS(X)                       \
    X(transcribe_version)                  \
    X(transcribe_status_string)            \
    X(transcribe_abi_struct_size)          \
    X(transcribe_log_set)                  \
    X(transcribe_init_backends)            \
    X(transcribe_model_load_params_init)   \
    X(transcribe_session_params_init)      \
    X(transcribe_run_params_init)          \
    X(transcribe_capabilities_init)        \
    X(transcribe_model_load_file)          \
    X(transcribe_model_free)               \
    X(transcribe_model_roles)              \
    X(transcribe_model_get_capabilities)   \
    X(transcribe_model_arch_string)        \
    X(transcribe_model_variant_string)     \
    X(transcribe_model_backend)            \
    X(transcribe_model_meta_val_str)       \
    X(transcribe_session_init)             \
    X(transcribe_session_free)             \
    X(transcribe_set_abort_callback)       \
    X(transcribe_run)                      \
    X(transcribe_full_text)

static struct {
#define CTR_FIELD(name) __typeof__(&name) name;
    CTR_FUNCS(CTR_FIELD)
#undef CTR_FIELD
} T;

static pthread_mutex_t g_load_lock = PTHREAD_MUTEX_INITIALIZER;
static bool g_load_attempted = false;
static atomic_bool g_loaded = false;
static int g_backend_status = CTR_ERR_NOT_LOADED;
static bool g_backends_done = false;
static char g_dir[4096] = "";
static char g_load_error[512] = "";
static void *g_handle = NULL;

static _Atomic(ctr_log_fn) g_log_fn = NULL;

static void log_trampoline(transcribe_log_level level, const char *msg, void *userdata) {
    (void)userdata;
    ctr_log_fn fn = atomic_load_explicit(&g_log_fn, memory_order_acquire);
    if (fn != NULL && msg != NULL) fn((int)level, msg);
}

void ctr_log_route(ctr_log_fn fn) {
    atomic_store_explicit(&g_log_fn, fn, memory_order_release);
}

static void set_error(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(g_load_error, sizeof g_load_error, fmt, ap);
    va_end(ap);
}

/* The library's view of a params struct must not be larger than ours, or its
 * _init() function would write past the end of our stack copy. */
static bool abi_fits(transcribe_abi_struct which, size_t ours, const char *label) {
    size_t theirs = T.transcribe_abi_struct_size(which);
    if (theirs == 0 || theirs > ours) {
        set_error("The speech engine library does not match VeloDive (%s is %zu bytes, expected %zu).",
                  label, theirs, ours);
        return false;
    }
    return true;
}

static bool load_locked(const char *dir) {
    if (dir == NULL || dir[0] == '\0') {
        set_error("The speech engine folder is missing.");
        return false;
    }
    char path[4096];
    if (snprintf(path, sizeof path, "%s/libtranscribe.dylib", dir) >= (int)sizeof path) {
        set_error("The speech engine folder path is too long.");
        return false;
    }
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (h == NULL) {
        const char *why = dlerror();
        set_error("The speech engine could not load: %s", why ? why : "unknown reason");
        return false;
    }

#define CTR_LOOKUP(name)                                                     \
    T.name = (__typeof__(T.name))dlsym(h, #name);                            \
    if (T.name == NULL) {                                                    \
        set_error("The speech engine library is missing %s.", #name);        \
        memset(&T, 0, sizeof T);                                             \
        dlclose(h);                                                          \
        return false;                                                        \
    }
    CTR_FUNCS(CTR_LOOKUP)
#undef CTR_LOOKUP

    /* Same major.minor as the vendored header (the 0.x ABI may change per minor). */
    const char *v = T.transcribe_version();
    int major = -1, minor = -1;
    if (v == NULL || sscanf(v, "%d.%d", &major, &minor) != 2 ||
        major != TRANSCRIBE_VERSION_MAJOR || minor != TRANSCRIBE_VERSION_MINOR) {
        set_error("The speech engine is version %s; VeloDive needs %s.", v ? v : "?", TRANSCRIBE_VERSION);
        memset(&T, 0, sizeof T);
        dlclose(h);
        return false;
    }
    if (!abi_fits(TRANSCRIBE_ABI_MODEL_LOAD_PARAMS, sizeof(struct transcribe_model_load_params), "load params") ||
        !abi_fits(TRANSCRIBE_ABI_SESSION_PARAMS, sizeof(struct transcribe_session_params), "session params") ||
        !abi_fits(TRANSCRIBE_ABI_RUN_PARAMS, sizeof(struct transcribe_run_params), "run params") ||
        !abi_fits(TRANSCRIBE_ABI_CAPABILITIES, sizeof(struct transcribe_capabilities), "capabilities")) {
        memset(&T, 0, sizeof T);
        dlclose(h);
        return false;
    }

    /* Install the log sink once, before any backend or model exists (the only
     * supported usage in 0.x). It stays silent until ctr_log_route(). */
    T.transcribe_log_set(log_trampoline, NULL);

    g_handle = h;
    snprintf(g_dir, sizeof g_dir, "%s", dir);
    return true;
}

bool ctr_library_load(const char *dir, char *err, size_t err_len) {
    pthread_mutex_lock(&g_load_lock);
    if (!g_load_attempted) {
        g_load_attempted = true;
        bool ok = load_locked(dir);
        atomic_store(&g_loaded, ok);
    }
    bool ok = atomic_load(&g_loaded);
    if (!ok && err != NULL && err_len > 0) snprintf(err, err_len, "%s", g_load_error);
    pthread_mutex_unlock(&g_load_lock);
    return ok;
}

bool ctr_library_loaded(void) { return atomic_load(&g_loaded); }

const char *ctr_library_version(void) {
    return atomic_load(&g_loaded) ? T.transcribe_version() : "";
}

int ctr_init_backends(void) {
    pthread_mutex_lock(&g_load_lock);
    if (!g_backends_done && atomic_load(&g_loaded)) {
        g_backends_done = true;
        /* Package-local registration. This static-backend build registers its
         * compiled-in devices here; on Apple silicon that is the Metal device
         * init (~50 ms, or ~3 s on the first run of a new app build while macOS
         * compiles and caches the shaders). A failure is reported, not fatal:
         * models may still load on the compiled-in CPU backend. */
        g_backend_status = (int)T.transcribe_init_backends(g_dir);
    }
    int st = g_backend_status;
    pthread_mutex_unlock(&g_load_lock);
    return st;
}

const char *ctr_status_string(int status) {
    if (status == CTR_ERR_NOT_LOADED) return "speech engine not loaded";
    if (atomic_load(&g_loaded)) return T.transcribe_status_string(status);
    return "speech engine error";
}

/* ---- Probe -------------------------------------------------------------- */

static void copy_str(char *dst, size_t cap, const char *src) {
    if (cap == 0) return;
    snprintf(dst, cap, "%s", src ? src : "");
}

int ctr_probe(const char *path, ctr_model_info *out) {
    if (out == NULL || path == NULL) return CTR_ERR_INVALID_ARG;
    memset(out, 0, sizeof *out);
    if (!atomic_load(&g_loaded)) return CTR_ERR_NOT_LOADED;

    struct transcribe_model_load_params lp;
    memset(&lp, 0, sizeof lp);
    T.transcribe_model_load_params_init(&lp);
    lp.metadata_only = true;
    lp.backend = TRANSCRIBE_BACKEND_CPU; /* no GPU device is touched for a header read */

    struct transcribe_model *m = NULL;
    transcribe_status st = T.transcribe_model_load_file(path, &lp, &m);
    if (st != TRANSCRIBE_OK || m == NULL) return st != TRANSCRIBE_OK ? (int)st : CTR_ERR_INVALID_ARG;

    copy_str(out->arch, sizeof out->arch, T.transcribe_model_arch_string(m));
    copy_str(out->variant, sizeof out->variant, T.transcribe_model_variant_string(m));
    copy_str(out->name, sizeof out->name, T.transcribe_model_meta_val_str(m, "general.name"));
    out->roles = T.transcribe_model_roles(m);

    if (out->roles & TRANSCRIBE_ROLE_ASR) {
        struct transcribe_capabilities caps;
        memset(&caps, 0, sizeof caps);
        T.transcribe_capabilities_init(&caps);
        if (T.transcribe_model_get_capabilities(m, &caps) == TRANSCRIBE_OK) {
            out->n_languages = caps.n_languages;
            out->language_detect = caps.supports_language_detect;
            size_t used = 0;
            for (int i = 0; i < caps.n_languages && caps.languages != NULL; i++) {
                const char *code = caps.languages[i];
                if (code == NULL) continue;
                size_t need = strlen(code) + (used ? 1 : 0);
                if (used + need + 1 > sizeof out->languages) break;
                if (used) out->languages[used++] = ',';
                memcpy(out->languages + used, code, strlen(code));
                used += strlen(code);
                out->languages[used] = '\0';
            }
        }
    }
    T.transcribe_model_free(m);
    return CTR_OK;
}

/* ---- Sessions ----------------------------------------------------------- */

struct ctr_session {
    struct transcribe_model *model;
    struct transcribe_session *session;
    atomic_bool abort_flag;
    int n_threads;
    bool on_cpu;
    char *path;
};

/* Polled by the library on the run thread between chunks / decode steps. */
static bool abort_callback(void *user_data) {
    return atomic_load_explicit((atomic_bool *)user_data, memory_order_acquire);
}

static void close_model(ctr_session *s) {
    if (s->session) T.transcribe_session_free(s->session);
    if (s->model) T.transcribe_model_free(s->model);
    s->session = NULL;
    s->model = NULL;
}

static int open_model(ctr_session *s, bool cpu) {
    struct transcribe_model_load_params lp;
    memset(&lp, 0, sizeof lp);
    T.transcribe_model_load_params_init(&lp);
    lp.backend = cpu ? TRANSCRIBE_BACKEND_CPU : TRANSCRIBE_BACKEND_AUTO;

    struct transcribe_model *m = NULL;
    transcribe_status st = T.transcribe_model_load_file(s->path, &lp, &m);
    if (st != TRANSCRIBE_OK) return (int)st;
    if (m == NULL) return CTR_ERR_INVALID_ARG;

    struct transcribe_session_params sp;
    memset(&sp, 0, sizeof sp);
    T.transcribe_session_params_init(&sp);
    sp.n_threads = s->n_threads;

    struct transcribe_session *sess = NULL;
    st = T.transcribe_session_init(m, &sp, &sess);
    if (st != TRANSCRIBE_OK || sess == NULL) {
        T.transcribe_model_free(m);
        return st != TRANSCRIBE_OK ? (int)st : CTR_ERR_INVALID_ARG;
    }
    T.transcribe_set_abort_callback(sess, abort_callback, &s->abort_flag);
    s->model = m;
    s->session = sess;
    s->on_cpu = cpu;
    return CTR_OK;
}

int ctr_open(const char *path, int n_threads, bool cpu_only, ctr_session **out) {
    if (out == NULL || path == NULL) return CTR_ERR_INVALID_ARG;
    *out = NULL;
    if (!atomic_load(&g_loaded)) return CTR_ERR_NOT_LOADED;

    ctr_session *s = calloc(1, sizeof *s);
    if (s == NULL) return CTR_ERR_OOM;
    s->path = strdup(path);
    if (s->path == NULL) { free(s); return CTR_ERR_OOM; }
    s->n_threads = n_threads > 0 ? n_threads : 0;
    atomic_init(&s->abort_flag, false);

    int st = open_model(s, cpu_only);
    if (st == CTR_ERR_BACKEND && !cpu_only) st = open_model(s, true); /* GPU failed: CPU */
    if (st != CTR_OK) {
        free(s->path);
        free(s);
        return st;
    }
    *out = s;
    return CTR_OK;
}

int ctr_run(ctr_session *s, const float *pcm, int n_samples, const char *language) {
    if (s == NULL || pcm == NULL || n_samples <= 0) return CTR_ERR_INVALID_ARG;
    if (s->session == NULL) return CTR_ERR_INVALID_ARG;

    struct transcribe_run_params rp;
    memset(&rp, 0, sizeof rp);
    T.transcribe_run_params_init(&rp);
    rp.timestamps = TRANSCRIBE_TIMESTAMPS_NONE; /* text only: skip alignment work */
    rp.language = language;

    transcribe_status st = T.transcribe_run(s->session, pcm, n_samples, &rp);
    if (st == TRANSCRIBE_ERR_BACKEND && !s->on_cpu) {
        /* The header's documented recovery: free, reload on the CPU, retry once. */
        close_model(s);
        int reopened = open_model(s, true);
        if (reopened != CTR_OK) return reopened;
        st = T.transcribe_run(s->session, pcm, n_samples, &rp);
    }
    return (int)st;
}

const char *ctr_text(const ctr_session *s) {
    if (s == NULL || s->session == NULL) return "";
    const char *t = T.transcribe_full_text(s->session);
    return t ? t : "";
}

const char *ctr_arch(const ctr_session *s) {
    if (s == NULL || s->model == NULL) return "";
    const char *t = T.transcribe_model_arch_string(s->model);
    return t ? t : "";
}

const char *ctr_variant(const ctr_session *s) {
    if (s == NULL || s->model == NULL) return "";
    const char *t = T.transcribe_model_variant_string(s->model);
    return t ? t : "";
}

const char *ctr_backend(const ctr_session *s) {
    if (s == NULL || s->model == NULL) return "";
    const char *t = T.transcribe_model_backend(s->model);
    return t ? t : "";
}

void ctr_set_abort(ctr_session *s, bool abort) {
    if (s == NULL) return;
    atomic_store_explicit(&s->abort_flag, abort, memory_order_release);
}

void ctr_free(ctr_session *s) {
    if (s == NULL) return;
    close_model(s);
    free(s->path);
    free(s);
}
