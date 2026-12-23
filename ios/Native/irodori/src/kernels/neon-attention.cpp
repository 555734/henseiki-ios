// The DiT's attention on a set's matrix products: for each head, the queries times the keys packed as a weight of n_kv
// channels, the softmax, and its weights times the values packed as a weight of head_dim channels. At bf16 the scaled
// queries, the keys, the values and the softmax's weights are rounded to BF16, as the plain kernels round them.
// VoiceClone (2026-12-22): at int8 the scaled queries and the keys less their mean (which leaves the softmax as it is)
// are rounded to int8 as a product's input rows and a weight's channels are (each row its own scale), their products
// summed in integers by the set's int8 tiles; the softmax and its weights times the values stay float32 as at f32. Modified from irodori-cpu 37305ce; see ../../README.md.

#include <cstring>
#include <stdexcept>

#include "neon-products.h"

namespace irodori::neon {

namespace {

thread_local Scratch<uint8_t> t_head, t_keys, t_values, t_query, t_weights, t_packed;
thread_local Scratch<float> t_scores;
thread_local Scratch<float> t_round, t_key_scales, t_query_scales, t_key_mean;  // VoiceClone: int8's rounding, scales, keys' mean

/**
 * The values of x times scale in the format's elements. VoiceClone: int8 rounds x times scale less `mean` (the keys'
 * mean, which adds the same to every score of a query and so leaves the softmax as it is) with its own scale, given in
 * `row_scale`.
 */
void convert_row(Format format, const float * x, int64_t n, float scale, uint8_t * y, float * row_scale = nullptr,
                 const float * mean = nullptr) {
    const float32x4_t s = set(scale);
    if (format == Format::Int8) {
        round_values(Form::Int8, n, [&](int64_t i, int64_t m) { return first_lanes(vsubq_f32(vmulq_f32(vld1q_f32(x + i), s), vld1q_f32(mean + i)), m); },
                     nullptr, t_round.get(n), y, row_scale);
        return;
    }
    if (format == Format::F32) {
        float * f = reinterpret_cast<float *>(y);
        for (int64_t i = 0; i < n; i += 4) vst1q_f32(f + i, vmulq_f32(vld1q_f32(x + i), s));
    } else {
        uint16_t * h = reinterpret_cast<uint16_t *>(y);
        for (int64_t i = 0; i < n; i += 4) vst1_u16(h + i, vshrn_n_u32(bf16_round(vmulq_f32(vld1q_f32(x + i), s)), 16));
    }
}

/**
 * The values of keys j to j + group - 1 for channels of one panel, each channel's side by side; rows past `n` zero.
 * Elements of 2 bytes in groups of 1, 2 or 4, or of 4 bytes alone.
 */
void group_values(const uint8_t * head, int64_t row, int64_t j, int64_t n, int64_t first, int64_t cols, const Layout & l, int64_t element, uint8_t * dst) {
    if (l.group == 1) {
        std::memcpy(dst, head + j * row + first * element, (size_t) (cols * element));
        if (cols < l.cols) std::memset(dst + cols * element, 0, (size_t) ((l.cols - cols) * element));
        return;
    }
    uint16_t * d = reinterpret_cast<uint16_t *>(dst);
    for (int64_t g = 0; g < l.group; g++) {
        const uint16_t * v = reinterpret_cast<const uint16_t *>(head + (j + g) * row) + first;
        for (int64_t c = 0; c < l.cols; c++) d[c * l.group + g] = j + g < n && c < cols ? v[c] : 0;
    }
}

}  // namespace

void release_attention_scratch() {
    for (auto * a : {&t_head, &t_keys, &t_values, &t_query, &t_weights, &t_packed}) *a = {};
    t_scores = {};
    t_round = {};
    t_key_scales = {};
    t_query_scales = {};
    t_key_mean = {};
}

void attention(const Isa & isa, Format format, const float * q, int64_t n_q, const KvSegment * segs, int n_segs, int64_t heads,
               int64_t head_dim, float scale, float * y) {
    if (head_dim <= 0 || head_dim % 16 != 0 || head_dim > 128) throw std::logic_error("heads must be a multiple of 16 values, at most 128");
    int64_t n_kv = 0;
    for (int s = 0; s < n_segs; s++) n_kv += segs[s].len;
    // VoiceClone: at int8 the keys (and queries) are int8, the values and the softmax's weights float32.
    const bool int8 = format == Format::Int8;
    const Format value_format = int8 ? Format::F32 : format;
    const Layout l = layout(isa, value_format), lk = layout(isa, format);
    const Form f = form(isa, value_format), fk = form(isa, format);
    const int64_t element = element_bytes(value_format), width = heads * head_dim, row = head_dim * element;
    // An int8 key row is rounded to whole blocks (padded with zeros), as a product's input row is.
    const int64_t key_element = element_bytes(format), key_row = int8 ? row_bytes(Form::Int8, head_dim) : head_dim * key_element;
    const int64_t key_panels = panels(n_kv, lk), value_panels = panels(head_dim, l), keys = key_panels * lk.cols;
    const int64_t in_keys = grouped(head_dim, lk), in_values = grouped(n_kv, l);
    const auto run = value_format == Format::F32 ? isa.run_f32 : isa.run_bf16;
    const auto pack = value_format == Format::F32 ? isa.pack_f32 : isa.pack_bf16;
    const auto run_keys = int8 ? isa.run_int8 : run;
    const auto pack_keys = int8 ? isa.pack_int8 : pack;
    const int64_t at_once = std::max<int64_t>(24, std::max(l.rows, lk.rows));
    const std::vector<float> zeros((size_t) std::max(keys, value_panels * l.cols), 0.0f);
    // `rows` rows of x, `bytes` apart, times the panels w into out (int8: with the rows' and the channels' scales).
    auto multiply = [&](const uint8_t * x, int64_t bytes, int64_t rows, int64_t in, const uint8_t * w, int64_t cols, float * out, int64_t stride,
                        bool keys_part, const float * x_scales, const float * w_scales) {
        const auto run_now = keys_part ? run_keys : run;
        const auto pack_now = keys_part ? pack_keys : pack;
        const Layout & ln = keys_part ? lk : l;
        const int64_t el = keys_part ? key_element : element;
        const void * xr[kChunk];
        for (int64_t r = 0; r < rows; r++) xr[r] = x + r * bytes;
        Block b{};
        b.terms = 1;
        b.x[0] = xr;
        b.w[0] = w;
        b.x_scales[0] = x_scales;
        b.w_scales[0] = w_scales;
        b.rows = rows;
        b.cols = cols;
        b.in = in;
        b.bias = zeros.data();
        b.y = out;
        b.y_stride = stride;
        if (pack_now) {
            uint8_t * packed = t_packed.get((rows + ln.rows - 1) / ln.rows * ln.rows * grouped(in, ln) * el);
            pack_now(xr, rows, in, packed);
            b.packed[0] = packed;
        }
        run_now(b);
    };
    parallel_for(heads, [&](int64_t h) {
        uint8_t * head = t_head.get(n_kv * std::max(row, key_row));
        uint8_t * kt = t_keys.get(keys * in_keys * key_element);
        uint8_t * vt = t_values.get(value_panels * l.cols * in_values * element);
        float * key_scales = int8 ? t_key_scales.get(keys) : nullptr;
        float * mean = int8 ? t_key_mean.get(head_dim) : nullptr;
        if (mean) {  // the keys' mean of each channel (scaled as the softmax sees them), in float32 then summed in order
            for (int64_t c = 0; c < head_dim; c++) mean[c] = 0.0f;
            for (int s = 0; s < n_segs; s++) {
                for (int64_t j = 0; j < segs[s].len; j++) {
                    const float * kr = segs[s].k + j * width + h * head_dim;
                    for (int64_t c = 0; c < head_dim; c += 4) vst1q_f32(mean + c, vaddq_f32(vld1q_f32(mean + c), vmulq_f32(vld1q_f32(kr + c), set(segs[s].scale))));
                }
            }
            for (int64_t c = 0; c < head_dim; c += 4) vst1q_f32(mean + c, vmulq_f32(vld1q_f32(mean + c), set(1.0f / (float) n_kv)));
        }
        auto gather = [&](const float * KvSegment::* from, Format as, int64_t bytes, float * row_scales) {
            uint8_t * at = head;
            int64_t n = 0;
            for (int s = 0; s < n_segs; s++) {
                for (int64_t j = 0; j < segs[s].len; j++, at += bytes, n++) {
                    convert_row(as, segs[s].*from + j * width + h * head_dim, head_dim, segs[s].scale, at, row_scales ? row_scales + n : nullptr,
                                row_scales ? mean : nullptr);
                }
            }
        };
        gather(&KvSegment::k, format, key_row, key_scales);
        if (key_scales) {
            for (int64_t j = n_kv; j < keys; j++) key_scales[j] = 0.0f;
        }
        const int64_t unit = lk.group * key_element, units = head_dim / lk.group;
        for (int64_t p = 0; p < key_panels; p++) {
            const int64_t first = p * lk.cols, n = std::min(lk.cols, n_kv - first);
            uint8_t * panel = kt + p * lk.cols * in_keys * key_element;
            if (n < lk.cols) std::memset(panel, 0, (size_t) (lk.cols * in_keys * key_element));
            transpose_units(head + first * key_row, key_row / unit, n, units, lk.cols, unit, panel);
        }
        gather(&KvSegment::v, value_format, row, nullptr);
        for (int64_t p = 0; p < value_panels; p++) {
            const int64_t first = p * l.cols, cols = std::min(l.cols, head_dim - first);
            uint8_t * panel = vt + p * l.cols * in_values * element;
            for (int64_t j = 0; j < in_values; j += l.group) group_values(head, row, j, n_kv, first, cols, l, element, panel + j * l.cols * element);
        }
        const int64_t query_bytes = row_bytes(fk, head_dim), weight_bytes = row_bytes(f, n_kv);
        uint8_t * ql = t_query.get(at_once * query_bytes);
        uint8_t * wl = value_format == Format::F32 ? nullptr : t_weights.get(at_once * weight_bytes);
        float * s = t_scores.get(at_once * keys);
        float * query_scales = int8 ? t_query_scales.get(at_once) : nullptr;
        float * rounding = int8 ? t_round.get(head_dim) : nullptr;
        for (int64_t r0 = 0; r0 < n_q; r0 += at_once) {
            const int64_t nr = std::min(at_once, n_q - r0);
            for (int64_t r = 0; r < nr; r++) {
                const float * from = q + (r0 + r) * width + h * head_dim;
                round_values(fk, head_dim, [&](int64_t i, int64_t) { return vmulq_f32(vld1q_f32(from + i), set(scale)); }, nullptr, rounding,
                             ql + r * query_bytes, query_scales ? query_scales + r : nullptr);
            }
            multiply(ql, query_bytes, nr, head_dim, kt, keys, s, keys, true, query_scales, key_scales);
            float inverse[kChunk];
            for (int64_t r = 0; r < nr; r++) {
                float * sr = s + r * keys;
                float32x4_t most = set(-INFINITY);
                for (int64_t j = 0; j + 4 <= n_kv; j += 4) most = vmaxq_f32(most, vld1q_f32(sr + j));
                float m = vmaxvq_f32(most);
                for (int64_t j = n_kv / 4 * 4; j < n_kv; j++) m = std::max(m, sr[j]);
                float32x4_t sum = set(0);
                if (value_format == Format::F32) {
                    for (int64_t j = 0; j < n_kv; j += 4) {
                        // Scores past the keys become zeros, so that they add nothing.
                        const float32x4_t e = first_lanes(exp_ps(vsubq_f32(vld1q_f32(sr + j), set(m))), n_kv - j);
                        vst1q_f32(sr + j, e);
                        sum = vaddq_f32(sum, e);
                    }
                } else {
                    round_values(f, n_kv, [&](int64_t j, int64_t n) {
                        const float32x4_t e = first_lanes(exp_ps(vsubq_f32(vld1q_f32(sr + j), set(m))), n);
                        sum = vaddq_f32(sum, vreinterpretq_f32_u32(bf16_round(e)));
                        return e;
                    }, nullptr, nullptr, wl + r * weight_bytes, nullptr);
                }
                inverse[r] = 1.0f / vaddvq_f32(sum);
            }
            float * out = y + r0 * width + h * head_dim;
            multiply(wl ? wl : reinterpret_cast<const uint8_t *>(s), wl ? weight_bytes : keys * 4, nr, n_kv, vt, head_dim, out, width, false, nullptr,
                     nullptr);
            for (int64_t r = 0; r < nr; r++) {
                for (int64_t i = 0; i < head_dim; i += 4) vst1q_f32(out + r * width + i, vmulq_f32(vld1q_f32(out + r * width + i), set(inverse[r])));
            }
        }
    });
}

}  // namespace irodori::neon
