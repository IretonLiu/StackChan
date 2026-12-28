/* SPDX-License-Identifier: MIT */
#include "pet_poc_audio_session.h"
#include <sdkconfig.h>

#if CONFIG_PET_POC_SERVER
#include "pet_hardware.h"
#include <pet/behaviour/pet_command_bridge.h>
#include <pet/behaviour/pet_listening_cue.h>
#include <pet/behaviour/pet_reported_state.h>
#include <pet/audio/pet_speech_gate.h>
#include <pet/audio/pet_speech_buffer_policy.h>
#include <pet/audio/pet_speech_stream_policy.h>
#include <pet/audio/pet_speech_completion.h>
#include <pet/protocol/pet_intent_json.h>
#include <cJSON.h>
#include <esp_ae_rate_cvt.h>
#include <esp_heap_caps.h>
#include <esp_log.h>
#include <esp_timer.h>
#include <esp_transport_ws.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>

namespace pet::hardware {
namespace {
constexpr const char* kTag = "PetPocAudio";
constexpr size_t kSourceFrames = 240;  // 10 ms at 24 kHz
constexpr size_t kMaxResampled = 512;
constexpr size_t kPcmSamples = 960;    // 60 ms at 16 kHz
constexpr int kNetworkTimeoutMs = 3000;
constexpr uint32_t kServerWatchdogMs = 15000;
constexpr uint32_t kSpeechMaxSamples = 24000 * 60;
using pet::audio::kSpeechChunkSamples;
using pet::audio::kSpeechPrefillSamples;
std::atomic_bool s_microphone_active{false};
std::atomic_bool s_speech_output_fault{false};
std::array<int16_t, kSourceFrames * 2> source{};
std::array<int16_t, kMaxResampled * 2> converted{};
std::array<int16_t, kPcmSamples> pcm{};

uint32_t millis() { return static_cast<uint32_t>(esp_timer_get_time() / 1000); }

bool sendControl(esp_transport_handle_t ws, const char* type)
{
    // ESP-IDF masks outbound payloads in place, so use a mutable buffer.
    char payload[64]{};
    const int size = std::snprintf(payload, sizeof(payload), "{\"type\":\"%s\"}", type);
    return size > 0 && size < static_cast<int>(sizeof(payload)) &&
           esp_transport_ws_send_raw(ws, static_cast<ws_transport_opcodes_t>(
               WS_TRANSPORT_OPCODES_TEXT | WS_TRANSPORT_OPCODES_FIN), payload, size, kNetworkTimeoutMs) == size;
}

const char* commandStatus(pet::behaviour::PetCommandStatus status)
{
    using pet::behaviour::PetCommandStatus;
    switch (status) {
        case PetCommandStatus::Started: return "started";
        case PetCommandStatus::Busy: return "busy";
        case PetCommandStatus::Invalid: return "invalid";
        case PetCommandStatus::Unsupported: return "unsupported";
        case PetCommandStatus::Expired: return "expired";
    }
    return nullptr;
}

bool sendCommandResult(esp_transport_handle_t ws, const char* id, const char* status)
{
    char result[160]{};
    const int size = std::snprintf(result, sizeof(result),
        "{\"type\":\"%s\",\"version\":%lu,\"id\":\"%s\",\"status\":\"%s\"}", pet::protocol::kResultType,
        static_cast<unsigned long>(pet::protocol::kIntentVersion), id, status);
    if (size <= 0 || size >= static_cast<int>(sizeof(result))) return false;
    return esp_transport_ws_send_raw(ws, static_cast<ws_transport_opcodes_t>(
        WS_TRANSPORT_OPCODES_TEXT | WS_TRANSPORT_OPCODES_FIN), result, size, kNetworkTimeoutMs) == size;
}

bool exactMembers(const cJSON* object, const char* const* names, size_t count)
{
    if (!cJSON_IsObject(object) || count > 8) return false;
    unsigned seen = 0;
    const cJSON* item = nullptr;
    cJSON_ArrayForEach(item, object) {
        if (item->string == nullptr) return false;
        size_t index = 0;
        while (index < count && std::strcmp(item->string, names[index]) != 0) ++index;
        if (index == count || (seen & (1u << index)) != 0) return false;
        seen |= 1u << index;
    }
    return seen == (1u << count) - 1u;
}

bool integerInRange(const cJSON* item, uint32_t minimum, uint32_t maximum, uint32_t& output)
{
    if (!cJSON_IsNumber(item) || !std::isfinite(item->valuedouble) || item->valuedouble < minimum ||
        item->valuedouble > maximum || std::floor(item->valuedouble) != item->valuedouble) return false;
    output = static_cast<uint32_t>(item->valuedouble);
    return true;
}

struct SpeechPlayback {
    char id[33]{};
    uint32_t samples = 0;
    uint32_t received = 0;
    uint32_t requested_ms = 0;
    int16_t* prefill = nullptr;
    size_t prefill_samples = 0;
    bool ready_sent = false;
    bool output_enabled = false;
#if CONFIG_PET_POC_SPEECH_STREAM
    bool streamed = false;
    bool tail_received = false;
#endif
};

bool sendSpeechStatus(esp_transport_handle_t ws, const char* type, const char* id, const char* status = nullptr)
{
    char result[160]{};
    const int size = status
        ? std::snprintf(result, sizeof(result), "{\"type\":\"%s\",\"id\":\"%s\",\"status\":\"%s\"}", type, id, status)
        : std::snprintf(result, sizeof(result), "{\"type\":\"%s\",\"id\":\"%s\"}", type, id);
    return size > 0 && size < static_cast<int>(sizeof(result)) &&
           esp_transport_ws_send_raw(ws, static_cast<ws_transport_opcodes_t>(
               WS_TRANSPORT_OPCODES_TEXT | WS_TRANSPORT_OPCODES_FIN), result, size, kNetworkTimeoutMs) == size;
}

void resetSpeech(SpeechPlayback& speech)
{
    const bool output_released = !speech.output_enabled || PetHardware::setAudioOutputEnabled(false);
    heap_caps_free(speech.prefill);
    speech = {};
    if (!output_released) s_speech_output_fault.store(true, std::memory_order_release);
    if (!s_speech_output_fault.load(std::memory_order_acquire)) {
        pet::audio::petSpeechGate.release();
    } else {
        // Never re-open the microphone while a failed speaker close may still
        // own the codec. A restart is required to recover this hardware fault.
        ESP_LOGE(kTag, "Speech output could not be released; microphone remains disabled");
    }
}

bool startSpeechOutput(SpeechPlayback& speech)
{
    if (speech.prefill == nullptr || speech.prefill_samples == 0 || speech.output_enabled) return false;
    if (!PetHardware::setAudioOutputEnabled(true)) return false;
    speech.output_enabled = true;
    for (size_t offset = 0; offset < speech.prefill_samples; offset += kSpeechChunkSamples) {
        const size_t remaining = speech.prefill_samples - offset;
        const size_t chunk = remaining < kSpeechChunkSamples ? remaining : kSpeechChunkSamples;
        if (!PetHardware::writeAudioSamples(speech.prefill + offset, chunk)) return false;
    }
    heap_caps_free(speech.prefill);
    speech.prefill = nullptr;
    speech.prefill_samples = 0;
    return true;
}

bool validSpeechId(const char* id)
{
    if (id == nullptr) return false;
    size_t size = 0;
    for (; id[size] != '\0'; ++size) {
        if (size >= 32 || !((id[size] >= '0' && id[size] <= '9') || (id[size] >= 'a' && id[size] <= 'f')))
            return false;
    }
    return size != 0;
}

struct CommandHistory {
    std::array<std::array<char, pet::behaviour::kPetCommandIdCapacity>, 8> ids{};
    size_t next = 0;
    bool duplicate(const char* id)
    {
        for (const auto& previous : ids) if (std::strcmp(previous.data(), id) == 0) return true;
        std::strcpy(ids[next].data(), id);  // id was bounded by parseIntent.
        next = (next + 1) % ids.size();
        return false;
    }
};

bool sendStateUpdate(esp_transport_handle_t ws, pet::behaviour::PetStateSync& sync)
{
    using namespace pet::behaviour;
    const auto state = petReportedState.load(std::memory_order_acquire);
    if (!sync.needsSend(state)) return true;
    const char* name = reportedStateName(state);
    if (name == nullptr) return false;
    char payload[96]{};
    const int size = std::snprintf(payload, sizeof(payload),
                                   "{\"type\":\"pet.state\",\"version\":1,\"state\":\"%s\"}", name);
    if (size <= 0 || size >= static_cast<int>(sizeof(payload)) ||
        esp_transport_ws_send_raw(ws, static_cast<ws_transport_opcodes_t>(
            WS_TRANSPORT_OPCODES_TEXT | WS_TRANSPORT_OPCODES_FIN), payload, size, kNetworkTimeoutMs) != size)
        return false;
    sync.sent(state);
    return true;
}

enum class Incoming { Continue, Closed, Error };
Incoming receiveMessage(esp_transport_handle_t ws, uint32_t& last_server_ms, CommandHistory& history,
                        pet::behaviour::PetStateSync& state_sync, SpeechPlayback& speech,
                        std::atomic_bool* audio_requested)
{
    char payload[1024]{};
    int count = esp_transport_read(ws, payload, sizeof(payload) - 1, 1000);
    if (count < 0) return Incoming::Error;
    if (count == 0) return Incoming::Continue;  // WebSocket ping/pong or timeout.
    const int frame_size = esp_transport_ws_get_read_payload_len(ws);
    if (!esp_transport_ws_get_fin_flag(ws) || frame_size <= 0 || frame_size >= static_cast<int>(sizeof(payload)) ||
        count > frame_size) return Incoming::Error;
    const auto opcode = esp_transport_ws_get_read_opcode(ws);
    // TLS/TCP can split even a small WebSocket frame across reads. Assemble
    // only this bounded frame; never wait indefinitely or accept fragmentation.
    while (count < frame_size) {
        const int part = esp_transport_read(ws, payload + count, frame_size - count, 1000);
        if (part <= 0 || part > frame_size - count) return Incoming::Error;
        count += part;
    }
    if (opcode == WS_TRANSPORT_OPCODES_BINARY) {
        if (audio_requested == nullptr || !speech.ready_sent || count <= 0 || count % 2 != 0)
            return Incoming::Error;
        const size_t samples = static_cast<size_t>(count / 2);
#if CONFIG_PET_POC_SPEECH_STREAM
        if (speech.streamed) {
            if (!pet::audio::validSpeechStreamChunk(speech.samples, speech.received, samples, speech.tail_received))
                return Incoming::Error;
            speech.tail_received = samples < pet::audio::kSpeechStreamChunkSamples;
        } else
#endif
        if (!pet::audio::validSpeechChunk(speech.samples, speech.received, samples)) return Incoming::Error;
        if (!speech.output_enabled) {
            if (speech.prefill == nullptr || speech.prefill_samples + samples > kSpeechPrefillSamples)
                return Incoming::Error;
            if (speech.prefill_samples == 0 && !pet::audio::petSpeechGate.beginPlayback()) return Incoming::Error;
            std::memcpy(speech.prefill + speech.prefill_samples, payload, count);
            speech.prefill_samples += samples;
            speech.received += static_cast<uint32_t>(samples);
#if CONFIG_PET_POC_SPEECH_STREAM
            const bool prefill_ready = speech.streamed
                ? speech.prefill_samples == kSpeechPrefillSamples
                : pet::audio::speechPrefillReady(speech.prefill_samples, speech.received, speech.samples);
#else
            const bool prefill_ready = pet::audio::speechPrefillReady(speech.prefill_samples, speech.received, speech.samples);
#endif
            if (prefill_ready && !startSpeechOutput(speech)) return Incoming::Error;
        } else {
            std::array<int16_t, kSpeechChunkSamples> output{};
            std::memcpy(output.data(), payload, count);
            if (!PetHardware::writeAudioSamples(output.data(), samples)) return Incoming::Error;
            speech.received += static_cast<uint32_t>(samples);
        }
        last_server_ms = millis();
        return Incoming::Continue;
    }
    if (opcode != WS_TRANSPORT_OPCODES_TEXT) return Incoming::Error;
    // Reject embedded NULs, including escaped NULs which cJSON would otherwise
    // truncate inside string values before validation.
    if (std::memchr(payload, '\0', count) != nullptr || std::strstr(payload, "\\u0000") != nullptr)
        return Incoming::Error;
    payload[count] = '\0';
    const char* end = nullptr;
    cJSON* message = cJSON_ParseWithOpts(payload, &end, true);
    const cJSON* type = message ? cJSON_GetObjectItemCaseSensitive(message, "type") : nullptr;
    Incoming result = Incoming::Error;
    if (cJSON_IsString(type)) {
        if (std::strcmp(type->valuestring, "session.end") == 0) {
            result = Incoming::Closed;
        } else if (std::strcmp(type->valuestring, "session.heartbeat") == 0 ||
                   std::strcmp(type->valuestring, "stream.ready") == 0 ||
                   std::strcmp(type->valuestring, "stream.stopped") == 0 ||
                   std::strcmp(type->valuestring, "pong") == 0 ||
                   std::strcmp(type->valuestring, "turn.empty") == 0) {
            result = Incoming::Continue;
            last_server_ms = millis();
        } else if (std::strcmp(type->valuestring, "turn.processing") == 0) {
            constexpr const char* fields[] = {"type"};
            if (exactMembers(message, fields, 1)) {
                pet::behaviour::petProcessingCuePending.store(true, std::memory_order_release);
                result = Incoming::Continue;
                last_server_ms = millis();
            }
        } else if (std::strcmp(type->valuestring, "state.request") == 0) {
            constexpr const char* fields[] = {"type", "version"};
            uint32_t state_version = 0;
            if (exactMembers(message, fields, 2) &&
                integerInRange(cJSON_GetObjectItemCaseSensitive(message, "version"), 1, 1, state_version)) {
                state_sync.requestSnapshot();
                result = Incoming::Continue;
                last_server_ms = millis();
            }
        } else if (std::strcmp(type->valuestring, "turn.dropped") == 0) {
            ESP_LOGW(kTag, "Server dropped a speech turn due to overload");
            result = Incoming::Continue;
            last_server_ms = millis();
        } else if (std::strcmp(type->valuestring, "speech.prepare") == 0
#if CONFIG_PET_POC_SPEECH_STREAM
                   || std::strcmp(type->valuestring, "speech.stream.prepare") == 0
#endif
        ) {
#if CONFIG_PET_POC_SPEECH_STREAM
            const bool streamed = std::strcmp(type->valuestring, "speech.stream.prepare") == 0;
#else
            constexpr bool streamed = false;
#endif
            const char* const fields[] = {"type", "id", streamed ? "max_samples" : "samples", "sample_rate"};
            const cJSON* id = cJSON_GetObjectItemCaseSensitive(message, "id");
            uint32_t samples = 0, sample_rate = 0;
            if (audio_requested != nullptr && speech.samples == 0 && exactMembers(message, fields, 4) &&
                cJSON_IsString(id) && validSpeechId(id->valuestring) &&
                integerInRange(cJSON_GetObjectItemCaseSensitive(message, streamed ? "max_samples" : "samples"),
                               1, kSpeechMaxSamples, samples) &&
                integerInRange(cJSON_GetObjectItemCaseSensitive(message, "sample_rate"), 24000, 24000, sample_rate)) {
                if (!pet::audio::petSpeechGate.request()) {
                    result = sendSpeechStatus(ws, "speech.done", id->valuestring, "busy") ? Incoming::Continue : Incoming::Error;
                } else {
                    speech.prefill = static_cast<int16_t*>(heap_caps_malloc(
                        kSpeechPrefillSamples * sizeof(int16_t), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
                    if (speech.prefill == nullptr) {
                        pet::audio::petSpeechGate.release();
                        result = sendSpeechStatus(ws, "speech.done", id->valuestring, "busy") ? Incoming::Continue : Incoming::Error;
                    } else {
                        std::strcpy(speech.id, id->valuestring);
                        speech.samples = samples;
                        speech.requested_ms = millis();
#if CONFIG_PET_POC_SPEECH_STREAM
                        speech.streamed = streamed;
#endif
                        result = Incoming::Continue;
                    }
                }
                last_server_ms = millis();
            }
        } else if (std::strcmp(type->valuestring, "speech.end") == 0) {
            constexpr const char* fields[] = {"type", "id"};
            const cJSON* id = cJSON_GetObjectItemCaseSensitive(message, "id");
            if (audio_requested != nullptr && exactMembers(message, fields, 2) && cJSON_IsString(id) &&
                validSpeechId(id->valuestring) && std::strcmp(id->valuestring, speech.id) == 0 &&
#if CONFIG_PET_POC_SPEECH_STREAM
                !speech.streamed &&
#endif
                speech.ready_sent && speech.output_enabled && speech.received == speech.samples) {
                if (!PetHardware::setAudioOutputEnabled(false)) return Incoming::Error;
                speech.output_enabled = false;
                if (pet::audio::petSpeechGate.resumeCapture() && sendSpeechStatus(ws, "speech.done", speech.id, "completed")) {
                    speech = {};
                    audio_requested->store(true, std::memory_order_release);
                    result = Incoming::Continue;
                    last_server_ms = millis();
                }
            }
#if CONFIG_PET_POC_SPEECH_STREAM
        } else if (std::strcmp(type->valuestring, "speech.stream.end") == 0) {
            constexpr const char* fields[] = {"type", "id", "samples"};
            const cJSON* id = cJSON_GetObjectItemCaseSensitive(message, "id");
            uint32_t declared = 0;
            if (audio_requested != nullptr && exactMembers(message, fields, 3) && cJSON_IsString(id) &&
                validSpeechId(id->valuestring) && std::strcmp(id->valuestring, speech.id) == 0 &&
                speech.streamed && speech.ready_sent &&
                integerInRange(cJSON_GetObjectItemCaseSensitive(message, "samples"), 1, kSpeechMaxSamples, declared) &&
                pet::audio::validSpeechStreamEnd(speech.samples, speech.received, declared)) {
                // Very short streams begin only after the final count is known.
                if (!speech.output_enabled && !startSpeechOutput(speech)) return Incoming::Error;
                // The I2S writer returns after filling DMA, not after playback.
                // Queue over one maximum-sized stereo DMA ring of silence so
                // all previously accepted speech has left the ring. Failure
                // aborts the session without a completed acknowledgement.
                const bool completed = pet::audio::completeSpeechPlayback(
                    [] { return PetHardware::drainAudioOutput(); },
                    [&speech] {
                        if (!PetHardware::setAudioOutputEnabled(false)) return false;
                        speech.output_enabled = false;
                        return true;
                    },
                    [] { return pet::audio::petSpeechGate.resumeCapture(); },
                    [&] { return sendSpeechStatus(ws, "speech.done", speech.id, "completed"); });
                if (completed) {
                    speech = {};
                    audio_requested->store(true, std::memory_order_release);
                    result = Incoming::Continue;
                    last_server_ms = millis();
                }
            }
#endif
        } else if (std::strcmp(type->valuestring, "speech.cancel") == 0) {
            constexpr const char* fields[] = {"type", "id"};
            const cJSON* id = cJSON_GetObjectItemCaseSensitive(message, "id");
            if (audio_requested != nullptr && exactMembers(message, fields, 2) && cJSON_IsString(id) &&
                validSpeechId(id->valuestring) && std::strcmp(id->valuestring, speech.id) == 0) {
                resetSpeech(speech);
                result = Incoming::Continue;
                last_server_ms = millis();
            }
        } else if (std::strcmp(type->valuestring, pet::protocol::kIntentType) == 0) {
            pet::behaviour::PetCommand command;
            const auto parsed = pet::protocol::parseIntent(message, command, millis());
            if (parsed != pet::protocol::IntentParse::Invalid) {
                if (history.duplicate(command.id)) {
                    result = sendCommandResult(ws, command.id, "duplicate") ? Incoming::Continue : Incoming::Error;
                } else if (parsed == pet::protocol::IntentParse::Unsupported) {
                    result = sendCommandResult(ws, command.id, "unsupported") ? Incoming::Continue : Incoming::Error;
                } else {
                    const auto queued = pet::behaviour::petCommandBridge.submit(command);
                    if (queued == pet::behaviour::PetExpressionSubmitResult::Queued) {
                        result = Incoming::Continue;
                    } else {
                        const char* status = queued == pet::behaviour::PetExpressionSubmitResult::Busy ? "busy" : "invalid";
                        result = sendCommandResult(ws, command.id, status) ? Incoming::Continue : Incoming::Error;
                    }
                }
                last_server_ms = millis();
            }
        }
    }
    cJSON_Delete(message);
    return result;
}
bool runPocAudioSession(esp_transport_handle_t ws, const std::atomic_bool& stop_requested, CommandHistory& history,
                        pet::behaviour::PetStateSync& state_sync, SpeechPlayback& speech)
{
    if (PetHardware::audioInputSampleRate() != 24000 || PetHardware::audioInputChannels() != 2 ||
        !PetHardware::audioInputHasReference()) {
        ESP_LOGE(kTag, "unsupported microphone format");
        return false;
    }
    esp_ae_rate_cvt_cfg_t config = {
        .src_rate = 24000, .dest_rate = 16000, .channel = 2, .bits_per_sample = ESP_AE_BIT16,
        .complexity = 2, .perf_type = ESP_AE_RATE_CVT_PERF_TYPE_SPEED,
    };
    esp_ae_rate_cvt_handle_t converter = nullptr;
    if (esp_ae_rate_cvt_open(&config, &converter) != ESP_AE_ERR_OK || converter == nullptr) {
        ESP_LOGE(kTag, "resampler initialization failed");
        return false;
    }
    uint32_t capacity = 0;
    if (esp_ae_rate_cvt_get_max_out_sample_num(converter, kSourceFrames, &capacity) != ESP_AE_ERR_OK ||
        capacity == 0 || capacity > kMaxResampled) {
        ESP_LOGE(kTag, "invalid resampler capacity");
        esp_ae_rate_cvt_close(converter);
        return false;
    }
    if (!sendControl(ws, "stream.start")) {
        ESP_LOGE(kTag, "stream start failed");
        esp_ae_rate_cvt_close(converter);
        return false;
    }
    if (!PetHardware::setAudioInputEnabled(true)) {
        ESP_LOGE(kTag, "cannot open microphone");
        esp_ae_rate_cvt_close(converter);
        return false;
    }
    s_microphone_active.store(true, std::memory_order_release);
    if (pet::audio::petSpeechGate.state() == pet::audio::SpeechGateState::Resuming)
        pet::audio::petSpeechGate.release();
    bool success = true;
    size_t buffered = 0;
    uint32_t last_server_ms = millis();
    bool server_ended_stream = false;
    ESP_LOGI(kTag, "Streaming PCM; server owns VAD and silence timeout");
    while (!stop_requested.load(std::memory_order_acquire)) {
        if (static_cast<uint32_t>(millis() - last_server_ms) >= kServerWatchdogMs) {
            ESP_LOGE(kTag, "server heartbeat timed out");
            success = false;
            break;
        }
        pet::behaviour::PetCommandResult command_result;
        if (pet::behaviour::petCommandBridge.takeResult(command_result)) {
            const char* status = commandStatus(command_result.status);
            if (status == nullptr || !sendCommandResult(ws, command_result.id, status)) {
                ESP_LOGE(kTag, "command result send failed"); success = false; break;
            }
        }
        if (!sendStateUpdate(ws, state_sync)) {
            ESP_LOGE(kTag, "controller state send failed"); success = false; break;
        }
        const int ready = esp_transport_poll_read(ws, 0);
        if (ready < 0) { success = false; break; }
        if (ready > 0) {
            const Incoming incoming = receiveMessage(ws, last_server_ms, history, state_sync, speech, nullptr);
            if (incoming == Incoming::Closed) {
                ESP_LOGI(kTag, "Server ended audio stream");
                server_ended_stream = true;
                break;
            }
            if (incoming == Incoming::Error) {
                ESP_LOGE(kTag, "invalid server message or disconnect");
                success = false;
                break;
            }
        }
        if (!PetHardware::readAudioSamples(source.data(), source.size())) {
            ESP_LOGE(kTag, "microphone read failed");
            success = false;
            break;
        }
        uint32_t output_frames = capacity;
        if (esp_ae_rate_cvt_process(converter, reinterpret_cast<esp_ae_sample_t>(source.data()), kSourceFrames,
                                    reinterpret_cast<esp_ae_sample_t>(converted.data()), &output_frames) != ESP_AE_ERR_OK ||
            output_frames > capacity) {
            ESP_LOGE(kTag, "resampling failed");
            success = false;
            break;
        }
        for (uint32_t i = 0; i < output_frames; ++i) {
            pcm[buffered++] = converted[i * 2];  // MR: microphone, not echo reference.
            if (buffered != pcm.size()) continue;
            constexpr int bytes = kPcmSamples * sizeof(int16_t);
            if (esp_transport_ws_send_raw(ws, static_cast<ws_transport_opcodes_t>(
                    WS_TRANSPORT_OPCODES_BINARY | WS_TRANSPORT_OPCODES_FIN),
                    reinterpret_cast<char*>(pcm.data()), bytes, kNetworkTimeoutMs) != bytes) {
                ESP_LOGE(kTag, "PCM send failed");
                success = false;
                goto finished;
            }
            buffered = 0;
        }
    }
finished:
    if (server_ended_stream && !sendControl(ws, "stream.stop")) {
        ESP_LOGE(kTag, "stream stop failed");
        success = false;
    }
    if (!PetHardware::setAudioInputEnabled(false)) {
        ESP_LOGE(kTag, "cannot release microphone");
        success = false;
        // Keep the indicator on if microphone release failed.
    } else {
        s_microphone_active.store(false, std::memory_order_release);
    }
    esp_ae_rate_cvt_close(converter);
    ESP_LOGI(kTag, "Streaming stopped");
    return success;
}
}  // namespace

bool runPocPresence(esp_transport_handle_t ws, const std::atomic_bool& stop_requested,
                    std::atomic_bool& audio_requested)
{
    if (!pet::behaviour::petCommandBridge.startSession()) {
        ESP_LOGE(kTag, "command bridge busy");
        return false;
    }
    CommandHistory history;
    pet::behaviour::PetStateSync state_sync;
    SpeechPlayback speech;
    uint32_t last_server_ms = millis();
    bool success = true;
    while (!stop_requested.load(std::memory_order_acquire)) {
        if (audio_requested.load(std::memory_order_acquire)) {
            // Give the speaker and room echo a brief tail before opening the mic.
            if (pet::audio::petSpeechGate.state() == pet::audio::SpeechGateState::Resuming)
                vTaskDelay(pdMS_TO_TICKS(250));
            success = runPocAudioSession(ws, stop_requested, history, state_sync, speech);
            audio_requested.store(false, std::memory_order_release);
            last_server_ms = millis();
            if (!success) break;
            continue;
        }
        if (static_cast<uint32_t>(millis() - last_server_ms) >= kServerWatchdogMs) {
            ESP_LOGE(kTag, "presence heartbeat timed out");
            success = false;
            break;
        }
        pet::behaviour::PetCommandResult command_result;
        if (pet::behaviour::petCommandBridge.takeResult(command_result)) {
            const char* status = commandStatus(command_result.status);
            if (status == nullptr || !sendCommandResult(ws, command_result.id, status)) {
                ESP_LOGE(kTag, "command result send failed"); success = false; break;
            }
        }
        if (!sendStateUpdate(ws, state_sync)) {
            ESP_LOGE(kTag, "controller state send failed"); success = false; break;
        }
#if CONFIG_PET_POC_SPEECH_STREAM
        if (speech.streamed && static_cast<uint32_t>(millis() - speech.requested_ms) >= 120000) {
            ESP_LOGE(kTag, "streamed speech timed out");
            success = false;
            break;
        }
#endif
        if (speech.samples != 0 && !speech.ready_sent) {
            if (pet::audio::petSpeechGate.state() == pet::audio::SpeechGateState::Ready) {
                if (!sendSpeechStatus(ws, "speech.ready", speech.id)) { success = false; break; }
                speech.ready_sent = true;
            } else if (static_cast<uint32_t>(millis() - speech.requested_ms) >= 5000) {
                if (!sendSpeechStatus(ws, "speech.done", speech.id, "busy")) { success = false; break; }
                resetSpeech(speech);
            }
        }
        const int ready = esp_transport_poll_read(ws, 100);
        if (ready < 0) { success = false; break; }
        if (ready > 0 && receiveMessage(ws, last_server_ms, history, state_sync, speech, &audio_requested) != Incoming::Continue) {
            ESP_LOGE(kTag, "invalid presence message or disconnect");
            success = false;
            break;
        }
    }
    resetSpeech(speech);
    for (unsigned attempt = 0; attempt < 100; ++attempt) {
        if (pet::behaviour::petCommandBridge.endSession()) break;
        vTaskDelay(1);
    }
    return success;
}

bool pocAudioSessionActive()
{
    return s_microphone_active.load(std::memory_order_acquire);
}
}  // namespace pet::hardware
#else
namespace pet::hardware {
bool runPocPresence(esp_transport_handle_t, const std::atomic_bool&, std::atomic_bool&) { return false; }
bool pocAudioSessionActive() { return false; }
}
#endif
