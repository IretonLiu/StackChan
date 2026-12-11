# Supervised Pet Server Provisioning — implementation design

Status: historical design and security assessment; see `kiwi-architecture-review.md`
for current implementation. No device credentials should be sent over the existing
BLE configuration characteristic yet.

## Existing code and constraints

- `app/lib/view/popup/select_blue_device.dart` discovers the device and initiates the existing app-side handshake. `app/lib/view/popup/device_wifi_config.dart` sends `setWifi`.
- `firmware/main/hal/hal_ble.cpp` handles `handshake`, `setWifi` and `getWifiStatus` in the full StackChan runtime.
- The existing GATT configuration characteristic in `firmware/main/hal/utils/bleprph/gatt_svr.c` does not declare encrypted or authenticated write requirements. Enabling NimBLE security does not by itself make this characteristic authenticated.
- The weak `secret_logic` implementation returns a constant handshake token. That default is not proof of device identity or authorization. Do not use it to protect pet bearer tokens.
- Minimal Pet Base currently excludes `hal_ble.cpp`, the existing setup app, and the network utilities. Its `StackChanBoard::StartNetwork()` intentionally does nothing. Enabling the old assistant runtime to get provisioning would also bring in unrelated behavior; instead extract the necessary capabilities behind Pet Base interfaces.
- The current board build has neither NVS encryption nor flash encryption enabled. NVS alone is not a hardware-protected secret store. Production credential-at-rest protection requires a separately reviewed provisioning/flash-encryption plan; enabling eFuses is irreversible and is not part of this change.
- The `kiwi-server` `/v1/pet` endpoint accepts bearer tokens and has an operator-only bootstrap CLI. Experimental accounts, household authorization and a pairing API exist, but secure physical-device provisioning is not complete. The old XiaoZhi endpoint has been removed.

## Decision: local PoC bootstrap (2026-11)

For the initial LAN proof of concept, phone and pet communicate via the Kiwi
server, not through a custom BLE provisioning channel. Each pet is registered
by an operator and receives unique credentials. The app discovers/selects
pets by MAC where useful, but MAC addresses are not authentication. Initial
Wi-Fi and endpoint settings are supplied through an ignored local firmware
configuration file; permanent mobile-supervised pairing remains future work.
Original StackChan setup UX can be reused later, but its constant handshake must
not be treated as an authentication mechanism. Do not embed a common secret in
the Android application. Normal pet images must not enable PoC Wi-Fi by default.

### Local Wi-Fi bootstrap

Copy `firmware/pet_configs/pet_firmware_base.defaults.local.example` to
`firmware/pet_configs/pet_firmware_base.defaults.local` and edit it locally.
The latter file is ignored by Git and is picked up by
`firmware/tools/pet_firmware_base.sh`. It enables an asynchronous station
connection with bounded retries; failure leaves local pet behavior running.
Remove the file to build the default offline image again. Use a 2.4 GHz network.
The configuration, generated `sdkconfig`, build logs and firmware binary may
contain the password: keep them private. This bootstrap is not encrypted at
rest, does not provision a server URL or token, and is not production pairing.

## Proposed trust boundaries

1. An authenticated mobile account is authorized for a household on the Kiwi server. Device IDs and MAC addresses alone do not authorize pairing.
2. The local device enters a short, explicitly user-initiated pairing window. Pairing requires a mutually authenticated, confidential channel with proof tied to that physical device and session. The existing constant handshake and open GATT characteristic are insufficient.
3. The server issues an expiring, single-use pairing authorization scoped to the household and device identity; redemption creates a high-entropy per-device bearer credential. Replays, other households, duplicate redemption, and expired requests are rejected.
4. The device receives its credential only inside the authenticated local channel, stores it without logging it, and connects over WSS with server certificate verification. The app may list, rotate and revoke devices; it must not retain or display device tokens after provisioning.
5. Failed or interrupted provisioning does not erase a working configuration. Unpairing/revocation must invalidate the current server session and disable reconnection with that credential.

## Minimal implementation sequence

1. Add persistent household/user authorization and server-side pairing-challenge lifecycle; test cross-household access, expiry, replay, revoke, and concurrent redemption. Do not expose anonymous device enrollment.
2. Design and implement the physical pairing proof and confidential BLE channel. Verify MITM resistance and platform support on the actual Android/iOS clients and device before sending credentials. Reuse UI/discovery where safe, not the constant handshake.
3. Extract a Pet Base setup service and safe storage interface. Integrate Wi-Fi credentials and configuration atomically, with bounded message sizes and explicit errors. Preserve face, wake word, audio, servo and LED lifecycles.
4. Add asynchronous Wi-Fi connectivity and a wake-triggered WSS handshake. Verify CA or certificate identity; never accept insecure certificates or silently downgrade to `ws://`. No audio until this connection is working.
5. Exercise reboots, invalid tokens, unavailable network/server, revoked devices, pairing interruption and secret-free logs. Use two devices to confirm household isolation.

## Operational prerequisites

A server hostname and TLS trust strategy are required for a real device connection. Until a mobile account and secure pairing channel exist, the local server CLI is strictly a development/operator bootstrap, not a safe substitute for the target pairing flow.
