/* SPDX-License-Identifier: MIT */
#pragma once

#include <pet/behaviour/pet_command_bridge.h>
#include <cJSON.h>
#include <cmath>
#include <cstring>

namespace pet::protocol {

enum class IntentParse { Invalid, Unsupported, Expression, Rest };

inline bool intentMembers(const cJSON* object, const char* const* names, unsigned count, unsigned required)
{
    if (!cJSON_IsObject(object) || count > 8) return false;
    unsigned seen = 0;
    const cJSON* item = nullptr;
    cJSON_ArrayForEach(item, object) {
        if (item->string == nullptr) return false;
        unsigned index = 0;
        while (index < count && std::strcmp(item->string, names[index]) != 0) ++index;
        if (index == count || (seen & (1u << index))) return false;
        seen |= 1u << index;
    }
    return (seen & required) == required;
}

inline bool intentNumber(const cJSON* value, uint32_t min, uint32_t max, uint32_t& result)
{
    if (!cJSON_IsNumber(value) || !std::isfinite(value->valuedouble) || value->valuedouble < min ||
        value->valuedouble > max || std::floor(value->valuedouble) != value->valuedouble) return false;
    result = static_cast<uint32_t>(value->valuedouble);
    return true;
}

template <size_t N>
inline bool intentNameIn(const cJSON* value, const char* const (&names)[N])
{
    if (!cJSON_IsString(value)) return false;
    for (const char* name : names) if (std::strcmp(value->valuestring, name) == 0) return true;
    return false;
}

// Validate the entire message before returning Unsupported. A composite with
// an unsupported cue is rejected atomically: no partial behavior is started.
inline IntentParse parseIntent(const cJSON* object, pet::behaviour::PetCommand& command, uint32_t now_ms)
{
    if (!intentMembers(object, kIntentFields, sizeof(kIntentFields) / sizeof(kIntentFields[0]), kIntentRequired))
        return IntentParse::Invalid;
    const cJSON* type = cJSON_GetObjectItemCaseSensitive(object, "type");
    const cJSON* id = cJSON_GetObjectItemCaseSensitive(object, "id");
    uint32_t value = 0;
    if (!cJSON_IsString(type) || std::strcmp(type->valuestring, kIntentType) != 0 ||
        !intentNumber(cJSON_GetObjectItemCaseSensitive(object, "version"), kIntentVersion, kIntentVersion, value) ||
        !intentNumber(cJSON_GetObjectItemCaseSensitive(object, "ttl_ms"), kMinTtlMs, kMaxTtlMs, command.ttl_ms) ||
        !cJSON_IsString(id)) return IntentParse::Invalid;
    const size_t length = std::strlen(id->valuestring);
    if (length == 0 || length > kMaxIdLength || length >= sizeof(command.id)) return IntentParse::Invalid;
    for (size_t i = 0; i < length; ++i) {
        const char c = id->valuestring[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return IntentParse::Invalid;
    }
    std::memcpy(command.id, id->valuestring, length + 1);
    const cJSON* expression = cJSON_GetObjectItemCaseSensitive(object, "expression");
    const cJSON* light = cJSON_GetObjectItemCaseSensitive(object, "light");
    const cJSON* sound = cJSON_GetObjectItemCaseSensitive(object, "sound");
    const cJSON* action = cJSON_GetObjectItemCaseSensitive(object, "action");
    if (!expression && !light && !sound && !action) return IntentParse::Invalid;
    if (action) {
        if (expression || light || sound || !intentMembers(action, kSoundCueFields, 1, 1) ||
            !intentNameIn(cJSON_GetObjectItemCaseSensitive(action, "name"), kActions)) return IntentParse::Invalid;
        command.kind = pet::behaviour::PetCommandKind::Rest;
        command.received_ms = now_ms;
        return IntentParse::Rest;
    }
    if (expression) {
        if (!intentMembers(expression, kTimedCueFields, 2, 3) ||
            !intentNumber(cJSON_GetObjectItemCaseSensitive(expression, "duration_ms"),
                          kMinExpressionDurationMs, kMaxExpressionDurationMs, command.request.duration_ms))
            return IntentParse::Invalid;
        const cJSON* name = cJSON_GetObjectItemCaseSensitive(expression, "name");
        if (!cJSON_IsString(name)) return IntentParse::Invalid;
        bool found = false;
        for (const auto candidate : kExpressions) {
            if (std::strcmp(name->valuestring, expressionName(candidate)) == 0) {
                command.request.expression = candidate;
                found = true;
                break;
            }
        }
        if (!found) return IntentParse::Invalid;
    }
    if (light && (!intentMembers(light, kTimedCueFields, 2, 3) ||
                  !intentNameIn(cJSON_GetObjectItemCaseSensitive(light, "name"), kLights) ||
                  !intentNumber(cJSON_GetObjectItemCaseSensitive(light, "duration_ms"),
                                kMinLightDurationMs, kMaxLightDurationMs, value))) return IntentParse::Invalid;
    if (sound && (!intentMembers(sound, kSoundCueFields, 1, 1) ||
                  !intentNameIn(cJSON_GetObjectItemCaseSensitive(sound, "name"), kSounds))) return IntentParse::Invalid;
    command.received_ms = now_ms;
    return (light || sound || !expression) ? IntentParse::Unsupported : IntentParse::Expression;
}

}  // namespace pet::protocol
