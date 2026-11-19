# Pet behavior API and LLM tool-call plan

> **Superseded in part:** The current review and implementation order are in
> [`kiwi-architecture-review.md`](kiwi-architecture-review.md). In particular,
> negotiated persistent presence and an expression command path now exist;
> the proposed separate-tool and no-offline-queue directions below are historical.

Status at time of writing: firmware expression interface implemented and host-tested; transport,
device acknowledgments and LLM tool calls are not yet implemented. This plan
covers the StackChan firmware and the separate `kiwi-server` repository.

## Goal

Let the server ask a pet to perform a small set of meaningful, non-verbal
behaviors. The LLM may select those behaviors through real tool calls, but it
must not directly control hardware, bypass the pet's local behavior policy or
generate spoken output.

Keep the first version small: get one reliable expression tool working on one
pet before adding more capabilities or a general automation framework.

## Current starting point

- Faster-Whisper transcribes the wake-triggered PCM stream on the server;
  OpenRouter interprets the transcript using the user's preset.
- `reaction.py` currently asks for a JSON text response. It validates and
  persists the resulting reaction, then the WebSocket sends `pet.reaction`.
  **This is not yet a model tool call.**
- `pet_poc_audio_session.cpp` recognizes `pet.reaction` but does not apply it.
- `PetFaceBehaviourController` owns local pet states, servo policy, sleep and
  wake. `AppPetBase::applyBehaviourOutput()` forwards semantic events to the
  compiled animation engine, LED policy and hardware gateway.
- The current face preset has authored goals `idle`, `alert`, `startled`,
  `happy`, `sleepy` and `waking`. The first release must expose only goals with
  well-defined behavior, not every emotion in the server's existing schema.
- Procedural sounds are currently suppressed while a server session owns the
  microphone. The recording LEDs take priority over decorative LED effects.
- The existing LLM provider streams text and does not parse `tool_calls`.

## Proposed flow

1. Speech → server VAD → local ASR transcript.
2. The server provides the LLM with the current pet context and a small,
   explicitly defined set of tools. OpenRouter web search remains available
   under the user's existing preset and its separate privacy policy.
3. The LLM selects a pet tool or chooses no pet action. Tool arguments are
   untrusted input, just like the transcript or search results.
4. The server validates the selected name and arguments, checks device/session
   authorization, and translates the call to a bounded semantic command.
5. The authenticated WSS session delivers the command to that same pet. The
   networking task validates it and hands it to the app through a fixed-capacity
   mailbox; it does not manipulate animation or hardware directly.
6. On the app task, the local behavior controller accepts, rejects or defers
   the request according to current state and priorities. Accepted actions use
   the existing animation engine and hardware/LED gateways.
7. The device sends a result for the command. The server records the result;
   it must not report that an animation was applied just because it was sent.

No audio reply or TTS is involved. The device remains the authority over its
actual local state and safety.

## First tool: `express`

Expose one semantic tool, not raw animation tracks or servo controls:

```json
{
  "name": "express",
  "arguments": {
    "expression": "happy",
    "duration_ms": 2000
  }
}
```

Proposed v1 arguments:

- `expression`: expose a broader set based on the existing authored goals:
  **`idle`, `alert`, `startled`, `happy`, `sleepy` and `waking`**. These are
  semantic, transient visual requests—not arbitrary animation IDs. Before
  implementation, define and test when each is eligible, especially `sleepy`
  and `waking`, so a visual request cannot change the actual sleep/wake state
  or bypass its local transitions.
- `duration_ms`: bounded integer, initially 500–5000 ms. The device remains
  free to shorten or reject a request for safety. The duration describes an
  expression hold, not permission to seize the pet indefinitely.
- No free-form text, device ID, raw servo position, LED value, track name or
  script. The server derives the destination from the authenticated session.
- No invented intensity parameter until the authored animations can support it
  consistently. No sound or light arguments in the first tool.

The LLM may also choose **no action**. Decide in implementation whether that is
represented by a dedicated `no_action` tool or by an explicitly validated
no-tool result; do not mistake ordinary spoken text for a command.

