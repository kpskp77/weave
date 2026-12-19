// Weave testbench top for the VCS regression — NOT library source: the DPI protocol lives in
// sv/weave/weave_pkg.sv, which must always be compiled together with this module. This file only
// bootstraps the C++ tests, drives the named-edge probe, and waits for the root task to finish, and
// lives next to the driver that compiles it (tests/svdpi_driver.cpp).
// Usage: compile this module together with your DUT/testbench top; the simulator loads the test
// library via -sv_lib.

// Consumer-scope stand-in for tests/svdpi_scope_semantics.cpp: this module deliberately imports
// nothing, so a process whose DPI scope is this instance cannot see weave_pkg's exports. The test
// switches the DPI scope here to reproduce "C++ reached through a consumer's own DPI import"; the
// backend has to fix the scope itself (src/backend/svdpi.cpp).
module weave_foreign_scope;
  timeunit 1ps; timeprecision 1ps;
  // keeps the instance and svScope from being elided
  function automatic void placeholder();
  endfunction
  export "DPI-C" function placeholder;
endmodule

// Timescale-stand-in for tests/sv_edge_semantics.cpp case9: a module whose timeunit deliberately
// differs from weave_pkg's. A `time` argument crosses the caller's scope as a bare integer in the
// CALLER's unit (SystemVerilog converts nothing), so a duration written as a time literal here
// would reach the 1ps backend 1000x short. Durations are femtoseconds instead — weave_ns/weave_ps
// build them from any scope — and this task proves it by measuring the elapsed time against the
// package's simulation time, plus the fs↔tick conversion itself. The `now()` queries are checked
// here too: `1s` and `$time` are evaluated inside the package, so neither
// `weave_sv_ticks_per_sec_` nor `weave_sv_now_ticks_` inherits this scope's unit.
module weave_ns_consumer;
  timeunit 1ns; timeprecision 1ps;
  import weave_pkg::*;

  task automatic bounded_probe(input weave_edge done_edge);
    automatic weave_edge idle = new("unit_idle");  // Nobody ever fires it: every bound expires
    automatic bit hit;
    automatic longint t0;
    automatic longint elapsed;
    automatic longint expected;
    automatic longint raw_t0 = longint'($time);  // This scope's own time, in ns
    // The base is the package's, not the caller's: 10^12 ticks per second means picosecond ticks
    // whatever timeunit this scope declared. Read here, from a 1ns scope, it must not shrink. The
    // literal is sized on purpose — an unsized decimal is 32-bit in VCS and truncates 10^12 to a
    // negative int, which fails the comparison while printing the right-looking value.
    if (weave_sv_ticks_per_sec_() != 64'd1000000000000)
      $fatal(1, "weave_sv_ticks_per_sec_ read %0d from a 1ns scope", weave_sv_ticks_per_sec_());
    // The same base read the other way round: a second is 10^15 fs, and this package's tick 10^3 fs.
    if (weave_sv_from_ticks_(weave_sv_ticks_per_sec_()) != 64'd1000000000000000)
      $fatal(1, "one second converted to %0d fs", weave_sv_from_ticks_(weave_sv_ticks_per_sec_()));
    if (weave_sv_fs_per_tick_() != 64'd1000)
      $fatal(1, "one tick converted to %0d fs", weave_sv_fs_per_tick_());
    // The two rules to_ticks carries on the C++ side: round up, clamp a non-positive duration.
    if (weave_sv_to_ticks_(1) != 1) $fatal(1, "1 fs did not round up to one tick");
    if (weave_sv_to_ticks_(1000) != 1 || weave_sv_to_ticks_(1001) != 2)
      $fatal(1, "the fs->tick conversion does not round up at the tick boundary");
    if (weave_sv_to_ticks_(0) != 0 || weave_sv_to_ticks_(-1) != 0)
      $fatal(1, "a non-positive duration must convert to 0 ticks");
    t0 = weave_now();
    idle.wait_edge_for(weave_ns(10), hit);  // 10ns, from a scope that counts in ns
    if (hit) $fatal(1, "weave_ns(10): a bound nobody fired must report no hit");
    if (weave_now() - t0 != weave_ns(10))
      $fatal(1, "simulation time advanced %0d fs over a 10ns bound", weave_now() - t0);
    // The contrast that makes the two checks above meaningful: this module's own $time counts the
    // same interval in ns, a thousandth of the package's tick count.
    if (longint'($time) - raw_t0 != 10)
      $fatal(1, "the local $time advanced %0d ns over a 10ns bound", longint'($time) - raw_t0);
    idle.wait_edge_for(weave_ps(500), hit);  // 500 ps: finer than this scope can write at all
    if (hit) $fatal(1, "weave_ps(500): a bound nobody fired must report no hit");
    // A sub-tick duration is legal and waits one tick, exactly like C++ sleep(1_fs) on a 1 ps
    // backend; a bare integer here would be femtoseconds, not this scope's units.
    idle.wait_edge_for(1, hit);  // 1 fs → one tick, i.e. 1000 fs of simulation time
    if (hit) $fatal(1, "a 1 fs bound must report no hit");
    elapsed = weave_now() - t0;
    expected = weave_ns(10) + weave_ps(500) + weave_sv_from_ticks_(1);
    if (elapsed != expected) $fatal(1, "the bounds elapsed %0d fs, not %0d", elapsed, expected);
    done_edge.fire();
  endtask
endmodule

module weave_tb;
  timeunit 1ps; timeprecision 1ps;
  import weave_pkg::*;

  weave_foreign_scope u_foreign_scope ();

  // ── named-edge probe (include/weave/sv.hpp) ──────────────────────────────
  // Three edges shared with C++ by name. cl_request / cl_ack are created here before the run starts
  // (SystemVerilog-first: C++ adopts these ids), with their responders registered in the first
  // delta cycle the run suspends in, so the C++ side can fire at any moment of the run and find the
  // other language already listening. cpp_first is created only after C++ has asked for it
  // (C++-first: this side must adopt the id C++ registered) and is echoed back on the same edge.
  // Inert for payloads that never touch these names (the examples payload does not): the processes
  // simply stay pending until $finish.
  weave_edge cl_request;  // Answered 10ns after a fire
  weave_edge cl_ack;  // Answered immediately
  weave_edge probe_gate;  // Opened by C++ right after it registers "cpp_first"
  // Bounded-wait probe (tests/sv_edge_semantics.cpp case8): start is opened by C++ once the run is
  // up, silent is never fired, expired/hit are answered by this side to report which outcome the
  // testbench's own wait_edge_for produced.
  weave_edge bounded_start;
  weave_edge bounded_silent;
  weave_edge bounded_expired;
  weave_edge bounded_fire;
  weave_edge bounded_hit;
  // Time-unit probe (tests/sv_edge_semantics.cpp case9): start is opened by C++ once the run is up,
  // done is fired by the consumer task above once its three bounds elapsed as intended.
  weave_edge unit_start;
  weave_edge unit_done;
  // Caller-owned notification probe (tests/sv_edge_semantics.cpp case10). C++ opens start, then
  // answers every parked waiter with one notify; each step is self-checked here before it reports.
  weave_edge notify_start;
  weave_edge notify_fire;
  weave_edge notify_parked;
  weave_edge notify_released;

  weave_ns_consumer u_ns_consumer ();

  // close() is a function by design — a non-suspending context must be able to release a
  // notification — so this wrapper is the compile-time proof: turning close() back into a task
  // breaks this line.
  function void close_notify(weave_notify p);
    p.close();
  endfunction

  initial begin
    automatic int status;
    cl_request = new("cl_request");
    cl_ack = new("cl_ack");
    probe_gate = new("probe_gate");
    bounded_start = new("bounded_start");
    bounded_silent = new("bounded_silent");
    bounded_expired = new("bounded_expired");
    bounded_fire = new("bounded_fire");
    bounded_hit = new("bounded_hit");
    unit_start = new("unit_start");
    unit_done = new("unit_done");
    notify_start = new("notify_start");
    notify_fire = new("notify_fire");
    notify_parked = new("notify_parked");
    notify_released = new("notify_released");
    // Forked before the run starts, so the legs are registered in the first delta cycle the run
    // suspends in.
    fork
      begin : cl_phase_request
        cl_request.wait_edge();
        #10ns;
        cl_request.fire();
      end
      begin : cl_phase_ack
        cl_ack.wait_edge();
        cl_ack.fire();
      end
      begin : cpp_first_probe
        automatic weave_edge adopted;
        probe_gate.wait_edge();
        if (weave_sv_edge_id_("cpp_first") < 0) $fatal(1, "C++ did not register cpp_first first");
        adopted = new("cpp_first");  // Adopts, does not create
        adopted.fire();  // Echo on the same edge: the id is shared, not a copy
      end
      // The SystemVerilog half of the bounded wait: the twin of the C++ bool wait(duration). The
      // zero bound is checked inline (it must not suspend, and must not report a hit), the other two
      // outcomes are driven by C++ — it fires nothing during the first bound and fires during the
      // second, so each outcome is decided here and reported by waking C++ on expired / hit.
      begin : bounded_wait_probe
        automatic bit hit;
        bounded_start.wait_edge();
        bounded_silent.wait_edge_for(weave_ns(1), hit);
        if (hit) $fatal(1, "wait_edge_for reported a hit that nobody fired");
        bounded_expired.fire();
        bounded_fire.wait_edge_for(weave_us(1), hit);
        if (!hit) $fatal(1, "wait_edge_for missed a fire inside the bound");
        bounded_hit.fire();
        bounded_silent.wait_edge_for(0, hit);
        if (hit) $fatal(1, "a zero bound must answer without suspending and without a hit");
      end
      // The time-unit contract: a duration must mean the same interval whatever timeunit the
      // caller's scope declares. Self-checked in the 1ns consumer above, reported back by waking C++.
      begin : tick_unit_probe
        unit_start.wait_edge();
        u_ns_consumer.bounded_probe(unit_done);
      end
      // A SystemVerilog-only per-object notification: a private event the caller owns, notifies on
      // and destroys.
      // Ordering is by event, never by delay — a waiter announces itself on notify_parked and only
      // then suspends, so C++ cannot answer before it is registered.
      begin : notify_probe
        automatic weave_notify p;
        automatic bit hit;
        automatic longint gen;
        notify_start.wait_edge();
        p = new();
        // Nothing is latched: a bound nobody notifies expires and the generation does not move on its
        // own — a level-triggered event would have left a flag here.
        p.wait_notify_for(weave_ns(1), hit);
        if (hit) $fatal(1, "weave_notify reported a hit that nobody notified");
        if (p.generation() != 0) $fatal(1, "a notification nobody sent moved its generation");
        // A non-positive bound answers without suspending, and it is not a hit either.
        p.wait_notify_for(0, hit);
        if (hit) $fatal(1, "a zero bound must answer without suspending and without a hit");
        // Release 1: an unbounded wait, released by a notify.
        fork
          begin
            gen = p.generation();
            notify_parked.fire();
            p.wait_notify();
            if (p.generation() != gen + 1) $fatal(1, "wait_notify returned without a notify");
            if (p.is_closed()) $fatal(1, "wait_notify saw a closed notification it did not close");
            notify_released.fire();
          end
          begin
            notify_fire.wait_edge();
            p.notify();
          end
        join
        // Release 2: the notify lands inside the bound, which is the one outcome a bound must report
        // as a hit.
        fork
          begin
            notify_parked.fire();
            p.wait_notify_for(weave_us(1), hit);
            if (!hit) $fatal(1, "a notify inside the bound was not a hit");
            notify_released.fire();
          end
          begin
            notify_fire.wait_edge();
            p.notify();
          end
        join
        // Release 3: close() wakes the waiter and hands the event it owns to the last waiter out. It
        // never suspends, so it returns while the waiter is only scheduled: the closer's side does
        // nothing after it, and every check runs on the waiter's side, ordered by notify_released.
        fork
          begin
            gen = p.generation();
            notify_parked.fire();
            p.wait_notify_for(weave_us(1), hit);
            if (!hit) $fatal(1, "a close must release a parked waiter as a hit");
            if (!p.is_closed()) $fatal(1, "a released waiter did not see the close");
            // A close is not a notify: the generation counts notifications, as in C++, and stays put.
            if (p.generation() != gen) $fatal(1, "a close moved the notification count");
            p.notify();  // Late notify: a no-op, never a write to a destroyed id
            p.wait_notify_for(weave_ns(1), hit);
            if (hit) $fatal(1, "a closed notification must answer without a hit");
            p.close();  // Idempotent
            notify_released.fire();  // Everything above passed
          end
          begin
            notify_fire.wait_edge();
            close_notify(p);  // From a function: close() must not need a task context
          end
        join
      end
    join_none
    weave_run(status);  // run C++ test and wait until the root task is terminal
    if (status != 0) $fatal(1);  // the library printed the result line on the root's landing
    $finish;
  end

endmodule
