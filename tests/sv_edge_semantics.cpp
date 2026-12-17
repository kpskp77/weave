// sv::Edge semantic self-check: one named edge both languages fire and wait on. The local half
// (case2, case3, case5, case6, case7) runs on both backends; the cross-language half runs only
// where a testbench claimed the names — tests/weave_tb.sv creates cl_request/cl_ack before the run
// starts (SystemVerilog-first binding: C++ adopts their ids) and adopts "cpp_first" after C++
// registered it (C++-first binding). Case8 is the other direction of the same API: the testbench's
// own bounded wait (weave_edge::wait_edge_for) is driven from C++, which fires nothing inside the
// first bound and fires during the second. Case9 pins the bound's unit: the argument is a duration
// in femtoseconds, and the testbench module it lands in declares timeunit 1ns while weave_pkg
// declares 1ps, so a duration written as a time literal there would be 1000x off (tests/weave_tb.sv
// `weave_ns_consumer` asserts it via weave_ns/weave_ps and the fs↔tick conversion, and C++
// cross-checks the same interval with now()). Each case prints [PASS]/[FAIL] through run_case, and
// report summarises at the end (see case_runner.hpp); the file is regressed by both weave_smoke_sc
// and weave_smoke_svdpi.

#include <stdexcept>
#include <string>
#include <weave/weave.hpp>

#include "case_runner.hpp"

using namespace weave;
using namespace weave::literals;
using weave_test::report;
using weave_test::run_case;

