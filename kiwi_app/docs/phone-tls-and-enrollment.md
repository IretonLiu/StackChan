# Private phone-to-Kiwi connection

## Scope

This is a private setup for one known pet and one phone. The firmware is not being publicly distributed. Use the existing device protocol; do not add an account system, BLE pairing protocol, public discovery service or automatic server fallback for this stage.

## Simple setup

1. Give the phone a stable private-network address or a hostname that Kiwi can actually resolve.
2. Provide a TLS certificate for that hostname (or an IP subjectAltName for an IP address). Keep its private key in app-private storage. A normal PEM key is adequate for this private prototype; it is not a non-exportable Android Keystore key.
3. Configure the phone host with the matching certificate and key, the CA certificate and a pet-specific token. The current manual test UI accepts app-readable file paths and stores its configuration using protected storage.
4. In a separate, supervised firmware build, configure the same hostname, port, CA and token using the existing ignored local configuration mechanism. Keep those local files and the resulting image private. Do not edit or erase the working device configuration until a test and rollback are ready.
5. Start the phone host explicitly and verify the connection. Kiwi continues to control wake, recording indication, microphone and speaker ownership, sleep and safety. The phone runs ASR and TTS locally and uses the approved OpenRouter preset.

This retains the existing certificate- and hostname-verified WSS connection and token authentication; it does not require building a new enrollment system. No production identity is generated, exported or installed by these instructions.

## What the current check does

Before starting the test host, the app runs a local TLS handshake against the configured CA and hostname. It catches a wrong CA, hostname or key before reading provider credentials. Automated coverage also verifies that an untrusted CA and a mismatched DNS identity are rejected, that TLS connections require the configured bearer token, that unauthenticated or wrong-token upgrades are refused, and that NSD rejects stale/non-private endpoint advertisements. `integration_test/phone_identity_test.dart` adds on-device untrusted-CA, IP-literal/hostname, wrong-token and unauthenticated checks. This does not check DNS or prove that the physical pet accepts the certificate chain; ESP TLS behavior, including the earlier authority-key-identifier error, and physical rogue-advertisement/DHCP-change tests still need real-device validation.

The current host is foreground-only, and non-speech actions and conversation history are incomplete. Model files, TLS identity and endpoint configuration still require manual setup. The phone does not automatically route back to IBN-5100.

## Before switching the pet

- Test the certificate chain, hostname, token and connection on Kiwi without bypassing verification.
- Verify microphone/speaker handoff, interruption, sleep and reconnection on hardware.
- Preserve the current server, working firmware configuration, credentials and retained transcripts; verify backups and restore before a deliberate cutover. The existing server is available for a manual rollback, not automatic fallback.
