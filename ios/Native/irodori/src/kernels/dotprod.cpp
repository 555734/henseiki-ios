// The dotprod set: the neon set with sdot's int8 tiles, float32 and BF16 as there.
// Modified by VoiceClone (2026-12-22) from irodori-cpu 37305ce: its float32, int8 and Q8_0 tiles run the build that
// set_tile_tuning names (the upstream build, or the same code built again for Cortex-A55 or Cortex-A78; marked
// "VoiceClone:"). Every build gives the same values; see ../../README.md.

#include "neon-products.h"

namespace irodori {

namespace neon {

void run_neon_f32(const Block & b);
void run_neon_f16(const Block & b);
void run_neon_bf16(const Block & b);
void run_dotprod_int8(const Block & b);
void dot_dotprod_int8(const int8_t * const * x, int n, const int8_t * w, int64_t in, int32_t * sums);

// VoiceClone: the same tiles built for Cortex-A55 and Cortex-A78 (neon-tiles-*.cpp, dotprod-tiles-*.cpp)
void run_neon_f32_a55(const Block & b);
void run_neon_f32_a78(const Block & b);
void run_neon_q8_a55(const Block & b);
void run_neon_q8_a78(const Block & b);
void run_dotprod_int8_a55(const Block & b);
void run_dotprod_int8_a78(const Block & b);

namespace {
/** VoiceClone: the build of a tile that set_tile_tuning names for the calling thread's core. */
template <void (*Generic)(const Block &), void (*A55)(const Block &), void (*A78)(const Block &)> void tuned(const Block & b) {
    switch (tile_tuning_here()) {
        case 1: A55(b); return;
        case 2: A78(b); return;
        default: Generic(b); return;
    }
}
}  // namespace

extern const Isa kDotprod;
const Isa kDotprod = {"dotprod", {6, 16, 1}, {6, 16, 1}, {6, 16, 4}, Form::BF16Wide,
                      tuned<run_neon_f32, run_neon_f32_a55, run_neon_f32_a78>, run_neon_f16, run_neon_bf16,  // VoiceClone: tuned
                      tuned<run_dotprod_int8, run_dotprod_int8_a55, run_dotprod_int8_a78>,
                      tuned<run_neon_q8, run_neon_q8_a55, run_neon_q8_a78>, nullptr, nullptr, nullptr, dot_dotprod_int8};

}  // namespace neon

const Kernels & dotprod_kernels() { return neon::kernels_of<neon::kDotprod>(); }

}  // namespace irodori
