# Kiwi voice latency investigation

Recorded 2026-12-25. This is a code investigation and a small supervised benchmark, not a controlled performance study.

## Summary

The reference XiaoZhi voice path reduces perceived delay by overlapping stages: streamed LLM text can be sent to TTS in short segments, synthesized audio can be delivered while later text is processed, and StackChan decodes and plays queued audio asynchronously. Exact behavior depends on the selected ASR and TTS providers. Kiwi's earlier prototype waited for a validated tool decision and then used local Kokoro on the phone; the first Kokoro callback is often the dominant local delay. The newest prototype instead runs an independent speech-only request and action-tool request in parallel from the final transcript.

## Findings from the reference projects

- `../../../xiaozhi-esp32-server/main/xiaozhi-server/core/connection.py` streams LLM output toward the TTS queue. `core/providers/tts/base.py` segments text at punctuation, including earlier punctuation for the first segment. Some TTS providers support bidirectional streaming; the checked-in default is EdgeTTS, so do not assume every configuration streams in the same way.
- `core/handle/sendAudioHandle.py` specifies 60 ms audio frames and immediately sends the first five packets in its default pacing mode; later packets use rate control. This is a transmission prebuffer, not proof of an equivalent audible startup time.
- `../../../StackChan/firmware/xiaozhi-esp32/main/audio/audio_service.h` describes separate microphone/encoding/sending and receiving/decoding/playback queues, with 60 ms Opus frames. The firmware processes playback asynchronously.
- The reference server's checked-in configuration selects Silero VAD with 200 ms minimum silence, local FunASR, ChatGLM, and EdgeTTS. Streaming ASR providers also exist, but are not the same as the default ASR configuration.
- The reference firmware has configurable echo cancellation and interruption behavior. Its checked-in device and server AEC defaults are off; do not infer that the default achieves full-duplex barge-in.
- The StackChan Go server handles app/device APIs and integration rather than running this full voice pipeline itself. Hosted services and provider choices can contribute substantial compute advantages over an entirely local phone TTS path.

## Kiwi implementation and measurements

- The earlier Kiwi prototype required a fully validated tool response before speech. Streaming is negotiated only when both `speech_v1` and `speech_stream_v1` are advertised; complete-PCM `speech_v1` remains available as an explicit rollback. No PCM is sent before matching `speech.ready`.
- The test phone build reduces VAD minimum silence from 720 ms to 350 ms, starts validated synthesis during speaker handoff, and sends the initial 200 ms prefill promptly before pacing the remainder. This shorter VAD setting still needs validation with natural pauses and noise.
- Two prior phone turns measured 7.21 s and 5.60 s from detected VAD end to first PCM sent. Two subsequent turns with the updated supervised build measured 5.67 s and 4.56 s. Provider response times and spoken replies differed, so these are **not controlled comparisons**; PCM send time is not audible speaker onset.
- In the updated turns, ASR took 0.49 s and 0.54 s; provider responses completed in 1.85 s and 1.10 s. First PCM arrived roughly 3.06 s and 2.83 s after stream prepare. No silence was inserted; both streams completed. The initial prefill reduced send time relative to audio duration by about 0.2 s.
- `speech.stream.end` to `speech.done` was approximately 0.81 s and 1.15 s in these two turns. Firmware completion includes DMA drain, output close, and capture resume; the cause of that interval has not been isolated, and audible tail safety remains unverified.
- Native Kokoro callbacks are sentence-sized, not guaranteed sub-sentence streaming. A supervised phone synthetic fixture produced two callbacks around 1.7 s and 3.2 s, whereas a short single-sentence fixture produced one only at completion. Results depend on text and device conditions.

## Clause-splitting experiment

Splitting a validated response at a sufficiently long first clause is enabled by default for prototype testing; `KIWI_EXPERIMENTAL_TTS_CLAUSES=false` restores unsplit synthesis. In a Linux native Kokoro-to-WSS experiment the second clause arrived too late and the existing 1.5 s synthesis-gap guard correctly cancelled the stream. The same comma-containing reply completed in an unsplit configuration. Audible continuity and cancellation remain to be tested on hardware.

## Kokoro deep dive

