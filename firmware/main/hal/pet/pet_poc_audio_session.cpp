/* SPDX-License-Identifier: MIT */
#include "pet_poc_audio_session.h"
#include <sdkconfig.h>

#if CONFIG_PET_POC_SERVER
#include "pet_hardware.h"
#include <pet/behaviour/pet_command_bridge.h>
#include <pet/behaviour/pet_listening_cue.h>
#include <pet/protocol/pet_intent_json.h>
#include <cJSON.h>
#include <esp_ae_rate_cvt.h>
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
std::atomic_bool s_microphone_active{false};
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

bool sendCommandResult(esp_transport_handle_t ws, const char* id, const char* status, uint32_t version)
{
    char result[160]{};
    const char* type = version == pet::protocol::kIntentVersion ? pet::protocol::kResultType : "pet.command_result";
    const int size = std::snprintf(result, sizeof(result),
        "{\"type\":\"%s\",\"version\":%lu,\"id\":\"%s\",\"status\":\"%s\"}", type,
        static_cast<unsigned long>(version), id, status);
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

bool parseCommand(const cJSON* message, pet::behaviour::PetCommand& command)
{
    using namespace pet::behaviour;
    constexpr const char* fields[] = {"type", "version", "id", "command", "args", "ttl_ms"};
    constexpr const char* arg_fields[] = {"expression", "duration_ms"};
    if (!exactMembers(message, fields, 6)) return false;
    const cJSON* version = cJSON_GetObjectItemCaseSensitive(message, "version");
    const cJSON* id = cJSON_GetObjectItemCaseSensitive(message, "id");
    const cJSON* name = cJSON_GetObjectItemCaseSensitive(message, "command");
    const cJSON* args = cJSON_GetObjectItemCaseSensitive(message, "args");
    uint32_t value = 0;
    if (!integerInRange(version, 1, 1, value) || !cJSON_IsString(id) || !cJSON_IsString(name) ||
        std::strcmp(name->valuestring, "express") != 0 || !exactMembers(args, arg_fields, 2) ||
        !integerInRange(cJSON_GetObjectItemCaseSensitive(message, "ttl_ms"), 1, 5000, command.ttl_ms)) return false;
    const size_t len = std::strlen(id->valuestring);
    if (len == 0 || len >= sizeof(command.id)) return false;
    for (size_t i = 0; i < len; ++i) {
        const char c = id->valuestring[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    }
    std::memcpy(command.id, id->valuestring, len + 1);
    const cJSON* expression = cJSON_GetObjectItemCaseSensitive(args, "expression");
    if (!cJSON_IsString(expression) ||
        !integerInRange(cJSON_GetObjectItemCaseSensitive(args, "duration_ms"),
                        kMinExpressionDurationMs, kMaxExpressionDurationMs, command.request.duration_ms)) return false;
    for (const auto candidate : pet::protocol::kExpressions) {
        if (std::strcmp(expression->valuestring, expressionGoalId(candidate)) == 0) {
            command.request.expression = candidate;
            command.received_ms = millis();
            return true;
        }
    }
    return false;
}

struct CommandHistory {
    std::array<std::array<char, pet::behaviour::kPetCommandIdCapacity>, 8> ids{};
    size_t next = 0;
    bool duplicate(const char* id)
    {
        for (const auto& previous : ids) if (std::strcmp(previous.data(), id) == 0) return true;
        std::strcpy(ids[next].data(), id);  // id was bounded by parseCommand.
        next = (next + 1) % ids.size();
        return false;
    }
};

enum class Incoming { Continue, Closed, Error };
Incoming receiveMessage(esp_transport_handle_t ws, uint32_t& last_server_ms, CommandHistory& history, uint32_t version)
{
    char payload[1024]{};
    const int count = esp_transport_read(ws, payload, sizeof(payload) - 1, 1000);
    if (count < 0) return Incoming::Error;
    if (count == 0) return Incoming::Continue;  // WebSocket ping/pong or timeout.
    if (esp_transport_ws_get_read_opcode(ws) != WS_TRANSPORT_OPCODES_TEXT ||
        !esp_transport_ws_get_fin_flag(ws) || esp_transport_ws_get_read_payload_len(ws) != count) {
        return Incoming::Error;
    }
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
        } else if (version == pet::protocol::kIntentVersion && std::strcmp(type->valuestring, "turn.processing") == 0) {
            constexpr const char* fields[] = {"type"};
            if (exactMembers(message, fields, 1)) {
                pet::behaviour::petProcessingCuePending.store(true, std::memory_order_release);
                result = Incoming::Continue;
                last_server_ms = millis();
            }
        } else if (std::strcmp(type->valuestring, "turn.dropped") == 0) {
            ESP_LOGW(kTag, "Server dropped a speech turn due to overload");
            result = Incoming::Continue;
            last_server_ms = millis();
        } else if ((version == 1 && std::strcmp(type->valuestring, "pet.command") == 0) ||
                   (version == pet::protocol::kIntentVersion && std::strcmp(type->valuestring, pet::protocol::kIntentType) == 0)) {
            pet::behaviour::PetCommand command;
            const auto parsed = version == 1
                ? (parseCommand(message, command) ? pet::protocol::IntentParse::Expression : pet::protocol::IntentParse::Invalid)
                : pet::protocol::parseIntent(message, command, millis());
            if (parsed != pet::protocol::IntentParse::Invalid) {
                if (history.duplicate(command.id)) {
                    result = sendCommandResult(ws, command.id, "duplicate", version) ? Incoming::Continue : Incoming::Error;
                } else if (parsed == pet::protocol::IntentParse::Unsupported) {
                    result = sendCommandResult(ws, command.id, "unsupported", version) ? Incoming::Continue : Incoming::Error;
                } else {
                    const auto queued = pet::behaviour::petCommandBridge.submit(command);
                    if (queued == pet::behaviour::PetExpressionSubmitResult::Queued) {
                        result = Incoming::Continue;
                    } else {
                        const char* status = queued == pet::behaviour::PetExpressionSubmitResult::Busy ? "busy" : "invalid";
                        result = sendCommandResult(ws, command.id, status, version) ? Incoming::Continue : Incoming::Error;
                    }
                }
                last_server_ms = millis();
            }
        } else if (version == 1 && std::strcmp(type->valuestring, "pet.reaction") == 0) {
            // Reaction routing is not implemented yet; no spoken reply.
            ESP_LOGI(kTag, "Server reaction received (not yet applied)");
            result = Incoming::Continue;
            last_server_ms = millis();
        }
    }
    cJSON_Delete(message);
    return result;
}
bool runPocAudioSession(esp_transport_handle_t ws, const std::atomic_bool& stop_requested, CommandHistory& history, uint32_t version)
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
            if (status == nullptr || !sendCommandResult(ws, command_result.id, status, version)) {
                ESP_LOGE(kTag, "command result send failed"); success = false; break;
            }
        }
        const int ready = esp_transport_poll_read(ws, 0);
        if (ready < 0) { success = false; break; }
        if (ready > 0) {
            const Incoming incoming = receiveMessage(ws, last_server_ms, history, version);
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
                    std::atomic_bool& audio_requested, uint32_t version)
{
    if (!pet::behaviour::petCommandBridge.startSession()) {
        ESP_LOGE(kTag, "command bridge busy");
        return false;
    }
    CommandHistory history;
    uint32_t last_server_ms = millis();
    bool success = true;
    while (!stop_requested.load(std::memory_order_acquire)) {
        if (audio_requested.load(std::memory_order_acquire)) {
            success = runPocAudioSession(ws, stop_requested, history, version);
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
            if (status == nullptr || !sendCommandResult(ws, command_result.id, status, version)) {
                ESP_LOGE(kTag, "command result send failed"); success = false; break;
            }
        }
        const int ready = esp_transport_poll_read(ws, 100);
        if (ready < 0) { success = false; break; }
        if (ready > 0 && receiveMessage(ws, last_server_ms, history, version) != Incoming::Continue) {
            ESP_LOGE(kTag, "invalid presence message or disconnect");
            success = false;
            break;
        }
    }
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
bool runPocPresence(esp_transport_handle_t, const std::atomic_bool&, std::atomic_bool&, uint32_t) { return false; }
bool pocAudioSessionActive() { return false; }
}
#endif
