#include "fps_counter.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cfloat>
#include <cstdio>
#include <mutex>

#include "platform/platform.h"

namespace asura::ui {

namespace {

using SwapCount = uint64_t (*)();
using TimingsAccum = void (*)(uint64_t*, uint64_t*);

SwapCount SwapCounter() {
  static const SwapCount counter = [] () -> SwapCount {
    // Already loaded by the SDK; only looked up.
    return reinterpret_cast<SwapCount>(
        platform::LoadedLibrarySymbol("rexgpu-mantra", "mantra_guest_swap_count"));
  }();
  return counter;
}

TimingsAccum FrameTimingsCounter() {
  static const TimingsAccum counter = [] () -> TimingsAccum {
    return reinterpret_cast<TimingsAccum>(
        platform::LoadedLibrarySymbol("rexgpu-mantra", "mantra_frame_timings_accum"));
  }();
  return counter;
}

struct PerfSnapshot {
  rex::ui::FrameStats stats;
  double cpu_ms = 0.0;
  double gpu_ms = 0.0;
  bool has_timings = false;
};

PerfSnapshot SamplePerf() {
  using Clock = std::chrono::steady_clock;
  static std::mutex mutex;
  static Clock::time_point window_start = Clock::now();
  static uint64_t window_swaps = 0;
  static uint64_t window_cpu_ns = 0;
  static uint64_t window_gpu_ns = 0;
  static PerfSnapshot cached;
  const SwapCount counter = SwapCounter();
  if (!counter) return {};
  std::lock_guard lock(mutex);
  const uint64_t swaps = counter();
  uint64_t cpu_ns = 0, gpu_ns = 0;
  const TimingsAccum timings = FrameTimingsCounter();
  if (timings) timings(&cpu_ns, &gpu_ns);
  const Clock::time_point now = Clock::now();
  const double seconds = std::chrono::duration<double>(now - window_start).count();
  if (seconds >= 0.5) {
    const uint64_t frames = swaps - window_swaps;
    cached.stats.fps = double(frames) / seconds;
    cached.stats.frame_time_ms = frames ? seconds * 1000.0 / double(frames) : 0.0;
    if (timings && frames > 0) {
      cached.cpu_ms = double(cpu_ns - window_cpu_ns) / 1e6 / double(frames);
      cached.gpu_ms = double(gpu_ns - window_gpu_ns) / 1e6 / double(frames);
      cached.has_timings = true;
    }
    window_start = now;
    window_swaps = swaps;
    window_cpu_ns = cpu_ns;
    window_gpu_ns = gpu_ns;
  }
  cached.stats.frame_count = swaps;
  return cached;
}

std::atomic<int> g_corner{0};

}  // namespace

void SetFpsCorner(int corner) { g_corner = std::clamp(corner, 0, 3); }

rex::ui::FrameStats GuestFrameStats() { return SamplePerf().stats; }

FpsCounterDialog::FpsCounterDialog(rex::ui::ImGuiDrawer* drawer, ImFont* font)
    : ImGuiDialog(drawer), font_(font) {}

void FpsCounterDialog::OnDraw(ImGuiIO& io) {
  const PerfSnapshot perf = SamplePerf();
  char text[96];
  if (perf.has_timings) {
    std::snprintf(text, sizeof(text), "%.0f FPS | CPU %.1fms | GPU %.1fms",
                  perf.stats.fps, perf.cpu_ms, perf.gpu_ms);
  } else {
    std::snprintf(text, sizeof(text), "%.0f FPS", perf.stats.fps);
  }
  ImFont* font = font_ ? font_ : ImGui::GetFont();
  const float size = std::max(14.0f, io.DisplaySize.y / 720.0f * 18.0f);
  const float margin = size * 0.6f;
  const float pad_x = size * 0.45f;
  const float pad_y = size * 0.25f;
  ImDrawList* draw = ImGui::GetForegroundDrawList();
  const ImVec2 text_size = font->CalcTextSizeA(size, FLT_MAX, 0, text);
  const int corner = g_corner.load(std::memory_order_relaxed);
  const ImVec2 at(corner & 1 ? io.DisplaySize.x - margin - text_size.x - pad_x : margin + pad_x,
                  corner & 2 ? io.DisplaySize.y - margin - text_size.y - pad_y : margin + pad_y);
  draw->AddRectFilled(
      ImVec2(at.x - pad_x, at.y - pad_y),
      ImVec2(at.x + text_size.x + pad_x, at.y + text_size.y + pad_y),
      IM_COL32(0, 0, 0, 145), size * 0.25f);
  draw->AddText(font, size, ImVec2(at.x + 1, at.y + 1), IM_COL32(0, 0, 0, 200), text);
  draw->AddText(font, size, at, IM_COL32(255, 236, 200, 255), text);
}

}  // namespace asura::ui
