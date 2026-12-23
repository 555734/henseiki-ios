// Modified by VoiceClone (2026-12-19, 2026-12-20, 2026-12-21, 2026-12-22) from irodori-cpu 37305ce: Request::latent_only,
// Result::latent/cut_samples, Synthesizer::decode_latent, Synthesizer::reuse_speaker, Request::text_state,
// Synthesizer::text_ids, Synthesizer::encode_texts, Synthesizer::latents_batch and Synthesizer::attention_precision
// (marked "VoiceClone:"). See ../README.md.
#pragma once

#include <cstdint>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <stdexcept>  // VoiceClone: attention_precision()
#include <string>
#include <utility>
#include <vector>

#include "codec.h"
#include "dit.h"
#include "duration.h"
#include "encoder.h"
#include "gguf.h"
#include "kernels.h"
#include "sampler.h"
#include "speaker.h"
#include "stages.h"
#include "text-encoder.h"

namespace irodori {

/** A voice: the speaker condition [tokens, dim] the model speaks in, or none for the runtime's no_ref. */
struct Voice {
    std::vector<float> speaker;
    int64_t tokens = 0;
};

/**
 * The official runtime's cut where a sampled latent goes flat (find_flattening_point()): the first frame from which
 * `window` frames, zeros past the end, have a standard deviation under `std_threshold` and a mean within
 * `mean_threshold` of zero. A request that keeps the tail is not cut.
 */
struct TailCut {
    bool keep = false;
    int window = 0;
    float std_threshold = 0, mean_threshold = 0;
};

/**
 * The speech a continuation follows: its mono samples at `sample_rate`, any rate, or, for the checks, the latent [frames,
 * 32] the codec's encoder gives of them.
 */
struct Preceding {
    std::vector<float> samples;
    int sample_rate = 0;
    std::vector<float> latent;
};

/** VoiceClone: a text's ids and their text condition, made before its request (Synthesizer::encode_texts). */
struct TextState {
    std::vector<int32_t> ids;
    std::vector<float> state;
};

struct Request {
    std::string text;
    /** The words of the speech the request continues (original_text), which the model reads before the text. */
    std::string original_text;
    /** The speech the request continues, or none; it and original_text go together. */
    std::shared_ptr<const Preceding> preceding;
    /** The voice caption, which describes the voice of a request without a reference. */
    std::string caption;
    /** The style caption, the request's instructions: the way of speaking. */
    std::string style;
    uint64_t seed = 0;
    int steps = 0;  // 0 for the model's default
    LengthOptions length;
    std::optional<Guidance> guidance;  // none for the model's own; only RF takes guidance
    std::optional<TailCut> tail;       // none for the model's own
    std::string decoder = kOwnDecoder;  // the codec's (codec_decoder), one of the synthesizer's decoders()
    /** The sampler's noise [frames, 32] and, in noise mode, the speaker's draw, instead of the seed's (for checks). */
    std::vector<float> noise, speaker_draw;
    /** May be called on any thread. Once true, stop the request and discard its remaining samples. */
    std::function<bool()> cancelled;
    /** VoiceClone: stop after the tail cut and return the sampled latent instead of decoding it (Result::latent). */
    bool latent_only = false;
    /**
     * VoiceClone: the text condition made beforehand; used instead of encoding the text only when its ids are the ids
     * the request encodes (no continuation), otherwise ignored.
     */
    std::shared_ptr<const TextState> text_state;
};

/** Configures glibc malloc arenas/trimming for low-memory mode; call before spawning worker threads. */
void configure_low_memory_allocator();

/**
 * Irodori-TTS v5-Small and its distillations from a text to its 48 kHz samples, in one pass: the text, caption and style
 * conditions, the predicted or fixed length, a continuation's preceding speech, the sampler, the tail cut and the codec,
 * which decodes only up to its reach past the cut.
 */
class Synthesizer {
public:
    /** `kernels` the set, run f32 by the encoders and the duration predictor; the DiT and the codec at `p`. */
    Synthesizer(const Gguf & model, const Kernels & kernels, const Precisions & p, bool low_memory = false);

