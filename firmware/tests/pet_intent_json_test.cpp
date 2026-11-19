#include <pet/protocol/pet_intent_json.h>
#include <cJSON.h>

#include <cassert>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>

int main()
{
    std::ifstream file(PET_INTENT_FIXTURES);
    assert(file.good());
    const std::string text{std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>()};
    cJSON* fixtures = cJSON_Parse(text.c_str());
    assert(cJSON_IsArray(fixtures));
    const cJSON* fixture = nullptr;
    cJSON_ArrayForEach(fixture, fixtures) {
        const cJSON* raw = cJSON_GetObjectItemCaseSensitive(fixture, "json");
        const cJSON* expected = cJSON_GetObjectItemCaseSensitive(fixture, "result");
        assert(cJSON_IsString(raw) && cJSON_IsString(expected));
        cJSON* json = cJSON_ParseWithOpts(raw->valuestring, nullptr, true);
        pet::behaviour::PetCommand command;
        auto result = json && std::strstr(raw->valuestring, "\\u0000") == nullptr
            ? pet::protocol::parseIntent(json, command, 123)
            : pet::protocol::IntentParse::Invalid;
        const char* actual = result == pet::protocol::IntentParse::Expression ? "expression" :
                             result == pet::protocol::IntentParse::Rest ? "rest" :
                             result == pet::protocol::IntentParse::Unsupported ? "unsupported" : "invalid";
        if (std::strcmp(actual, expected->valuestring) != 0)
            std::fprintf(stderr, "fixture mismatch: expected %s got %s: %s\n", expected->valuestring, actual, raw->valuestring);
        assert(std::strcmp(actual, expected->valuestring) == 0);
        if (result != pet::protocol::IntentParse::Invalid) assert(command.received_ms == 123);
        cJSON_Delete(json);
    }
    cJSON_Delete(fixtures);
}