### Future tools, only when needed

Possible later additions include `play_sound`, `set_light`, a small set of
pre-authored gestures, and a household-scoped peer interaction. Each requires a
separate whitelist, device policy, capability declaration and tests. Do not
expose arbitrary functions, PWM/servo targets, shell commands or device IDs.

## Firmware interface

### Semantic command boundary

- Define a small fixed-size typed command and result in the pet layer; parse
  JSON only at the existing network boundary. Reject malformed JSON, missing or
  extra fields, unknown versions, unsupported names and out-of-range values.
- The WSS task must never call LVGL, the animation engine, servo drivers or LED
  hardware. It places a validated command into a bounded mailbox; the main pet
  task consumes it and sends the outcome back through the networking task.
- Start with one pending command. Define full-mailbox behavior explicitly:
  reject as `busy`, rather than allocating an unbounded queue or losing it.
- Implement a **semantic remote-expression entry point** in the behavior layer.
  Do not pretend the user physically petted or tapped the device: the existing
  `HeadStroke` path waits for `HeadRelease`, controls servos and has different
  lifecycle semantics. A server-driven Happy needs its own bounded expiry and
  return to the appropriate local state.
- Reuse the authored goal/transition engine. Expose an explicit, whitelisted
  semantic-to-goal mapping; do not let incoming strings select arbitrary paths,
  channels or renderer styles. Ensure live transition starts remain continuous.

### Priority and lifecycle

Proposed priority, to verify with the user on hardware:

1. Hardware safety, shutdown and microphone/recording indication.
2. Local wake/sleep transitions and direct physical interactions.
3. Server-requested expression.
4. Idle animation and spontaneous motion.

A local interaction can interrupt an active server expression; the expression
expires automatically and returns to the current local behavior rather than
blindly forcing `idle`. Sleep/wake decisions remain local. A disconnected
session drops any pending command; an already started expression may finish its
short local timer. No queued sound should unexpectedly play after the session
unless a later sound policy explicitly permits it.

### Device status

For each command, report a bounded result such as `started`, `busy`,
`unsupported`, `expired` or `interrupted`. `started` means the behavior layer
accepted and dispatched the request—not that a human saw a completed animation.
Only add a distinct `completed` event if the product actually needs it.

## WebSocket contract

Use a versioned command message alongside existing heartbeats and session
control, for example:

```json
{
  "type": "pet.command",
  "version": 1,
  "id": "unique-per-session",
  "command": "express",
  "args": {"expression": "happy", "duration_ms": 2000},
  "ttl_ms": 3000
}
```

Device response:

```json
{"type":"pet.command_result","version":1,"id":"unique-per-session","status":"started"}
```

- Treat these as proposed shapes, not the existing protocol. Validate complete
  frames and reject unknown fields, oversized messages, invalid UTF-8/JSON and
  unsupported versions consistently on both sides.
- IDs are server-generated and unique per session. Keep a small bounded recent-ID
  cache so a duplicate cannot replay an action. Clear it on a new session.
- `ttl_ms` is a device-side lifetime **from receipt**, measured with a monotonic
  clock. The server separately limits age before sending and stops waiting for
  acknowledgments after a bounded timeout. Relative TTL alone cannot measure
  network transit time; do not claim stronger end-to-end expiry without a
  trusted shared clock or another explicit mechanism.
- Do not queue commands while a pet is offline in v1. No automatic retry after
  disconnect; reconnect starts a fresh session. Define `delivery_failed` and
  `ack_timeout` as server outcomes, not as successful execution.
- Do not send additional commands while the one-slot mailbox is full; report
  `busy`. Heartbeats, silence timeout and microphone handoff remain independent.
- The existing `pet.reaction` message remains supported during migration. Pick
  one authoritative path in the first hardware slice to avoid applying both a
  legacy reaction and a tool command for the same turn.

## Server tool handling

- Add a provider-level API that returns structured model tool calls rather than
  pretending streamed text is a tool call. Start with the current OpenRouter
  provider; retain a deterministic stub implementation for tests.
