// See irodori_bridge.h. The same requests as the Android bridge's nativeOpen / nativeVoice / nativeLatent: int8 DiT and
// codec, f32 attention, the speaker's keys and values reused per voice (checked bit for bit first), the model's own
// steps, tail and guidance, latent only.

#include "irodori_bridge.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <new>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "error.h"
#include "gguf.h"
#include "kernels.h"
#include "parallel.h"
#include "sentences.h"
#include "synthesizer.h"

struct IrodoriCpuEngine {
    std::unique_ptr<irodori::Gguf> model;
    irodori::Kernels kernels{};  // the Synthesizer keeps a reference: it stays where it is
    std::unique_ptr<irodori::Synthesizer> synth;
    std::optional<irodori::Voice> voice;
    std::string kernel_note;
    std::atomic<bool> cancel{false};
    int threads = 0;
    double max_reference_seconds = 0;
    int hop = 0, latent_dim = 0;
};

namespace {

void say(char * error, int size, const std::string & message) {
    if (!error || size <= 0) return;
    const size_t n = std::min(message.size(), (size_t) size - 1);
    std::memcpy(error, message.data(), n);
    error[n] = 0;
}

/** Runs `work`, turning what it throws into -1 and the reason. */
template <class Work>
int guarded(char * error, int size, Work work) {
    try {
        work();
        return 0;
    } catch (const irodori::RequestError & r) {
        say(error, size, std::string(r.code) + "|" + r.option + "|" + r.what());
    } catch (const std::bad_alloc &) {
        say(error, size, "irodori-cpu: out of memory");
    } catch (const std::exception & x) {
        say(error, size, std::string("irodori-cpu: ") + x.what());
    } catch (...) {
        say(error, size, "irodori-cpu: unknown error");
    }
    return -1;
}

struct Sampled {
    std::vector<float> latent;
    int frames = 0;
    int64_t cut = 0;
};

bool too_long(const irodori::RequestError & e) { return e.code == "out_of_range" && e.option == "text"; }

/** As the Android bridge's halves(): the clause (else word) boundary nearest the middle. */
std::optional<std::pair<std::string, std::string>> halves(const std::string & text) {
    for (const irodori::Cut cut : {irodori::Cut::Clauses, irodori::Cut::Words}) {
        const auto spans = irodori::cut_spans(text, cut);
        if (spans.size() < 2) continue;
        const double middle = (double) text.size() / 2;
        size_t best = 1;
        for (size_t k = 2; k < spans.size(); k++) {
            if (std::abs((double) spans[k - 1].second - middle) < std::abs((double) spans[best - 1].second - middle)) best = k;
        }
        const size_t at = spans[best - 1].second;
        const auto trim = [](std::string s) {
            const size_t f = s.find_first_not_of(" \t\r\n"), l = s.find_last_not_of(" \t\r\n");
            return f == std::string::npos ? std::string() : s.substr(f, l - f + 1);
        };
        std::string a = trim(text.substr(0, at)), b = trim(text.substr(at));
        if (!a.empty() && !b.empty()) return std::make_pair(a, b);
    }
    return std::nullopt;
}

void sample(IrodoriCpuEngine * e, const std::string & text, uint64_t seed, Sampled & out) {
    irodori::Request r;
    r.text = text;
    r.seed = seed;
    r.tail = e->synth->default_tail();
    if (e->synth->guided()) r.guidance = e->synth->default_guidance();
    r.latent_only = true;
    r.cancelled = [e] { return e->cancel.load(std::memory_order_relaxed); };
    irodori::Synthesizer::Result result;
    try {
        result = e->synth->synthesize(r, *e->voice);
    } catch (const irodori::RequestError & x) {
        if (!too_long(x)) throw;
        const auto h = halves(text);
        if (!h) throw;
        sample(e, h->first, seed, out);
        if (e->cancel.load()) return;
        sample(e, h->second, seed, out);
        return;
    }
    if (e->cancel.load()) return;
    if (out.frames == 0) {
        out.latent = std::move(result.latent);
        out.frames = result.frames;
        out.cut = result.cut_samples;
        return;
    }
    // a later half follows the earlier one's kept frames (its tail cut), as irodori-cpu's speak_text() joins halves
    const int kept = (int) std::min<int64_t>(out.frames, (out.cut + e->hop - 1) / e->hop);
    out.latent.resize((size_t) kept * e->latent_dim);
    out.latent.insert(out.latent.end(), result.latent.begin(), result.latent.end());
    out.cut = (int64_t) kept * e->hop + result.cut_samples;
    out.frames = kept + result.frames;
}

}  // namespace

