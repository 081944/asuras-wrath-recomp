# rexgpu-mantra: native-renderer GPU plugin, built from this repo.
# Compiles the SDK's backend-independent GPU base sources by path so
# thirdparty/rexglue stays unmodified.
set(MANTRA_SDK_GFX "${REXSDK_DIR}/src/graphics")

# Keep the pinned SDK intact. Android wakes on both ring writes and callbacks,
# so it only needs a short polling window between adjacent command batches.
set(mantra_cp "${MANTRA_SDK_GFX}/command_processor.cpp")
if(ANDROID)
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${mantra_cp}")
    file(READ "${mantra_cp}" cp_source)
    foreach(token "loop_count > 500" "pending_fns_.push(std::move(fn));")
        string(FIND "${cp_source}" "${token}" pos)
        if(pos EQUAL -1)
            message(FATAL_ERROR "Review Android command waits after SDK update: missing ${token}")
        endif()
    endforeach()
    string(REPLACE "loop_count > 500" "loop_count >= 32" cp_source "${cp_source}")
    string(REPLACE "pending_fns_.push(std::move(fn));"
        "pending_fns_.push(std::move(fn));\n    write_ptr_index_event_->Set();"
        cp_source "${cp_source}")
    # Pass contiguous type-0 shader constant writes through the same range
    # handler as SET_CONSTANT. Preserve the SDK path for repeated registers.
    set(type0 "uint32_t write_one_reg = (packet >> 15) & 0x1;")
    string(FIND "${cp_source}" "${type0}" type0_pos)
    if(type0_pos EQUAL -1)
        message(FATAL_ERROR "Review type-0 shader constant packets after SDK update")
    endif()
    string(REPLACE "${type0}" "${type0}
  if (!write_one_reg && count > 1 && base_index >= XE_GPU_REG_SHADER_CONSTANT_000_X &&
      base_index + count <= XE_GPU_REG_SHADER_CONSTANT_511_W + 1) {
    WriteRegisterRangeFromRing(reader, base_index, count);
    return true;
  }" cp_source "${cp_source}")
    set(mantra_cp "${CMAKE_CURRENT_BINARY_DIR}/android_command_processor.cpp")
    file(CONFIGURE OUTPUT "${mantra_cp}" CONTENT "${cp_source}" @ONLY)
endif()

set(MANTRA_BASE_SOURCES
    ${MANTRA_SDK_GFX}/flags.cpp
    ${MANTRA_SDK_GFX}/register_file.cpp
    ${MANTRA_SDK_GFX}/registers.cpp
    ${MANTRA_SDK_GFX}/pipeline/shader/shader.cpp
    ${MANTRA_SDK_GFX}/format/ucode.cpp
    ${MANTRA_SDK_GFX}/sampler_info.cpp
    ${MANTRA_SDK_GFX}/graphics_system.cpp
    ${mantra_cp}
    ${MANTRA_SDK_GFX}/util/draw_extent_estimator.cpp
    ${MANTRA_SDK_GFX}/util/draw.cpp
    ${MANTRA_SDK_GFX}/packet_disassembler.cpp
    ${MANTRA_SDK_GFX}/primitive_processor.cpp
    ${MANTRA_SDK_GFX}/pipeline/render_target/cache.cpp
    ${MANTRA_SDK_GFX}/shared_memory.cpp
    ${MANTRA_SDK_GFX}/pipeline/texture/cache.cpp
    ${MANTRA_SDK_GFX}/pipeline/shader/interpreter.cpp
    ${MANTRA_SDK_GFX}/pipeline/shader/translator.cpp
    ${MANTRA_SDK_GFX}/pipeline/shader/translator_disasm.cpp
)

# Host shaders (GLSL -> SPIR-V words, #included by copy_pipelines.cpp).
find_program(MANTRA_GLSLC glslc REQUIRED)
set(MANTRA_SHADER_DIR "${CMAKE_CURRENT_SOURCE_DIR}/shaders")
set(MANTRA_SHADER_OUT "${CMAKE_CURRENT_BINARY_DIR}/shaders")
file(MAKE_DIRECTORY "${MANTRA_SHADER_OUT}")
set(MANTRA_SHADER_INCS)
# Included by upscale.frag: FidelityFX FSR 1 (MIT), Snapdragon GSR 1 (BSD-3),
# NVIDIA Image Scaling (MIT).
set(MANTRA_SHADER_HEADERS
    "${MANTRA_SHADER_DIR}/fsr1/ffx_a.h"
    "${MANTRA_SHADER_DIR}/fsr1/ffx_fsr1.h"
    "${MANTRA_SHADER_DIR}/sgsr/sgsr1.glsl"
    "${MANTRA_SHADER_DIR}/nis/nis_coef.glsl"
    "${MANTRA_SHADER_DIR}/nis/nis_scaler.glsl")
# <output name>|<source>|<extra glslc args>
foreach(_spec
    "fullscreen.vert|fullscreen.vert|"
    "copy.frag|copy.frag|"
    "copy_ms.frag|copy.frag|-DMULTISAMPLE"
    "upscale.frag|upscale.frag|"
    "upscale_easu.frag|upscale.frag|-DEASU"
    "upscale_sgsr.frag|upscale.frag|-DSGSR"
    "upscale_nis.frag|upscale.frag|-DNIS"
    "upscale_rcas.frag|upscale.frag|-DRCAS"
    "upscale_fxaa.frag|upscale.frag|-DFXAA"
    "rect_list.geom|rect_list.geom|")
  string(REPLACE "|" ";" _parts "${_spec}")
  list(GET _parts 0 _name)
  list(GET _parts 1 _src)
  list(GET _parts 2 _args)
  set(_out "${MANTRA_SHADER_OUT}/${_name}.inc")
  add_custom_command(
      OUTPUT "${_out}"
      COMMAND ${MANTRA_GLSLC} --target-env=vulkan1.1 -O -mfmt=num ${_args}
              "${MANTRA_SHADER_DIR}/${_src}" -o "${_out}"
      DEPENDS "${MANTRA_SHADER_DIR}/${_src}" ${MANTRA_SHADER_HEADERS}
      COMMENT "glslc ${_name}"
      VERBATIM)
  list(APPEND MANTRA_SHADER_INCS "${_out}")
endforeach()

add_library(rexgpu-mantra SHARED
    plugin_main.cpp
    native_graphics_system.cpp
    native_command_processor.cpp
    shader_cache.cpp
    vk_image.cpp
    copy_pipelines.cpp
    upscale_pass.cpp
    rendering_backend_dynamic.cpp
    rendering_backend_render_pass.cpp
    render_targets.cpp
    shader_interface.cpp
    solid_fill.cpp
    buffer_cache.cpp
    draw_pipelines.cpp
    pipeline_store.cpp
    guest_draw.cpp
    texture_cache.cpp
    texture_decode_bc.cpp
    texture_swap.cpp
    memexport.cpp
    movie_frame.cpp
    hud_layout.cpp
    ${ASURA_PLATFORM_SOURCES}  # the cache folder
    ${MANTRA_SHADER_INCS}
    ${MANTRA_BASE_SOURCES}
)

set_target_properties(rexgpu-mantra PROPERTIES
    CXX_VISIBILITY_PRESET hidden
    VISIBILITY_INLINES_HIDDEN ON
)
if(UNIX AND NOT APPLE)
  set_target_properties(rexgpu-mantra PROPERTIES
      BUILD_RPATH "$ORIGIN" INSTALL_RPATH "$ORIGIN" BUILD_WITH_INSTALL_RPATH ON)
elseif(WIN32)
  target_link_libraries(rexgpu-mantra PRIVATE shell32 ole32)  # platform_win.cpp
endif()

target_include_directories(rexgpu-mantra PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}
    ${MANTRA_SHADER_OUT}
    ${REXSDK_DIR}
    ${REXSDK_DIR}/include
    ${REXSDK_DIR}/thirdparty/renderdoc
)

