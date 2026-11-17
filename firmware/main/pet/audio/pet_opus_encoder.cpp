/* SPDX-License-Identifier: MIT */
#include "pet_opus_encoder.h"

#include <esp_log.h>
#include <esp_opus_enc.h>

namespace pet::audio {
namespace {
constexpr const char* kTag = "PetOpus";
}

PetOpusEncoder::~PetOpusEncoder()
{
    close();
}

bool PetOpusEncoder::open()
{
    if (encoder_ != nullptr) return false;
    esp_opus_enc_config_t config = ESP_OPUS_ENC_CONFIG_DEFAULT();
    config.sample_rate = 16000;
    config.channel = 1;
    config.bits_per_sample = 16;
    config.bitrate = 24000;
    config.frame_duration = ESP_OPUS_ENC_FRAME_DURATION_60_MS;
    config.application_mode = ESP_OPUS_ENC_APPLICATION_VOIP;
    config.complexity = 0;
    config.enable_vbr = true;
    const auto result = esp_opus_enc_open(&config, sizeof(config), &encoder_);
    if (result != ESP_AUDIO_ERR_OK || encoder_ == nullptr) {
        ESP_LOGE(kTag, "encoder initialization failed: %d", static_cast<int>(result));
        encoder_ = nullptr;
        return false;
    }
    int input_bytes = 0;
    int output_bytes = 0;
    if (esp_opus_enc_get_frame_size(encoder_, &input_bytes, &output_bytes) != ESP_AUDIO_ERR_OK ||
        input_bytes != static_cast<int>(kSamplesPerFrame * sizeof(int16_t)) || output_bytes <= 0 ||
        output_bytes > static_cast<int>(kMaxPacketBytes)) {
        ESP_LOGE(kTag, "unsupported encoder frame size");
        close();
        return false;
    }
    return true;
}

void PetOpusEncoder::close()
{
    if (encoder_ != nullptr) {
        esp_opus_enc_close(encoder_);
        encoder_ = nullptr;
    }
}

bool PetOpusEncoder::encode(Samples& samples, Packet& packet, size_t& packet_size)
{
    packet_size = 0;
    if (encoder_ == nullptr) return false;
    esp_audio_enc_in_frame_t input{};
    input.buffer = reinterpret_cast<uint8_t*>(samples.data());
    input.len = samples.size() * sizeof(samples[0]);
    esp_audio_enc_out_frame_t output{};
    output.buffer = packet.data();
    output.len = packet.size();
    const auto result = esp_opus_enc_process(encoder_, &input, &output);
    if (result != ESP_AUDIO_ERR_OK || output.encoded_bytes == 0 || output.encoded_bytes > packet.size()) {
        ESP_LOGE(kTag, "encoder frame failed: %d", static_cast<int>(result));
        return false;
    }
    packet_size = output.encoded_bytes;
    return true;
}

}  // namespace pet::audio
