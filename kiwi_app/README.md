# Kiwi Companion — Android prototype

An isolated Flutter prototype based on the Kiwi Android designs. The intended architecture is for this app to **replace the IBN-5100 backend**: host Kiwi's authenticated WSS connection, run ASR and TTS locally, and make the approved OpenRouter calls. No automatic server fallback.

## What's implemented

- Pet-focused home and decorative model-activity fragment shader with static fallback, reduced-motion support and background pause.
- Android can discover StackChan devices using the original app's Bluetooth bridge and advertised service IDs. In debug mode, a running test backend can offer to stage its settings on a compatible experimental pet build and separately activate them after user confirmation. A harmless feature probe precedes any token transfer; acknowledgement of activation does **not** mean Kiwi connected. The current device firmware does not support this yet; the experimental firmware is unflashed and untested on hardware.
- `lib/pet_backend/` contains real, tested backend pieces:
  - **Local VAD** (Silero, integrity-checked) segmenting bounded 16 kHz PCM in its own isolate.
  - **Local ASR** (Zipformer transducer) on complete bounded turns, in a persistent worker isolate.
  - **OpenRouter client** pinned to the fixed HTTPS endpoint and an operator-approved `@preset/...`, always sending `data_collection: deny` and `zdr: true`, accepting one strictly validated tool decision, with no `search_web` tool.
  - **Local TTS** defaults to on-phone LiteRT **Pocket TTS** (`alba` voice, fused LM on GPU, prefilled in CPU4 batches of 32 tokens, prefill/decoder transformers on CPU4 and SEANet decode on GPU) streaming 24 kHz PCM chunks through `KiwiPocketTtsBridge.kt`; its pinned manifest is `pocketTtsModelHashes` (`pt_flowlm_prefill_fp16.tflite` adds batched prompt prefill). Its models live in the `pocket-tts` sibling directory next to the TTS directory and are verified before load. `KIWI_POCKET_TTS=false` is the explicit rollback to Kokoro multi-lang (`bm_lewis`) in a persistent worker isolate. Both paths produce bounded 24 kHz PCM with the adjustable 55 Hz robot effect, opt-in gain/limiter, and may be overridden by `KIWI_SPEECH_STREAM=false` to complete-PCM delivery.
  - **Turn processor** running ASR → validated decision → TTS, cancellable at each stage, discarding stale results.
  - **TLS-only pet WSS host**, **`speech_v1` handoff state machine**, **Keystore-backed credential vault**, and **pinned model manifests**.
- The Model screen now has a **debug-only, manual test configuration** for the foreground phone host. It requires app-readable model and TLS files, a test identity, a test OpenRouter key and an operator-approved preset. Startup verifies the phone certificate and private key against the configured CA and endpoint hostname via loopback TLS; this does not provision Kiwi or verify its DNS/ESP TLS behavior. The pet home reports only actual host connection state; the matrix remains decorative. The host starts automatically from a previously saved configuration when the app opens or returns to the foreground, and stops when the app is backgrounded. Initial configuration and a saved provider key are still required.
- The experimental WSS path keeps capture open for non-speech or empty turns, discarding incoming audio while processing. For a spoken reply it stops capture and waits for `stream.stop` and matching `speech.ready` before paced PCM. Conversation state and up to four prior user/reply pairs are held in memory for the current connection only, and updated only after confirmed playback. Expressions and capability-gated sleep requests are sent as intents; sleep is delivered only after capture stops. Simulated TLS/WSS tests exercise handoff, failures and cancellation. This is not yet full desktop-server parity.
- **Experimental hardware use only:** wake, chat and spoken replies have been observed on a physical pet using a temporary identity; discovery reconnection has also been observed after a phone app restart. Secure enrollment, certificate/hostname provisioning, model distribution, foreground service, complete conversation handling, native-worker lifecycle hardening and independent security review remain unfinished. Negative ESP TLS tests and broader hardware testing are still needed. Preserve a working configuration and rollback before testing.
- The previous private server-client experiment (`kiwi_api.dart`, `runtime_panel.dart`) is retained for reference but is not imported or mounted by the app.

