# 8-bit graphs for the speed-first mode

The Android app makes these files on the phone (`OnnxFp32.int8Compute` / `int8LightDecoder`) and uses them only when
they are byte-identical to the pins in `Int8Variants.kt`. The iOS app ships the same bytes instead (pins in
`Sources/VoiceCloneCore/SpeedSettings.swift`, checked again on the device before use).

- `int8c-<model>.onnx` (text_encoder, duration, context_kv, dit_step): read their weights from `<model>.onnx` of the
  installed MF mixed8 pack; the app copies them into the pack folder as `.int8c-<model>.onnx`.
- `int8c-light_decoder.onnx`: reads its other weights from `light_decoder.onnx`, which is next to it in the app bundle.
  Used only when the on-device check passes (`Light8Check`: at least 25 dB SNR against the FP32 light decoder and
  faster than 0.9x of it).
