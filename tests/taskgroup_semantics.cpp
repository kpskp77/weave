// Weave C++ bookkeeping self-check: verifies TaskGroup's asyncio.TaskGroup semantics on a real
// SystemC kernel (weave_smoke_sc). Synchronisation is fully event-driven (pure delta cycles) and
// does not depend on host wall time.
// Each case prints [PASS]/[FAIL] through run_case, and report summarises at the end (see
// case_runner.hpp).

#include <exception>
#include <stdexcept>
#include <string>
#include <weave/weave.hpp>

#include "case_runner.hpp"

using namespace weave;
using weave_test::report;
using weave_test::run_case;

namespace {
// Unwraps the i-th sub-exception of an ExceptionGroup as its what() text, carrying the same case
// prefix as the inline assertions so a failure names the case it belongs to.
std::string sub_what(const char* cs, const ExceptionGroup& eg, std::size_t i) {
  try {
    std::rethrow_exception(eg.exceptions().at(i));
  } catch (const std::exception& e) {
    return e.what();
  } catch (...) {
  }
  throw std::logic_error(std::string(cs) + ": sub-exception must be a std::exception");
}
}  // namespace

WEAVE_TEST(taskgroup_semantics) {
  // case 1: everything succeeds → wait returns normally and every child is finished
  run_case(__func__, "case1", [&] {
    Event ga, gb;
    TaskGroup tg;
    auto a = tg.create_task("tg1_a", [&] { ga.wait(); });
    auto b = tg.create_task("tg1_b", [&] { gb.wait(); });
    ga.set();
    gb.set();
    tg.wait();
    if (!a.done() || !b.done() || a.cancelled() || b.cancelled())
      throw std::logic_error("case1: all children must finish DONE");
  });

  // case 2: a child failure → cancel siblings, and after all have landed throw an ExceptionGroup
  // wrapping that failure (asyncio wraps even a single failure)
  run_case(__func__, "case2", [&] {
    Event block;
    TaskGroup tg;
    [[maybe_unused]] auto failer =
        tg.create_task("tg2_failer", [] { throw std::runtime_error("tg2_boom"); });
    auto victim = tg.create_task("tg2_victim", [&] { block.wait(); });
    try {
      tg.wait();
      throw std::logic_error("case2: unreachable");
    } catch (const ExceptionGroup& eg) {
      if (eg.exceptions().size() != 1)
        throw std::logic_error("case2: a single failure must still be wrapped");
      if (sub_what("case2", eg, 0) != "tg2_boom")
        throw std::logic_error("case2: the child failure must be aggregated into the group");
    }
    if (!victim.cancelled()) throw std::logic_error("case2: sibling must be cancelled on failure");
    if (!victim.done())
      throw std::logic_error("case2: siblings must be settled before wait returns");
  });

  // case 3: a child cancelled externally → tolerated, no sibling cancellation, wait returns
  // normally
  run_case(__func__, "case3", [&] {
    Event block, go;
    TaskGroup tg;
    auto victim = tg.create_task("tg3_victim", [&] { block.wait(); });
    auto good = tg.create_task("tg3_good", [&] { go.wait(); });
    auto killer = create_task("tg3_killer", [&] { victim.cancel(); });  // A task outside the group
    go.set();
    tg.wait();  // victim being cancelled is not a failure: returns normally
    if (!victim.cancelled()) throw std::logic_error("case3: victim should be cancelled");
    if (!good.done() || good.cancelled())
      throw std::logic_error("case3: external cancel must not abort siblings");
    killer.await();
  });

  // case 4: the caller of wait is cancelled → cascade-cancel every child and throw CancelledError
  // once they have landed
  run_case(__func__, "case4", [&] {
    Event block, ready;
    TaskGroup tg;  // waiter references tg/block from this frame; waiter.await() guarantees it
                   // finishes first
    auto c1 = tg.create_task("tg4_c1", [&] { block.wait(); });
    auto c2 = tg.create_task("tg4_c2", [&] { block.wait(); });
    auto waiter = create_task("tg4_waiter", [&] {
      ready.set();
      try {
        tg.wait();
        throw std::logic_error("case4: unreachable");
      } catch (const CancelledError&) {
        // Expected path: propagate after the cascade cancellation
      }
    });
    ready.wait();  // waiter is now blocked inside tg.wait() (the hand-off itself synchronises)
    waiter.cancel();
    waiter.await();
    if (waiter.cancelled())
      throw std::logic_error("case4: waiter swallowed CancelledError and finished DONE");
    if (!c1.cancelled() || !c2.cancelled())
      throw std::logic_error("case4: outer cancel must cascade to all children");
  });

  // case 5: create_task after wait / a second wait → logic_error; an empty group returns
  // immediately
  run_case(__func__, "case5", [&] {
    TaskGroup tg;
    tg.wait();  // Empty group: does not block, returns normally
    try {
      tg.create_task("tg5_x", [] {});
      throw std::logic_error("case5: unreachable");
    } catch (const std::logic_error& e) {
      if (std::string(e.what()).find("after wait") == std::string::npos) throw;
    }
    try {
      tg.wait();
      throw std::logic_error("case5: unreachable");
    } catch (const std::logic_error& e) {
      if (std::string(e.what()).find("twice") == std::string::npos) throw;
    }
  });

  // case 6: failures follow completion order, not creation order: a later-created task that fails
  // earlier wins; the group keeps that completion order
  run_case(__func__, "case6", [&] {
    Event gate;
    TaskGroup tg;
    auto late = tg.create_task("tg6_late", [&] {
      gate.wait();
      throw std::runtime_error("tg6_late");
    });
    [[maybe_unused]] auto early =
        tg.create_task("tg6_early", [] { throw std::runtime_error("tg6_early"); });
    try {
      tg.wait();
      throw std::logic_error("case6: unreachable");
    } catch (const ExceptionGroup& eg) {
      if (eg.exceptions().size() != 1)
        throw std::logic_error("case6: only the landed failure is in the group");
      if (sub_what("case6", eg, 0) != "tg6_early")
        throw std::logic_error("case6: first failure by completion order must win");
    }
    if (!late.cancelled()) throw std::logic_error("case6: pending sibling must be cancelled");
  });

  // case 7: cancel() from outside the group (Python 3.15+) → all unfinished children are cancelled
  // externally, which is not a failure and does not trigger chain sibling cancellation; wait
  // returns normally
  run_case(__func__, "case7", [&] {
    Event block;
    TaskGroup tg;
    auto a = tg.create_task("tg7_a", [&] { block.wait(); });
    auto b = tg.create_task("tg7_b", [&] { block.wait(); });
    tg.cancel();  // Without a msg
    tg.wait();    // The external-cancellation tolerance path: returns normally
    if (!a.cancelled() || !b.cancelled())
      throw std::logic_error("case7: cancel() must cancel all unfinished children");
  });

  // case 8: cancel(msg): a child catching CancelledError can read the msg; already-DONE children
  // are unaffected
  run_case(__func__, "case8", [&] {
    Event block, ready;
    std::string seen;
    TaskGroup tg;
    auto done_child = tg.create_task("tg8_done", [] {});
    [[maybe_unused]] auto watcher = tg.create_task("tg8_watcher", [&] {
      ready.set();  // Reports having advanced to just before the blocking point
      try {
        block.wait();
      } catch (const CancelledError& c) {
        if (c.msg()) seen = std::string(*c.msg());
      }
    });
    // The event hand-off is a synchronisation barrier: ready.wait returning guarantees watcher is
    // blocked on block (done_child was created first, ran first, and is already DONE)
    ready.wait();
    tg.cancel("shutdown");
    tg.wait();
    if (seen != "shutdown")
      throw std::logic_error("case8: child must observe cancel msg from TaskGroup.cancel()");
    if (!done_child.done() || done_child.cancelled())
      throw std::logic_error("case8: already-DONE child must be untouched");
  });

  // case 9: two children fail → ExceptionGroup aggregates BOTH, in completion order — the first
  // failure (in completion order) triggers the sibling cancellation, and a failure landing during
  // the drain is collected too (asyncio aggregates it into the group as well)
  run_case(__func__, "case9", [&] {
    Event gate, blocked;
    TaskGroup tg;
    auto a = tg.create_task("tg9_a", [&] {
      blocked.set();
      try {
        gate.wait();
      } catch (const CancelledError&) {
        // Refuses the cascade cancellation: lands FAILED during the drain, not CANCELLED
        throw std::runtime_error("tg9_a");
      }
    });
    [[maybe_unused]] auto b =
        tg.create_task("tg9_b", [] { throw std::runtime_error("tg9_b"); });  // Lands first
    blocked.wait();  // tg9_a is parked on gate; tg9_b has failed and is waiting to be collected
    try {
      tg.wait();
      throw std::logic_error("case9: unreachable");
    } catch (const ExceptionGroup& eg) {
      if (eg.exceptions().size() != 2)
        throw std::logic_error("case9: both failures must be aggregated");
      if (sub_what("case9", eg, 0) != "tg9_b" || sub_what("case9", eg, 1) != "tg9_a")
        throw std::logic_error("case9: the group must keep completion order, not creation order");
    }
    if (!a.done() || !b.done())
      throw std::logic_error("case9: every child must be settled before wait returns");
  });

  // case 10: a sibling that swallows the cascade cancellation and returns normally is not a
  // failure → the group contains only the genuine failure, and wait() still throws
  run_case(__func__, "case10", [&] {
    Event never;
    TaskGroup tg;
    [[maybe_unused]] auto failer =
        tg.create_task("tg10_failer", [] { throw std::runtime_error("tg10_boom"); });
    auto stubborn = tg.create_task("tg10_stubborn", [&] {
      try {
        never.wait();
      } catch (const CancelledError&) {
        // Refuses cancellation: finishes DONE, which is not a failure
      }
    });
    try {
      tg.wait();
      throw std::logic_error("case10: unreachable");
    } catch (const ExceptionGroup& eg) {
      if (eg.exceptions().size() != 1)
        throw std::logic_error("case10: only the genuine failure belongs to the group");
      if (sub_what("case10", eg, 0) != "tg10_boom")
        throw std::logic_error("case10: the genuine failure must be aggregated");
    }
    if (!stubborn.done() || stubborn.cancelled())
      throw std::logic_error("case10: the DONE sibling must be settled, not cancelled");
  });

  // case 11: waiter cancelled while a child fails during the drain → the child failure takes
  // priority over cancellation and wait() throws ExceptionGroup (asyncio.TaskGroup)
  run_case(__func__, "case11", [&] {
    Event block, child_ready, ready;
    TaskGroup tg;
    auto stubborn = tg.create_task("tg11_stubborn", [&] {
      child_ready.set();
      try {
        block.wait();
      } catch (const CancelledError&) {
        // Refuses the cascade cancellation: lands FAILED during the drain, not CANCELLED
        throw std::runtime_error("tg11_boom");
      }
    });
    bool saw_group = false;
    bool saw_cancel = false;
    std::string failure_what;
    auto waiter = create_task("tg11_waiter", [&] {
      child_ready.wait();  // Ensures the child is parked before the waiter starts waiting
      ready.set();
      try {
        tg.wait();
        throw std::logic_error("case11: unreachable");
      } catch (const CancelledError&) {
        saw_cancel = true;
      } catch (const ExceptionGroup& eg) {
        saw_group = true;
        if (eg.exceptions().size() != 1)
          throw std::logic_error("case11: only the child failure belongs to the group");
        failure_what = sub_what("case11", eg, 0);
      }
    });
    ready.wait();  // waiter is now blocked inside tg.wait()
    waiter.cancel();
    try {
      waiter.await();
      throw std::logic_error("case11: awaiting a cancelled waiter must throw CancelledError");
    } catch (const CancelledError&) {
      // The re-armed cancellation is observed by whoever awaits the cancelled waiter.
    }
    if (saw_cancel)
      throw std::logic_error("case11: CancelledError must not win over a child failure");
    if (!saw_group) throw std::logic_error("case11: wait() must throw ExceptionGroup");
    if (failure_what != "tg11_boom")
      throw std::logic_error("case11: the child failure must be preserved");
    if (!stubborn.done() || stubborn.cancelled())
      throw std::logic_error("case11: the failing child must be settled as FAILED");
    if (!waiter.cancelled())
      throw std::logic_error("case11: waiter must end CANCELLED after catching ExceptionGroup");
  });

  // case 12: the waiter is cancelled after a child failure has already started the drain → wait()
  // still throws ExceptionGroup first, but re-arms the waiter with its original msg; the next
  // blocking point receives CancelledError with that msg
  run_case(__func__, "case12", [&] {
    Event block, fail_now, child_ready, waiter_ready, draining, land_gate, about_to_wait, after;
    TaskGroup tg;
    auto stubborn = tg.create_task("tg12_stubborn", [&] {
      child_ready.set();
      try {
        block.wait();
      } catch (const CancelledError&) {
        // Refuse the cascade cancellation for now: report that wait() is draining, then fail after
        // the external cancellation has arrived.
        draining.set();
        land_gate.wait();
        throw std::runtime_error("tg12_boom");
      }
    });
    [[maybe_unused]] auto failer = tg.create_task("tg12_failer", [&] {
      fail_now.wait();
      throw std::runtime_error("tg12_fail");
    });
    bool saw_group = false;
    bool saw_cancel = false;
    std::string reported_msg;
    auto waiter = create_task("tg12_waiter", [&] {
      waiter_ready.set();
      try {
        tg.wait();
        throw std::logic_error("case12: unreachable");
      } catch (const ExceptionGroup& eg) {
        saw_group = true;
        if (eg.exceptions().size() != 2 || sub_what("case12", eg, 0) != "tg12_fail" ||
            sub_what("case12", eg, 1) != "tg12_boom")
          throw std::logic_error(
              "case12: both child failures must be in the group in completion "
              "order");
      }
      try {
        about_to_wait.set();
        after.wait();
        throw std::logic_error("case12: re-armed cancellation was not delivered");
      } catch (const CancelledError& c) {
        saw_cancel = true;
        if (c.msg()) reported_msg = std::string(*c.msg());
      }
    });
    auto releaser = create_task("tg12_releaser", [&] {
      about_to_wait.wait();
      after.set();
    });
    child_ready.wait();   // stubborn is parked on block
    waiter_ready.wait();  // waiter has entered tg.wait()
    fail_now.set();       // failer fails and wait() starts draining stubborn
    draining.wait();      // stubborn has caught the cascade cancel and parked on land_gate
    waiter.cancel("tg12_cancel");
    land_gate.set();
    waiter.await();
    releaser.await();
    if (!saw_group) throw std::logic_error("case12: wait() must throw ExceptionGroup");
    if (!saw_cancel)
      throw std::logic_error("case12: pending cancellation must fire at the next blocking point");
    if (reported_msg != "tg12_cancel")
      throw std::logic_error("case12: cancellation msg must be preserved across re-arm");
    if (!stubborn.done() || stubborn.cancelled())
      throw std::logic_error("case12: the failing child must be settled as FAILED");
    if (!waiter.done() || waiter.cancelled())
      throw std::logic_error("case12: waiter caught CancelledError and must end DONE");
  });

  report(__func__);
}