- The earlier supervised Android measurements used CPU inference, four threads, a primed persistent worker and INT8 Kokoro. The local INT8 model is 114,202,993 bytes, plus a 28,200,960-byte voices file; smaller disk size does not by itself establish a speed ranking. The later supervised build uses locally converted FP16 weights with FP32 computation.
- The two 2.8–3.1 s figures run from `speech.stream.prepare` to first PCM sent. They include local synthesis, worker/callback handoff and PCM conversion, plus any waiting for readiness. They are not isolated native inference measurements. In these turns readiness preceded first PCM by seconds, so readiness was not the apparent critical-path blocker.
- Direct warmed phone callbacks for synthetic fixtures measured 1.823 s for 1.700 s of audio and 1.668 s for 1.585 s of first-sentence audio. This is slightly slower than real time for those fixtures. Callback granularity matters: a short single sentence produced just one callback at completion.
- Previous fixed-text tests showed four threads approximately 10–20% faster than two in short runs, but alternating tests showed large thermal/order effects. Four threads were already used for the recent turns. Measure before increasing parallelism; the app currently permits at most four.
- A local Piper `en_US-lessac-medium` model is already cached on the development host (63,201,294 bytes, 22.05 kHz, eSpeak phonemization). It is a candidate for an Android comparison, **not a measured phone result**. The phone's sherpa-onnx binding exposes VITS, but its version 2.0.3 ignores the former `dataDir` phonemization setting: verify compatible phonemization and model inputs rather than assuming a drop-in. Kiwi's wire path requires 24 kHz mono, so that voice also needs validated resampling.
- Compare warmed first-audio time, total synthesis time/audio duration, quality, peak memory, temperature and battery on the same phone with the same synthetic phrases. Preserve Kokoro and `speech_v1` rollback; test model licensing, asset hashes, local-only behavior and cancellation before any deployment.

## Clause-buffer experiment (development host)

An offline native Kokoro benchmark used two fixed synthetic phrases, alternating unsplit/split/split/unsplit with four threads. It generated no sound and made no provider calls. For the first phrase, splitting moved the first callback from 5.49–5.75 s to 3.82–4.07 s, but the second callback would require an estimated 1.71–1.88 s additional initial wait for continuous playback; the estimated no-gap start was 5.70–5.78 s. The unsplit case had one callback. For the second phrase, even unsplit generation yielded two callbacks and an estimated 2.37–2.66 s additional wait; splitting did not materially change that pattern. These are **Linux host results**, not phone timings, and a handful of runs cannot establish a stable speedup.

The estimate assumes whole callback chunks instantly become playable and computes the maximum deficit relative to cumulative prior audio. It is an idealized lower bound for the observed callback trace, not a simulation of WSS pacing, device prefill, audible onset, or future turns. Test code: `test/support/clause_buffer_model.dart`, `test/support/kokoro_clause_benchmark.dart`, `test/kokoro_clause_benchmark_test.dart`, `integration_test/tts_clause_benchmark_test.dart`.

### Offline phone results

On the SM-S921B with the same fixed phrases, four threads and alternating modes, the first phrase reached its first callback in 2.91–2.92 s unsplit and 1.96–1.97 s split. The split runs had an estimated 56–67 ms no-gap startup deficit; the unsplit runs had one callback. Split synthesis produced about 3.01 s of audio versus 2.48 s unsplit, so the outputs are not acoustically identical and voice quality requires listening. The second phrase already produced two callbacks unsplit; both modes had first callbacks around 2.04–2.07 s and estimated deficits around 394–406 ms. Two runs per mode are insufficient for thermal or tail-latency conclusions.

The phone benchmark was local, used synthetic text, and did not send or play speech. The exact prior app APK was restored and its hash verified, app data retained, and Kiwi reconnected. This does not demonstrate that split speech is safe in the actual device stream.

### Lead-aware WSS prototype

A phone sender experiment, enabled by default for prototype testing, waits while previously sent audio is estimated to leave more than a 40 ms playback cushion, then sends bounded silence if the producer is still late. `KIWI_EXPERIMENTAL_STREAM_LEAD_WAIT=false` restores the earlier sender. It rechecks at most every 20 ms and keeps the existing 1.5 s silence limit. In simulated TLS/WSS tests, a 60 ms gap with a partial chunk completed without silence, a longer simulated gap inserted 140 ms rather than immediately filling the sender lead, and a sustained stall cancelled. Disconnect and pre-ready producer failure remained fail-closed. An unsplit native Kokoro-to-WSS run passed, but the slow split native Linux run still cancelled on the gap guard. Playback lead is estimated, not measured from Kiwi; neither the 40 ms margin nor audible continuity has been verified on hardware.

## FP16-weight phone test

The FP32 model was converted locally to FP16 **weight storage**, with casts back to FP32 for computation. The converted graph passed the ONNX checker and is pinned as `model.fp16.onnx` in `lib/pet_backend/verified_models.dart`; the original INT8 model remains in place. `KIWI_TTS_FP16_WEIGHTS=true` explicitly selects this verified file for a supervised build without changing the saved model setting. Omitting it returns to the saved selection. The conversion does not establish that CPU inference runs in FP16 or that memory and power usage improve.

A synthetic on-phone test using the actual `LocalTts` worker passed: with four threads, the first PCM for one fixed short phrase arrived in 1.473 s and contained 1.726 s of audio. This is one run, not a controlled comparison against INT8 or an end-to-end speaker test. The live FP16 app was installed; real conversation latency and sound quality still need checking.

## Buffered FP16 voice: latency review

