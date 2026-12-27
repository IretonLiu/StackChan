# Kiwi companion UX — proposed build plan

Status: **first Android slice implemented and positively tested by the user**. The phone-only 404/reconnection hero, connection-focused Home, practical Model overview, capability-gated happy/alert requests and compact last-reported pet state are in the prototype. Two initial physical taps returned `busy` while Kiwi was asleep; the user subsequently tried the interaction and confirmed it worked. The physical phone displayed an authenticated `awake` report after reconnect. Automated tests cover hero reconnection, interruption and reduced motion, but the user has not yet reviewed the animation on physical disconnect/reconnect. Further state, cancellation and reliability validation remains. Preserve the established style guide and continue the broader UX plan below.

## Immersive home revision

The user approved the [immersive home study](https://www.figma.com/design/MXXUUoTMF6vOjnUljua9Lb/Untitled?node-id=10-2). The Flutter revision presents the hero as a full-screen stage, with an on-demand menu for Interact, Pet State, Model and Settings; hero touch still requests a physical expression, and the 404 animation remains phone-only. The model and existing phone-host controls remain reachable. Analyzer and 183 tests pass (11 skipped). Following explicit user approval, the isolated supervised APK candidate was installed in place after verifying the installed APK and matching debug signing certificates; the previous APK was backed up privately and app data was retained. The phone showed the Model page and a connected Kiwi after installation. User validation of the immersive home and menu remains pending.

## Product direction

Kiwi is a pet companion, a way to interact with the physical pet, and a central control room. The app should make the pet emotionally prominent while progressively revealing real state, interactions, and technical detail. Keep the established monochrome, sharp tactical/neo-brutalist visual language, generous negative space, and the large Kiwi hero. See the existing [home concept](https://www.figma.com/design/MXXUUoTMF6vOjnUljua9Lb/Untitled?node-id=3-2) and [model concept](https://www.figma.com/design/MXXUUoTMF6vOjnUljua9Lb/Untitled?node-id=4-51).

## Guardrails

- Never manufacture pet, recording, model health, or playback state. Distinguish unknown, stale, reported and inferred; show action acceptance separately from confirmed completion.
- Kiwi retains authority over wake, recording indication, microphone/speaker ownership, sleep and physical safety. Check capabilities before offering device actions.
- Discovery provides routing, not identity. Preserve independently provisioned CA and DNS identity verification before sending credentials; never offer a TLS bypass. No automatic desktop-server fallback; retain explicit compatibility rollbacks.
- Today the phone host stops when the app is backgrounded. Secure production enrollment, model distribution, complete chat history and app-origin chat are not finished. Do not present them as complete.
- Recognition and TTS run on the phone; the configured model calls use OpenRouter. Explain the actual data boundary and existing persistent recognized-transcript logging. Do not add transcript retention, deletion, or disclosure changes silently.
- Keep interaction accessible: labels in addition to color, touch targets, screen-reader semantics, text scaling, reduced motion, and graceful narrow-screen layouts. Do not use decorative animation to imply a live microphone or a real model event.
- Coordinate pet-side state and action changes with the active firmware agent through Redline. Preserve uncommitted work and working settings.

## Phase 0 — settle the interaction design

**Outcome:** reviewed flows and a scoped first slice, not implementation.

1. Map current states and available events from the Android host and device protocol; inventory what is truly observable, including freshness and failure modes.
2. Design connected, starting, offline, unknown and needs-attention Home states; keep Kiwi's hero prominent. Design the connection-detail and recovery path.
3. Design Model with real pipeline roles, activity, local/cloud boundaries and last-turn timings; retain the matrix as secondary visual character. Make unavailable and stale states explicit.
4. Design a clear interaction entry point and both selected interaction modes: supported physical-pet actions/expressions and touch on the Kiwi hero. User direction: touching the on-screen Kiwi should directly trigger a supported physical-pet response when connected. Explore the specific gesture-to-action mapping, feedback and offline behavior.
5. Design conversation and controls at an appropriate level of detail; separate current functionality from future concepts.
6. Review Figma flows, copy and accessibility on Android-size screens. Preserve the existing visual style; UX, hierarchy, navigation and interactions may change.

**Exit:** user reviews key flows, navigation, gesture behavior and states. No claim that Figma concepts are implemented.

## Phase 1 — truthful pet-first home and connection recovery

**Outcome:** a useful companion screen backed by existing signals.

- Introduce an explicit presentation model for host starting/running/stopped/error; pet connected/waiting/unknown; and device reports where available. The prototype now shows last-reported awake/sleeping/waking/unknown and receipt time; offline reports are last-known, and a new authenticated session clears the prior snapshot until a fresh report arrives. `state_v1` sends an initial snapshot and changes, not periodic heartbeats, so elapsed time alone is not proof of staleness. Avoid treating host readiness as verified cloud or pet readiness.
- Replace legacy Bluetooth discovery as a primary Kiwi setup action; preserve any existing diagnostic/legacy path explicitly and do not imply it enrolls Pet Base.
- Show a concise next action, a connection-detail view, and context-aware recovery. Include the current foreground-only limitation and an honest unknown-cause path. Keep technical details available without exposing secrets.
- Make the phone app's pet hero a state-driven pixel-art stage: disconnected shows a shabby wooden **404** sign; upon a real authenticated connection the on-screen Kiwi jumps in and throws the sign away, then settles into the connected pose. This sign and entrance animation exist **only in the phone app**: do not render them on the physical Kiwi or send any device command to trigger them. The separate user-initiated hero touch interaction may request a supported physical-pet response. Draw the sign and any new Kiwi frames with crisp, unfiltered pixel edges in the established monochrome style. An initial sign study is [in Figma](https://www.figma.com/design/MXXUUoTMF6vOjnUljua9Lb/Untitled?node-id=7-2); it is a visual draft, not an app asset.
- Drive transitions only from actual session state, not discovery alone. Distinguish starting/unknown from disconnected in accessible text; provide a static connected/disconnected alternative for reduced motion. A connection lost during animation must immediately resolve to the correct state, and repeated callbacks must not repeatedly replay the entrance. On an initial already-connected render, use the settled pose; replay the entrance on a genuine disconnected-to-connected transition. Keep a non-animated text status and accessible touch interaction.
- Preserve the pet hero and accessible non-color status indicators.

**Exit:** widget and state-transition tests cover starting, connected, stopped, waiting, error, unknown and stale states; Android tests cover lifecycle/background and reconnection; physical testing verifies the displayed state against the device and phone. Keep manual test configuration reachable for supervised work.

## Phase 2 — practical model and processing room

**Outcome:** the Model page replaces placeholders with grounded information.

- Inventory the actual runtime configuration and event sources for local recognition, local TTS, speech-provider request, and independent action-provider request. Display configured identifiers and local/cloud locations, not assumed provider-selected models or unverified health.
- Show real current activity and failures when observable; show idle/unknown/unavailable explicitly. Keep the matrix secondary and avoid implying recording or inference without evidence.
- Provide a last-turn timeline from measured events: recognition, complete speech reply, action decision, first PCM, device-ready and playback milestones where instrumented. Show unavailable metrics honestly and distinguish parallel stages; record inserted silence if observable.
- Use bounded, in-memory diagnostic data by default; no new persistent sensitive logs. Offer details without prompts, transcript contents, credentials or audio.

**Exit:** tests cover parallel calls, late/cancelled events, error, unknown and stale activity; timings are tied to defined measurement points, and physical playback measurements are separately validated. Local model settings may remain read-only until safely configurable.

## Phase 3 — pet actions and on-screen touch

**Outcome:** two complementary, accessible interaction modes, delivered as small testable vertical slices.

### A. Supported physical-pet expressions/actions

- Inventory and validate the current phone/firmware intent contract and negotiated capabilities; offer only actions the connected pet actually supports. The existing phone session has a capability-gated `express` path for model-selected reactions and a separately handled `rest` path; it is not yet a public UI action interface. `pet.intent_result` reports `started`, `busy`, `invalid`, `unsupported`, `expired` or `duplicate`; `started` is acceptance, not proof of physical completion.
- Design a bounded app-origin command path through the existing authenticated session, including unique IDs, expiry, acknowledgement correlation, rate limits, cancellation/disconnect handling, and arbitration with concurrent speech and device-owned safety. Reuse the existing protocol rather than introducing a second unauthenticated channel. Coordinate any firmware contract changes before implementation.
- Provide a clear, capability-aware action surface. Show pending, accepted, failed, unsupported or unavailable using real responses; show completed only if a separate authoritative signal exists. Do not silently queue offline actions.

### B. Touching the on-screen Kiwi

First implemented interaction: tapping the hero requests the pet's `happy` expression when the authenticated session advertises `express`. The interface reports “Request sent,” “Kiwi accepted,” “Kiwi is busy,” or failure; it does not claim the pet displayed the expression based on `started`. A visible **HAPPY FACE** button performs the same action and provides a discoverable, accessible alternative; **ALERT FACE** requests `alert`. No stroke mapping is assumed in the first slice. Dedicated local touch animation remains to be designed.

- Design the hero as a tactile interaction surface with a discoverable hint and an equivalent accessible button/semantic action. User wants touch to directly trigger a physical-pet response when connected; confirm the proposed action mapping in design review.
- Apply exactly the same capability checks, safety, rate limits and truthful acknowledgement states as the action surface. A connected pet that lacks the necessary capability is unavailable for that interaction. Offline or local-only feedback must not imply Kiwi physically responded; do not silently queue touch actions.
- Define behavior for offline, unsupported, busy, rapid repeated input, screen readers and reduced motion. Keep the current pixel art and established visual language.

**Exit:** tests cover supported and unsupported capabilities, acknowledgements, expiry, disconnect, repeated gestures, concurrent speech, offline behavior and accessibility. Verify physical expressions/actions and gesture outcomes on real Kiwi, without claiming completion from acceptance. No retention changes without explicit approval.

## Phase 4 — conversation, settings and deeper pet state

**Outcome:** expand based on reviewed priorities and real device contracts.

- Conversation: distinguish currently persisted recognized transcripts from a complete two-sided history; design bounded access, retention and deletion only after explicit decisions. Do not invent unavailable past replies.
- Settings/control room: introduce safe, validated voice, personality, provider and model controls as supported. Show pending/current/error states and preserve rollback; protect keys and avoid arbitrary file/endpoint inputs in the normal UX.
- Pet state: coordinate firmware contracts for additional behavior, sleep or other signals, including timestamps, freshness, capabilities and acknowledgements. Design state views and interactions together.

**Exit:** each feature has reviewed privacy, security, accessibility and hardware acceptance tests; unsupported features are absent or unmistakably unavailable.

## Phase 5 — reliable setup and availability

**Outcome:** guided setup and predictable operation beyond the supervised prototype.

- Design reviewed secure enrollment, physical proof, certificate/identity provisioning, recovery and revocation with firmware owners; a Bluetooth advertisement or mDNS result is not authentication.
- Deliver and verify on-device models with storage, updates and recovery; avoid debug-only file paths.
- If approved, implement Android foreground-service hosting with visible notification, opt-in lifecycle and battery behavior. Until then, state the foreground-only limitation.
- Validate wrong CA/name, rogue advertisements, network changes, reconnect, audio handoff, interruption, lifecycle and restore on real devices. Preserve existing working identity and rollback paths.

**Exit:** separately reviewed security and privacy gates, end-to-end hardware tests, and user approval before claiming production readiness.

## Open product decisions

1. Which additional supported expressions/actions should be prominent, and should rest be included among them?
2. Confirm the proposed tap → `happy` mapping and determine whether later gestures should request other supported actions. Review offline, unsupported and local-feedback copy.
3. How should pet-state details be reached alongside the interactive hero?
4. Does Conversation deserve its own navigation destination? Candidate structure: Kiwi / Conversation / Model / Controls; review against actual use.
5. If app-origin text is added later, should replies display on the phone, be spoken by Kiwi, or offer a choice? What history should exist, for how long, and with what deletion/export controls? Preserve existing recognized-transcript logging until explicitly changed.
6. Is background availability desired, considering a persistent Android notification, battery use and platform constraints?

## Delivery approach

Work in the isolated Android worktree. First review the design and event inventory; build phases in small independently testable slices. Coordinate firmware-owned contracts with the parallel agent via the StackChan Redline board. Before any phone install, compare the new APK signing certificate with the installed app and known working build; never uninstall or clear data as a workaround. Do not touch private credentials, identity files, or backups.
