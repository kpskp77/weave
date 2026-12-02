// Weave testbench top for the VCS regression — NOT library source: the DPI protocol lives in
// sv/weave_pkg.sv, which must always be compiled together with this module. This file only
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
  bit alive = 1'b1;  // keeps the instance from being elided
endmodule

// Timescale-stand-in for tests/sv_edge_semantics.cpp case9: a module whose timeunit deliberately
// differs from weave_pkg's. A `time` argument crosses the caller's scope as a bare integer in the
// CALLER's unit (SystemVerilog converts nothing), so a bound written as a literal here would reach
// the 1ps backend 1000x short. The bound is a tick count instead, and weave_ps/weave_ns are what
// make it unit-safe from any scope; this task proves it by measuring the elapsed time in backend
// ticks. The clock queries are checked here too: `1s` and `$time` are evaluated inside the package,
// so neither `weave_sv_ticks_per_sec` nor `weave_sv_now_ticks` inherits this scope's unit.
module weave_ns_consumer;
  timeunit 1ns; timeprecision 1ps;
  import weave_pkg::*;

  task automatic bounded_probe(input weave_edge done_edge);
    automatic weave_edge idle = new("unit_idle");  // Nobody ever fires it: every bound expires
    automatic bit hit;
    automatic longint t0;
    automatic longint elapsed;
    automatic longint expected;
    automatic longint raw_t0 = longint'($time);  // This scope's own clock, in ns
    // The base is the package's, not the caller's: 10^12 ticks per second means picosecond ticks
    // whatever timeunit this scope declared. Read here, from a 1ns scope, it must not shrink. The
    // literal is sized on purpose — an unsized decimal is 32-bit in VCS and truncates 10^12 to a
    // negative int, which fails the comparison while printing the right-looking value.
    if (weave_sv_ticks_per_sec() != 64'd1000000000000)
      $fatal(1, "weave_sv_ticks_per_sec read %0d from a 1ns scope", weave_sv_ticks_per_sec());
    t0 = weave_sv_now_ticks();
    idle.wait_edge_for(weave_ns(10), hit);  // 10000 ticks, from a scope that counts in ns
    if (hit) $fatal(1, "weave_ns(10): a bound nobody fired must report no hit");
    if (weave_sv_now_ticks() - t0 != weave_ns(10))
      $fatal(
          1, "weave_sv_now_ticks advanced %0d ticks over a 10ns bound", weave_sv_now_ticks() - t0
      );
    // The contrast that makes the two checks above meaningful: this module's own $time counts the
    // same interval in ns, a thousandth of the package's tick count.
    if (longint'($time) - raw_t0 != 10)
      $fatal(1, "the local clock advanced %0d ns over a 10ns bound", longint'($time) - raw_t0);
    idle.wait_edge_for(weave_ps(500), hit);  // 500 ticks: finer than this scope can write at all
    if (hit) $fatal(1, "weave_ps(500): a bound nobody fired must report no hit");
    idle.wait_edge_for(10, hit);  // A bare integer is a tick count, not 10 of this scope's units
    if (hit) $fatal(1, "a raw integer bound is a tick count, not a duration");
    elapsed = weave_sv_now_ticks() - t0;
    expected = weave_ns(10) + weave_ps(500) + 10;
    if (elapsed != expected) $fatal(1, "the bounds elapsed %0d ticks, not %0d", elapsed, expected);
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
  // Tick-unit probe (tests/sv_edge_semantics.cpp case9): start is opened by C++ once the run is up,
  // done is fired by the consumer task above once its three bounds elapsed as intended.
  weave_edge unit_start;
  weave_edge unit_done;

  weave_ns_consumer u_ns_consumer ();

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
        if (weave_sv_edge_id("cpp_first") < 0) $fatal(1, "C++ did not register cpp_first first");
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
      // The tick-unit contract: a bound must mean the same duration whatever timeunit the caller's
      // scope declares. Self-checked in the 1ns consumer above, reported back by waking C++.
      begin : tick_unit_probe
        unit_start.wait_edge();
        u_ns_consumer.bounded_probe(unit_done);
      end
    join_none
    weave_run(status);  // run C++ test and wait until the root task is terminal
    if (status != 0) $fatal(1, "WEAVE TEST FAILED (status=%0d)", status);
    $display("WEAVE TEST PASSED");
    $finish;
  end

endmodule