Four supervised turns with the 400 ms startup buffer had detected VAD end to first PCM send of 5.215, 6.161, 3.399 and 3.997 seconds; all reported zero inserted silence. ASR took 0.482–0.942 seconds and provider completion 0.921–2.201 seconds. Pitch processing was 7–25 ms per callback. The completed single-callback reply paid almost none of the startup wait, while the other three spent about 417–421 ms between the first processed chunk and first PCM sent. These are not audible-onset measurements and zero inserted silence does not rule out device-side underruns.

Candidate next trial: reduce the bounded startup wait from 400 ms to 200 ms, compare repeated similar turns and listening results, and track inserted silence and device underruns. If a fixed compromise is unreliable, investigate adaptive buffering using measured synthesis/consumption history, while retaining bounds and fail-closed cancellation. Provider and first-chunk synthesis remain larger and more variable delays than the buffer; compare model/provider alternatives separately and retain local TTS and verified tool decisions.

## Reference comparison: current priorities

- The reference server overlaps streamed LLM text and provider-dependent TTS generation. Kiwi now starts a speech-only request, with no tools or action instructions, in parallel with a separate validated action-tool request from the same final transcript. Speech no longer waits for tool validation. Validated rest/end actions are deferred until active speech finishes, per user choice; reactions can be delivered independently. This is a new implementation with unit/WSS coverage but no controlled real-turn latency benchmark yet; the extra request and provider load may alter latency.
- Both systems use incremental audio and an initial burst, but the reference server immediately sends five 60 ms Opus packets; Kiwi sends ten 20 ms PCM frames after readiness and, for an active producer, may wait up to 400 ms from first PCM to reduce stutter. Compressed transport alone is not shown to be the bottleneck on the LAN.
- Reference StackChan separates network/decode/playback queues. In the inspected Kiwi mDNS worktree, the receive path writes PCM to the speaker after prefill rather than using the same asynchronous playback architecture. Investigate bounded queueing and device-side underrun instrumentation with the firmware owner; do not assume a code refactor will improve first-audio time without measurement.
- The checked-in reference configuration uses 200 ms VAD silence; Kiwi now uses 350 ms. Another reduction is possible but costs more risk of cutting off normal pauses. Streaming ASR is available in reference providers but is not the selected default; a local incremental ASR comparison remains unmeasured for Kiwi.
- Reference performance is provider/configuration dependent: the checked-in server selects local FunASR and hosted ChatGLM/EdgeTTS, while the original StackChan app server is not itself the voice pipeline. Do not attribute observed responsiveness to an unmeasured specific hosted deployment.

## Parallel speech and tool actions

`OpenRouterSpeechClient.streamClauses` uses OpenRouter SSE to stream validated
plain-text clauses with no `tools` or `tool_choice`; there are no action
instructions in its prompt. There is no conversational word or character limit
on the complete response; only a generous technical buffer bound protects
memory, and TTS begins on the first completed clause while later speech tokens
are still arriving. `generate` remains available for the non-streaming
compatibility path. The existing
`OpenRouterDecisionClient.decideAction` asks only for action tools (react,
ignore, rest, end) and cannot return spoken text. `PhoneTurnEngine` starts both
requests concurrently after ASR, using separate HTTPS transports. Speech can
reach TTS and hand off the speaker while the action request is still pending.
The local chat trigger gates whether speech is eligible; the tool result is not
allowed to decide whether to speak. Existing unified decision mode remains for
compatibility tests and explicit fallback configurations.

While speech is active, validated rest/end actions are held until playback
completion and then applied; action errors do not block speech, and speech
failures do not block separately validated actions; a speech stream that fails
after a clause was emitted cancels the stream rather than producing uncapped
speech. Cancellation remains bounded by active requests. On the phone, request
logs should be checked for `speech_first_clause_after_asr_ms`,
`provider_speech_*`, and `provider_action_*` after deployment.

## Speech vs action model benchmark

On 2026-12-25 an on-phone synthetic benchmark used the app's actual request
shapes, privacy restrictions (`data_collection: deny`, ZDR), strict response
validation, and the existing secure OpenRouter credential (never logged). It
ran two rounds per case, sequentially per model; timings are HTTP completion
latency on the phone, not end-to-end audio latency. There was no playback or
user speech. The source was a temporary integration test; exact per-turn
timings still need real-turn validation.

Speech candidates returned 12 possible replies over six prompts (two rounds).
`mistralai/mistral-small-2603` was 12/12 valid at 666 ms median with a 128-token
cap, and 12/12 at 766 ms median with 512. The current preset was 1,227 ms median
at 512 (12/12 valid) but only 9/12 valid at 128, consistent with reasoning or
finish truncation. `openai/gpt-5.4-nano` was 12/12 at 918 ms median at 512;
`deepseek/deepseek-v4.1-flash-1214` was 12/12 at 1,428 ms. Several providers
returned 404 under the ZDR/no-collection restrictions; GPT-5-nano and the tested
Qwen model returned invalid finish states. The fastest reliable speech model was
Mistral Small 2603, now selected by default via `KIWI_SPEECH_MODEL`.