    /**
     * A synthesizer that multiplies `base`'s packed weights and keeps its own buffers, caches and speaker encoder, so
     * that it synthesizes beside `base` and its other lanes, each on a thread of its own (--parallel). `base` must
     * outlive it; with low memory each builds its stages as it runs them, as `base` does.
     */
    Synthesizer(const Synthesizer & base);
    Synthesizer & operator=(const Synthesizer &) = delete;

    /** The voice of a voice file as `speech voice` writes it: a reference's latent, or a speaker condition itself. */
    Voice load_voice(const std::string & path) const;
    Voice voice_from_latent(const std::vector<float> & latent) const;
    /** Frees the speaker encoder once all voices are loaded; a later latent voice reloads it on demand. */
    void release_speaker_encoder();

    struct Result {
        std::vector<float> samples;
        int frames = 0;
        int64_t tokens = 0;
        double text_seconds = 0, sampling_seconds = 0, codec_seconds = 0;  // text_seconds through the DiT's prepare
        StageCounts stages;
        /** VoiceClone, with Request::latent_only: the sampled latent [frames, 32] and the samples the tail cut keeps. */
        std::vector<float> latent;
        int64_t cut_samples = 0;
    };

    /** Called with the speech's samples in order as the codec decodes them, on any of the threads. */
    using Audio = std::function<void(const float * samples, int64_t n)>;

    /**
     * The speech of `r` in `voice`; a request the runtime would refuse throws RequestError naming the option. `send`,
     * when given, has the samples as they are decoded, before synthesize returns them all.
     *
     * A continuation, as the official runtime's continuation_wav and original_text, reads the original text and the text
     * joined, and attends to the prefix encoder's states of the most recent preceding speech that fits the training clip
     * with the new; the codec decodes the new latent after the last second of that speech, which it leaves out of the
     * audio. The first continuation builds the codec's encoder, the prefix encoder and the DiT's projections of the
     * prefix, which are kept, or with low memory freed after the request; the first request of a distilled decoder
     * builds that decoder in the same way.
     */
    Result synthesize(const Request & r, const Voice & voice, const Audio & send = nullptr);

    /**
     * VoiceClone: the codec part of synthesize() for a latent that latent_only returned (no continuation): decodes its
     * frames up to the codec's reach past `samples` with `decoder` and keeps `samples` of the audio, as synthesize() does.
     */
    Result decode_latent(std::vector<float> latent, int frames, int64_t samples, const std::string & decoder,
                         const Audio & send = nullptr, const std::function<bool()> & cancelled = nullptr);

    /** VoiceClone: the ids synthesize() encodes for a request of `text` with no continuation; throws as it would. */
    std::vector<int32_t> text_ids(const std::string & text) const;

    /**
     * VoiceClone: the text conditions of several texts' ids (text_ids) in one pass (TextEncoder::encode_batch), for
     * Request::text_state; one text's is synthesize()'s own encode. The caller compares a batch with each text alone
     * before it uses batches (the bridge does so once per engine).
     */
    std::vector<std::vector<float>> encode_texts(const std::vector<std::vector<int32_t>> & ids) const;

    /**
     * VoiceClone (build 124): the latents of several requests with their DiT steps in one pass (Sampler::sample_batch),
     * each as synthesize() makes it with latent_only: its text (or text_state), length, noise and conditions as for it
     * alone, then the steps of all in lockstep, then its own tail cut. Only requests synthesize() would run the same
     * way: latent_only, no continuation, guidance, caption, style or given noise, the same steps, and a model without
     * guidance; otherwise std::logic_error (the caller runs them one at a time). text_seconds is each request's own,
     * sampling_seconds the batch's time shared by frames. Empty when cancelled.
     */
    std::vector<Result> latents_batch(const std::vector<const Request *> & rs, const Voice & voice);

    /** Whether the model continues preceding speech (irodori-tts.prefix_condition). */
    bool continues() const { return continues_; }

    /** The decoders of the codec that a request chooses from, its own first (codec_decoders()). */
    const std::vector<std::string> & decoders() const { return decoders_; }