WEAVE_TEST(sv_edge_semantics) {
  // case 1: round trip on a name the testbench created first — C++ adopts that id, a fire from C++
  // reaches the SystemVerilog waiter, and a fire from SystemVerilog reaches the C++ waiter
  run_case(__func__, "case1", [&] {
    sv::Edge request{"cl_request"};
    sv::Edge ack{"cl_ack"};
    if (!request.bound() || !ack.bound()) return;  // No testbench (the SystemC backend)
    const time_point t0 = now();
    request.fire();  // Ask; the testbench answers on the same edge 10ns later
    request.wait();
    if (now() - t0 != 10_ns)
      throw std::logic_error("case1: the testbench must answer 10ns after the request");
    ack.fire();  // Reverse direction: a SystemVerilog wait() must wake and answer
    ack.wait();  // Its answer is what proves it woke
  });

  // case 2: the name is the binding — two Edge objects built from one name share the event, so a
  // fire() on one releases a wait() on the other
  run_case(__func__, "case2", [&] {
    sv::Edge fired{"local_edge"};
    sv::Edge waited{"local_edge"};
    Event parked;
    auto t = create_task("local_edge_waiter", [&] {
      parked.set();
      waited.wait();
    });
    parked.wait();  // The child has suspended in wait() (process scheduling barrier)
    fired.fire();
    t.await();
  });

  // case 3: edge semantics — a fire() with no waiter is gone, so a later wait() still blocks (the
  // cancellation is what proves it never returned, not a timeout)
  run_case(__func__, "case3", [&] {
    sv::Edge e{"unlatched"};
    e.fire();  // Nobody is waiting: the edge is gone
    Event parked;
    auto t = create_task("late_waiter", [&] {
      parked.set();
      e.wait();  // Must not return because of the earlier fire
    });
    parked.wait();
    t.cancel();
    bool cancelled = false;
    try {
      t.await();
    } catch (const CancelledError&) {
      cancelled = true;
    }
    if (!cancelled) throw std::logic_error("case3: a fire before the wait must not be remembered");
  });

  // case 4: C++ registers the name first, the testbench adopts that id instead of creating its own
  // (the gate is opened only after the C++ waiter is parked on the edge, so no edge can be lost)
  run_case(__func__, "case4", [&] {
    sv::Edge adopted{"cpp_first"};  // Registered under this name before the testbench hears of it
    sv::Edge gate{"probe_gate"};
    if (!gate.bound()) return;  // No testbench (the SystemC backend)
    Event armed;
    auto echo = create_task("cpp_first_echo", [&] {
      armed.set();
      adopted.wait();  // Blocks until the testbench adopts this id and fires it
    });
    armed.wait();  // The child has suspended in wait(); the testbench is still on the gate
    gate.fire();   // Let it adopt; it echoes on the same edge
    echo.await();
    if (!adopted.bound())
      throw std::logic_error("case4: the testbench must adopt the id C++ registered first");
  });

  // case 5: an Edge is a handle, so a copy is the *same* edge rather than a private impl — fire()
  // on the copy must release a wait() on the original (case2 covers the same thing for two
  // independent constructors; this one pins the copy path, which is what the pointer layout buys)
  run_case(__func__, "case5", [&] {
    sv::Edge original{"copied_edge"};
    sv::Edge copy = original;  // Trivially copyable handle: no name string, no allocation
    if (copy.bound() != original.bound())
      throw std::logic_error("case5: a copy must answer bound() from the shared entry");
    Event parked;
    auto t = create_task("copied_edge_waiter", [&] {
      parked.set();
      original.wait();
    });
    parked.wait();  // The child has suspended on the original (process scheduling barrier)
    copy.fire();    // The copy is the same edge
    t.await();
  });

  // case 6: the bounded wait — an edge has the same two answers as Event/Pulse, and the bound is
  // the only thing that can end a wait nobody fires (a non-positive bound never suspends at all)
  run_case(__func__, "case6", [&] {
    sv::Edge fired{"bounded_edge"};
    sv::Edge silent{"bounded_silent"};
    Event parked;
    bool got_fire = false;
    bool got_nothing = true;
    auto t = create_task("bounded_edge_waiter", [&] {
      parked.set();
      got_fire = fired.wait(1_s);
      got_nothing = silent.wait(1_ms);
    });
    parked.wait();  // The child has suspended in the first bounded wait
    fired.fire();
    t.await();
    if (!got_fire) throw std::logic_error("case6: a fire before the deadline must report true");
    if (got_nothing) throw std::logic_error("case6: an expired bound must report false");
    if (silent.wait(duration{0}))
      throw std::logic_error("case6: a zero bound must not suspend, and an edge latches nothing");
  });

  // case 7: cancellation still wins over the bound — a cancelled waiter must never be able to read
  // the false return as "the deadline expired"
  run_case(__func__, "case7", [&] {
    sv::Edge e{"bounded_cancel"};
    Event parked;
    auto t = create_task("bounded_cancelled_waiter", [&] {
      parked.set();
      (void)e.wait(1_s);
    });
    parked.wait();
    t.cancel();
    bool cancelled = false;
    try {
      t.await();
    } catch (const CancelledError&) {
      cancelled = true;
    }
    if (!cancelled) throw std::logic_error("case7: cancellation must not be reported as a timeout");
  });

  // case 8: the SystemVerilog twin of the bound — tests/weave_tb.sv calls wait_edge_for on its own
  // edge, and this side decides both outcomes by (not) firing. The wait that must come back empty
  // is the first one; the second one is released by a fire inside the bound. The zero-bound query
  // is asserted over there too, where no C++ suspension is involved
  run_case(__func__, "case8", [&] {
    sv::Edge start{"bounded_start"};
    sv::Edge expired{"bounded_expired"};
    sv::Edge fire{"bounded_fire"};
    sv::Edge hit{"bounded_hit"};
    if (!start.bound()) return;  // No testbench (the SystemC backend)
    start.fire();                // Release the testbench's bounded-wait probe
    expired.wait();              // Returns once its first bound expired and it reported no hit
    fire.fire();                 // Now let the second bound be released by a fire
    hit.wait();                  // Returns once it reported the hit
  });

  run_case(__func__, "case9", [&] {
    sv::Edge start{"unit_start"};
    sv::Edge done{"unit_done"};
    if (!start.bound()) return;  // No testbench (the SystemC backend)
    const time_point t0 = now();
    start.fire();  // Release the 1ns consumer's time-unit probe
    done.wait();   // Returns once its three bounds elapsed as the units say
    // The same interval, measured on this side: 10ns + 500ps + the one tick a 1 fs bound rounded up
    // to. Equal deltas is the cross-language proof that a bound means a duration, not the caller's
    // timeunit.
    const duration elapsed = now() - t0;
    if (elapsed != 10_ns + 500_ps + 1_ps)
      throw std::logic_error("case9: the time-unit bound elapsed " +
                             std::to_string(elapsed.count()) + " fs, not 10501000");
  });

  // case10: the SV-only caller-owned notification — an event the testbench owns, not a name it
  // shares. Each round parks the notification's waiter, then releases it: a notify for the first
  // two rounds, close() for the third, which hands the event it owns to the last waiter out
  // (close() is a function, so it never blocks). The testbench asserts the outcome of every round;
  // this side only supplies the ordering (the parked edge proves the waiter is registered before
  // we notify).
  run_case(__func__, "case10", [&] {
    sv::Edge start{"notify_start"};
    sv::Edge fire{"notify_fire"};
    sv::Edge parked{"notify_parked"};
    sv::Edge released{"notify_released"};
    if (!start.bound()) return;  // No testbench (the SystemC backend)
    start.fire();                // Release the notification probe
    // Three rounds: notify, notify, close. Each park/release pair is one round of the probe.
    for (int round = 0; round < 3; ++round) {
      parked.wait();    // Its waiter is registered now
      fire.fire();      // notify, notify, close
      released.wait();  // That waiter is out, and the round's checks passed
    }
  });

  report(__func__);
}
