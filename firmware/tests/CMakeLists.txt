cmake_minimum_required(VERSION 3.16)

project(stackchan_firmware_tests LANGUAGES CXX)

enable_testing()
find_package(Python3 REQUIRED COMPONENTS Interpreter)

# These tests assert their results. A Release configuration defines NDEBUG, which
# compiles every assert() away and turns the suite into a no-op that always passes.
# Undefine it after CMAKE_CXX_FLAGS so assertions stay active in every build type.
add_compile_options(-UNDEBUG)

add_test(NAME face_preset_compiler_test
    COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/face_preset_compiler_test.py)

add_test(NAME face_schema_test
    COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/face_schema_test.py)

add_test(NAME pet_pixel_defaults_test
    COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/pet_pixel_defaults_test.py)

add_executable(motion_math_test
    motion_math_test.cpp
    ../main/stackchan/motion/motion_math.cpp
)

target_include_directories(motion_math_test PRIVATE
    ../main
)

target_compile_features(motion_math_test PRIVATE cxx_std_17)

add_test(NAME motion_math_test COMMAND $<TARGET_FILE:motion_math_test>)

add_executable(pet_audio_engine_test
    pet_audio_engine_test.cpp
    ../main/pet/audio/pet_audio_engine.cpp
    ../main/pet/audio/pet_audio_programs.cpp
)

target_include_directories(pet_audio_engine_test PRIVATE
    ../main
)

target_compile_features(pet_audio_engine_test PRIVATE cxx_std_17)

add_test(NAME pet_audio_engine_test COMMAND $<TARGET_FILE:pet_audio_engine_test>)

add_executable(pet_mdns_policy_test pet_mdns_policy_test.cpp)
target_include_directories(pet_mdns_policy_test PRIVATE ../main)
target_compile_features(pet_mdns_policy_test PRIVATE cxx_std_17)
add_test(NAME pet_mdns_policy_test COMMAND $<TARGET_FILE:pet_mdns_policy_test>)

add_executable(pet_speech_gate_test pet_speech_gate_test.cpp)
target_include_directories(pet_speech_gate_test PRIVATE ../main)
target_compile_features(pet_speech_gate_test PRIVATE cxx_std_17)
add_test(NAME pet_speech_gate_test COMMAND $<TARGET_FILE:pet_speech_gate_test>)

add_executable(pet_speech_stream_policy_test pet_speech_stream_policy_test.cpp)
target_include_directories(pet_speech_stream_policy_test PRIVATE ../main)
target_compile_features(pet_speech_stream_policy_test PRIVATE cxx_std_17)
add_test(NAME pet_speech_stream_policy_test COMMAND $<TARGET_FILE:pet_speech_stream_policy_test>)

add_executable(pet_speech_drain_test pet_speech_drain_test.cpp)
target_include_directories(pet_speech_drain_test PRIVATE ../main)
target_compile_features(pet_speech_drain_test PRIVATE cxx_std_17)
add_test(NAME pet_speech_drain_test COMMAND $<TARGET_FILE:pet_speech_drain_test>)

add_executable(pet_voice_activity_test
    pet_voice_activity_test.cpp
    ../main/pet/audio/pet_voice_activity.cpp
)
target_include_directories(pet_voice_activity_test PRIVATE ../main)
target_compile_features(pet_voice_activity_test PRIVATE cxx_std_17)
add_test(NAME pet_voice_activity_test COMMAND $<TARGET_FILE:pet_voice_activity_test>)

add_executable(face_pixel_compositor_test
    face_pixel_compositor_test.cpp
)

target_include_directories(face_pixel_compositor_test PRIVATE
    ../main
)

target_compile_features(face_pixel_compositor_test PRIVATE cxx_std_17)

add_test(NAME face_pixel_compositor_test COMMAND $<TARGET_FILE:face_pixel_compositor_test>)

add_executable(pixel_face_rasterizer_test pixel_face_rasterizer_test.cpp)
target_include_directories(pixel_face_rasterizer_test PRIVATE ../main)
target_compile_features(pixel_face_rasterizer_test PRIVATE cxx_std_17)
add_test(NAME pixel_face_rasterizer_test COMMAND $<TARGET_FILE:pixel_face_rasterizer_test>)

add_executable(water_pixel_render_test water_pixel_render_test.cpp)
target_include_directories(water_pixel_render_test PRIVATE ../main)
target_compile_features(water_pixel_render_test PRIVATE cxx_std_17)
target_compile_definitions(water_pixel_render_test PRIVATE CONFIG_PET_WATER_ANIMATION=1)
add_test(NAME water_pixel_render_test COMMAND $<TARGET_FILE:water_pixel_render_test>)

