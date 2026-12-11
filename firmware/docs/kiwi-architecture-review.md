# Adaptive pet architecture: review implementation

This supersedes the transport and roadmap assumptions in `pet-tool-api-plan.md`.
The pet is non-verbal, the device owns reflexes and safety, and the server must
not treat a suggested or started action as confirmed emotional state.

## Implemented foundation

- A device negotiates wire protocol 2 with `pet.hello` after the
  authenticated server hello. It declares its firmware version and supported
  capabilities; the server selects a supported version in `hello.ready`. The
  current firmware advertises `express`, `rest`, `processing_cue`,
  `express_sad_angry`, `state_v1` and `wake_v1`. The older wire protocol and
  unnegotiated streaming paths have been removed for the v1 release target.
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
- `state_v1` is a bounded, latest-value controller-state uplink. A compatible
  server requests a fresh snapshot after each negotiated connection; the
  device then reports changes as `pet.state` (`unknown`, `awake`, `sleeping`,
  `waking`). Intermediate rapid transitions can coalesce; this is not a durable
  event history. The server stores only the last report and its server receipt
  time. A report describes the controller, not a confirmed physical pose. The
  authenticated household API exposes `last_reported_state` and `received_at`,
  which may be stale while disconnected. Older servers do not request reports.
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
  local sleep state: LED rings off, backlight at 20% of its previous level,
  reduced face refresh and servo power released after settling. A screen tap,
  WakeNet detection or an explicit server `waking` expression can wake it;
  passive presence, audio ownership, head touch and shake cannot. Recording
  indication retains priority if the microphone is active. Wi-Fi, WakeNet and
  the CPU remain running: this is not MCU deep sleep, and savings are unmeasured.
  A `started` result records acceptance, not confirmed completion. Rest-request
  transcripts are not currently stored as reaction turns.
- A household-authorized HTTP request can explicitly send the existing `waking`
  intent to an online `wake_v1` device. The device accepts it only while locally
  asleep. Bounded in-process idempotency prevents a repeated key from re-sending
  within its 60-second window; it is not durable across server restart. Offline
  requests are not queued and connection-loss/acknowledgement-timeout outcomes
  remain uncertain. A started acknowledgement is separate from later state reports.

## Required next architecture slices — not yet implemented

1. **Light and sound intent support.** Implement safe capability-specific cue
   dispatch and explicit partial results before advertising either capability.
   Establish playback-versus-microphone policy and recording-light priority;
   do not silently replay stale sound after a stream.
2. **Real feedback and ownership.** Controller sleep/wake snapshots are now
   reported as described above; touch and richer local behavior events are not
   yet implemented. Add an optional bounded server baseline hint that local behavior can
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
   message it cannot parse. The current live-only relay now refuses delivery
   without `peer_event_v1`; existing firmware does not advertise that capability.
   It is not an inbox.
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
   `react` with a single emotion label, `enter_rest` or `ignore_turn` with no
   arguments. Ignore skips device commands, mood updates and transcript storage;
   the transcript was already sent to the configured LLM and the local
   processing cue may already have appeared. Model classification is fallible;
   ambiguous speech may still be treated as directed to the pet. Mood numeric
   values are server-side policy defaults, not model output or observed state.
   Unknown, multiple, malformed and oversized calls fail closed; OpenRouter
   provider restrictions and preset search remain configured. Richer tools
   remain future work.
7. **Handshake completeness.** Add a stable preset fingerprint and carefully
   bounded current local-state snapshot, then use per-capability/version
   negotiation for every intent. Explicitly reject incompatible versions;
   support old devices only through a bounded migration path, not silent guesses.

## Verification still required

Hardware tests verified protocol-2 expression acceptance, sleep/wake reporting,
state reconciliation after server restart, and an authorized wake including an
idempotent replay. These predate the removal of the older protocol paths and must
be repeated on the release candidate. Wi-Fi interruption, revocation while idle
and during audio, and longer sessions remain to be verified. Measure idle and
streaming face performance against the pet-only baseline. Host tests cannot
establish microphone handoff, timing or visible behavior.
