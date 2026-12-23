# irodori-cpu (vendored)

iOS copy (2026-12-24): the Android app's `android/app/src/main/jni/irodori` at voiceclone commit `b309182`, without the
x86 kernels (`src/kernels/avx*`, `amx.cpp`) and the desktop build files, plus one change: `tile_tuning_here` in
`src/kernels/dispatch.cpp` returns 0 on Apple platforms (no `sched_getcpu`; the iOS app never asks for mode 3). The
iOS bridge is `../irodori_bridge.cpp`. What follows is the Android copy's README.

Source of [irodori-cpu](https://github.com/nyosegawa/irodori-cpu) at commit
`37305cefca39b5d26839efb726d901c642d85d7a`, Apache License 2.0 (`LICENSE`, Copyright 2026 Sakasegawa).
It runs Irodori-TTS v5 (here the PDD 2-step model, downloaded in the app) for the developer view's
「v5エンジン（試験）」 (`docs/IRODORI_V5_ENGINE.md`).

Changes from upstream:

- Removed: the audio file encoders in `src/audio` (aac, mp3, opus, flac); the app writes WAV itself.
  `src/audio/fft`, `pcm` and `bitwriter` stay.
- `src/synthesizer.h`, `src/synthesizer.cpp` (marked `VoiceClone:`): `Request::latent_only` stops after the tail
  cut and returns the sampled latent (`Result::latent`, `Result::cut_samples`) instead of decoding it, and
  `Synthesizer::decode_latent` is the codec part of `synthesize()` for such a latent (no continuation).
  `latent_only` followed by `decode_latent` gives the same samples as `synthesize()` (checked bit for bit by
  `android/jvmcheck` `IrodoriCpuTest` against `irodori_reference`, which calls `synthesize()`).

- `src/dit.h`, `src/dit.cpp`, `src/synthesizer.h`, `src/synthesizer.cpp` (build 120, 2026-12-20, marked `VoiceClone:`):
  `Dit::reuse_speaker` / `Synthesizer::reuse_speaker` keep the speaker condition's keys and values of every block
  for the voice in use instead of making them for every sentence (for a 68.6 s reference, 430 tokens: about 10 G
  multiply-adds a sentence). The voice's second sentence makes them again and compares them bit for bit; only when
  identical are they used from the third sentence on, otherwise never. Off by default and with low memory (the DiT
  is dropped after every request); the bridge turns it on. `android/jvmcheck` `V5SpeedupTest` checks that the latents
  equal those made without reuse, in any order of sentences and voices.

- `src/kernels/neon-tiles.cpp` (build 121, 2026-12-20, marked `VoiceClone:`): `run_neon_q8` (Q8_0 weights, used by
  the neon, dotprod and i8mm sets for the text encoder, duration predictor and speaker encoder) dequantized a panel's
  weights again for every tile of six rows; for blocks of more than six rows it now dequantizes 256 inputs at a time
  once and runs every tile of rows through the F32 tile's steps (`strip_q8`). Each sum still starts from the bias and
  adds input after input, term after term, in the same fused multiply-adds, so every output is the same float, bit
  for bit: checked on 432 random blocks against upstream's file (`bench/v5/q8test.cpp`, `bench/v5/orig`) and on whole
  latents of both builds (`bench/v5/speed.cpp`), on ARM64 CI with dotprod and i8mm. ARM64 CI (Neoverse-N2, 2 threads):
  0.82x at 11 rows, 0.63x at 25 to 48 rows; text and prepare of a sentence 19 to 28 % faster.

- `src/text-encoder.h`, `src/text-encoder.cpp`, `src/synthesizer.h`, `src/synthesizer.cpp` (build 124, 2026-12-21,
  marked `VoiceClone:`): `TextEncoder::encode_batch` makes the text conditions of several texts in one pass. The
  linear layers run over the rows of all texts together; RoPE and attention still run per text (tables built for the
  longest). Each output is summed by one job over all its inputs in the same order whatever the rows around it, so
  every condition equals `encode()` of that text alone, bit for bit: `bench/v5/textbatch.cpp` checks every batch size
  and start offset (376 sentences) on x86 and on ARM64 CI with neon, dotprod and i8mm, default and
  `-ffp-contract=off` builds, 0 different; ARM64 CI: batches of 4 take 0.79x of one at a time. `Request::text_state`
  hands a condition made this way to `synthesize()` (used only when its token ids equal the request's).
- `src/kernels.h`, `src/kernels/dispatch.cpp`, `src/kernels/neon-products.cpp`, `src/kernels/avx2-products.cpp`,
  `src/kernels/avx512-products.cpp` (build 124, 2026-12-21, marked `VoiceClone:`): `set_job_factor` / `job_factor`
  set how many jobs per thread the matrix products are cut into (upstream's fixed 8 unless set). Only which thread
  computes which outputs changes (no sum is split), so the values are the same; `V5SpeedupTest` checks 2, 4, 16 and
  32 against 8 bit for bit. The app keeps another number only where the device measured it faster with identical
  latents.

- `src/dit.h`, `src/dit.cpp`, `src/sampler.h`, `src/sampler.cpp`, `src/synthesizer.h`, `src/synthesizer.cpp` (build 124,
  2026-12-21, marked `VoiceClone:`): `Dit::velocity_batch`, `Sampler::sample_batch` and `Synthesizer::latents_batch` make
  several sentences' latents with their DiT steps in one pass: each sentence's text, length, noise and conditions as
  `synthesize()` makes them, then every matrix product of each step over all sentences' rows at once (each weight read
  once for all), RoPE and the attention per sentence, then each one's tail cut. Only requests with `latent_only` and
  no continuation, guidance, caption, style or given noise, on a model without guidance and not in the low-memory
  mode; otherwise `std::logic_error`. Each latent equals the one `synthesize()` makes alone, bit for bit
  (`V5SpeedupTest`, `bench/v5/ditbatch.cpp`: desktop, 24 latents in pairs, 0 different, 0.89x of one at a time). The
  app uses pairs only where the device measured them faster with identical latents.
- `src/kernels.h`, `src/kernels/neon-products.h`, `src/kernels/neon-attention.cpp`, `src/dit.cpp`, `src/synthesizer.h`
  (2026-12-22, marked `VoiceClone:`): `Kernels::attention_int8` (ARM sets only) computes the attention's scores from
  int8 queries and keys: the scaled queries and the keys less their per-channel mean (a common shift of every score
  of one query, which leaves the softmax as it is) are rounded to int8 rows with one scale each, as a product's input
  rows and a weight's channels are, and summed in integers by the set's int8 tiles; the softmax and its weights times
  the values stay float32. `Precision::Int8` for the attention selects it in `Dit` (`attention_of`);
  `Synthesizer::attention_precision` switches it (`dit_k_` is no longer const). The float32 and bfloat16 paths are
  unchanged bit for bit (`bench/v5/attn8.cpp`: same checksums as before the change). It changes the output (about
  35 dB from float32 on random values), so it is only measured for quality (`irodori-v5-variants-quality.yml`). That
  comparison (run 50885097656) found the speaker similarity worse (ECAPA -0.0028, 95 % interval -0.0050..-0.0006), so
  the app never selects it.
- `src/kernels.h`, `src/kernels/dispatch.cpp`, `src/kernels/dotprod.cpp` (build 131, 2026-12-22, marked `VoiceClone:`) and the
  added files `src/kernels/neon-tiles-a55.cpp`, `neon-tiles-a78.cpp`, `dotprod-tiles-a55.cpp`, `dotprod-tiles-a78.cpp`:
  `neon-tiles.cpp` and `dotprod-tiles.cpp` built again under other names with `-mtune=cortex-a55` / `-mtune=cortex-a78`
  (only the scheduling differs: the same operations in the same order, int32 sums exact, no contraction), and the dotprod
  set's float32, int8 and Q8_0 tiles run the build `set_tile_tuning` names: irodori-cpu's (default), the A55 one, the A78
  one, or per core (`sched_getcpu`; the A55 build on the given little cores). Every build gives the same latents bit for
  bit (`bench/v5/tiles.cpp` under qemu, `V5SpeedupTest.tileBuildsDoNotChangeTheLatent` on ARM64 CI); the app keeps a
  build only where the device measured it faster with identical latents.

Files added by VoiceClone:

- `voiceclone_irodori.cpp`: the JNI bridge used by `IrodoriCpu.kt` (`libvoiceclone_irodori`). Since build 120 it also
  turns the reuse above on or off and reports its state, and changes the threads and the CPUs of irodori-cpu's pool
  between calls (the app's per-device CPU choice for v5, used only after the latents were identical on the device).
  Since build 121 it can also hold lanes (`nativeLanes`, `nativeLaneLatent`): copies of the synthesizer that share its
  packed weights with buffers of their own, each run on its own `ThreadGroup` with its own stop flag, so that two
  sentences' latents are made at once (used only where the app measured it faster with identical latents).
  Since build 124 it makes two sentences' latents in one pass (`nativePairLatent`, `sample_pair`; sentences the batch
  does not take are made one at a time), batches the text conditions of the next sentences the app names (`encode_ahead`; the engine's
  first batch is compared bit for bit with each text alone, and batching stays off if any differs), sets the jobs per
  thread (`nativeJobs`) and, for the v5 total test only, can time each kernel (`profiling`, `nativeKernelProfile`;
  an engine opened with `profile` only).
- `reference.cpp`: `irodori_reference`, a desktop/CI tool that runs upstream's whole `synthesize()` for the tests.
- `CMakeLists.txt`: desktop/CI build of the bridge and the reference tool (upstream's per-ISA kernel build; since build
  131 also the Cortex-A55/A78 builds of the tiles).
  The APK is built by `../Android.mk` (ARM kernels only: neon, dotprod, i8mm; selected at run time).
