// The iOS app's C bridge to irodori-cpu (Native/irodori, Apache-2.0, see its README.md), the Android app's v5 engine
// (android/app/src/main/jni/irodori/voiceclone_irodori.cpp) without JNI: Irodori-TTS v5 PDD2 makes each sentence's
// latent, which the app's light decoder makes audible (the speed-first standard since the Android app's build 119).
// Every call runs on the calling thread; irodori_cancel may be called from any thread.
#ifndef IRODORI_BRIDGE_H
#define IRODORI_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct IrodoriCpuEngine IrodoriCpuEngine;

/** Opens the model (mapped; its weights are packed once). NULL on failure, with the reason in `error`. */
IrodoriCpuEngine * irodori_open(const char * path, int threads, int low_memory, char * error, int error_size);

/** What the engine runs with. */
void irodori_info(IrodoriCpuEngine * engine, int * sample_rate, int * hop, int * latent_dim, double * max_reference_seconds, int * threads,
                  char * kernels, int kernels_size);

/** The voice from an enrolment latent [frames x latent dim]. 0 done, 1 stopped, -1 failed (reason in `error`). */
int irodori_set_voice(IrodoriCpuEngine * engine, const float * latent, int64_t count, char * error, int error_size);

/**
 * One sentence's latent with irodori-cpu's tail cut (a sentence the model refuses as too long is made in halves, as the
 * Android bridge does). `*latent` is allocated with malloc (free it with irodori_free). 0 done, 1 stopped, -1 failed.
 */
int irodori_latent(IrodoriCpuEngine * engine, const char * text, uint64_t seed, float ** latent, int * frames, int64_t * cut_samples,
                   char * error, int error_size);

void irodori_free(float * latent);

/** Stops the call running now (it returns 1). */
void irodori_cancel(IrodoriCpuEngine * engine);

void irodori_close(IrodoriCpuEngine * engine);

#ifdef __cplusplus
}
#endif

#endif
