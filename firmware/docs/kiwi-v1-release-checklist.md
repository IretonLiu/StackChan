# Kiwi v1 hosted release checklist

Status: **in progress; not approved for public hosting**. This checklist tracks
what must be established before calling the current pet/server system a hosted
production release. It is not a security certification or a deployment guide.
The pet is non-verbal; reminders and other practical applications are later work.

## First cleanup slice

- [x] Remove the legacy XiaoZhi spoken-audio service, TTS providers and scripts,
  remote audio ASR provider, and obsolete Opus pet protocol. Keep local
  procedural device sounds and the current Faster-Whisper/OpenRouter path.
- [x] Require negotiated wire protocol 2, reject older or unnegotiated sessions,
  and keep audio upload limited to wake-triggered streams.
- [x] Hosted mode rejects cleartext transport and unexpected hosts, requires
  explicit real providers and a named OpenRouter preset, and disables the
  deterministic expression test. Proxy trust remains an operator responsibility.
- [x] Reject insecure SQLite file permissions in hosted mode; bound per-process
  login attempts and password-hashing concurrency, PCM frame rates, peer count,
  peer-rate entries, stalled peer sends and local ASR admission. Cancelled native
  inference keeps its model lock until the underlying thread actually exits.
- [x] Prevent stale reactions from a previous wake session reaching a new one.
- [x] Preserve current transcript retention: reaction transcripts remain stored
  indefinitely; no old data was deleted. Ignored/rest turns retain their prior
  behavior. This is a deliberate policy choice, not a production retention plan.

## Blocking production work

- [ ] Establish a deployment-specific threat model and independent security
  review, including TLS termination, trusted proxy IPs and headers, hostnames,
  device and user credential lifecycle, logging and incident response. The local
  PoC CA lacks an Authority Key Identifier and fails Python's strict X.509 mode;
  use a standards-compliant production PKI rather than relaxing verification.
- [ ] Implement and verify authenticated physical-device provisioning and
  secure credential storage. The LAN PoC embeds extractable credentials in
  firmware/build artifacts; it is not a production provisioning mechanism.
- [ ] Add edge request-size, connection and distributed abuse limits; verify
  behavior behind the actual hosting platform and trusted proxy. Existing app
  limits are per-process defense in depth, not a distributed security boundary.
- [ ] Design durable wake/idempotency and command outcomes across process
  restarts, and a single source of truth for connection ownership before adding
  workers or replicas. The current relay and wake cache are in-process only.
- [ ] Specify and implement secure storage, backups, restore tests, access and
  deletion/export procedures, and disk-capacity monitoring for the chosen
  indefinite transcript policy. No silent deletion of existing data.
- [ ] Verify account lifecycle, rate limits at the edge, credential rotation,
  revocation, password recovery and administrative operations; the current
  account and pairing implementations are experimental.
- [ ] Document and validate the operator-managed OpenRouter preset, including
  tool and caching choices, without adding per-turn verification. Keep explicit
  `zdr: true` and `data_collection: deny`; search has a separate data policy.
- [ ] Establish deployment, versioning, rollback, migration and monitoring
  procedures, including alerting for dropped turns, audio faults, repeated
  reconnects, expired commands and provider failures without logging transcripts.
- [ ] Hardware-test release candidates for wake/voice/silence, repeated wake,
  sleep/wake, screen/LED safety, session longer than two minutes, Wi-Fi and server
  interruption, device revocation, queue overload and state reconciliation.
- [ ] Load-test realistic concurrent pets and recording sessions against the
  actual host. State and wake acknowledgement are not proof of physical state.
- [ ] Produce the full technical specification after implementation and tests.

The optional local streaming-ASR implementation remains shadow-only until
validated against representative consented device audio, especially initial words
and negation. The live DeepSeek preset must not be changed for pet transcripts
without approval. Parallel renderer, shape-schema and Kiwi Studio work is outside
this cleanup slice and must not be overwritten.
