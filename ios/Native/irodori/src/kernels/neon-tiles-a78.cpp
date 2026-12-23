// VoiceClone (2026-12-22): neon-tiles.cpp compiled again under other names with the build's -mtune=cortex-a78: the same
// operations in the same order (no contraction, no reassociation), only scheduled for that core, so the values are the
// same bit for bit. kDotprod runs it where set_tile_tuning says (dotprod.cpp). Added by VoiceClone; see ../../README.md.
#define run_neon_f32 run_neon_f32_a78
#define run_neon_f16 run_neon_f16_a78
#define run_neon_bf16 run_neon_bf16_a78
#define run_neon_int8 run_neon_int8_a78
#define dot_neon_int8 dot_neon_int8_a78
#define run_neon_q8 run_neon_q8_a78
#include "neon-tiles.cpp"
