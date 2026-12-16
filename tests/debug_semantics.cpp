// Wait-graph diagnostics self-check: a blocked task reports its in-weave blocking point and how
// long it has been held there (in simulation time), a PENDING task is live but not a waiter, a
// landed task leaves the graph, and dump() is callable from a task and from outside any task
// without throwing (it reports through simlog, "weave.debug", so a run shows the graph in the same
// stream as the core trace). Each case prints [PASS]/[FAIL] through run_case, and report summarises
// at the end (see case_runner.hpp). It shares the assertion-body style with task_semantics.cpp and
// is regressed by both the weave_smoke_sc and weave_smoke_svdpi backends.

#include <exception>
#include <stdexcept>
#include <string>
#include <weave/weave.hpp>

#include "../src/core/core_internal.hpp"
#include "case_runner.hpp"

using namespace weave;
using namespace weave::literals;
using weave_test::report;
using weave_test::run_case;

namespace {

const debug::Waiter* find_waiter(const debug::Snapshot& snap, int task_id) {
  for (const debug::Waiter& w : snap.waiters) {
    if (w.task_id == task_id) return &w;
  }
  return nullptr;
}

bool has_live(const debug::Snapshot& snap, const std::string& name) {
  for (const std::string& n : snap.pending_tasks) {
    if (n == name) return true;
  }
  return false;
}

}  // namespace