add_executable(water_bottle_morph_test water_bottle_morph_test.cpp)
target_include_directories(water_bottle_morph_test PRIVATE ../main)
target_compile_features(water_bottle_morph_test PRIVATE cxx_std_17)
add_test(NAME water_bottle_morph_test COMMAND $<TARGET_FILE:water_bottle_morph_test>)

add_executable(water_animation_test water_animation_test.cpp)
target_include_directories(water_animation_test PRIVATE ../main)
target_compile_features(water_animation_test PRIVATE cxx_std_17)
add_test(NAME water_animation_test COMMAND $<TARGET_FILE:water_animation_test>)

add_executable(pixel_status_overlay_test pixel_status_overlay_test.cpp)
target_include_directories(pixel_status_overlay_test PRIVATE ../main)
target_compile_features(pixel_status_overlay_test PRIVATE cxx_std_17)
add_test(NAME pixel_status_overlay_test COMMAND $<TARGET_FILE:pixel_status_overlay_test>)

add_executable(face_outline_coverage_test face_outline_coverage_test.cpp)
target_include_directories(face_outline_coverage_test PRIVATE ../main)
target_compile_features(face_outline_coverage_test PRIVATE cxx_std_17)
add_test(NAME face_outline_coverage_test COMMAND $<TARGET_FILE:face_outline_coverage_test>)

add_executable(pet_servo_power_policy_test pet_servo_power_policy_test.cpp)
target_include_directories(pet_servo_power_policy_test PRIVATE ../main)
target_compile_features(pet_servo_power_policy_test PRIVATE cxx_std_17)
add_test(NAME pet_servo_power_policy_test COMMAND $<TARGET_FILE:pet_servo_power_policy_test>)

add_executable(pet_hardware_policy_test
    pet_hardware_policy_test.cpp
    ../main/hal/pet/pet_hardware_policy.cpp
)

target_include_directories(pet_hardware_policy_test PRIVATE
    ../main
)

target_compile_features(pet_hardware_policy_test PRIVATE cxx_std_17)

add_test(NAME pet_hardware_policy_test COMMAND $<TARGET_FILE:pet_hardware_policy_test>)