Kiwi must retain authority over wake, recording indication, microphone/speaker ownership and sleep. Do not weaken TLS certificate/hostname verification or authentication. Existing IBN-5100 data and credentials must be preserved until a separately reviewed migration and cutover. See [phone TLS and enrollment design](docs/phone-tls-and-enrollment.md) for trust boundaries and remaining gates. The opt-in phone NSD and separate Kiwi resolver prototypes are described in [LAN discovery](docs/lan-discovery.md); stable identity provisioning remains unfinished.

## Measured on SM-S921B (Android 17, debug build)

Public fixture audio (`0.wav`, 6.6 s excerpt — not a user recording):

| Stage | Cold | Warm |
|---|---|---|
| ASR (Zipformer int8, 2 threads) | ~1.08 s | ~0.23 s |
| TTS (Kokoro int8, `bm_lewis`, 2 threads) | ~4.9–6.0 s | ~1.6–2.2 s |

Cold TTS is dominated by loading a 109–311 MB model; keeping the engine isolate alive makes warm replies faster. The phone now runs discarded synthetic Whisper and TTS warm-ups before opening its WSS listener. These historical measurements exclude network, VAD accumulation, LLM latency and the device's 200 ms speech prefill. The Zipformer path rehashes its manifest before inference; the TTS and opt-in Whisper workers verify model files at worker load and reuse the loaded model without per-turn rehashing. A later physical test measured roughly 0.4–0.5 s recognition, 0.8–2.8 s provider latency and 2.5–4.7 s synthesis for different replies. Priming cannot eliminate provider or synthesis time. A separate synthesis-time streaming path and its callback measurements are documented in [streamed voice](docs/streamed-voice.md); it is used by default only when both sides negotiate the capability, with complete-PCM fallback otherwise.

FP32 Kokoro measured ~6.7 s cold / ~3.8 s warm before persistent workers; INT8 is smaller, faster, and the current candidate for the explicit Kokoro rollback.

Pocket TTS measurement through Kiwi's bridge on this phone (corrected CPU `dectx`, streaming `dec_tx` graph, batched prompt prefill, natural Pocket defaults: gain 150%, soft limiter on, robot 0%): prepare/load 5.7 s including model-manifest hashing; short phrase first audio **1.13 s**, 1.36 s audio in 2.14 s total; 5.28 s phrase first audio **1.20 s**, all chunks in 6.00 s with sender lead staying ahead of playback; cancellation cleared in 43 ms. With the SEQ=32 CPU4 prefill graph (chunked above 32 tokens), on-phone `prefill_ms` is **59–63 ms**; a short phrase reached first audio **657 ms**, a long phrase **388 ms**, and 4.8 s of audio finished in 2.45 s total. The provider action/speech transports are prewarmed while wake capture runs. Startup verification uses native SHA-256 (Pocket 329 MB in 274 ms, Whisper 153 MB in 301 ms). LiteRT GPU program caching covers the GPU graphs; warm Pocket startup is ~2.1 s (models still fully verified). Full details in the investigation doc. GPU `dectx` is corrupted on this phone too (corr 0.51 / ~1 dB SNR vs CPU even at FP32), so it is CPU by default and `force_gpu.txt` is diagnostic only. Pocket uses its natural speed and pitch; Pocket-specific `KIWI_POCKET_TTS_GAIN_PERCENT`, `KIWI_POCKET_TTS_SOFT_LIMIT`, and `KIWI_POCKET_TTS_ROBOT_PERCENT` override its gain/limiter/modulation (Kokoro defines are ignored on this path). `KIWI_SPEECH_STREAM=false` keeps complete-PCM fallback. See [streamed voice](docs/streamed-voice.md) and [voice latency investigation](docs/voice-latency-investigation.md).

## Build and test

```bash
flutter pub get
flutter analyze
flutter test test
flutter build apk --debug
```