WEAVE_TEST(debug_semantics) {
  // case 1: a task blocked in Event::wait shows up with its id, name and backend event, and leaves
  // the graph once it has landed
  run_case(__func__, "case1", [&] {
    Event gate, parked;
    auto t = create_task("parked_waiter", [&] {
      parked.set();
      gate.wait();
    });
    parked.wait();  // The child has suspended in gate.wait()
    const debug::Snapshot snap = debug::snapshot();
    const debug::Waiter* w = find_waiter(snap, t.id());
    if (w == nullptr) throw std::logic_error("case1: a blocked task must appear in the wait graph");
    if (w->task_name != "parked_waiter")
      throw std::logic_error("case1: the waiter must carry the task name");
    if (w->ev_id < 0) throw std::logic_error("case1: the waiter must carry its backend event id");
    if (w->blocked_for.count() < 0)
      throw std::logic_error("case1: the wait age must not be negative");
    if (!has_live(snap, "parked_waiter"))
      throw std::logic_error("case1: a blocked task is also a live task");
    if (!snap.ownerless_waiters.empty())
      throw std::logic_error("case1: a task wait must not be reported as an ownerless wait");
    gate.set();
    t.await();
    const debug::Snapshot after = debug::snapshot();
    if (find_waiter(after, t.id()) != nullptr)
      throw std::logic_error("case1: a landed task must leave the wait graph");
    if (has_live(after, "parked_waiter"))
      throw std::logic_error("case1: a terminal task must leave the live list");
  });

  // case 2: the age of a wait is simulation time — it advances with the simulation clock, not with
  // a wall clock, while the task stays parked
  run_case(__func__, "case2", [&] {
    Event gate, parked;
    auto t = create_task("aged_waiter", [&] {
      parked.set();
      gate.wait();  // No timeout leg: nothing but gate.set() can release it
    });
    parked.wait();
    sleep(2_ms);
    const debug::Snapshot snap = debug::snapshot();
    const debug::Waiter* w = find_waiter(snap, t.id());
    if (w == nullptr) throw std::logic_error("case2: the parked task must still be in the graph");
    if (w->blocked_for < 2_ms)
      throw std::logic_error("case2: the wait age must follow simulation time (>= 2ms)");
    gate.set();
    t.await();
  });

  // case 3: a task that has been created but has not run yet is live, not a waiter
  run_case(__func__, "case3", [&] {
    Event gate, started;
    auto t = create_task("never_started", [&] {
      started.set();
      gate.wait();
    });
    const debug::Snapshot snap = debug::snapshot();  // No blocking point crossed yet
    if (!has_live(snap, "never_started"))
      throw std::logic_error("case3: a PENDING task must be listed as live");
    if (find_waiter(snap, t.id()) != nullptr)
      throw std::logic_error("case3: a PENDING task is not blocked on anything yet");
    started.wait();
    gate.set();
    t.await();
  });

  // case 4: a non-Event suspension (the timeout leg of sleep) is reported as well, and dump()
  // prints without suspending or throwing, from a task and from a plain call
  run_case(__func__, "case4", [&] {
    Event parked;
    auto t = create_task("sleeping_waiter", [&] {
      parked.set();
      sleep(1_ms);  // Suspension on a timer leg, not on an Event waiter
    });
    parked.wait();
    const debug::Snapshot snap = debug::snapshot();
    const debug::Waiter* w = find_waiter(snap, t.id());
    if (w == nullptr) throw std::logic_error("case4: a sleeping task must appear in the graph");
    if (w->blocked_for >= 1_ms)
      throw std::logic_error("case4: a just-blocked task must not look expired yet");
    debug::dump("case4-blocked");  // Must print the waiter above and return
    t.await();
    debug::dump(nullptr);  // A null tag must fall back to the default prefix
    debug::dump("");       // Likewise an empty tag
    const debug::Snapshot after = debug::snapshot();
    if (find_waiter(after, t.id()) != nullptr)
      throw std::logic_error("case4: the woken task must have left the graph");
  });

  // case 5: a FAILED task nobody retrieved is reported exactly once by the internal
  // unretrieved-failure sweep (asyncio's "Task exception was never retrieved"), while an awaited
  // failure is never listed; reporting does not consume the exception itself — a later await
  // still rethrows it
  run_case(__func__, "case5", [&] {
    auto orphan = create_task("dbg5_orphan", [] { throw std::runtime_error("dbg5_boom"); });
    auto retrieved = create_task("dbg5_retrieved", [] { throw std::runtime_error("dbg5_seen"); });
    try {
      retrieved.await();
      throw std::logic_error("case5: unreachable");
    } catch (const std::runtime_error&) {
      // Expected path: await retrieves the failure
    }
    // dbg5_orphan was created first and its body never crosses a blocking point, so it has already
    // landed by the time the await above returns
    const auto unretrieved = detail::take_unretrieved_failures();
    if (unretrieved.size() != 1)
      throw std::logic_error("case5: exactly the unawaited failure must be reported");
    if (unretrieved[0].task_id != orphan.id())
      throw std::logic_error("case5: the reported task must be the orphan");
    if (unretrieved[0].task_name != "dbg5_orphan")
      throw std::logic_error("case5: the report must carry the task name");
    if (unretrieved[0].what != "dbg5_boom")
      throw std::logic_error("case5: the report must carry the failure's what()");
    const auto again = detail::take_unretrieved_failures();
    if (!again.empty()) throw std::logic_error("case5: each failure must be reported at most once");
    try {
      orphan.await();
      throw std::logic_error("case5: unreachable");
    } catch (const std::runtime_error& e) {
      if (std::string(e.what()) != "dbg5_boom")
        throw std::logic_error("case5: reporting must not consume the exception");
    }
  });

  // case 6: failures a combinator consumes are never listed — gather(return_exceptions=True)
  // retrieves the mapped failure, TaskGroup collects into ExceptionGroup — and a CANCELLED task
  // is not a failure at all
  run_case(__func__, "case6", [&] {
    auto bad = create_task("dbg6_bad", [] { throw std::runtime_error("dbg6_boom"); });
    (void)gather({bad}, return_exceptions);  // Maps the failure into the result: retrieved
    TaskGroup tg;
    [[maybe_unused]] auto grouped =
        tg.create_task("dbg6_grouped", [] { throw std::runtime_error("dbg6_grouped"); });
    try {
      tg.wait();
      throw std::logic_error("case6: unreachable");
    } catch (const ExceptionGroup&) {
      // Expected path: the group consumed the failure
    }
    Event block;
    auto victim = create_task("dbg6_victim", [&] { block.wait(); });
    auto killer = create_task("dbg6_killer", [&victim] { victim.cancel(); });
    try {
      victim.await();
      throw std::logic_error("case6: unreachable");
    } catch (const CancelledError&) {
      // Expected path: cancellation is not a failure
    }
    killer.await();
    const auto left = detail::take_unretrieved_failures();
    if (!left.empty())
      throw std::logic_error("case6: combinator-consumed and cancelled tasks must not be listed");
  });

  report(__func__);
}
