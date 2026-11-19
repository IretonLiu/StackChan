# Adaptive pet architecture: review implementation

This supersedes the transport and roadmap assumptions in `pet-tool-api-plan.md`.
The pet is non-verbal, the device owns reflexes and safety, and the server must
not treat a suggested or started action as confirmed emotional state.

## Implemented foundation

- A device can negotiate protocol 2 (or legacy 1) with `pet.hello` after the
  authenticated server hello. It declares its firmware version and supported
  capabilities; the server selects a supported version in `hello.ready`. The
  current firmware advertises `express`, `rest`, `processing_cue` and
  `express_sad_angry`. Protocol 1 remains a compatibility
  path; unnegotiated older clients retain the original audio-session behavior.
- Negotiated control stays connected with heartbeats while the microphone is
  closed. Wake-up requests `stream.start`; after silence the server sends
  `session.end`, accepts in-flight PCM until `stream.stop`, and returns to
  control-only presence. The device reconnects after failure. Local audio,
  wake detection and behavior are not blocked merely by idle presence.
- Stateful Silero processes 32 ms windows with per-stream state and 720 ms
  end-silence. An optional local streaming ASR shadow runs concurrently and
  compares against authoritative Whisper; it never triggers behavior.
- If the bounded transcription queue fills, the newest completed turn is
  explicitly dropped and reported; the connection remains open. Devices with
  `processing_cue` may show a short local Alert cue while processing; it is
  replaceable by a semantic intent and interrupted by local interaction.
- `pet_state` is a **server mood estimate**, not observed device state. It
  has an update time and six-hour decay-on-read; the initial migration sets
  unknown old timestamps to migration time. Prompt context includes UTC and at
  most three prior validated reaction summaries, not prior transcript text.
  The transcript database is still unbounded and needs a retention policy.

- Protocol 2 uses a single `pet.intent` / `pet.intent_result` wire path for
  both deterministic and model-derived expression requests. Its vocabulary,
  bounds and mood mapping come from `pet_protocol/intent.json`; regenerate both
  repositories with `python3 firmware/tools/generate_pet_intent_contract.py`.
  Firmware and server test shared golden fixtures. A started result is acceptance,
  not proof of completion. Duration and receipt-relative TTL are bounded.
- The v2 shape reserves optional expression, light and sound cues. Current
  firmware implements expression and the separate rest action. The server explicitly logs and omits
  sound/light cues even if claimed by a device; a received composite containing
  them is rejected atomically as `unsupported`, with no partial execution.
  Thus no sound can seize the microphone and recording LEDs retain priority.
  Mapping mood to authored poses is an approximation, not confirmed mood: for
  example `curious` maps to `alert`. Sad and angry have dedicated poses when
  `express_sad_angry` is advertised; older v2 peers receive idle and alert.
- Devices with `rest` capability can receive a discrete `action: rest` intent.
  A native LLM tool may request it only for a direct instruction to rest now;
  model decisions are not a security guarantee. The server ends the audio stream
  and waits for `stream.stop` before sending the action. A newer audio session
  supersedes an older decision. The device rejects rest while audio is active or
  a higher-priority local interaction is in progress, and otherwise uses its
  normal dim/servo-release sleep state. WakeNet can wake it. A `started` result
  records acceptance, not confirmed completion. Rest-request transcripts are
  not currently stored as reaction turns.

## Required next architecture slices — not yet implemented

1. **Light and sound intent support.** Implement safe capability-specific cue
   dispatch and explicit partial results before advertising either capability.
   Establish playback-versus-microphone policy and recording-light priority;
   do not silently replay stale sound after a stream.
2. **Real feedback and ownership.** Device-authoritative sleep/wake, touch and
   local behavior events need a bounded, validated `pet.event` uplink, with
   explicit behavior on overflow and disconnection. Store only necessary recent
   events. Add an optional bounded server baseline hint that local behavior can
   override; do not apply a server mood as a physical state transition. A
   `started` result means accepted, not completed or confirmed mood. Link turn
   and command IDs and persist each result independently of the mood estimate.
   Design an explicit retention policy before accumulating more personal data.
3. **Durable household relay.** Persist validated, household-scoped, expiring
   intents with bounded per-recipient capacity, sender rate limits and indexes.
   Deliver to a negotiated recipient at connection or while online. Require an
   explicit recipient acknowledgment before removal and define duplicate IDs,
   retry, expiry, revocation and at-least-once behavior; sending is not receipt.
   A device that does not advertise the relevant capability must not be sent a
   message it cannot parse. Current relay remains live-only and is not an inbox.
4. **Context and bounded memory.** Design a short, explicitly updated summary
   and retention/privacy policy. Current three-reaction context is not a
   narrative summary. UTC is not a pet-local timezone; acquire timezone through
   explicit configuration before claiming time-of-day behavior.
5. **Responsiveness and overload.** Make replaceable ambient expressions
   latest-wins without changing local-interaction priority or losing acknowledgments;
   retain busy for discrete actions. Add a bounded interrupt control and a fast,
   locally authoritative heard/thinking cue, avoiding speaker/mic contention.
   A dropped turn must remain observable. Consider what should happen to an
   in-flight provider request when a stream stops before adding cancellation.
6. **Structured LLM seam.** Protocol 2 uses one required compact tool call:
   `react` with a single emotion label or `enter_rest` with no arguments. Mood
   numeric values are explicit server-side policy defaults, not model output or
   observed state. Unknown, multiple, malformed and oversized calls fail closed;
   OpenRouter provider restrictions and preset search remain configured. A
   distinct no-action outcome and richer tools remain future work.
7. **Handshake completeness.** Add a stable preset fingerprint and carefully
   bounded current local-state snapshot, then use per-capability/version
   negotiation for every intent. Explicitly reject incompatible versions;
   support old devices only through a bounded migration path, not silent guesses.

## Verification still required

The user verified wake/audio/silence and a second wake on the same persistent
connection under protocol 1; server logs showed two accepted Happy commands.
The device also maintained idle control for over three minutes and reconnected
after a server restart. Protocol 2 still requires a hardware expression/ack test.
Wi-Fi interruption, revocation while idle and during audio, and control commands
while the microphone is closed remain untested. Measure idle and streaming face
performance against the pet-only baseline. Host tests cannot establish microphone
handoff, timing or visible behavior.