Action candidates used 14 safety-critical synthetic cases (rest/end positive,
negation, question, self-description, hypothetical, third-party, scheduled;
28 trials over two rounds). At 512 tokens the current preset scored **28/28**
with 917 ms median. GPT-5.4-mini scored 28/28 at 924 ms median with a 128-token
cap; it is comparable but not chosen, keeping the approved action preset.
GPT-5.4-nano misclassified 5/28 (e.g. self-reported sleepiness or questions
into actions); Claude Haiku 5.5 misclassified 4/28 (negated sleep and scheduled
end); Qwen 3.5 35B mostly returned invalid finish states. The preset was only
22/28 valid at 128 tokens, so 128 was truncating its response; both speech and
action requests now use a 512-token cap. The earlier server-side benchmark had
also shown the preset at 14/14 with a 1,386 ms median using a different prompt
and a 20 s timeout. No direct-model benchmark reproduces preset-specific
routing or guardrails; use only pinning/approved model IDs and preserve the
no-data-collection/ZDR flags. The action model remains the configured
`@preset/kiwi-no-data-retention` for accuracy.

### Stutter diagnosis and clause merging

Real phone logs with clause streaming showed 260–1,100 ms of inserted silence over
the first three turns. Kokoro callbacks showed the cause: the speech extractor
emitted one-word first clauses (about 0.53 s of audio after pitch processing),
so playback ran out before the next longer clause finished synthesizing (next
callbacks 0.75–1.54 s later). The extractor now merges punctuation-delimited
fragments until a clause has at least **3 words** (or emits the tail at stream
end). This delays the first clause slightly when the model starts with a very
short fragment but gives TTS a larger audio cushion and reduces fixed per-clause
synthesis overhead. Tests cover merging two short comma fragments and starting
TTS on the merged first clause before the response stream ends. Hardware
listening after this change has not yet been measured.

### Streaming speech clause smoke test (phone)

A temporary on-phone integration test read the secured key without logging it
and called `OpenRouterSpeechClient.streamClauses` against
`mistralai/mistral-small-2603` for six synthetic prompts, two rounds. All 12
responses were valid, 6–11 words and delivered as 2–4 clauses (SSE clauses
arrived as tokens crossed punctuation+whitespace; an earlier test build had a
12-word cap that was removed after user clarification). First-clause time was
555–1,252 ms and total completion 567–1,260 ms: only 2–108 ms separated first
clause from full completion because these very short replies arrive in a fast
token burst.
TTS now starts on the first clause without waiting for the stream to finish,
but provider startup is still the dominant cost for these fixtures. This test
does not prove real conversational latency or playback continuity; the app was
restored afterward with app data preserved.

## Pocket TTS FP16 evaluation

Pocket TTS (Kyutai) is an Apache/MIT/CC-BY-4.0 local CPU streaming model family:
its Python `generate_audio_stream()` is a real generator yielding audio chunks,
with a stop event. The published sherpa-onnx int8 ONNX export (~198 MB total)
uses a reference clip for zero-shot voice cloning. There is no published FP16
sherpa export; the non-int8 export is FP32 (~451 MB), so I converted its FLOAT
initializers to FLOAT16 storage with explicit FP32 casts for computation and
validated all five ONNX graphs. This is weight-only FP16, not FP16 compute on
CPU, and all model files were kept in `/tmp` for evaluation only.

On-phone evaluation (SM-S921B, 2 threads, 24 kHz, 12 s reference clip, fixed
synthetic phrases): model load 1.41 s; short phrase total 1.297 s for 1.497 s of
audio with first callback at 1.198 s; medium phrase 2.598 s for 2.606 s with
first callback 2.082 s; longer phrase 6.496 s for 4.354 s with first callback
4.488 s. All callbacks were 28,800 samples (1.2 s) in the sherpa runtime, not
fine-grained chunks. The host FP16-weight run was slower than int8 (e.g. 2.6 s
vs 2.0 s on a medium phrase) because weights are cast to FP32 and compute stays
FP32. Thus Pocket's architecture is promising, but the current sherpa FP16
path does not meet low-latency streaming or sustained realtime on this phone;
native FP16 GPU/LiteRT or a different export/runtime needs evaluation before
integration. The exact pre-test app APK was restored and temporary model files
removed from the phone; no app or firmware behavior changed.

## Pocket TTS FP16 LiteRT Android trial

