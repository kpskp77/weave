#pragma once

// The test suite's own report lines, through simlog ("weave.test"): same stream, level control and
// simulator-time stamp as the core trace and the run headline. Test side only (like
// case_runner.hpp).

#include <simlog/simlog.h>

#include <memory>

namespace weave_test {

inline std::shared_ptr<spdlog::logger> log() {
  static const auto l = simlog::get("weave.test");
  return l;
}

}  // namespace weave_test
