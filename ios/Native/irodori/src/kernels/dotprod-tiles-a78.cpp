// VoiceClone (2026-12-22): dotprod-tiles.cpp compiled again under other names with the build's -mtune=cortex-a78: its sums
// are exact in int32 and its float epilogue is the same operations in the same order (no contraction), only scheduled for
// that core, so the values are the same bit for bit. kDotprod runs it where set_tile_tuning says (dotprod.cpp). Added by
// VoiceClone; see ../../README.md.
#define run_dotprod_int8 run_dotprod_int8_a78
#define dot_dotprod_int8 dot_dotprod_int8_a78
#include "dotprod-tiles.cpp"