A standalone `com.pockettts` Android sample (separate package, generated from the
MIT LiteRT-Models PocketTTS sample) was built with LiteRT 2.1.6 and the published
FP16 TFLite graphs (~225 MB) plus the `alba` voice. It loaded on the SM-S921B and
reported `lm:GPU dectx:CPU dec:GPU`. Fixed synthetic phrase timings including
full decode (sample app decodes after generation, not streaming): short 1.5 s audio
in 1.947 s (0.78x realtime); medium 2.6 s in 2.351 s (1.12x); long 5.1 s in
3.879 s (1.32x). With `force_gpu.txt` enabling `dectx:GPU` (lm/dectx/dec all GPU),
the long phrase produced 5.0 s audio in 2.985 s (1.66x realtime), but the sample
README reports degraded Mimi decoder output on Mali GPUs; this phone's Xclipse
GPU quality was not independently validated. The generated WAV was saved at
`build/kiwi-pocket-litert-allgpu.wav` and played on the laptop for listening.

The sample still decodes after generating each chunk, so these are throughput
measurements, not first-audio streaming latency. Integrating streaming audio
would require changing the Kotlin/Flutter pipeline to emit decoded frames as
they arrive (and validating GPU decode quality and cancellation). Kiwi's current
installed app was not changed; the separate benchmark app/assets remain installed
for now.

A follow-up standalone streaming experiment initially decoded every 8 latent
frames by invoking the fixed 64-frame `dec_tx` and 256-frame `deconly` graphs
with padded future frames. That was much slower (short 1.5 s audio 11.6 s,
long 5.0 s 27.7 s) because the SEANet `deconly` graph computes a full ~20.5 s
window on every invocation. I then measured the SEANet receptive field in eager
Pocket TTS: with a **16-frame window and 8 frames of left context**, streaming
chunks reproduce the full 256-frame output with max difference 0.0. I exported
a 16-frame FP16 `deconly` graph (8.2 MB) and rebuilt the standalone LiteRT app
to decode incrementally every 8 latent frames.

Results with all graphs on this phone's GPU (`lm:GPU dectx:GPU dec:GPU`): first
audio 595–1,091 ms, 0.64 s audio chunks arriving every ~0.35–0.46 s, and
sustained generation 1.23–1.40× realtime over 1.7–5.3 s phrases. With
`dectx:CPU` first audio was 878–1,246 ms but sustained generation was only
0.76–0.90× realtime (slightly behind playback). The all-GPU streamed WAV was
placed at `build/kiwi-pocket-litert-stream-allgpu.wav` and played for listening;
Kiwi's Flutter app remains untouched. **Correction after Kiwi integration:**
deterministic same-seed comparison later showed GPU `dectx` output is corrupted
on this Xclipse phone as well (corr 0.51, ~1.07 dB SNR vs CPU; GPU FP32 no
better), so the all-GPU timings above are not usable for quality; the final
Kiwi integration uses CPU `dectx` with a compact streaming graph.

## Kiwi Pocket TTS integration

Pocket TTS is now integrated into Kiwi as the default phone TTS through
`KiwiPocketTtsBridge.kt` and `lib/pet_backend/pocket_tts.dart`. The 16-frame
SEANet streaming graph and the streaming `pt_mimi_dec_tx_fp16.tflite` graph
(41 input frames, 8 new frames per call, runtime early-chunk mask) are pinned
in `pocketTtsModelHashes`; files are read from the `pocket-tts` sibling of the
configured TTS directory. LiteRT 2.3.2 plus the separate `litert-gpu` artifact
is used because AGP 9 rejects LiteRT 2.1.6's duplicate library namespace.
`KIWI_POCKET_TTS=false` retains the Kokoro rollback. The active Pocket engine
path buffers the complete validated speech response (no regex/word-count
clause split) and drains autoregressive audio chunks; Pocket preserves its
natural rate/pitch and has its own gain/limiter/robot defaults (150%, soft
limiter on, robot 0) so the 320% Kokoro tuning does not over-compress it.

After the first integration test, listening on Kiwi revealed severe distortion.
A deterministic same-seed on-phone comparison showed the Mimi decoder
transformer's GPU output is corrupted on this Xclipse phone too: correlation
0.508 and 1.07 dB SNR versus CPU, and GPU FP32 precision gave the identical
0.508/1.07 dB result. The GPU `dectx` placement was therefore a mistake.
`PocketTtsSynthesizer.kt` now pins `dectx` to CPU by default (`lm:GPU
dectx:CPU dec:GPU`); `force_gpu.txt` remains diagnostic only. To recover
streaming speed with CPU `dectx`, the decoder-transformer graph was re-exported
as a compact streaming window (32 frames of left context plus 8 target frames;
640 positions instead of 1024, with a runtime mask for the first chunks). The
eager version matched the full reference to ~1e-5 across all chunks including
a 3-frame tail, and the FP16 TFLite graph matched with max diff ~1e-3 and
correlation 0.99999997.

