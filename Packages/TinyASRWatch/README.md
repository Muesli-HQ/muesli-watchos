# TinyASRWatch

watchOS Swift wrapper and prebuilt static XCFramework for [dkaraush/tinyasr](https://github.com/dkaraush/tinyasr)
(Apache License 2.0; Silero VAD is MIT). Exports the `TinyASR` Swift module so
`MuesliWatch` compiles identically standalone and when embedded inside `muesli-ios`.

- **Source commit:** `ded454fb` (library API v10)
- **Slices:**
  - `watchos-arm64_arm64_32` (`arm64` minos 26.0 for Series 9+/Ultra 2+/watchOS 26+, `arm64_32` minos 10.0 for Series 4–8/watchOS 10–11)
  - `watchos-arm64_x86_64-simulator` (watchOS Simulator)
- **Runtime:** Pure CPU SIMD (`sdot`/NEON) with Apple GCD (`dispatch_apply_f`) threading and
  `tinyasr_load_file` tensor-by-tensor streaming (~52–59 MiB peak `phys_footprint` on watchOS
  for `en-ru-uk.tzf` + `silero_vad.onnx`, 320 ms streaming chunks, zero GPU/Core ML overhead).

## Rebuilding

```bash
rustup toolchain install 1.97.1
rustup component add rust-src --toolchain 1.97.1
./scripts/build-tinyasr-watch-xcframework.sh
```
