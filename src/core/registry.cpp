// Test registry and backend bootstrap entry (run registered tests / query the root task state).

#include <map>
#include <utility>
#include <weave/debug.hpp>
#include <weave/test.hpp>

#include "core_internal.hpp"
#include "trace.hpp"

namespace weave {

namespace {
std::map<std::string, test_fn>& registry() {
  static std::map<std::string, test_fn> r;
  return r;
}

// Report any task failure nobody retrieved before the next test starts (asyncio's "Task exception
// was never retrieved", which fires at most once per task). Warning-only, like asyncio: a task
// dropped on the floor must be visible, but it does not fail the run. Both this warning and the
// run's headline go through simlog ("weave.registry"), the same stream as the core trace and the
// test suite's own lines, so SIMLOG_LEVEL controls every diagnostic uniformly.
void report_unretrieved_failures() {
  for (const debug::UnretrievedFailure& f : debug::take_unretrieved_failures()) {
    detail::trace_registry()->warn("[WARN] task {} '{}': exception was never retrieved: {}",
                                   f.task_id, f.task_name, f.what);
  }
}
}  // namespace

bool register_test(std::string name, test_fn fn) {
  registry().emplace(std::move(name), fn);
  return true;
}

namespace detail {

int root_status() {
  if (g_root < 0) return -1;
  switch (record(g_root).state) {
    case TaskState::DONE:
      return 0;
    case TaskState::FAILED:
      return 1;
    case TaskState::CANCELLED:
      return 2;
    default:
      return -1;
  }
}

int run_registered_test() {
  if (registry().empty()) return -1;
  // All registered tests run serially inside the root task: each test is a child task and the root
  // awaits its completion before running the next one; any FAILED test → the root task FAILs (the
  // whole run fails). Serial + deterministic (delta-cycle); order-independent parallelism is left
  // as a future extension.
  Task root = create_task("weave_root", [] {
    for (const auto& [name, fn] : registry()) {
      detail::trace_registry()->debug("test '{}' start", name);
      Task t = create_task(name, fn);
      t.await();
      report_unretrieved_failures();
    }
    // A fire-and-forget task of the LAST test may still land after the final await; sweep once
    // more before the root completes. Tasks still pending at this point (and failing after the run
    // has stopped) are out of scope, mirroring asyncio's interpreter-shutdown edge.
    report_unretrieved_failures();
  });
  g_root = root.id_;
  // The run's headline is the core's report, not a backend's or a testbench's: printing it on the
  // root's landing path (weave_task_main_) gives every backend the same line at the same point,
  // after the root body's unretrieved-failure sweep. The fatal path never reaches it, because the
  // run ends before a root status exists.
  detail::add_done_callback(g_root, [] {
    const int st = root_status();
    if (st == 0)
      detail::trace_registry()->info("WEAVE TEST PASSED");
    else
      detail::trace_registry()->info("WEAVE TEST FAILED (status={})", st);
  });
  return record(g_root).done_ev;
}

}  // namespace detail
}  // namespace weave
