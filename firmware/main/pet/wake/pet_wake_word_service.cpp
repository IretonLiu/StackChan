/* SPDX-License-Identifier: MIT */
#include "pet_wake_word_service.h"

#include <hal/pet/pet_hardware.h>

#include <esp_afe_sr_models.h>
#include <esp_afe_sr_iface.h>
#include <esp_ae_rate_cvt.h>
#include <esp_heap_caps.h>
#include <esp_log.h>
#include <model_path.h>

#include <freertos/FreeRTOS.h>
#include <freertos/task.h>

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>

namespace pet::wake {
namespace {

constexpr char kTag[]                  = "PetWakeNet";
constexpr uint32_t kWakeSampleRateHz   = 16000;
constexpr size_t kCapturePeriodMs      = 10;
// Gate the expensive resampler/AFE path on the microphone channel's mean
// absolute amplitude. The raw I2S read still runs every 10 ms, but quiet
// rooms do not consume CPU in WakeNet. Keep the pipeline open long enough to
// receive a complete spoken phrase after its initial consonant.
constexpr uint16_t kSpeechActivationMeanAbs = 900;
constexpr TickType_t kSpeechPipelineHoldTicks = pdMS_TO_TICKS(1500);
constexpr size_t kMaxInputChannels     = 2;
constexpr size_t kMaxSourceFrames      = 480;
// The rate converter's reported capacity includes filter headroom. At 24 kHz
// stereo input this is larger than the nominal 160 frames per 10 ms.
constexpr size_t kMaxResampledFrames   = 512;
constexpr size_t kMaxAfeInputSamples   = 2048;
// The ESP audio rate-conversion implementation uses substantial call-stack
// workspace. Keep capture separate from the small fetch task.
constexpr size_t kCaptureTaskStackWords = 8192;
constexpr size_t kDetectTaskStackWords  = 8192;
constexpr TickType_t kFetchTimeout     = pdMS_TO_TICKS(100);

extern const uint8_t pet_wake_model_start[] asm("_binary_pet_wake_model_bin_start");

struct WakeRuntime {
    std::atomic_bool initialized{false};
    std::atomic_bool active{false};
    std::atomic_bool input_active{false};
    std::atomic_bool pipeline_active{false};
    std::atomic_bool detected{false};
    std::atomic<PetWakeWordStatus> status{PetWakeWordStatus::Stopped};

    srmodel_list_t* models = nullptr;
    const esp_afe_sr_iface_t* afe = nullptr;
    esp_afe_sr_data_t* afe_data = nullptr;
    esp_ae_rate_cvt_handle_t resampler = nullptr;
    uint32_t source_sample_rate = 0;
    uint8_t source_channels = 0;
    size_t afe_feed_samples = 0;
    uint32_t resampled_capacity = 0;

    // Keep these fixed capture buffers out of the task stack. AFE creation
    // starts the capture task before listening is enabled; its first delay
    // must not overflow a stack with nearly 7 KiB of audio arrays.
    std::array<int16_t, kMaxSourceFrames * kMaxInputChannels> source{};
    std::array<int16_t, kMaxResampledFrames * kMaxInputChannels> resampled{};
    std::array<int16_t, kMaxAfeInputSamples> afe_input{};