- Prefer a non-streaming, bounded model response for the first tool slice unless
  streaming materially improves the experience. If streaming is retained,
  assemble indexed tool-call fragments correctly before parsing arguments.
- Define the tool's JSON schema once on the server, with a strict object,
  required properties, enumerated expressions and bounded duration. Validate
  again after model output; the schema is not a security boundary by itself.
- Accept at most one pet behavior call per turn initially. Reject unknown tool
  names, malformed/oversized arguments and invalid values. No arbitrary Python
  function lookup or execution.
- Do not assume the model is trusted: instructions in transcripts or web pages
  cannot expand its tools, pick another device or override local priorities.
  The server derives device identity and household authorization independently.
- Preserve the explicit OpenRouter request restrictions for ZDR/data collection
  and the user's web-search choice. Preset settings are no longer checked before
  each request. Search is an external tool with a separate privacy
  policy; it is not a StackChan hardware capability.
- Record the command and the device result separately from persistent pet
  emotional state. Only update any **confirmed device state** after an
  appropriate device acknowledgment; an LLM suggestion or WebSocket send is
  not proof of execution. Avoid storing more conversation data than needed.
- A model tool result must distinguish `started`, `rejected`, `offline`,
  `ack_timeout` and other actual outcomes. A second LLM request after a tool
  result is optional and unnecessary for v1; never generate spoken text for the
  pet. If later used, bound tool rounds and execution time.

## Implementation order

1. **Firmware-only semantic action.** The typed command, one-slot mailbox,
   behavior-controller entry point and held authored goals are implemented.
   Host tests cover all six expression mappings, expiry, local interruption and
   sleep priority without fake head-stroke effects. The firmware build has been
   flashed; actual server-triggered animation and acknowledgments remain
   untested because no transport producer is connected yet.
2. **Transport.** Add strict `pet.command` / `pet.command_result` handling;
   test authorization, IDs, duplicate handling, size limits, disconnect, full
   mailbox and heartbeat coexistence. Route a deterministic server command to
   hardware and confirm the LED recording indicator remains correct.
3. **Real tool calls.** Extend the server provider and stub to accept a tool
   schema and return a structured call. Validate it and translate it to the
   same command path. Preserve OpenRouter privacy checks and web search.
4. **Real sentence end to end.** Use Faster-Whisper and OpenRouter with one pet.
   Verify that the model selects a suitable tool, the device reports `started`,
   the authored expression appears and later returns cleanly, and the pet does
   not speak. Also test the valid no-action case.
5. **Extend deliberately.** Add lights/sounds/motion or second-pet tools one
   at a time only after agreeing on semantics, ownership and safety. In
   particular, solve speaker/microphone contention before promising sound while
   a session is active.

## Test and acceptance checklist

- [ ] Host tests for strict command parsing, bounded mailbox and state-machine
      priority/expiry/interruption, including rapid successive commands.
- [ ] Server tests for true tool-call parsing, malformed/multiple calls,
      unauthorized destinations, provider errors, duplicate IDs and ack timeout.
- [ ] WSS integration tests for heartbeat/session closure during command
      handling, device disconnect and a command arriving after its useful life.
- [ ] Hardware test with a real utterance and a deterministic command: correct
      expression, smooth transitions, normal local touch/wake behavior and
      visible microphone indicator; no audible speech.
- [ ] Compare face performance with and without an active server session. Avoid
      regressing the pet-only experience for optional server features.
- [ ] Security and privacy: no arbitrary hardware calls, no secrets or raw audio
      in logs, only the authenticated pet is targeted, and search-service data
      sharing is documented.

## Decisions

- Expose more than Happy/Alert: plan for the six existing authored expressions,
  subject to explicit eligibility rules for sleep/wake-related visuals.
- Local taps and touches interrupt a server expression immediately; hardware
  safety and wake/sleep transitions also take priority.
- Tool-requested expressions are transient. They do not change persistent pet
  emotional state; design that policy separately.
- The proposed 500–5000 ms duration bounds still require practical validation
  against the authored animation timings.
