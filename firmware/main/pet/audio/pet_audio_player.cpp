/* SPDX-License-Identifier: MIT */
#include "pet_audio_player.h"

#include <hal/pet/pet_hardware.h>

#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include <freertos/task.h>

#include <atomic>
#include <cstdint>

namespace pet::audio {
namespace {

constexpr size_t kRenderFrames = 240;  // 10 ms at the fixed 24 kHz output rate.
constexpr uint32_t kTaskStackWords = 4096;
constexpr UBaseType_t kTaskPriority = 4;

enum class PlayerCommandKind : uint8_t {
    Play,
    Stop,
};

struct PlayerCommand {
    PlayerCommandKind kind = PlayerCommandKind::Stop;
    const SoundProgram* program = nullptr;
    SoundRenderParameters parameters{};
};

StaticQueue_t s_queue_storage{};
uint8_t s_queue_buffer[sizeof(PlayerCommand)]{};
QueueHandle_t s_queue = nullptr;
StaticTask_t s_task_storage{};
StackType_t s_task_stack[kTaskStackWords]{};
std::atomic_bool s_playing{false};
// Set before queuing so a pending start cannot race an exclusive speech handoff.
std::atomic_bool s_busy{false};
std::atomic_bool s_paused{false};
std::atomic_bool s_quiescent{true};
bool s_started = false;

void playbackTask(void*)
{
    PetAudioEngine engine;
    int16_t output[kRenderFrames]{};

    for (;;) {
        PlayerCommand command{};
        xQueueReceive(s_queue, &command, portMAX_DELAY);
        if (s_paused.load(std::memory_order_acquire) || command.kind != PlayerCommandKind::Play ||
            command.program == nullptr || !engine.start(*command.program, command.parameters)) {
            s_busy.store(false, std::memory_order_release);
            if (s_paused.load(std::memory_order_acquire)) s_quiescent.store(true, std::memory_order_release);
            continue;
        }

        PetHardware::setAudioOutputEnabled(true);
        s_playing.store(true, std::memory_order_release);
        while (engine.playing()) {
            // Latest sound wins. A pending sound is never queued behind a stale
            // pet reaction, which keeps audible feedback aligned with the face.
            if (xQueueReceive(s_queue, &command, 0) == pdTRUE) {
                if (command.kind == PlayerCommandKind::Stop || command.program == nullptr) {
                    engine.stop();
                } else {
                    engine.start(*command.program, command.parameters);
                }
            }
            if (!engine.playing()) break;

            engine.render(output, kRenderFrames);
            if (!PetHardware::writeAudioSamples(output, kRenderFrames)) {
                engine.stop();
            }
        }
        PetHardware::setAudioOutputEnabled(false);
        s_playing.store(false, std::memory_order_release);
        s_busy.store(false, std::memory_order_release);
        if (s_paused.load(std::memory_order_acquire)) s_quiescent.store(true, std::memory_order_release);
    }
}

bool ensureTask()
{
    if (s_started) return true;

    s_queue = xQueueCreateStatic(1, sizeof(PlayerCommand), s_queue_buffer, &s_queue_storage);
    if (s_queue == nullptr) return false;
    TaskHandle_t task = xTaskCreateStaticPinnedToCore(playbackTask, "pet_audio", kTaskStackWords, nullptr,
                                                       kTaskPriority, s_task_stack, &s_task_storage, tskNO_AFFINITY);
    if (task == nullptr) return false;
    s_started = true;
    return true;
}

}  // namespace

bool PetAudioPlayer::play(const SoundProgram& program, const SoundRenderParameters& parameters)
{
    if (s_paused.load(std::memory_order_acquire) || !PetAudioEngine::validate(program, parameters) || !ensureTask())
        return false;
    const PlayerCommand command{PlayerCommandKind::Play, &program, parameters};
    s_busy.store(true, std::memory_order_release);
    return xQueueOverwrite(s_queue, &command) == pdPASS;
}

void PetAudioPlayer::stop()
{
    if (!s_started) return;
    const PlayerCommand command{};
    xQueueOverwrite(s_queue, &command);
}

void PetAudioPlayer::pause()
{
    bool expected = false;
    if (!s_paused.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) return;
    if (!s_started) {
        s_quiescent.store(true, std::memory_order_release);
        return;
    }
    s_quiescent.store(false, std::memory_order_release);
    const PlayerCommand command{};
    xQueueOverwrite(s_queue, &command);
}

void PetAudioPlayer::resume()
{
    s_paused.store(false, std::memory_order_release);
}

bool PetAudioPlayer::quiescent()
{
    return s_paused.load(std::memory_order_acquire) && s_quiescent.load(std::memory_order_acquire);
}

bool PetAudioPlayer::playing()
{
    return s_busy.load(std::memory_order_acquire) || s_playing.load(std::memory_order_acquire);
}

}  // namespace pet::audio
