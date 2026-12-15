#pragma once

// The examples' report lines go through simlog ("weave.example") — the same stream, level control
// and simulator-time stamp as weave's own diagnostics. Example-only helper.

#include <simlog/simlog.h>

#include <memory>

namespace weave_demo {

inline std::shared_ptr<spdlog::logger> log() {
  static const auto l = simlog::get("weave.example");
  return l;
}

}  // namespace weave_demo