Measurements through the real Kiwi bridge after the correction: prepare/load
5.7 s including manifest verification; short phrase first audio 1.13 s,
1.36 s audio in 2.14 s total; long 5.28 s phrase first audio 1.20 s, all
9 chunks in 6.00 s total; native chunk intervals 515–682 ms for 640 ms audio
with the initial prefill/lead preventing playback starvation; cancellation
cleared busy in 43 ms. Pocket-specific gain/limiter output peaks stayed below
~27.1k with no clipped samples. This validates native streaming, the Dart
channel, cancellation and bounded output on the phone; physical pet listening
after reinstalling this corrected APK is still required. During this work one
instrumentation run with a mismatched debug signing key caused Android to
uninstall and reinstall the app, clearing the Keystore-protected secure store;
models/TLS files were restored and the non-secret backend configuration plus
pet token were restored, but the OpenRouter key must be re-entered on the phone.

## Physical end-to-end timeline capture (2026-12-26)

Captured three physical Kiwi turns with the corrected Pocket build (phone
logcat plus Kiwi USB serial; relative to VAD end; no transcript content kept):

| Stage | Turn 1 (13-word reply) | Turn 2 (3-word reply) | Turn 3 (8-word reply) |
|---|---:|---:|---:|
| ASR done | 535 ms | 405 ms | 378 ms |
| Speech provider first text | 1568 ms | 1783 ms | 865 ms |
| Speech provider full text | 1606 ms | 1889 ms | 1079 ms |
| Device `speech.ready` | 945 ms | 672 ms | 673 ms |
| Pocket first audio (native) | 1431 ms | 844 ms | 1076 ms |
| First PCM sent | 3121 ms | 2754 ms | 2171 ms |
| Estimated speaker enable (serial) | ~3.24 s | ~2.82 s | ~2.47 s |
| PCM send duration / audio | 3647 / 3840 ms | 1566 / 1680 ms | 2306 / 2480 ms |
| Inserted silence | 0 ms | 0 ms | 0 ms |
| Playback complete (`speech.done`) | 7578 ms | 5213 ms | 5119 ms |

Key findings:
- First-audio latency is dominated by the speech provider (0.87–1.89 s from
  VAD end) and Pocket startup (0.84–1.43 s), plus ASR (0.38–0.54 s). Provider
  first-to-full-text separation was only 38, 106 and 214 ms, so full-text
  buffering costs little in these short turns.
- Device handshake (`speech.ready`) completes by 0.67–0.94 s, well before
  Pocket's first audio; WSS/device setup is not the first-audio bottleneck.
- Parallel action completion was 1.58–2.80 s and never delayed speech.
- Playback stayed ahead: 0 ms inserted silence on all turns, and PCM send time
  was shorter than audio duration on every turn.
- The gap between first PCM send and serial speaker enable varied (~70–300 ms).
  The sender currently yields with `Future.delayed(Duration.zero)` between each
  of the 10 prefill frames; this likely delays the prefill completion and
  speaker start. Added a `prefill_sent_ms` log for future captures.
- First-turn Pocket first audio was ~0.4–0.6 s slower than later turns,
  suggesting a one-time warm-up effect; `prepare()` currently loads Pocket but
  does not synthesize a discarded warm-up phrase.

Next optimization candidates from this capture: send the 10 prefill frames in
a tight batch (and log `prefill_sent_ms`), add a discarded Pocket warm-up in
`prepare()`, and then reduce Pocket first-audio/decoder work if provider and
Pocket startup remain dominant.

## Batched Pocket prompt prefill (2026-12-26)

The physical timeline showed Pocket first-audio time scaling with text token
count (roughly 49 ms/token in real turns; controlled standalone tests likewise
grew from ~0.77 s at 3–10 tokens to 1.19 s at 25 and 2.01 s at 40). The
existing fixed-shape `pt_flowlm_fused_fp16.tflite` processes one token per
invocation, so replaying a 20-token prompt cost ~1 s of GPU dispatch/sync
before audio generation began.

Added a batched causal prompt-prefill graph
`pt_flowlm_prefill_fp16.tflite` (SEQ=64, 132.3 MB, pinned digest
`ad312b06690ead0f80fe3007f17cc3833cf1b77a7b033db30ae03f86052e5605`):
- Inputs: token embeddings `[1,64,1024]`, RoPE cos/sin `[1,1,64,64]`,
  additive causal/voice mask `[1,1,64,576]`, packed `pk/pv` `[1,96,512,64]`.
- Outputs: prompt K/V `[1,96,64,64]` each for the first T tokens; host copies
  them into the packed KV cache and continues with the existing per-frame
  fused step graph.
- Validated against one-token-at-a-time replay: max cond diff 1.0e-4, latent
  diff 8.5e-5, KV diff 3.0e-5; TFLite FP16 KV correlation 1.00000000,
  max diff 9.5e-6.
- Device placement: `lm:GPU lm_prefill:GPU dectx:CPU dec:GPU`.

On-device integration through the Kiwi bridge with fixed text:
- 8-token short prompt: native first audio **688 ms** (bridge **740 ms**),
  total 1.76 s for 1.52 s audio.
- 25-token phrase (warm): native first audio **531 ms** (bridge **536 ms**),
  all chunks in 4.45 s for **4.64 s** audio (faster than realtime overall).
