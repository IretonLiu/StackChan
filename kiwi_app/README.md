# Kiwi Companion — Android prototype

An isolated Flutter prototype based on the Kiwi Android designs. The intended architecture is for this app to **replace the IBN-5100 backend**: host Kiwi's authenticated WSS connection, run ASR and TTS locally, and make the approved OpenRouter calls. No automatic server fallback.

## What's implemented

- Pet-focused home and decorative model-activity fragment shader with static fallback, reduced-motion support and background pause.
- Android can discover StackChan devices using the original app's Bluetooth bridge and advertised service IDs. In debug mode, a running test backend can offer to stage its settings on a compatible experimental pet build and separately activate them after user confirmation. A harmless feature probe precedes any token transfer; acknowledgement of activation does **not** mean Kiwi connected. The current device firmware does not support this yet; the experimental firmware is unflashed and untested on hardware.
- `lib/pet_backend/` contains real, tested backend pieces:
  - **Local VAD** (Silero, integrity-checked) segmenting bounded 16 kHz PCM in its own isolate.
  - **Local ASR** (Zipformer transducer) on complete bounded turns, in a persistent worker isolate.
  - **OpenRouter client** pinned to the fixed HTTPS endpoint and an operator-approved `@preset/...`, always sending `data_collection: deny` and `zdr: true`, accepting one strictly validated tool decision, with no `search_web` tool.
  - **Local TTS** (Kokoro multi-lang, `bm_lewis`) in a persistent worker isolate, producing bounded 24 kHz PCM with the existing 55 Hz robot effect and no automatic boost.
  - **Turn processor** running ASR → validated decision → TTS, cancellable at each stage, discarding stale results.
  - **TLS-only pet WSS host**, **`speech_v1` handoff state machine**, **Keystore-backed credential vault**, and **pinned model manifests**.
- The Model screen now has a **debug-only, manual test configuration** for the foreground phone host. It requires app-readable model and TLS files, a test identity, a test OpenRouter key and an operator-approved preset. Startup verifies the phone certificate and private key against the configured CA and endpoint hostname via loopback TLS; this does not provision Kiwi or verify its DNS/ESP TLS behavior. The pet home reports only actual host connection state; the matrix remains decorative. The host starts automatically from a previously saved configuration when the app opens or returns to the foreground, and stops when the app is backgrounded. Initial configuration and a saved provider key are still required.
- The experimental WSS path keeps capture open for non-speech or empty turns, discarding incoming audio while processing. For a spoken reply it stops capture and waits for `stream.stop` and matching `speech.ready` before paced PCM. Conversation state and up to four prior user/reply pairs are held in memory for the current connection only, and updated only after confirmed playback. Expressions are sent as intents; sleep requests remain disabled. Simulated TLS/WSS tests exercise handoff, failures and cancellation. This is not yet full desktop-server parity.
- **Experimental hardware use only:** secure enrollment, certificate and hostname provisioning, distribution of models, foreground service, complete conversation/action handling, native-worker lifecycle hardening and independent security review remain unfinished. The updated multi-turn flow has not yet been validated on physical hardware. Preserve a working configuration and rollback before testing.
- The previous private server-client experiment (`kiwi_api.dart`, `runtime_panel.dart`) is retained for reference but is not imported or mounted by the app.

Kiwi must retain authority over wake, recording indication, microphone/speaker ownership and sleep. Do not weaken TLS certificate/hostname verification or authentication. Existing IBN-5100 data and credentials must be preserved until a separately reviewed migration and cutover. See [phone TLS and enrollment design](docs/phone-tls-and-enrollment.md) for trust boundaries and remaining gates.

## Measured on SM-S921B (Android 17, debug build)

Public fixture audio (`0.wav`, 6.6 s excerpt — not a user recording):

| Stage | Cold | Warm |
|---|---|---|
| ASR (Zipformer int8, 2 threads) | ~1.08 s | ~0.23 s |
| TTS (Kokoro int8, `bm_lewis`, 2 threads) | ~4.9–6.0 s | ~1.6–2.2 s |

Cold TTS is dominated by loading a 109–311 MB model; keeping the engine isolate alive makes warm replies faster. These historical measurements exclude network, VAD accumulation, LLM latency and the device's 200 ms speech prefill. They also predate removal of the metadata-only model hash cache: manifests are now rehashed before inference, so current end-to-end timings need to be remeasured. Phone TTS remains the chosen architecture, even though the measured warm Kokoro time was slower than the ~0.7 s IBN-5100 benchmark.

FP32 Kokoro measured ~6.7 s cold / ~3.8 s warm before persistent workers; INT8 is smaller, faster, and the current candidate.

## Build and test

```bash
flutter pub get
flutter analyze
flutter test test
flutter build apk --debug
```

The debug build uses generated development signing and an example application ID; it is not a production release. Never put tokens, OpenRouter keys, personal data or credentials into source, command arguments or build artifacts.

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
