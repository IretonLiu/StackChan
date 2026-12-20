# Experimental synthesis-time streaming

Status: **experimental; default for negotiated peers, not hardware-cutover
verified**. Android uses streaming by default only if Kiwi advertises both
`speech_v1` and `speech_stream_v1`; otherwise it retains complete-PCM
`speech_v1`. `KIWI_SPEECH_STREAM=false` is an explicit compatibility rollback.
The separate Kiwi firmware worktree enables its receiver by default via
`CONFIG_PET_POC_SPEECH_STREAM` (set it to `n` for a device-side complete-PCM
rollback). The integrated path has simulated TLS/WSS tests; the physical
streaming test was not yet verified when this was written.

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

## Required behavior

- Only a fully validated model decision may initiate a handoff. No partial ASR,
  speculative response or partial tool-call output can start speech.
- Negotiate `speech_v1` and `speech_stream_v1`; streaming is the default path
  when both are advertised. A simulated pet test verifies the complete-PCM
  fallback when capability is absent, and the build define can force rollback.
- Stop capture and wait for Kiwi's readiness before sending PCM. Keep wake,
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
  full-utterance gain. Do not stack phone and firmware gain; evaluate acoustic
  safety and transitions before enabling on physical hardware.
- Test malformed messages, zero/mismatched lengths, slow synthesis, queue
  limits, producer failure, disconnect, speaker/codec failure, cancellation,
  reconnect and fallback. A CoreS3-specific drain queues more than one full
  stereo DMA ring of silence, checking each direct I2S write before closing the
  speaker; this depends on current board geometry and still needs physical
  testing. The combined phone/Kiwi path has not yet been exercised on hardware.

Synthetic benchmark tests use app-readable public model files and fixed phrases.
They replace the debug APK temporarily: back up and restore the exact installed
APK and preserve app data when running them on a device.
