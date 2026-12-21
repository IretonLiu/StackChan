# Experimental phone discovery for Pet Base

Status: **supervised development prototype**. On 2026-12-20, an isolated test
firmware and temporary CA/DNS-SAN identity were flashed to a physical pet and
phone. The pet discovered the phone and received an authenticated WSS hello;
it also rediscovered and reconnected after the phone app was force-stopped and
restarted. A configured-port mismatch correctly rejected the phone before
connection. Host policy tests and ESP-IDF builds also pass. The prior full flash
was independently read twice and retained for rollback; the phone's saved
settings were not changed by the temporary app. This does not yet validate wrong
CA/name rejection on ESP hardware, DHCP changes, or reliable spoken turns.

By default `CONFIG_PET_POC_MDNS_DISCOVERY` is disabled; the existing configured
host remains in use. The opt-in mode queries `_kiwi-pet._tcp` for at most two
seconds and considers at most four distinct IPv4 candidates on the pet's Wi-Fi
station subnet. Candidates must be RFC1918 unicast, not the pet's own address,
and must advertise the configured server port. Each connection attempt chooses
one candidate, rotating across retries. No candidate means no connection; it
never silently falls back to the configured IP or a desktop backend. The app's
existing retry scheduler controls subsequent attempts.

The opt-in test configuration also has `CONFIG_PET_POC_SPEAKER_VOLUME`
(default 70, maximum 85) for supervised loudness checks. It affects every
speaker sound, including local wake cues. In the minimal Pet Base image this
compile-time value is always applied at boot; a persisted `audio/output_volume`
setting is not loaded. Do not stack it with other experimental device or phone
gain without coordinating and conducting a cautious acoustic test.

mDNS supplies **untrusted routing information**, never a server identity or
credential. `CONFIG_PET_POC_SERVER_TLS_NAME` is a separately provisioned DNS
identity; malformed names and IP literals fail closed. The TLS transport checks
that name against the provisioned CA independently of the discovered IP using
`esp_transport_ssl_set_common_name`. The WebSocket transport establishes its
TLS parent before sending its authorization header. The WebSocket log tag is
restricted to warning or higher because ESP-IDF can log auth headers at DEBUG.
DNS records and service instance names do not confer trust. An attacker can
still deny service with multicast traffic or incorrect announcements.

The phone must use the same expected DNS identity in its certificate and must
advertise the configured port. No credential, CA key or private key belongs in
an mDNS record or source control. Current local BLE setup is not an authenticated
credential-provisioning mechanism. Preserve the working static-IP firmware,
certificate, token and a verified rollback before any supervised test.

## Before a production cutover

- Coordinate with the other firmware agent and reconcile their uncommitted
  changes; this work was intentionally built in a separate worktree.
- Install a separate private DNS-SAN phone certificate and matching trust anchor
  under an explicitly supervised test configuration; preserve current identity.
- The positive ESP certificate/hostname path reached an authenticated hello.
  Test wrong CA, wrong name and rogue mDNS advertisement on hardware. Confirm
  no token reaches a peer before verified TLS and secrets are absent from logs.
- Test discovery for DHCP changes, Wi-Fi reconnect, phone app background/return,
  multiple/stale advertisements, client isolation, multicast loss, and port
  mismatch; observe bounded retries, memory and stack headroom.
- Test merging with active firmware work, restore the prior configuration and
  confirm rollback on hardware. mDNS discovery is not secure pairing.