# Plugin-local: guest-visible GPU math should not go through fast-math.
target_compile_options(rexgpu-mantra PRIVATE -fno-fast-math -Wno-unused-variable)

if(COMMAND rexglue_apply_target_settings)
  rexglue_apply_target_settings(rexgpu-mantra)   # same settings the app targets get
endif()

if(COMMAND rex_target_pch)
  rex_target_pch(rexgpu-mantra
      <mutex> <unordered_map>
      <rex/math.h> <rex/memory.h> <rex/thread/mutex.h> <rex/system/xmemory.h>
      <rex/graphics/xenos.h> <rex/graphics/registers.h>
      <rex/graphics/format/ucode.h> <rex/graphics/pipeline/shader/shader.h>)
endif()

# Everything PRIVATE. Link only rexruntime, never the rexcore/rexui object libs.
target_link_libraries(rexgpu-mantra PRIVATE rexruntime)
foreach(_t xxHash::xxhash Vulkan::Headers GPUOpen::VulkanMemoryAllocator)
  if(TARGET ${_t})
    target_link_libraries(rexgpu-mantra PRIVATE ${_t})
  endif()
endforeach()

# rexglue_setup_target stages GPU plugins only when the executable relinks;
# re-stage this one whenever it is rebuilt on its own.
if(TARGET asura_wrath)
  add_custom_command(TARGET rexgpu-mantra POST_BUILD
      COMMAND ${CMAKE_COMMAND} -E copy_if_different
          $<TARGET_FILE:rexgpu-mantra> $<TARGET_FILE_DIR:asura_wrath>
      VERBATIM)
endif()