- Cancellation still clears in ~43 ms.
- Prepare/load rose to **8.6 s** including 329 MB manifest hashing and loading
  the extra graph; reducing foreground model verification time is a separate
  follow-up.

This removes the linear prompt-token penalty from first-audio latency. Next
remaining first-audio costs are the speech provider (~0.7–1.5 s), ASR
(~0.4–0.5 s), Pocket's 8-frame generation decode (~0.4–0.5 s), and device
prefill (~0.1–0.3 s).

## Native model verification startup speedup

`KiwiModelVerifyBridge.kt` computes SHA-256 digests with Android's native
`MessageDigest` on a background executor; Dart still checks the pinned manifest
and exact file/stat bounds, and fails closed on missing/incomplete/wrong
digests. In the Whisper-primary build the unused Zipformer manifest is skipped;
all models actually loaded are still fully verified before the listener binds.

Measured on SM-S921B (cold app foreground start):
- Pocket 329 MB verification: **274 ms** (previously ~3.0 s in Dart)
- Whisper 153 MB verification: **301 ms** (previously 2,194 ms)
- Whisper prepare+prime: **1,559 ms** (previously 3,454 ms)
- Pocket graph prepare/load: **5,710 ms** (now the dominant remaining startup cost)
- `lm:GPU lm_prefill:GPU dectx:CPU dec:GPU` loaded and the pet reconnected with
  existing data/config preserved.

## Pocket GPU graph-load cache

Per-graph sequential load profile on SM-S921B before caching: LM fused
**2,029 ms**, prefill **2,324 ms**, dectx CPU **22 ms**, dec **1,088 ms**
(total prepare ~5,533 ms). Loading the three GPU graphs concurrently was
tested and rejected: GPU-driver contention made the total **5,751 ms** and
individual loads much slower.

Enabled LiteRT GPU program serialization on the GPU graphs with
`CompiledModel.GpuOptions(serializationDir = <pocket-tts>/.gpu_cache,
modelCacheKey = "<file>:<size>:<mtime>", serializeProgramCache = true)`.
Results:
- Cold (empty cache): prepare **6,340 ms** (one-time cache write adds ~0.8 s);
  LM 2,477 ms, prefill 2,647 ms, dec 1,124 ms.
- Warm restart (cache present): prepare **1,674 ms** — LM **448 ms**,
  prefill **1,086 ms**, dec **73 ms**, dectx CPU **14 ms** — about **3.9 s
  saved** versus the uncached 5,533 ms.
- Cache files occupy ~310 MB under `files/kiwi/pocket-tts/.gpu_cache`; keys
  change when a model file's name/size/mtime changes, and all model files are
  still SHA-256 verified before loading.

This is the current graph-load speedup. Keeping the native Pocket graphs
resident across foreground stop/resume (rather than only relying on the warm
disk cache) is a possible further reduction if needed.

## Playback cushion and CPU decoder threads (2026-12-26)

A 15-turn physical session showed Pocket first audio stable at 631–712 ms and
chunk intervals 393–611 ms (avg 538 ms) for 640 ms audio, with no sender-inserted
silence. However the sender paced at exact realtime after the 200 ms prefill, so
after the first chunk gap only ~30–100 ms of playback cushion remained; any
Wi-Fi/scheduler jitter could underrun the device. The session also showed
provider variance (usually ~0.9–1.9 s, with one ~8 s completion stall) while
actions ran in parallel and did not block speech.

Implemented bounded send-ahead pacing (400 ms target lead) and a 150 ms Pocket
startup buffer; the PCM log now reports `lead_min_ms/lead_max_ms`
(`KIWI_STREAM_TARGET_LEAD_MS`, `KIWI_POCKET_TTS_STARTUP_BUFFER_MS`) and the
speech provider logs `headers_ms/first_chunk_ms/complete_ms`.

A follow-up session still showed large `inserted_silence_ms` (240–2,240 ms) and
chunk intervals of 750–880 ms. Per-chunk native stage timing identified the
cause: the CPU `dectx` graph was using too few XNNPACK threads. Setting
`CompiledModel.CpuOptions(numThreads = 4)` on `dectx` reduced its per-chunk cost
to ~75 ms; an integration run measured `step_ms` ~157–235 ms, `decode_ms`
~118–167 ms (`tx_ms` ~74–107, `seanet_ms` ~42–59) per 640 ms audio chunk, so
chunks complete every ~300–345 ms (~1.8× realtime), with first audio **377–534 ms**
native and cancellation clearing in 43 ms. `dectx` remains on CPU for quality;
only its thread count changed.

## GPU prefill corruption and CPU prefill (2026-12-26)