    /**
     * VoiceClone: Dit::reuse_speaker for this synthesizer's DiT: the speaker's keys and values made once per voice,
     * used from a voice's third request only when its second made them again bit for bit. Kept off with low memory,
     * which drops the DiT after every request.
     */
    void reuse_speaker(bool on) {
        reuse_speaker_ = on && !low_memory_;
        if (dit_) dit_->reuse_speaker(reuse_speaker_);
    }
    Dit::Reuse speaker_reuse() const { return dit_ ? dit_->speaker_reuse() : reuse_speaker_ ? Dit::Reuse::Pending : Dit::Reuse::Off; }

    /**
     * VoiceClone (2026-12-22): the DiT's attention at `p` from the next request on: F32 (irodori-cpu's), or Int8 where the
     * set has attention_int8 (has_int8_attention()); its latents differ from F32's.
     */
    void attention_precision(Precision p) {
        if (p == Precision::Int8 && !dit_k_.attention_int8) throw std::runtime_error("these kernels have no int8 attention");
        dit_k_.attention_precision = p;
    }
    Precision attention_precision() const { return dit_k_.attention_precision; }
    bool has_int8_attention() const { return dit_k_.attention_int8 != nullptr; }

    bool low_memory() const { return low_memory_; }
    int sample_rate() const { return sample_rate_; }
    bool guided() const { return sampler_config_.flow == Flow::Rf; }
    bool fixed_steps() const { return sampler_config_.flow == Flow::Pdd; }
    bool has_caption() const { return text_.has(Condition::Caption); }
    bool has_style() const { return text_.has(Condition::Style); }
    bool has_tags() const { return tags_; }
    const Guidance & default_guidance() const { return sampler_config_.guidance; }
    const TailCut & default_tail() const { return tail_; }
    int default_steps() const { return sampler_config_.default_steps; }

private:
    struct CachedCondition {
        std::vector<float> state;
        int64_t tokens = 0;
    };
    struct ConditionCache {
        std::map<std::string, CachedCondition> entries;
        std::deque<std::string> order;
        const CachedCondition * find(const std::string & key) const;
        void put(const std::string & key, CachedCondition value);
    };

    /**
     * The last `last` frames of the latent of a continuation's preceding speech, as the runtime's
     * load_continuation_latent() encodes the whole of it, and the frames of the whole.
     */
    std::vector<float> encode_history(const Preceding & preceding, const std::function<int64_t(int64_t total)> & last, int64_t & total);

    /** The decoder `name`, built where this synthesizer does not hold it yet. */
    Codec & codec(const std::string & name);

    const Gguf & m_;
    const Kernels & k_;
    Kernels dit_k_;  // VoiceClone: not const, for attention_precision()
    const Kernels codec_k_;
    bool low_memory_ = false;
    TextEncoder text_;
    mutable std::optional<LatentEncoder> speaker_;
    std::optional<LatentEncoder> prefix_;
    std::optional<CodecEncoder> encoder_;
    std::optional<Duration> duration_;
    std::optional<Dit> dit_;
    bool reuse_speaker_ = false;  // VoiceClone: reuse_speaker()
    std::optional<Sampler> sampler_;
    std::optional<Codec> codec_;
    std::vector<std::string> decoders_;
    std::map<std::string, Codec> distilled_;  // those asked for so far, each lane's its own
    SamplerConfig sampler_config_;
    LengthLimits length_limits_;
    int sample_rate_ = 0, codec_hop_ = 0;
    ConditionCache caption_cache_, style_cache_;
    TailCut tail_;
    std::string caption_prefix_, style_prefix_;
    int64_t caption_max_tokens_ = 0, style_max_tokens_ = 0, speaker_dim_ = 0;
    int latent_dim_;
    bool tags_, continues_ = false;
    // The history a continuation keeps, the training clip it shares with the new speech, the frames of it the codec
    // decodes before the new, and its loudness.
    int64_t prefix_max_frames_ = 0, clip_frames_ = 0, decode_frames_ = 0;
    double prefix_lufs_ = 0;
};

}  // namespace irodori
