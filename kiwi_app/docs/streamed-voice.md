# Experimental synthesis-time streaming

For the reference architecture comparison and recent measurements, see
[Voice latency investigation](voice-latency-investigation.md).

Status: **experimental; Pocket TTS is the default on-phone engine, not
hardware-cutover verified**. Android uses streaming by default only if Kiwi
advertises both `speech_v1` and `speech_stream_v1`; otherwise it retains
complete-PCM `speech_v1`. `KIWI_SPEECH_STREAM=false` is an explicit
compatibility rollback. Kiwi firmware keeps `CONFIG_PET_POC_SPEECH_STREAM` off
by default pending hardware validation; the supervised test image explicitly
enabled it. Physical tests have exercised the combined path, but DMA drain,
tails, underruns and cancellation still need validation.

## Default Pocket TTS path (Kiwi integration)

`KIWI_POCKET_TTS=true` (default) selects the on-phone LiteRT Pocket TTS engine
through `KiwiPocketTtsBridge.kt` in the `kiwi/pocket_tts` method channel. Its
graphs and host assets live in the sibling `pocket-tts` directory next to the
saved Kokoro TTS directory, e.g. `files/kiwi/pocket-tts`. The pinned model
manifest is `pocketTtsModelHashes` in `lib/pet_backend/verified_models.dart`;
startup verifies every file before loading. The engine currently uses the
`alba` voice only (Kyutai Pocket TTS, CC-BY-4.0; voice CC-BY-4.0).

The speech provider streams validated text deltas; `PhoneTurnEngine` waits for
the complete bounded response and then calls
`LocalTts.synthesizePcmTextStream`. Pocket TTS starts audio generation from
its own autoregressive decoder after 8 latent frames (0.64 s), and emits
streamed PCM while still generating the rest of the reply. There is no regex
or word-count clause splitting, no minimum-clause-word heuristic, and the
active Pocket path passes a zero startup buffer to the WSS sender. The 60 s
sample cap, 128-event cap, 60 s deadline, bounded frame queue, and 1.5 s
consecutive-silence guard still apply (the earlier 12 s / 32-event cap killed
long replies mid-stream; it was raised for long-form speech while keeping
bounded transport). Cancellation is forwarded to the native
worker and observed at frame/chunk boundaries.

Pocket bypasses the Kokoro-only speed and pitch resampling settings; its
natural voice rate and pitch are preserved. Pocket has its own defaults
(`KIWI_POCKET_TTS_GAIN_PERCENT=150`, `KIWI_POCKET_TTS_SOFT_LIMIT=true`,
`KIWI_POCKET_TTS_ROBOT_PERCENT=0`) instead of the Kokoro gain/limiter/robot
settings. Its CPU decoder output has peak ~0.66/rms ~0.12, so the old 320%
Kokoro gain over-compressed it.

**The Mimi decoder transformer (`pt_mimi_dec_tx`) and prompt-prefill
transformer run on CPU4; SEANet `deconly` runs on GPU.** The Xclipse GPU
delegate corrupts decoder attention and prefill output (correlation 0.51 /
~1.07 dB SNR for `dectx`, 0.617 / 1.17 dB SNR for prefill versus CPU; GPU FP32
showed the same corruption), while `deconly` GPU matches CPU closely
(correlation 0.999983, 44.7 dB SNR). CPU prefill is bit-identical across runs.
`lm` remains on GPU: CPU4 `lm` produced different waveforms (correlation 0.583
versus GPU, though offline ASR still transcribed both) and sounded
harsh/noisy on physical playback, so `force_cpu.txt`/`force_gpu.txt` entries
for `lm`, `prefill` or `dectx` remain diagnostic only. The default placement is
`lm:GPU lm_prefill:CPU4 dectx:CPU4 dec:GPU`. `pt_mimi_dec_tx_fp16.tflite`
is a 41-frame-input/8-new-frame streaming graph (32-frame left context with a
runtime early-chunk mask, 14.7 MB) verified against the full 64-frame reference
(max diff ~1e-5 eager, correlation 1.0 including short tail chunks).

