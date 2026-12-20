# Experimental synthesis-time streaming

Status: **in progress; not enabled in the app**. The ordinary `speech_v1` path
remains the default and sends fully synthesized PCM. The Android worker now has
an experimental bounded sentence-chunk source, and a separate Kiwi firmware
worktree contains a disabled-by-default `speech_stream_v1` receiver prototype.
They are not connected end to end and must not be treated as a working feature.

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

## Required contract before enabling

- Only a fully validated model decision may initiate a handoff. No partial ASR,
  speculative response or partial tool-call output can start speech.
- Negotiate `speech_v1` and `speech_stream_v1`; only use streaming when both
  the peer and an explicit local test switch enable it. Preserve complete-PCM
  `speech_v1` unchanged when capability is absent.
- Stop capture and wait for Kiwi's readiness before sending PCM. Keep wake,
  microphone ownership, speaker ownership and recording indication under
  firmware control, including cancellation and all failure paths.
- Bound maximum total samples to 12 seconds, frame size to 480 mono samples,
  buffering and catch-up; allow one short frame only at the end and verify the
  final sample count. Cancel rather than acknowledge failed or truncated audio.
- Sentence callbacks can arrive slower than playback consumes them; the
  200 ms firmware prefill cannot guarantee glitch-free audio. Measure underruns
  and cancellation on hardware before making any performance claim.
- Decide how to preserve the current peak-limited phone gain and modulation
  safely when future chunks are unknown. Do not stack independent phone and
  firmware gain, and do not silently alter the current volume behavior.
- Test malformed messages, zero/mismatched lengths, slow synthesis, queue
  limits, producer failure, disconnect, speaker/codec failure, cancellation,
  reconnect and fallback. A CoreS3-specific drain queues more than one full
  stereo DMA ring of silence, checking each direct I2S write before closing the
  speaker; this depends on current board geometry and still needs physical
  testing. The Android wire delivery and end-to-end path are still missing.

Synthetic benchmark tests use app-readable public model files and fixed phrases.
They replace the debug APK temporarily: back up and restore the exact installed
APK and preserve app data when running them on a device.
