/*
 * SPDX-License-Identifier: MIT
 */
#pragma once

#include "face_motion.h"
#include "face_pose_engine.h"

#include <array>
#include <cstdint>

namespace pet::preset {

inline constexpr uint32_t kFaceTransitionGuardDurationMs = 120;
inline constexpr uint8_t kMaxFaceTransitionGuardChannels = 2 * kMaxFacePoseTargets;

enum class FaceMotionSource : uint8_t {
    Keyframes,
    Sine,
};

struct FaceMotionKeyframe {
    float time_seconds = 0.0f;
    float value        = 0.0f;
};

/** A bounded scalar source selected by compiled preset data. */
struct FaceMotionTrackDefinition {
    uint8_t node_index      = 0;
    FacePoseChannel channel = FacePoseChannel::TransformTranslationX;
    uint8_t element_index   = 0;
    uint8_t priority        = 0;
    MotionResponseProfile response{};
    FaceMotionSource source             = FaceMotionSource::Keyframes;
    const FaceMotionKeyframe* keyframes = nullptr;
    uint8_t keyframe_count              = 0;
    MotionEasing easing                 = MotionEasing::Linear;
    // Parameters for FaceMotionSource::Sine.  They are ignored by keyframes.
    float center         = 0.0f;
    float amplitude      = 0.0f;
    float period_seconds = 1.0f;
    float phase_radians  = 0.0f;
    // Transition tracks sample their first key from the live evaluated face
    // when their goal activates; loops retain authored starts.
    bool capture_start    = false;
    // Editor/compiler invariant: the terminal key is the selected pose value.
    bool linked_terminal  = false;
};

struct FaceMotionProgramDefinition {
    const char* id                          = nullptr;
    const FaceMotionTrackDefinition* tracks = nullptr;
    uint8_t track_count                     = 0;
    float duration_seconds                  = 0.0f;
    bool loop                               = false;
    uint8_t priority                        = 0;
};

/** A named, event-selectable compiled animation goal. */
struct FaceAnimationGoalDefinition {
    const char* id                                  = nullptr;
    const char* pose_id                             = nullptr;
    FaceAnimationEventMask event_mask               = kNoFaceAnimationEvent;
    uint8_t priority                                = 0;
    uint32_t duration_ms                            = 0;
    const FaceMotionProgramDefinition* programs     = nullptr;
    uint8_t program_count                           = 0;
};

/** Fixed-capacity state for the generic event/program scheduler. */
struct FaceAnimationRuntime {
    FacePoseRuntime pose{};
    std::array<FacePoseRuntimeTarget, kMaxFacePoseTargets> pose_baseline{};
    // Fixed, allocation-free captured starts for every possible active track.
    std::array<std::array<float, kMaxFaceMotionTracks>, kMaxFaceMotionPrograms> captured_starts{};
    // A generic handoff envelope protects the union of outgoing and
    // destination pose channels, including channels without authored tracks.
    std::array<FacePoseChannelReference, kMaxFaceTransitionGuardChannels> transition_guard_channels{};
    std::array<float, kMaxFaceTransitionGuardChannels> transition_guard_starts{};
    uint8_t transition_guard_count      = 0;
    uint32_t transition_guard_elapsed_ms = 0;
    bool transition_guard_active         = false;
    // The app rebuilds `evaluation` from authored base nodes before every
    // advance. Keep the last rendered result so an automatic goal completion
    // can hand off from Alert/Sleepy/etc., not briefly from neutral base.
    FacePresetEvaluation last_evaluation{};
    bool last_evaluation_valid = false;
    // Local behavior can hold a transient goal beyond its authored auto-expiry.
    bool hold_active_goal = false;
    const FaceAnimationGoalDefinition* active_goal  = nullptr;
    const FaceAnimationGoalDefinition* default_goal = nullptr;
    uint32_t elapsed_ms                             = 0;
    bool initialized                                = false;
};

[[nodiscard]] bool initializeFaceAnimation(const FacePresetDefinition& preset, const FacePresetEvaluation& base,
                                           FaceAnimationRuntime& runtime);
[[nodiscard]] bool dispatchFaceAnimation(const FacePresetDefinition& preset, FaceAnimationEvent event,
                                         const FacePresetEvaluation& current, FaceAnimationRuntime& runtime);
// Internal semantic callers may select an existing compiled goal by ID. Network
// input must first pass through the fixed PetExpression whitelist.
[[nodiscard]] bool dispatchFaceAnimationGoal(const FacePresetDefinition& preset, const char* goal_id,
                                             const FacePresetEvaluation& current, FaceAnimationRuntime& runtime,
                                             bool hold = false);
[[nodiscard]] bool advanceFaceAnimation(const FacePresetDefinition& preset, float delta_seconds,
                                        FacePresetEvaluation& evaluation, FaceAnimationRuntime& runtime,
                                        bool* changed = nullptr);

}  // namespace pet::preset
