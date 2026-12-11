#!/usr/bin/env bash
# Android localhost-only TLS protocol test. Replaces the installed debug build
# during the test; it never uses a production token or certificate.
set -euo pipefail
if [[ $# != 1 || ! $1 =~ ^[A-Za-z0-9._:-]+$ ]]; then
  echo 'Usage: tools/test_android_host.sh <adb-device-serial>' >&2
  exit 2
fi
serial=$1
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d /tmp/kiwi-android-wss.XXXXXX)
remote="/data/local/tmp/kiwi-wss-test-$$"
cleanup() {
  adb -s "$serial" shell rm -f "$remote-cert.pem" "$remote-key.pem" >/dev/null 2>&1 || true
  if [[ -f "$tmp/preview.apk" ]]; then
    if ! adb -s "$serial" install -r "$tmp/preview.apk" >/dev/null; then
      echo 'WARNING: could not restore the normal debug app; reinstall it manually.' >&2
    else
      adb -s "$serial" shell monkey -p com.example.kiwi_companion 1 >/dev/null 2>&1 || true
    fi
    cp "$tmp/preview.apk" "$root/build/app/outputs/flutter-apk/app-debug.apk" || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT
umask 077
(cd "$root" && XDG_CONFIG_HOME="$HOME/.local/share/kiwi-flutter-config" \
  ANDROID_HOME="$HOME/.local/share/kiwi-android-sdk" \
  ANDROID_SDK_ROOT="$HOME/.local/share/kiwi-android-sdk" flutter build apk --debug)
cp "$root/build/app/outputs/flutter-apk/app-debug.apk" "$tmp/preview.apk"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp/key.pem" -out "$tmp/cert.pem" \
  -days 1 -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
adb -s "$serial" push "$tmp/cert.pem" "$remote-cert.pem" >/dev/null
adb -s "$serial" push "$tmp/key.pem" "$remote-key.pem" >/dev/null
# The files are synthetic, localhost-only and deleted after testing. Android's
# app sandbox must be able to read them during instrumentation.
adb -s "$serial" shell chmod 644 "$remote-cert.pem" "$remote-key.pem"
cd "$root"
# Do not uninstall the app or delete its data on teardown. DDS is required by
# current Flutter's custom golden-comparator VM-service stream.
XDG_CONFIG_HOME="$HOME/.local/share/kiwi-flutter-config" \
ANDROID_HOME="$HOME/.local/share/kiwi-android-sdk" \
ANDROID_SDK_ROOT="$HOME/.local/share/kiwi-android-sdk" \
flutter test --no-uninstall integration_test/pet_wss_integration_test.dart -d "$serial" \
  --dart-define="KIWI_TEST_CERT=$remote-cert.pem" --dart-define="KIWI_TEST_KEY=$remote-key.pem"