Prompt prefill uses `pt_flowlm_prefill_fp16.tflite` (127 MB, SEQ=32, pinned
digest `a88a0464...`), processed in CPU4 batches of up to 32 tokens (chunked
repeatedly for longer prompts), then installs the resulting K/V cache before
audio generation; the fused one-step graph remains for per-frame audio
generation. Host validation matched per-token replay (cond max diff 1.1e-4,
TFLite KV max diff 1.1e-5, correlation 1.0). On the phone `prefill_ms` is
typically **59–63 ms** for short prompts; a short phrase measured first audio
**657 ms** and a 4.8 s phrase **388 ms**, finishing 4.8 s of audio in 2.45 s
total (~2x realtime), with cancellation clearing in 42 ms. Longer prompts use
multiple batches (covered by an integration case over 32 tokens).

Startup verification uses a native Android SHA-256 bridge
(`KiwiModelVerifyBridge.kt`) off the UI thread: Pocket's 329 MB manifest
verification measured **274 ms** and Whisper's 153 MB verification **301 ms**
(down from ~3.0 s and 2.19 s in Dart); when Whisper is primary, the unused
Zipformer manifest is not verified. LiteRT GPU program serialization caches the
GPU graphs (`lm`, `dec`) in `files/kiwi/pocket-tts/.gpu_cache`; CPU graphs are
loaded directly (prefill ~0.43 s, dectx ~0.11 s). Warm Pocket startup was ~2.1 s
total; cold cache-writing load is slower (~6 s). All models are still SHA-256
verified before load. Parallel GPU graph loading was slower on this driver and
was reverted.

On-device integration tests through the Kiwi bridge exercise short, long,
chunked (>32-token) and cancelled phrases; output bounds and busy-state clearing
pass. Physical pet listening, DMA drain/underrun, tail handling and cancellation
remain to be validated on Kiwi hardware.

The first provider request can overlap its TLS/HTTP setup with wake capture:
when listening starts, `PhoneTurnEngine` best-effort prewarms the action and
streaming speech clients with a small authenticated `GET /api/v1/key` (no
transcript or speech text; bounded 5 s timeouts, 60 s idle pool lifetime) so
the first turn does not always pay a fresh handshake. Prewarm failures are
ignored and normal requests report their own errors.

`KIWI_POCKET_TTS=false` is the explicit rollback to the Kokoro path described
below. In that mode the historical clause-splitting and startup-buffer
experiments remain available for comparison; they are not used by the default
Pocket path.

## Measured behavior

On a physical SM-S921B using the loaded four-thread Kokoro INT8 model and fixed,
synthetic text, a two-sentence utterance emitted its first native callback at
about 1.7 s and its second at 3.2 s. A short single-sentence utterance emitted
only one callback at the end, about 1.8 s. These are sentence-sized callbacks,
not arbitrary sub-sentence streaming; real model outputs and hardware conditions
will vary. A wrapper test confirmed the Android worker exposes two callbacks
with a 12-second total sample limit. Nothing from those tests was played or
sent to a provider. The experimental worker checks the native sample rate
before exposing callbacks and now limits each job to 32 chunks, 12 seconds of
samples and an absolute 30-second deadline; it does not implement
consumer-driven native backpressure.

In the Kokoro rollback path, splitting a validated reply at its first
sufficiently long clause is enabled by default in the prototype. Set
`KIWI_EXPERIMENTAL_TTS_CLAUSES=false` to restore unsplit synthesis. In a Linux native Kokoro-to-WSS test, the second
clause arrived too late and the existing 1.5-second gap guard correctly
cancelled the stream; an unsplit run with the same reply completed. These are
host results: phone playback, gaps and prosody still need supervised testing.

An independent sender experiment is also enabled by default in the prototype;
`KIWI_EXPERIMENTAL_STREAM_LEAD_WAIT=false` restores the previous pacing behavior.
After sending the 200 ms prefill, it estimates remaining
playback lead from sent samples and a monotonic clock. On a producer gap it
waits until the estimated lead falls to 40 ms before padding; it rechecks at
most every 20 ms. This can reduce premature silence caused by sending ahead,
but the estimate is not a device playback acknowledgement and 40 ms may be
insufficient under scheduling, network, or DMA jitter. Existing 1.5-second
consecutive-silence and total-duration bounds still apply. Simulated WSS tests
cover short and partial chunks, prolonged stalls, disconnect, and failure
before readiness. An unsplit native Kokoro-to-WSS host test passed with this
flag, while a slow split native host test still hit the stall guard. Neither
combination has been hardware-validated; the experiment does not fix slow
synthesis, and audible continuity still requires testing.

## Startup buffer for synthesis gaps

