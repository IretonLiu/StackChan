#!/usr/bin/env bash
# On-phone local VAD/ASR/TTS test with public fixtures. Copies only public test
# audio and model files; it never uses a production token, key or recording.
set -euo pipefail
if [[ $# != 5 || ! $1 =~ ^[A-Za-z0-9._:-]+$ ]]; then
  echo 'Usage: tools/test_android_audio.sh <adb-serial> <asr-dir> <vad-onnx> <tts-dir> <public-16k-pcm>' >&2
  exit 2
fi
serial=$1
asr_dir=$(realpath "$2")
vad_model=$(realpath "$3")
tts_dir=$(realpath "$4")
sample=$(realpath "$5")
root=$(cd "$(dirname "$0")/.." && pwd)
remote="/data/local/tmp/kiwi-audio-test-$$"
tmp=$(mktemp -d)
full_pipeline=${KIWI_ANDROID_FULL_PIPELINE:-0}
adb() { command adb -s "$serial" "$@"; }
cleanup() {
  adb shell rm -rf "$remote" >/dev/null 2>&1 || true
  if [[ $full_pipeline == 1 && -f "$tmp/preview.apk" ]]; then
    if ! adb install -r "$tmp/preview.apk" >/dev/null; then
      echo 'WARNING: could not restore the normal debug app; reinstall it manually.' >&2
    else
      adb shell monkey -p com.example.kiwi_companion 1 >/dev/null 2>&1 || true
    fi
    cp "$tmp/preview.apk" "$root/build/app/outputs/flutter-apk/app-debug.apk" || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

for required in \
  "$asr_dir/encoder-epoch-99-avg-1.int8.onnx" \
  "$asr_dir/decoder-epoch-99-avg-1.int8.onnx" \
  "$asr_dir/joiner-epoch-99-avg-1.int8.onnx" \
  "$asr_dir/tokens.txt" \
  "$vad_model" \
  "$tts_dir/${KIWI_TTS_MODEL_FILE:-model.onnx}" "$tts_dir/voices.bin" "$tts_dir/tokens.txt" \
  "$tts_dir/lexicon-gb-en.txt" "$sample"; do
  [[ -f $required ]] || { echo "Missing required test file: $required" >&2; exit 2; }
done

# The app sandbox needs read access to this temporary fixture directory only.
adb shell mkdir -p "$remote/asr" "$remote/tts"
adb push "$sample" "$remote/sample.pcm" >/dev/null
adb push "$vad_model" "$remote/silero_vad.onnx" >/dev/null
for name in encoder-epoch-99-avg-1.int8.onnx decoder-epoch-99-avg-1.int8.onnx \
            joiner-epoch-99-avg-1.int8.onnx tokens.txt; do
  adb push "$asr_dir/$name" "$remote/asr/$name" >/dev/null
done
for name in "${KIWI_TTS_MODEL_FILE:-model.onnx}" voices.bin tokens.txt lexicon-gb-en.txt; do
  adb push "$tts_dir/$name" "$remote/tts/$name" >/dev/null
done
if [[ $full_pipeline == 1 ]]; then
  # flutter test overwrites the debug APK; build and preserve an ordinary
  # preview first so teardown does not leave the instrumentation app installed.
  (cd "$root" && XDG_CONFIG_HOME="$HOME/.local/share/kiwi-flutter-config" \
    ANDROID_HOME="$HOME/.local/share/kiwi-android-sdk" \
    ANDROID_SDK_ROOT="$HOME/.local/share/kiwi-android-sdk" flutter build apk --debug)
  apk="$root/build/app/outputs/flutter-apk/app-debug.apk"
  cp "$apk" "$tmp/preview.apk"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp/key.pem" -out "$tmp/cert.pem" \
    -days 1 -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 >/dev/null 2>&1
  adb push "$tmp/cert.pem" "$remote/cert.pem" >/dev/null
  adb push "$tmp/key.pem" "$remote/key.pem" >/dev/null
fi
adb shell chmod -R 755 "$remote"

cd "$root"
test_file=integration_test/local_audio_test.dart
if [[ $full_pipeline == 1 ]]; then test_file=integration_test/phone_pipeline_test.dart; fi
dds_args=()
if [[ ${KIWI_NO_DDS:-0} == 1 ]]; then dds_args+=(--no-dds); fi
# This build is instrumented and temporarily replaces the ordinary debug app.
XDG_CONFIG_HOME="$HOME/.local/share/kiwi-flutter-config" \
ANDROID_HOME="$HOME/.local/share/kiwi-android-sdk" \
ANDROID_SDK_ROOT="$HOME/.local/share/kiwi-android-sdk" \
  flutter test --no-uninstall "${dds_args[@]}" "$test_file" -d "$serial" \
    --dart-define="KIWI_AUDIO_TEST_ROOT=$remote" \
    --dart-define="KIWI_TTS_MODEL_FILE=${KIWI_TTS_MODEL_FILE:-model.onnx}"
