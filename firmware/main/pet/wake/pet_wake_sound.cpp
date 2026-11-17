/* SPDX-License-Identifier: MIT */
#include "pet_wake_sound.h"

#include <hal/pet/pet_hardware.h>

#include <freertos/FreeRTOS.h>
#include <freertos/task.h>

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>

namespace pet::wake {
namespace {

extern const uint8_t pet_wake_ack_start[] asm("_binary_pet_wake_ack_24khz_mono_s16le_pcm_start");
extern const uint8_t pet_wake_ack_end[] asm("_binary_pet_wake_ack_24khz_mono_s16le_pcm_end");

constexpr size_t kSamplesPerWrite = 480;  // 20 ms at the CoreS3's 24 kHz output rate.
// Opening the ESP codec device and its logging path needs more than a 4 KiB
// FreeRTOS stack on this board.
constexpr size_t kTaskStackWords  = 4096;

std::atomic_bool s_initialized{false};
std::atomic_bool s_playing{false};
TaskHandle_t s_task = nullptr;
StaticTask_t s_task_storage{};
StackType_t s_task_stack[kTaskStackWords]{};

void playbackTask(void*)
{
    for (;;) {
        ulTaskNotifyTake(pdTRUE, portMAX_DELAY);

        PetHardware::setAudioOutputEnabled(true);
        const auto* samples = reinterpret_cast<const int16_t*>(pet_wake_ack_start);
        const size_t count  = static_cast<size_t>(pet_wake_ack_end - pet_wake_ack_start) / sizeof(int16_t);
        std::array<int16_t, kSamplesPerWrite> output{};
        for (size_t offset = 0; offset < count; offset += output.size()) {
            const size_t chunk = (count - offset) < output.size() ? (count - offset) : output.size();
            for (size_t i = 0; i < chunk; ++i) output[i] = samples[offset + i];
            if (!PetHardware::writeAudioSamples(output.data(), chunk)) break;
        }
        PetHardware::setAudioOutputEnabled(false);
        s_playing.store(false, std::memory_order_release);
    }
}

void initialize()
{
    if (s_initialized.exchange(true, std::memory_order_acq_rel)) return;
    s_task = xTaskCreateStaticPinnedToCore(playbackTask, "pet_wake_cue", kTaskStackWords, nullptr,
                                           tskIDLE_PRIORITY + 2, s_task_stack, &s_task_storage, 0);
}

}  // namespace

bool PetWakeSound::playing()
{
    return s_playing.load(std::memory_order_acquire);
}

void PetWakeSound::playAcknowledgement()
{
    initialize();
    if (s_task == nullptr || s_playing.exchange(true, std::memory_order_acq_rel)) return;
    xTaskNotifyGive(s_task);
}

}  // namespace pet::wake
