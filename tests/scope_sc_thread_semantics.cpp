// SystemC-only self-check (src/backend/systemc.cpp): task identity is per *process*, so a plain
// SC_THREAD that suspends while a task body is parked must see no identity at all — and an
// ownerless leaf wait must still reach the diagnostics and the timeout leg.
//
// This is the one assertion body without an SVDPI twin: the foreign process here is a raw
// sc_spawn thread, created by the test itself, while on the SVDPI side the equivalent actor is an
// SV `initial`/package process that can only be built in the testbench (tests/weave_tb.sv), not in
// C++. It is therefore linked into weave_smoke_sc alone (see the file lists in xmake.lua).
//
// The ownerless cases (2, 3) live here for the same reason plus one more: a DPI import that blocks
// would suspend the simulator under the consumer's own frames, which AGENTS.md forbids in tests, so
// an SVDPI payload must never exercise an ownerless *suspension*. The bookkeeping under test is
// backend-agnostic (src/core/task.cpp, src/core/event.cpp), so covering it on SystemC is enough.
//
// What goes wrong without the per-process key: the parked task's identity leaks to the foreign
// suspension, which then writes its wait into that task's record (state / wait_ev / cancel leg) —
// the silent mis-attribution described in bugs.md.

#include <optional>
#include <stdexcept>
#include <systemc>
#include <utility>
#include <weave/weave.hpp>

#include "case_runner.hpp"

using namespace weave;
using namespace weave::literals;
using weave_test::report;
using weave_test::run_case;

namespace {

int owner_id() {
  const std::optional<Task> t = current_task();
  return t ? t->id() : -1;
}

}  // namespace

WEAVE_TEST(scope_sc_thread_semantics) {
  run_case(__func__, "case1", [&] {
    Event parked;
    Event release;
    Event checked;
    int before = -7;
    int after = -7;
    int task_after = -7;

    Task t = create_task("sc_foreign", [&] {
      parked.set();
      release.wait();
      task_after = owner_id();
    });
    parked.wait();  // the task now sits inside release.wait(), holding its identity

    // A process that is not a weave task (the SystemC analogue of an SV `initial`): it suspends
    // while the task above is parked.
    sc_core::sc_spawn([&] {
      before = owner_id();
      sleep(1_ns);
      after = owner_id();
      checked.set();
    });
    checked.wait();  // the spawned process returned: ordering is carried by events only

    if (before != -1 || after != -1)
      throw std::logic_error("case1: a non-task process inherited a parked task's identity");

    // The foreign suspension must also leave the parked task's own entry alone.
    release.set();
    t.await();
    if (task_after != t.id())
      throw std::logic_error("case1: the parked task lost its identity to the foreign suspension");
  });

  // case 2: an ownerless leaf wait is reported, and only while it is parked. A process that runs no
  // task body must not be given a fabricated task id: it appears in the snapshot's own ownerless
  // list, with the primitive that blocked it, and the entry is retracted when the wait returns.
  run_case(__func__, "case2", [&] {
    Event gate;
    Event parked;
    Event released;
    sc_core::sc_spawn([&] {
      parked.set();
      gate.wait();
      released.set();
    });
    parked.wait();  // The spawned process is now inside gate.wait(): it suspends first

    const debug::Snapshot snap = debug::snapshot();
    if (snap.ownerless_waiters.size() != 1)
      throw std::logic_error("case2: the ownerless wait must be reported exactly once");
    const debug::OwnerlessWaiter& w = snap.ownerless_waiters.front();
    if (w.primitive != "Event::wait")
      throw std::logic_error("case2: the snapshot must name the blocking primitive");
    if (w.ev_id < 0) throw std::logic_error("case2: an event wait must carry its event id");
    // No identity was fabricated: no task is attached to that event (the test task itself is
    // running, and the only blocked task is the root awaiting this test)
    for (const debug::Waiter& tw : snap.waiters)
      if (tw.ev_id == w.ev_id)
        throw std::logic_error("case2: an ownerless wait must not be attached to a task");
    debug::dump("case2-ownerless");  // The fatal report path: must print the same list, not throw

    gate.set();
    released.wait();
    if (!debug::snapshot().ownerless_waiters.empty())
      throw std::logic_error("case2: the entry must be retracted when the wait returns");
  });

  // case 3: the bound is the ownerless caller's way out — the timeout leg needs no identity, so an
  // expired wait returns false and leaves the process runnable; a set() before the deadline still
  // reports true through the same call
  run_case(__func__, "case3", [&] {
    Event silent;  // Never set: the bound must expire
    Event gate;    // Set by the test while the spawned process is parked on it
    Event parked;  // "about to block on gate"
    Event done;    // "the spawned process finished"
    duration waited;
    bool timed_out = false;
    bool woke = false;

    sc_core::sc_spawn([&] {
      const time_point t0 = now();
      timed_out = !silent.wait(1_us);
      waited = now() - t0;
      parked.set();
      woke = gate.wait(1_ms);
      done.set();
    });
    parked.wait();  // The spawned process is parked on gate (it suspends before this resumes)
    gate.set();
    done.wait();

    if (!timed_out)
      throw std::logic_error("case3: an expired ownerless bound must report a timeout");
    if (waited < 1_us) throw std::logic_error("case3: the deadline must be honoured");
    if (!woke) throw std::logic_error("case3: a set() before the deadline must report a release");
    if (!debug::snapshot().ownerless_waiters.empty())
      throw std::logic_error("case3: a bound must not leave an entry behind");
  });

  report(__func__);
}
