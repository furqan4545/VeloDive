// VeloDive's voiceprint bridge ("Only my voice" in hands-free): makes a speaker embedding of a
// phrase with sherpa-onnx's C API. Like the transcribe shim, nothing links the library: it is
// dlopen'ed at run time (Contents/Frameworks/voice), so VeloDive starts on any Mac without it.
#ifndef CSHERPA_VOICE_H
#define CSHERPA_VOICE_H

#ifdef __cplusplus
extern "C" {
#endif

/// Loads libsherpa-onnx-c-api.dylib (its libonnxruntime.dylib sits next to it) and the speaker
/// model. Returns the voiceprint length (> 0), or a negative number with a message in `err`:
/// -1 the library didn't load, -2 a function is missing, -3 the model didn't load. Loading again
/// after success returns the same length. Thread-safe.
int csv_load(const char *lib_path, const char *model_path, int threads, char *err, int err_len);

/// The voiceprint of 16 kHz mono samples into `out` (up to `out_cap` floats). Returns its length,
/// 0 when the audio is too short to tell, or -1 when nothing is loaded. Thread-safe (one at a time).
int csv_embed(const float *pcm, int n_samples, int sample_rate, float *out, int out_cap);

#ifdef __cplusplus
}
#endif

#endif