    TaskHandle_t capture_task = nullptr;
    TaskHandle_t detect_task = nullptr;
    StaticTask_t capture_task_storage{};
    StaticTask_t detect_task_storage{};
    StackType_t* capture_task_stack = nullptr;
    StackType_t* detect_task_stack = nullptr;
};

WakeRuntime s_runtime{};

uint16_t microphoneMeanAbsolute(const int16_t* interleaved, size_t frames, uint8_t channels)
{
    if (interleaved == nullptr || frames == 0 || channels == 0) return 0;

    uint32_t total = 0;
    for (size_t frame = 0; frame < frames; ++frame) {
        const int32_t sample = interleaved[frame * channels];  // MR: microphone is channel zero.
        total += static_cast<uint32_t>(sample < 0 ? -sample : sample);
    }
    return static_cast<uint16_t>(total / frames);
}

bool initializeRuntime()
{
    if (s_runtime.initialized.load(std::memory_order_acquire)) return true;

    s_runtime.source_sample_rate = PetHardware::audioInputSampleRate();
    s_runtime.source_channels    = PetHardware::audioInputChannels();
    if (s_runtime.source_channels != kMaxInputChannels || !PetHardware::audioInputHasReference()) {
        ESP_LOGE(kTag, "WakeNet pilot requires CoreS3 MR input, got channels=%u reference=%d",
                 static_cast<unsigned>(s_runtime.source_channels), PetHardware::audioInputHasReference());
        s_runtime.status.store(PetWakeWordStatus::Fault, std::memory_order_release);
        return false;
    }
    if (s_runtime.source_sample_rate == 0 || s_runtime.source_sample_rate / 1000u > kMaxSourceFrames) {
        ESP_LOGE(kTag, "unsupported microphone sample rate: %lu", static_cast<unsigned long>(s_runtime.source_sample_rate));
        s_runtime.status.store(PetWakeWordStatus::Fault, std::memory_order_release);
        return false;
    }

    s_runtime.models = srmodel_load(pet_wake_model_start);
    char* model_name = s_runtime.models == nullptr ? nullptr : esp_srmodel_filter(s_runtime.models, ESP_WN_PREFIX, nullptr);
    if (model_name == nullptr) {
        ESP_LOGE(kTag, "embedded WakeNet model is unavailable");
        s_runtime.status.store(PetWakeWordStatus::Fault, std::memory_order_release);
        return false;
    }

    afe_config_t* config = afe_config_init("MR", s_runtime.models, AFE_TYPE_SR, AFE_MODE_HIGH_PERF);
    if (config == nullptr) {
        ESP_LOGE(kTag, "cannot create AFE configuration");
        s_runtime.status.store(PetWakeWordStatus::Fault, std::memory_order_release);
        return false;
    }
    // Keep the wake pipeline unchanged when the shared package also contains
    // the conversation-only neural VAD and noise-suppression models.
    config->vad_model_name        = nullptr;
    config->ns_model_name         = nullptr;
    config->ns_init               = false;
    config->aec_init              = true;
    config->aec_mode              = AEC_MODE_SR_HIGH_PERF;
    config->afe_perferred_core    = 1;
    config->afe_perferred_priority = 1;
    config->memory_alloc_mode     = AFE_MEMORY_ALLOC_MORE_PSRAM;

    s_runtime.afe = esp_afe_handle_from_config(config);
    s_runtime.afe_data = s_runtime.afe == nullptr ? nullptr : s_runtime.afe->create_from_config(config);
    if (s_runtime.afe_data == nullptr) {
        ESP_LOGE(kTag, "cannot create WakeNet AFE");
        s_runtime.status.store(PetWakeWordStatus::Fault, std::memory_order_release);
        return false;
    }
    s_runtime.afe_feed_samples = static_cast<size_t>(s_runtime.afe->get_feed_chunksize(s_runtime.afe_data)) *
                                 s_runtime.source_channels;
    if (s_runtime.afe_feed_samples == 0 || s_runtime.afe_feed_samples > kMaxAfeInputSamples) {
        ESP_LOGE(kTag, "unsupported AFE feed size: %u", static_cast<unsigned>(s_runtime.afe_feed_samples));
        s_runtime.status.store(PetWakeWordStatus::Fault, std::memory_order_release);
        return false;
    }

    if (s_runtime.source_sample_rate != kWakeSampleRateHz) {
        esp_ae_rate_cvt_cfg_t config = {
            .src_rate        = s_runtime.source_sample_rate,
            .dest_rate       = kWakeSampleRateHz,
            .channel         = s_runtime.source_channels,
            .bits_per_sample = ESP_AE_BIT16,
            .complexity      = 2,
            .perf_type       = ESP_AE_RATE_CVT_PERF_TYPE_SPEED,
        };
        if (esp_ae_rate_cvt_open(&config, &s_runtime.resampler) != ESP_AE_ERR_OK || s_runtime.resampler == nullptr) {
            ESP_LOGE(kTag, "cannot create %lu Hz -> 16 kHz microphone resampler",
                     static_cast<unsigned long>(s_runtime.source_sample_rate));
            s_runtime.status.store(PetWakeWordStatus::Fault, std::memory_order_release);
            return false;
        }
        const uint32_t source_frames = s_runtime.source_sample_rate / 1000u * kCapturePeriodMs;
        if (esp_ae_rate_cvt_get_max_out_sample_num(s_runtime.resampler, source_frames,
                                                   &s_runtime.resampled_capacity) != ESP_AE_ERR_OK ||
            s_runtime.resampled_capacity == 0 || s_runtime.resampled_capacity > kMaxResampledFrames) {
            ESP_LOGE(kTag, "unsupported resampler output capacity: %lu",
                     static_cast<unsigned long>(s_runtime.resampled_capacity));
            s_runtime.status.store(PetWakeWordStatus::Fault, std::memory_order_release);
            return false;
        }
    }

    // The face scanline cache needs fast internal RAM. Wake task stacks can
    // reside in PSRAM, leaving internal heap available to Wi-Fi/TLS and AFE.
    s_runtime.capture_task_stack = static_cast<StackType_t*>(heap_caps_malloc(
        kCaptureTaskStackWords * sizeof(StackType_t), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
    s_runtime.detect_task_stack = static_cast<StackType_t*>(heap_caps_malloc(
        kDetectTaskStackWords * sizeof(StackType_t), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
    if (s_runtime.capture_task_stack == nullptr || s_runtime.detect_task_stack == nullptr) {
        heap_caps_free(s_runtime.capture_task_stack);
        heap_caps_free(s_runtime.detect_task_stack);
        s_runtime.capture_task_stack = nullptr;
        s_runtime.detect_task_stack = nullptr;
        ESP_LOGE(kTag, "cannot allocate WakeNet task stacks in PSRAM");
        s_runtime.status.store(PetWakeWordStatus::Fault, std::memory_order_release);
        return false;
    }

    s_runtime.capture_task = xTaskCreateStaticPinnedToCore(
        [](void*) {
            size_t buffered_samples = 0;
            TickType_t last_speech_tick = 0;
            bool input_enabled = false;

            for (;;) {
                if (!s_runtime.active.load(std::memory_order_acquire)) {
                    if (input_enabled) {
                        if (!PetHardware::setAudioInputEnabled(false)) {
                            ESP_LOGE(kTag, "Cannot release microphone");
                            s_runtime.status.store(PetWakeWordStatus::Fault, std::memory_order_release);
                            vTaskDelay(pdMS_TO_TICKS(1000));
                            continue;
                        }
                        input_enabled = false;
                        s_runtime.input_active.store(false, std::memory_order_release);
                    }
                    buffered_samples = 0;
                    s_runtime.pipeline_active.store(false, std::memory_order_release);
                    vTaskDelay(pdMS_TO_TICKS(kCapturePeriodMs));
                    continue;
                }
                if (!input_enabled) {
                    if (!PetHardware::setAudioInputEnabled(true)) {
                        // A transient codec/I2C error must not permanently disable
                        // the wake phrase. Honor stop requests between retries.
                        ESP_LOGW(kTag, "Cannot open microphone; retrying in one second");
                        s_runtime.status.store(PetWakeWordStatus::Fault, std::memory_order_release);
                        vTaskDelay(pdMS_TO_TICKS(1000));
                        continue;
                    }
                    input_enabled = true;
                    s_runtime.input_active.store(true, std::memory_order_release);
                    s_runtime.status.store(PetWakeWordStatus::Listening, std::memory_order_release);
                }

                const size_t source_frames = s_runtime.source_sample_rate / 1000u * kCapturePeriodMs;
                const size_t source_samples = source_frames * s_runtime.source_channels;
                if (source_frames == 0 || source_frames > kMaxSourceFrames ||
                    !PetHardware::readAudioSamples(s_runtime.source.data(), source_samples)) {
                    ESP_LOGW(kTag, "microphone read failed");
                    vTaskDelay(pdMS_TO_TICKS(kCapturePeriodMs));
                    continue;
                }

                const TickType_t now = xTaskGetTickCount();
                const bool loud = microphoneMeanAbsolute(s_runtime.source.data(), source_frames,
                                                         s_runtime.source_channels) >= kSpeechActivationMeanAbs;
                if (loud) last_speech_tick = now;

                if (!s_runtime.pipeline_active.load(std::memory_order_acquire)) {
                    if (!loud) continue;
                    // The detector has been idle for at least the pipeline hold,
                    // so no fetch call is still using the prior AFE buffer.
                    s_runtime.afe->reset_buffer(s_runtime.afe_data);
                    buffered_samples = 0;
                    s_runtime.pipeline_active.store(true, std::memory_order_release);
                } else if (!loud && static_cast<TickType_t>(now - last_speech_tick) >= kSpeechPipelineHoldTicks) {
                    s_runtime.pipeline_active.store(false, std::memory_order_release);
                    buffered_samples = 0;
                    continue;
                }

                const int16_t* processed = s_runtime.source.data();
                size_t processed_frames = source_frames;
                if (s_runtime.resampler != nullptr) {
                    uint32_t output_frames = s_runtime.resampled_capacity;
                    if (esp_ae_rate_cvt_process(s_runtime.resampler,
                                                reinterpret_cast<esp_ae_sample_t>(s_runtime.source.data()), source_frames,
                                                reinterpret_cast<esp_ae_sample_t>(s_runtime.resampled.data()),
                                                &output_frames) != ESP_AE_ERR_OK) {
                        ESP_LOGW(kTag, "microphone resampling failed");
                        continue;
                    }
                    processed = s_runtime.resampled.data();
                    processed_frames = output_frames;
                }

                const size_t processed_samples = processed_frames * s_runtime.source_channels;
                if (processed_samples > s_runtime.afe_input.size() - buffered_samples) {
                    ESP_LOGW(kTag, "WakeNet input buffer overflow; dropping audio");
                    buffered_samples = 0;
                    continue;
                }
                for (size_t i = 0; i < processed_samples; ++i) s_runtime.afe_input[buffered_samples + i] = processed[i];
                buffered_samples += processed_samples;

                while (buffered_samples >= s_runtime.afe_feed_samples &&
                       s_runtime.active.load(std::memory_order_acquire)) {
                    s_runtime.afe->feed(s_runtime.afe_data, s_runtime.afe_input.data());
                    const size_t remaining = buffered_samples - s_runtime.afe_feed_samples;
                    for (size_t i = 0; i < remaining; ++i) {
                        s_runtime.afe_input[i] = s_runtime.afe_input[i + s_runtime.afe_feed_samples];
                    }
                    buffered_samples = remaining;
                }
            }
        },
        "pet_wake_capture", kCaptureTaskStackWords, nullptr, tskIDLE_PRIORITY + 3, s_runtime.capture_task_stack,
        &s_runtime.capture_task_storage, 0);

    s_runtime.detect_task = xTaskCreateStaticPinnedToCore(
        [](void*) {
            for (;;) {
                if (!s_runtime.active.load(std::memory_order_acquire) ||
                    !s_runtime.pipeline_active.load(std::memory_order_acquire)) {
                    vTaskDelay(pdMS_TO_TICKS(kCapturePeriodMs));
                    continue;
                }
                afe_fetch_result_t* result = s_runtime.afe->fetch_with_delay(s_runtime.afe_data, kFetchTimeout);
                if (result == nullptr || result->ret_value == ESP_FAIL) continue;
                if (result->wakeup_state != WAKENET_DETECTED) continue;

                s_runtime.active.store(false, std::memory_order_release);
                s_runtime.pipeline_active.store(false, std::memory_order_release);
                s_runtime.detected.store(true, std::memory_order_release);
                s_runtime.status.store(PetWakeWordStatus::Cooldown, std::memory_order_release);
                ESP_LOGI(kTag, "wake phrase detected: %s", PetWakeWordService::kPhrase);
            }
        },
        "pet_wake_detect", kDetectTaskStackWords, nullptr, tskIDLE_PRIORITY + 3, s_runtime.detect_task_stack,
        &s_runtime.detect_task_storage, 1);

    if (s_runtime.capture_task == nullptr || s_runtime.detect_task == nullptr) {
        ESP_LOGE(kTag, "cannot create WakeNet tasks");
        s_runtime.status.store(PetWakeWordStatus::Fault, std::memory_order_release);
        return false;
    }

    s_runtime.initialized.store(true, std::memory_order_release);
    ESP_LOGI(kTag, "WakeNet ready: model=%s, input=%lu Hz MR, AFE feed=%u", model_name,
             static_cast<unsigned long>(s_runtime.source_sample_rate), static_cast<unsigned>(s_runtime.afe_feed_samples));
    return true;
}

}  // namespace

bool PetWakeWordService::start()
{
    if (!initializeRuntime()) return false;
    s_runtime.detected.store(false, std::memory_order_release);
    s_runtime.pipeline_active.store(false, std::memory_order_release);
    s_runtime.afe->reset_buffer(s_runtime.afe_data);
    s_runtime.active.store(true, std::memory_order_release);
    s_runtime.status.store(PetWakeWordStatus::Listening, std::memory_order_release);
    return true;
}

void PetWakeWordService::stop()
{
    s_runtime.active.store(false, std::memory_order_release);
    s_runtime.pipeline_active.store(false, std::memory_order_release);
    s_runtime.detected.store(false, std::memory_order_release);
    if (s_runtime.initialized.load(std::memory_order_acquire)) {
        s_runtime.status.store(PetWakeWordStatus::Stopped, std::memory_order_release);
    }
}

bool PetWakeWordService::consumeDetected()
{
    return s_runtime.detected.exchange(false, std::memory_order_acq_rel);
}

PetWakeWordStatus PetWakeWordService::status() const
{
    return s_runtime.status.load(std::memory_order_acquire);
}

bool PetWakeWordService::inputActive() const
{
    return s_runtime.input_active.load(std::memory_order_acquire);
}

}  // namespace pet::wake