`KIWI_TTS_STARTUP_BUFFER_MS` defaults to 400 ms for the Kokoro rollback path
(allowed range 0–1000; set 0 for the earlier behavior); the Pocket path uses
`KIWI_POCKET_TTS_STARTUP_BUFFER_MS` (default 150 ms, range 0–1000). Once the first PCM arrives, the sender waits at
most this long before starting a still-active producer; the clock runs during
speaker handoff, and completed responses start as soon as ready. This gives
later clauses a head start but can add up to 400 ms to initial playback. It
does not guarantee gap-free audio when synthesis is slower than playback, and
all existing silence, duration and cancellation limits still apply. Hardware
listening and jitter tests are needed.

## Voice pace and pitch

The prototype can set `KIWI_TTS_SPEED_PERCENT` (native synthesis speed, default
100) and `KIWI_TTS_PITCH_CENTS` (upward pitch shift in cents, default 0). The
supervised phone setting is 102 and 200 respectively: the 2-semitone pitch
resampling also shortens audio, so the combined output is approximately 14.5%
faster. Output remains 24 kHz PCM. A band-limited resampler keeps state across
streamed chunks; one extra bounded event is reserved for its filter tail.
Return to original speed and pitch with 100 and 0. The resampler changes
formants as well as pitch and still needs physical listening and stutter tests.

## Required behavior

- Speech and actions are separate, bounded validated requests started in
  parallel after the final transcript. The speech request has no tools or
  action instructions, streams plain-text clauses over SSE, and does not wait
  for tool validation; the action request has no speech tools. There is **no
  conversational word or character limit** on the speech response; only
  technical transport/memory and audio-duration bounds apply. Once punctuation
  and following whitespace complete a clause, TTS can start on that clause
  while the rest of the speech response is still arriving. No partial ASR or
  speculative output is used.
  Validated rest/end actions wait for the current spoken reply to finish when
  speech is active, then apply. Speech generation or TTS failure does not block
  a separately validated action.
- Non-speech ASR annotations such as `(coughing)` or `[BLANK_AUDIO]` are
  ignored before provider requests in an active conversation, so a background
  noise does not trigger an extra spoken reply. This is a narrow transcript
  filter, not a conversational length limit; actions and speech remain parallel
  independent requests for real utterances.
- Negotiate `speech_v1` and `speech_stream_v1`; streaming is the default path
  when both are advertised. A simulated pet test verifies the complete-PCM
  fallback when capability is absent, and the build define can force rollback.
- After capture stops, synthesis may overlap the speaker handoff, but the phone
  must wait for matching Kiwi readiness before sending any PCM. Keep wake,
  microphone ownership, speaker ownership and recording indication under
  firmware control, including cancellation and all failure paths.
- Bound maximum total samples to 12 seconds, frame size to 480 mono samples,
  buffering and catch-up; allow one short frame only at the end and verify the
  final sample count. Cancel rather than acknowledge failed or truncated audio.
- Sentence callbacks can arrive slower than playback consumes them. The phone
  feeds paced full frames from a bounded buffer and inserts silence when a
  chunk is late after playback starts, rather than pausing transmission and
  starving the device. Consecutive silence is capped at 1.5 s; further delay
  cancels the stream. Padding counts toward the 12-second/32-event wire limit.
  A generation stall can therefore sound like silence, so underruns, chunk
  transitions and cancellation still require physical testing.
- The streamed path preserves modulation phase across chunks, but applies the
  existing peak limiter separately to each chunk because future peaks are not
  known. This can change perceived loudness between chunks and differs from
  full-utterance gain. A supervised build may instead use `KIWI_TTS_SOFT_LIMIT=true`
  to apply fixed-knee dynamic-range compression with digital peak headroom;
  this changes dynamics and still requires listening. Do not stack phone and
  firmware gain; a digital limiter does not guarantee safe acoustic volume.
- Test malformed messages, zero/mismatched lengths, slow synthesis, queue
  limits, producer failure, disconnect, speaker/codec failure, cancellation,
  reconnect and fallback. A CoreS3-specific drain queues more than one full
  stereo DMA ring of silence, checking each direct I2S write before closing the
  speaker; this depends on current board geometry and still needs physical
  validation.

Synthetic benchmark tests use app-readable public model files and fixed phrases.
They replace the debug APK temporarily: back up and restore the exact installed
APK and preserve app data when running them on a device. **Never run Flutter
instrumentation with a different debug signing key/configuration than the
installed app**: Android cannot update across signatures and will uninstall it,
deleting app files and the Keystore-protected secure settings store. Use the
same signing configuration as the ordinary build (or a separate test
application ID).
