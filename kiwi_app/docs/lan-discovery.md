# Experimental phone LAN discovery

Status: **supervised prototype**. A physical Android phone advertised a WSS
listener with a disposable DNS-SAN certificate. A LAN client verified that
identity and connected; wrong-hostname and untrusted-CA handshakes failed before
application data. A separate opt-in Kiwi resolver then discovered the phone and
completed an authenticated WSS hello on hardware; it rediscovered the phone
after the app was restarted. Device-side negative TLS tests, DHCP rebinding,
and stable identity provisioning remain open. The default build continues using
the configured IP, and the test setup preserved a manual rollback.

## Contract

When built with `--dart-define=KIWI_DYNAMIC_DISCOVERY=true`, the Android app
requires a configured **DNS certificate identity** (not an IP literal) and
matching trust anchor. It locates the default network's private IPv4 Wi-Fi
address, verifies the configured TLS certificate against the configured CA and
identity, binds the authenticated `/v1/pet` WSS host to that address, then
registers the DNS-SD service `_kiwi-pet._tcp.` using Android NSD. The service
instance name `Kiwi-Companion` is for discovery only; Android may rename it to
resolve a collision. The registration contains the port and no TXT credentials.
The listener still requires the existing per-pet bearer token.

IP address and NSD advertisements are untrusted routing data. Kiwi must verify
an independently provisioned CA and expected DNS identity, even when connecting
to the discovered IP, before sending the bearer credential. Never derive the
expected identity or CA from the advertisement, skip TLS verification, or use
the legacy unauthenticated BLE handshake to transfer credentials. The Kiwi
prototype uses ESP-IDF's `esp_transport_ssl_set_common_name`; a positive
connection succeeded on hardware, but wrong-name, wrong-CA and rogue-service
rejection still require real-device validation. A service announcement or registration success is not proof of a pet
connection. Spoofed advertisements can still cause denial of service.

The host withdraws its advertisement and closes the old listener before
rebinding after a network change. If no private default Wi-Fi address exists,
it stops advertising and waits for network changes. It stops with the app on
backgrounding, and registration failure must not expose a partial service.
Android versions before API 33 cannot associate an NSD registration with one
specific network using `NsdServiceInfo.setNetwork`; no secrets are advertised.
Local multicast, router configuration, Wi-Fi band bridging, client isolation,
Android permissions, and concurrent network/lifecycle changes require physical
testing. This is not an authenticated pairing protocol.

## Migration and rollback

1. Prepare and verify a new phone certificate containing the stable DNS SAN;
   do not embed the certificate private key, pet token or CA key in source.
2. Separately provision the matching CA, expected identity and discovery
   implementation on Kiwi through a reviewed supervised process. This cannot
   be completed by the legacy BLE handshake.
3. Build the opt-in phone image and test on the same private LAN. A production
   enrollment and user-facing switch do not yet exist.
4. Preserve the working IP-specific certificate, app settings and firmware.
   Turn off the build flag and restore the prior setup for manual rollback;
   no automatic desktop-server fallback is introduced.

The test-only phone profile must have a configured `serverHostname` matching
its new DNS SAN; the dynamically selected listen address is never treated as
its certificate identity. Do not overwrite a working device configuration until
end-to-end TLS, failure behavior and rollback have been tested on hardware.
