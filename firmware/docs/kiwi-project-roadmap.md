# Kiwi: project roadmap

> Historical planning snapshot: implementation has advanced since this was
> written. See `kiwi-architecture-review.md` for the current status.

Status: LAN proof of concept. This is an implementation plan, not a claim that
all features are production-ready.

## Goal

Build two independent, expressive StackChan pets that can understand speech
through a central server and interact with each other. The pets respond through
face, movement, lights and procedural sounds; **they do not speak**.

The core experience is a responsive, visually appealing pet. Add server features
only when they do not make that experience unacceptable. Prefer the simplest
working implementation over optional features or infrastructure.

## What exists today

### Device

- Authored Bézier expressions, eyelid occlusion, transitions and a custom
  scanline face renderer. Horizontal boundary smoothing has been flashed and
  visually accepted; it is not full two-dimensional antialiasing.
- Local face, servo, LED and procedural-sound behavior; these do not depend on
  the server. The device remains capable of local behavior while offline.
- Local “Hi Stack Chan” WakeNet detection. A wake-triggered session transfers
  microphone ownership to the server client. After release, WakeNet resumes;
  transient microphone-open failures are retried.
- An opt-in LAN PoC client: Wi-Fi, certificate-verified WSS, unique bearer
  credential, 16 kHz mono PCM uplink and a server heartbeat watchdog. The LED
  rings indicate when the session owns the microphone.
- On a recent hardware test, server-side silence detection ended a session and
  WakeNet resumed. More repetition, noise and failure testing remain.
- A separate pet-only performance build exists for comparison. Internal RAM,
  CPU and face rendering remain tight; the older `pet-base-budgets.md` describes
  superseded renderer configurations and needs a fresh measurement.

### Server

- The separate `kiwi-server` repository provides an authenticated, non-verbal
  `/v1/pet` WebSocket endpoint and SQLite-backed, independently keyed pet
  state. Tokens are stored as hashes.
- The current PCM stream is segmented by server-side Silero VAD. The server
  ends a session after 60 seconds without detected speech and sends heartbeats;
  audio frames and heartbeats alone do not extend the silence deadline.
- The server can produce and persist a validated non-verbal reaction. The
  local test server now uses Faster-Whisper and OpenRouter; one hardware
  transcript was confirmed by the user and produced a validated reaction.
  Transcripts are currently saved in SQLite. More varied tests remain.
- The server currently asks the model for JSON text, not native tool calls;
  the firmware receives reactions but does not apply them.
- Directed, household-scoped peer relay exists server-side. Firmware handling,
  two-physical-device testing and spontaneous interaction are not complete.
- Experimental owner accounts and P-256 pairing proof exist. The pairing proof
  was tested on a separate device image, but a complete secure mobile pairing
  flow does not exist.
- Development TLS material and the local database now live under
  `~/.local/share/kiwi-server/local-poc/`, not `/tmp`. The PoC is not ready for
  public exposure or production use.

Reference commits: firmware `b32c6b5`, server `66e442d`. Parallel Kiwi Studio and
shape-schema work is separate and must not be overwritten by this plan.

## Operating principles

- The pet never sends spoken or synthesized replies. Existing procedural pet
  sounds are allowed.
- Wake detection remains local. Audio is streamed only during an active,
  wake-triggered session, and the session indicator remains visible while it
  owns the microphone.
- The server decides speech turns and the 60-second silence timeout. The device
  closes on server request, connection failure or heartbeat timeout and returns
  microphone ownership to WakeNet. No short fixed session cap should interrupt
  an ongoing conversation.
- Server-side VAD is not speaker identification: a TV or another person may
  keep the session active. Measure this limitation; do not claim perfect silence
  detection.
- Preserve authored expressions, painter order, eyelid masking, local behavior
  and real-time responsiveness. Never silently accept malformed protocol data
  or fabricate a reaction after an error.
- WSS must validate certificates. Do not log device tokens, Wi-Fi credentials,
  raw audio or transcripts by default. Local PoC credentials embedded in
  firmware are not protected against physical extraction.

## Phase 1 — Make the single-pet path real

**Outcome:** one pet can hear a real sentence and produce a real, non-verbal
server reaction without degrading its local behavior.

### 1. Real speech recognition

- [ ] Configure the local server to use Faster-Whisper instead of stub ASR;
      keep the LLM stub initially. Do not embed provider credentials in firmware.
- [ ] Verify actual microphone PCM, speech boundaries, pre-roll and transcripts
      with several short and longer sentences. Check latency and missed words.
- [ ] Check silence, background noise, music and nearby speech; tune server VAD
      only as needed. Do not add device-side neural processing unless necessary.
- [ ] Offer a deliberate local way to inspect test transcripts, with a clear
      privacy warning. Do not enable transcript logging by default.
- [ ] Repeat wake → speech → 60 seconds without detected speech → release →
      wake again. Confirm LED indication and no spoken response.

### 2. Real interpretation

- [ ] Configure one real LLM provider and ask it for the existing strict
      reaction JSON. Keep model/provider selection server-side.
- [ ] Verify that the reaction responds meaningfully to different sentences
      and current pet state, without generating a spoken reply.
- [ ] Test invalid JSON, unsupported values, timeouts and provider failures.
      Reject failures visibly; never silently accept or invent a reaction.

### 3. Apply reactions on the device