add_test(NAME pet_intent_contract_generated_test
    COMMAND ${Python3_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/../tools/generate_pet_intent_contract.py --check --cpp-only)

add_executable(pet_intent_json_test pet_intent_json_test.cpp)
target_include_directories(pet_intent_json_test PRIVATE ../main)
target_compile_features(pet_intent_json_test PRIVATE cxx_std_17)
target_compile_definitions(pet_intent_json_test PRIVATE PET_INTENT_FIXTURES="${CMAKE_CURRENT_SOURCE_DIR}/../pet_protocol/intent-fixtures.json")
if(DEFINED ENV{IDF_PATH} AND EXISTS "$ENV{IDF_PATH}/components/json/cJSON/cJSON.c")
    enable_language(C)
    target_sources(pet_intent_json_test PRIVATE "$ENV{IDF_PATH}/components/json/cJSON/cJSON.c")
    target_include_directories(pet_intent_json_test PRIVATE "$ENV{IDF_PATH}/components/json/cJSON")
else()
    find_package(PkgConfig REQUIRED)
    pkg_check_modules(CJSON REQUIRED IMPORTED_TARGET libcjson)
    target_link_libraries(pet_intent_json_test PRIVATE PkgConfig::CJSON)
endif()
add_test(NAME pet_intent_json_test COMMAND $<TARGET_FILE:pet_intent_json_test>)

add_executable(pet_wake_capture_policy_test pet_wake_capture_policy_test.cpp)
target_include_directories(pet_wake_capture_policy_test PRIVATE ../main)
target_compile_features(pet_wake_capture_policy_test PRIVATE cxx_std_17)
add_test(NAME pet_wake_capture_policy_test COMMAND $<TARGET_FILE:pet_wake_capture_policy_test>)

add_executable(pet_wifi_retry_policy_test pet_wifi_retry_policy_test.cpp)
target_include_directories(pet_wifi_retry_policy_test PRIVATE ../main)
target_compile_features(pet_wifi_retry_policy_test PRIVATE cxx_std_17)
add_test(NAME pet_wifi_retry_policy_test COMMAND $<TARGET_FILE:pet_wifi_retry_policy_test>)

add_executable(pairing_window_test
    pairing_window_test.cpp
    ../main/pet/provisioning/pairing_window.cpp
)
target_include_directories(pairing_window_test PRIVATE ../main)
target_compile_features(pairing_window_test PRIVATE cxx_std_17)
add_test(NAME pairing_window_test COMMAND $<TARGET_FILE:pairing_window_test>)

add_executable(pet_face_behaviour_controller_test
    pet_face_behaviour_controller_test.cpp
    ../main/pet/behaviour/pet_face_behaviour_controller.cpp
)

target_include_directories(pet_face_behaviour_controller_test PRIVATE
    ../main
)

target_compile_features(pet_face_behaviour_controller_test PRIVATE cxx_std_17)

add_test(NAME pet_face_behaviour_controller_test COMMAND $<TARGET_FILE:pet_face_behaviour_controller_test>)

add_executable(pet_light_behaviour_controller_test
    pet_light_behaviour_controller_test.cpp
    ../main/pet/behaviour/pet_light_behaviour_controller.cpp
)

target_include_directories(pet_light_behaviour_controller_test PRIVATE
    ../main
)

target_compile_features(pet_light_behaviour_controller_test PRIVATE cxx_std_17)

add_test(NAME pet_light_behaviour_controller_test COMMAND $<TARGET_FILE:pet_light_behaviour_controller_test>)

add_executable(face_expression_test
    face_expression_test.cpp
    ../main/pet/face/face.cpp
    ../main/pet/face/glyph_paths.cpp
    ../main/pet/face/face_animation.cpp
)

target_include_directories(face_expression_test PRIVATE
    ../main
)

target_compile_features(face_expression_test PRIVATE cxx_std_17)

add_test(NAME face_expression_test COMMAND $<TARGET_FILE:face_expression_test>)

add_executable(motion_response_test
    motion_response_test.cpp
    ../main/pet/preset/motion_response.cpp
)

target_include_directories(motion_response_test PRIVATE
    ../main
)

target_compile_features(motion_response_test PRIVATE cxx_std_17)

add_test(NAME motion_response_test COMMAND $<TARGET_FILE:motion_response_test>)

add_executable(face_pose_engine_test
    face_pose_engine_test.cpp
    ../main/pet/preset/face_pose_engine.cpp
    ../main/pet/preset/motion_response.cpp
    ../main/pet/shape/rounded_polygon.cpp
    ../main/pet/shape/shape_path.cpp
)

target_include_directories(face_pose_engine_test PRIVATE
    ../main
)

target_compile_features(face_pose_engine_test PRIVATE cxx_std_17)

add_test(NAME face_pose_engine_test COMMAND $<TARGET_FILE:face_pose_engine_test>)

add_executable(face_animation_engine_test
    face_animation_engine_test.cpp
    ../main/pet/preset/face_animation_engine.cpp
    ../main/pet/preset/face_pose_engine.cpp
    ../main/pet/preset/motion_response.cpp
    ../main/pet/shape/rounded_polygon.cpp
    ../main/pet/shape/shape_path.cpp
)

target_include_directories(face_animation_engine_test PRIVATE
    ../main
)

target_compile_features(face_animation_engine_test PRIVATE cxx_std_17)

add_test(NAME face_animation_engine_test COMMAND $<TARGET_FILE:face_animation_engine_test>)

add_executable(face_drawing_mailbox_test
    face_drawing_mailbox_test.cpp
    ../main/pet/face/face_drawing_mailbox.cpp
)

target_include_directories(face_drawing_mailbox_test PRIVATE
    ../main
)

target_compile_features(face_drawing_mailbox_test PRIVATE cxx_std_17)

add_test(NAME face_drawing_mailbox_test COMMAND $<TARGET_FILE:face_drawing_mailbox_test>)

add_executable(shape_core_test
    shape_core_test.cpp
    ../main/pet/shape/circle.cpp
    ../main/pet/shape/rounded_polygon.cpp
    ../main/pet/shape/shape_path.cpp
    ../main/pet/shape/shape_face_adapter.cpp
    ../main/pet/preset/face_preset_evaluator.cpp
    ../main/pet/preset/face_preset_renderer.cpp
    ../main/pet/shape/soft_polygon.cpp
)

target_include_directories(shape_core_test PRIVATE
    ../main
)

target_compile_features(shape_core_test PRIVATE cxx_std_17)

add_test(NAME shape_core_test COMMAND $<TARGET_FILE:shape_core_test>)

add_executable(face_preview
    face_preview.cpp
    face_svg_renderer.cpp
    ../main/pet/face/face.cpp
    ../main/pet/face/glyph_paths.cpp
)

target_include_directories(face_preview PRIVATE
    ../main
)

target_compile_features(face_preview PRIVATE cxx_std_17)

add_executable(shape_preview
    shape_preview.cpp
    ../main/pet/shape/shape_path.cpp
    ../main/pet/shape/rounded_polygon.cpp
    ../main/pet/shape/soft_polygon.cpp
)

target_include_directories(shape_preview PRIVATE
    ../main
)

target_compile_features(shape_preview PRIVATE cxx_std_17)