Follow-up listening after the CPU-thread change still reported stuttering even
with zero inserted silence and ~1.8x realtime synthesis. Deterministic
same-seed captures on the phone isolated the remaining cause: the batched
prefill graph on the Xclipse GPU produces corrupted audio relative to CPU
prefill (waveform correlation **0.617**, SNR **1.17 dB**, same duration),
mirroring the earlier `dectx` GPU problem. Repeated CPU-prefill runs were
bit-identical (correlation 1.0, max diff 0.0). The SEANet `deconly` GPU graph
was clean versus CPU (correlation **0.999983**, SNR **44.7 dB**, max diff 0.0116).

`prefill` is now also pinned to CPU with 4 XNNPACK threads by default:
`lm:GPU lm_prefill:CPU4 dectx:CPU4 dec:GPU`. `force_gpu.txt` containing
`prefill` remains a diagnostic opt-in. CPU prefill adds roughly 0.15–0.25 s to
first audio (`prefill_ms` ~200–227 ms vs ~45–90 ms on GPU) but synthesis remains
~1.5–1.9x realtime with zero inserted silence and correct audio; warm startup
`tts_prepare_and_prime_ms` measured ~2.2 s. The unused prefill GPU program-cache
file was removed.

## Shorter CPU prefill and provider prewarm (2026-12-27)

The SEQ=64 CPU prefill cost ~200–227 ms per turn. Exporting a validated
SEQ=32 graph (same transformer weights, smaller fixed batch, hash
`a88a0464d72fc91dfb8f2f10cf9403ab79109ce40710b9788e8179f85a68176e`) and chunking
prompts longer than 32 tokens reduced on-phone `prefill_ms` to **59–63 ms**;
a short phrase reached first audio at **657 ms** and a long phrase at **388 ms**,
generating 4.8 s of audio in 2.45 s total. An integration case exercises
chunked (>32-token) prefill.

Because action and speech requests use separate provider connections, the
first turn can pay two TLS/HTTP handshakes. `PhoneTurnEngine.startTurn()` now
starts a best-effort prewarm while wake capture runs: each transport issues a
bounded authenticated `GET https://openrouter.ai/api/v1/key` (no transcript or
speech text), keeps the client pool warm for 60 s, and ignores prewarm failures.
Unit tests verify both providers are prewarmed without blocking VAD startup.

A regression in the uncommitted follow-up work had made speech await the
action request; that was restored to the required parallel independent
requests while retaining capability gating and failure propagation.

Physical device validation after the prewarm/SEQ=32 install was interrupted
when the phone disconnected from adb; the installed APK and end-to-end timing
still need a final supervised check.

## LM GPU corruption and CPU4 LM (2026-12-27)

A physical session after the CPU4 prefill/dectx fix still sounded stuttery,
but phone logs showed clean pacing (`inserted_silence_ms=0`, lead 219–400 ms,
chunks ~310 ms for 640 ms audio) and zero clipped samples. Deterministic
same-seed captures then isolated the last GPU attention graph: `lm` GPU versus
CPU correlation **0.583**, SNR **0.93 dB**, while `dec` GPU versus CPU remained
0.999983 / 44.7 dB. CPU `lm` measured roughly the same per-step cost and loaded
in 328 ms versus 1,069 ms on GPU, but physical playback with CPU4 `lm` was
reported as static/noisy even though offline ASR still transcribed both
variants. `lm` is therefore back on GPU: `lm:GPU lm_prefill:CPU4 dectx:CPU4
dec:GPU`. `force_cpu.txt`/`force_gpu.txt` overrides remain diagnostic only.
A long prompt then exposed a separate bug: the 12 s / 32-event stream limit
rejected the 61-word reply (`FormatException`), cancelled speech and closed the
session, which the app then reconnected. The phone and firmware technical
bounds are raised to 60 s / 128 events (with a 120 s firmware stream timeout)
while remaining bounded.

## Non-speech annotation handling (2026-12-28)

A long physical story completed normally at 20.8 s with zero inserted silence
and 34 streamed chunks. Afterwards a cough was transcribed by Whisper as
`(coughing)`; because the conversation was active, the independent speech
call produced an extra short reply even though the action was `ignore_turn`.
`PhoneTurnEngine` now ignores whisper-style bracketed non-speech annotations
before either provider request, while keeping speech/action parallel and
independent for real utterances.

## Next checks

- Compare repeated similar utterances, logging detected end, first PCM, and independently measured audible onset; account for provider and thermal variation.
- Listen for truncated speech caused by the shorter VAD tail, stutter, unnatural gaps, and speaker-tail truncation.
- Instrument firmware drain, speaker close, and capture resume separately; coordinate with the firmware owner and do not weaken completion safety merely to improve the timing number.
- Investigate faster genuinely incremental local synthesis and safer generation buffering; clause splitting is already enabled in the prototype.
- Preserve verified TLS identity, bounded buffering and cancellation; retain manual rollback paths. Recognized transcript logs contain private speech and should not be copied into project notes.

Related: `streamed-voice.md`; Redline task `r-phone-latency-streaming` on `stackchan-pet-architecture`.