See [Pet behavior API and LLM tool-call plan](pet-tool-api-plan.md) for the
proposed semantic device interface, native model tools and acknowledgment path.

- [ ] Validate incoming `pet.reaction` messages on the firmware side and map
      supported emotions, intensity and duration to existing face, LED, servo
      and procedural-sound policies. Today the firmware only logs receipt.
- [ ] Define priorities and interruption/expiry behavior so reactions do not
      break sleep, local touch, transitions, microphone ownership or safety.
- [ ] Test each supported cue, including unsupported/malformed responses and
      session closure while a reaction is active.

**Exit:** one real sentence produces a suitable visible/non-verbal response on
hardware; silence and connection loss release the session; the user accepts the
face responsiveness. Document what was measured and any remaining limitations.

## Phase 2 — Reliability, performance and privacy

**Outcome:** a single pet is dependable enough for extended local use.

- [ ] Measure the current renderer and memory on the same face animation in
      pet-only, WakeNet idle and active PCM-streaming modes. Record actual
      render cadence, worst visible stalls, internal-heap headroom and stack
      watermarks. Agree on acceptable visual performance with the user before
      making further renderer changes.
- [ ] Investigate false head-pet events separately: compare untouched idle with
      and without servo movement, then validate real strokes. See Obsidian
      ticket `STACKCHAN-017`; do not guess at a filter that breaks real petting.
- [ ] Exercise server unavailable, WSS disconnect, bad certificate, revoked
      token, stalled audio, missed heartbeats, device reboot and microphone
      open/close errors. The red session indicator must reflect microphone
      ownership, including error paths.
- [ ] Test long speech, multiple turns, overlapping provider work and two
      sessions concurrently. Keep queues and buffers bounded and ensure slow
      provider calls cannot block heartbeat or session closure.
- [ ] Make revocation and provider cancellation behavior explicit and test it;
      do not assume an in-flight ASR/LLM operation stops immediately.
- [ ] Decide transcript retention, deletion and access policy. Current SQLite
      storage is persistent and is not an approved production privacy policy.
- [ ] Check idle and active power/heat, crash recovery and long-running heap
      stability. Keep the device's local behaviors usable when offline.

**Exit:** repeatable hardware and failure tests pass, the session never remains
open merely because the server disappeared, and remaining VAD limitations are
documented. A conversation can continue beyond a minute while speech continues.

## Phase 3 — Two pets and social behavior

**Outcome:** two physical pets retain independent state and can exchange safe,
non-verbal interactions.

- [ ] Provision two different identities in the same household; verify token,
      state and session isolation and persistence across server restarts.
- [ ] Connect both physical devices and deliver a directed intent through the
      existing household-scoped relay. Implement and validate firmware handling.
- [ ] Specify delivery semantics before adding offline queues: expiry/TTL,
      duplicate handling, disconnects and whether missed interactions are
      discarded. Prevent cross-household delivery.
- [ ] Add spontaneous pet-to-pet behavior only after directed relay works.
      Start with a small, state-driven rule set; enforce cooldowns, bounded
      rates, sleep/quiet periods and safety priorities.
- [ ] Verify that speech or interaction with one pet does not overwrite the
      other's state or make either pet speak.

**Exit:** two pets can independently respond to a person and exchange at least
one directed interaction; spontaneous behavior is bounded and testable.

## Phase 4 — Supervised pairing and deployment

**Outcome:** remove manual PoC provisioning without weakening identity or
exposing the server prematurely.

- [ ] Finish owner account/session lifecycle and household authorization;
      implement login throttling and other abuse protections.
- [ ] Design and implement mobile-supervised device pairing with a physical,
      time-limited pairing action, proof of device identity and confidential
      transport. Review the existing P-256 experiment before reusing it.
- [ ] Provision distinct, revocable, long-lived pet credentials; support device
      listing, removal and recovery from interrupted/lost pairing responses.
- [ ] Decide and implement device credential storage appropriate for the threat
      model. The current embedded secrets are extractable; irreversible security
      eFuses require separate review and explicit approval.
- [ ] Deploy TLS with a maintainable certificate, hostname and renewal strategy.
      Device certificate verification remains mandatory; no plaintext fallback.
- [ ] Add rate limits, bounded resource use, operational monitoring, backup and
      restore, database migration and a documented deployment/recovery process.
- [ ] Security-review authentication, household isolation, revocation,
      transcript access, logging and protocol validation before public exposure.

**Exit:** an owner can securely pair and revoke two pets without manual secret
injection; an external security/deployment review has no unresolved blockers.

## Phase 5 — Final validation and technical specification

- [ ] Run full host/server suites and repeat end-to-end hardware tests for both
      pets. Include extended idle, long conversation, outages, reboots and
      simultaneous activity, plus visual/performance acceptance.
- [ ] Record tested firmware/server versions, resource measurements, provider
      configuration, known limits and recovery steps.
- [ ] Write the requested full technical specification **after implementation**:
      architecture and trust boundaries, protocol and message schemas, state
      machines, audio flow, behavior priorities, provisioning, security/privacy,
      deployment, resource budgets and test evidence.

## Immediate next action

Implement the first typed, bounded firmware expression interface, then connect
it to a deterministic server command. Follow the
[tool-call plan](pet-tool-api-plan.md) before adding native LLM tool calls.