extern "C" {

IrodoriCpuEngine * irodori_open(const char * path, int threads, int low_memory, char * error, int error_size) {
    auto e = std::make_unique<IrodoriCpuEngine>();
    const int status = guarded(error, error_size, [&] {
        if (threads > 0) irodori::set_threads(threads);
        const irodori::Precisions p{irodori::Precision::Int8, irodori::Precision::Int8, irodori::Precision::F32};
        const char * why = nullptr;
        e->kernels = irodori::select_kernels(p, &why);
        e->kernel_note = std::string(e->kernels.name) + (why ? std::string(" (") + why + ")" : std::string());
        e->model = std::make_unique<irodori::Gguf>(path);
        e->synth = std::make_unique<irodori::Synthesizer>(*e->model, e->kernels, p, low_memory != 0);
        e->synth->reuse_speaker(true);
        e->threads = irodori::threads();
        e->max_reference_seconds = e->model->f64("irodori-tts.reference.max_seconds");
        e->hop = (int) e->model->u64("irodori-tts.codec.hop_length");
        e->latent_dim = (int) e->model->u64("irodori-tts.latent_dim");
    });
    return status == 0 ? e.release() : nullptr;
}

void irodori_info(IrodoriCpuEngine * e, int * sample_rate, int * hop, int * latent_dim, double * max_reference_seconds, int * threads,
                  char * kernels, int kernels_size) {
    if (sample_rate) *sample_rate = e->synth->sample_rate();
    if (hop) *hop = e->hop;
    if (latent_dim) *latent_dim = e->latent_dim;
    if (max_reference_seconds) *max_reference_seconds = e->max_reference_seconds;
    if (threads) *threads = e->threads;
    say(kernels, kernels_size, e->kernel_note);
}

int irodori_set_voice(IrodoriCpuEngine * e, const float * latent, int64_t count, char * error, int error_size) {
    e->cancel.store(false);
    std::optional<irodori::Voice> v;
    const int status = guarded(error, error_size, [&] {
        if (e->latent_dim <= 0 || count <= 0 || count % e->latent_dim != 0) throw std::runtime_error("the voice latent does not have whole frames");
        v = e->synth->voice_from_latent(std::vector<float>(latent, latent + count));
        e->synth->release_speaker_encoder();
    });
    if (status != 0) return status;
    if (e->cancel.load()) return 1;
    e->voice = std::move(v);
    return 0;
}

int irodori_latent(IrodoriCpuEngine * e, const char * text, uint64_t seed, float ** latent, int * frames, int64_t * cut_samples,
                   char * error, int error_size) {
    *latent = nullptr;
    *frames = 0;
    *cut_samples = 0;
    if (!e->voice) {
        say(error, error_size, "irodori-cpu: no voice");
        return -1;
    }
    e->cancel.store(false);
    Sampled s;
    const int status = guarded(error, error_size, [&] { sample(e, text, seed, s); });
    if (status != 0) return status;
    if (e->cancel.load() || s.frames == 0) return 1;
    float * out = (float *) std::malloc(s.latent.size() * sizeof(float));
    if (!out) {
        say(error, error_size, "irodori-cpu: out of memory");
        return -1;
    }
    std::memcpy(out, s.latent.data(), s.latent.size() * sizeof(float));
    *latent = out;
    *frames = s.frames;
    *cut_samples = s.cut;
    return 0;
}

void irodori_free(float * latent) { std::free(latent); }

void irodori_cancel(IrodoriCpuEngine * e) {
    if (e) e->cancel.store(true);
}

void irodori_close(IrodoriCpuEngine * e) { delete e; }

}  // extern "C"