The debug build uses generated development signing and an example application ID; it is not a production release. Never put tokens, OpenRouter keys, personal data or credentials into source, command arguments or build artifacts. `KIWI_DYNAMIC_DISCOVERY=true` and `KIWI_WHISPER_PRIMARY=true` opt into LAN discovery and Whisper respectively. `KIWI_POCKET_TTS=false` rolls back to Kokoro; `KIWI_POCKET_VOICE` selects the Pocket voice (currently `alba`); `KIWI_POCKET_TTS_GAIN_PERCENT`, `KIWI_POCKET_TTS_SOFT_LIMIT`, and `KIWI_POCKET_TTS_ROBOT_PERCENT` tune Pocket loudness/modulation independently. `KIWI_TTS_ROBOT_PERCENT` selects modulation strength (default 25); `KIWI_TTS_GAIN_PERCENT` selects bounded experimental gain (default 100). `KIWI_TTS_THREADS` selects 1–4 Kokoro threads (default 2); benchmark heat and battery before changing it. `KIWI_SPEECH_MODEL` overrides the operator-selected speech preset/model (prototype default `mistralai/mistral-small-2603`, benchmarked separately from the action preset); keep explicit no-data/ZDR routing and re-benchmark after changes. Streaming is enabled for negotiated peers by default; `KIWI_SPEECH_STREAM=false` forces the complete-PCM fallback. Streaming has simulated TLS/WSS coverage but has not been hardware-tested end to end. Coordinate any phone gain with device speaker settings; a digital peak cap cannot guarantee acoustic safety. Recognized transcripts are intentionally logged locally for diagnostics and can contain private speech.

### Optional native fixture checks (host)

Skipped automatically when the variables are unset:

```bash
KIWI_TEST_ASR_MODEL=<zipformer-dir> KIWI_TEST_ASR_PCM=<16 kHz mono pcm> \
KIWI_TEST_TTS_MODEL=<kokoro-dir> KIWI_TEST_VAD_MODEL=<silero_vad.onnx> \
LD_LIBRARY_PATH=$HOME/.pub-cache/hosted/pub.dev/sherpa_onnx_linux-2.0.3/linux/x64 \
flutter test test/local_asr_test.dart test/local_tts_test.dart test/local_vad_test.dart
```

### Optional on-phone checks

```bash
./tools/test_android_host.sh <adb-serial>            # TLS/WSS protocol
./tools/test_android_audio.sh <adb-serial> <asr-dir> <silero.onnx> <tts-dir> <16k.pcm>
```

Both scripts use localhost and public fixtures, not production credentials. For the full pipeline, use a fixture transcribed exactly as “let's chat” (or “let us chat”); the phone only enables spoken conversation after that trigger. Run with the screen unlocked. To test the assembled Android VAD → ASR → synthetic OpenRouter decision → TTS → simulated-pet WSS path, set `KIWI_ANDROID_FULL_PIPELINE=1` when running `test_android_audio.sh`; it builds and restores the normal debug app and removes the temporary fixture files. The test preserves the installed app with `--no-uninstall`.

On the SM-S921B the full pipeline test passed with the INT8 model and DDS enabled. An earlier `--no-dds` run printed passing assertions but failed overall because the Flutter VM-service golden-comparator stream was unavailable. DDS is now enabled by default; the test uses a synthetic provider response, so it is not a real OpenRouter or Kiwi test.

`KIWI_TTS_MODEL_FILE=model.int8.onnx` selects the INT8 Kokoro build. `lib/pet_backend/verified_models.dart` pins SHA-256 digests so unexpected model files fail closed; the hashes are an integrity check, not proof of provenance, and distribution/update design is still open.

A separate, opt-in `integration_test/tts_thread_benchmark_test.dart` compares 4 and 2 threads in alternating order using fixed text, without network, audio playback or user recordings. Set `--dart-define=KIWI_TTS_BENCHMARK_ROOT=<app-readable-kokoro-int8-dir>` when running it on Android. Flutter instrumentation replaces the installed debug APK: back up the exact APK first and reinstall it afterward; `--no-uninstall` preserves app data but does not restore the APK. Instrumentation must use the **same debug signing key** as the installed build: if the signature differs, Android uninstalls the app first and deletes app files plus Keystore-protected settings. `integration_test/pocket_tts_device_test.dart` exercises the Pocket bridge with `--dart-define=KIWI_POCKET_DEVICE_ROOT=<app-readable-pocket-tts-dir>` and fixed text only. Account for thermal and battery effects when comparing results.
