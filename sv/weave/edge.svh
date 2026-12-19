`ifndef WEAVE_EDGE_SVH
`define WEAVE_EDGE_SVH

  // ── named edge shared with C++ (include/weave/sv.hpp) ────────────────────
  // Same semantics as an `event`: nothing is latched, so a fire before the other language waits is
  // lost, and the id is never destroyed (the edge lives as long as the run). The name is the whole
  // binding: `new` asks C++ for the id it registered, and only when C++ has not mentioned the name
  // yet does this side create the event and publish it.
  // Two waits, mirroring the C++ pair: `wait_edge` (unbounded, needs the peer to fire) and
  // `wait_edge_for` (bounded — the only way out of a wait nobody fires).
  class weave_edge;
    // No user of this class has any business poking at these: the surface is the methods below.
    local string name_;
    local int id_ = -1;

    function new(string n);
      name_ = n;
      id_   = weave_sv_edge_id_(n);
      if (id_ < 0) id_ = weave_sv_create_event_();
      weave_sv_edge_bind_(n, id_);  // Adopt-or-publish, and mark the name as claimed
    endfunction

    // The binding, read-only: a caller that must name this edge somewhere else (a DPI argument, a
    // log line, a table of edges) needs the name it was constructed with, and a handle whose
    // registration failed has to be distinguishable from a live one.
    function string name();
      return name_;
    endfunction

    function bit valid();
      return (id_ >= 0);
    endfunction

    function void fire();
      weave_sv_trigger_(id_);
    endfunction

    // Named wait_edge, not wait: `wait` is a SystemVerilog keyword and cannot be a method name.
    task wait_edge();
      int status;
      weave_sv_wait_(id_, -1, -1, status);  // No timeout leg, no abort leg
    endtask

    // Bounded form, the twin of the C++ `bool sv::Edge::wait(duration)`: hit = 1 when a fire released
    // the wait, 0 when the bound ran out first. The bound is a duration in femtoseconds, the unit of
    // the C++ side — write it with weave_ns/weave_us/weave_ms (10_ns ↔ weave_ns(10)), which are
    // unit-safe from any testbench timescale. A sub-tick duration rounds up to one tick, so a
    // positive bound always waits; a non-positive one is a query, answered without suspending (an
    // edge latches nothing, so there is never anything to report). No abort leg: a testbench process
    // has no task identity to cancel through.
    task wait_edge_for(input longint timeout_fs, output bit hit);
      int status;
      longint ticks;
      ticks = weave_sv_to_ticks_(timeout_fs);
      if (ticks <= 0) begin
        hit = 1'b0;
        return;
      end
      weave_sv_wait_(id_, ticks, -1, status);
      hit = (status == 0) ? 1'b1 : 1'b0;
    endtask
  endclass

`endif  // WEAVE_EDGE_SVH
