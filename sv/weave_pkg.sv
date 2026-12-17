// ── Weave SystemVerilog backend ──────────────────────────────────────────
// DPI contract with src/backend/svdpi.cpp:
//   export (C++→SV): spawn/trigger/event table/ticks/generic wait, forming the only blocking
//                    mechanism; plus the fatal report (weave_sv_fatal_) that ends a run the core
//                    cannot continue
//   import (SV→C++): weave_start_ bootstrap, weave_task_main_ task body, weave_test_status_
//
// Convention: this package's timeunit determines the conversion base for #() and the 1s literal;
// both sides derive the fs→tick conversion from it (rounding up) — C++ in detail::to_ticks, SV in
// weave_sv_to_ticks_/from_ticks, the only place femtoseconds and ticks meet. A task suspension is an
// SV process suspension, and the C++ call stack freezes with it.
//
// Suspension model — why weave_sv_wait_ contains no fork:
//   The port contract (src/core/port.hpp, guarantee 4) asks for edge semantics: a wait may report
//   "event hit" only for a trigger that happens after it started waiting. SystemC gets that for
//   free — sc_core::wait(e | ab) registers and yields in one kernel action, and
//   sc_event::triggered() is delta-scoped. SystemVerilog has no such primitive, and the fork
//   …join_any approximation leaks on both halves:
//     · the legs are scheduled in a later delta, so registration is not atomic: a trigger can land
//       in between, and a `disable fork` issued by another wait kills legs that never got to run;
//     · the only observation primitive, wait (ev.triggered), is sticky for the whole time slot, so
//       a trigger older than the wait reads as a fresh hit. The core legitimately reuses one raw
//       event id across consecutive waits (as_completed's wake_ev, wait's wake_ev, TaskGroup's
//       wake_ev/drain_ev); with sticky observation those waits never block and the C++ side spins
//       in a zero-delay loop ($time frozen, simv at 100% CPU).
//   Therefore wakeups are delivered by a synchronous registry write instead: weave_sv_trigger_()
//   — reached from the trigger path, i.e. synchronously, like sc_event::notify() — marks every
//   waiter registered on that id and rings that waiter's private wakeup event, and the waiter
//   itself suspends in `if (w_state_[wd] == 0) @(w_evt_[wd])`. No fork, no disable fork, no
//   dependence on which delta forked legs would have run in, and no observation of the sticky
//   flag. The durable w_state_ flag is what keeps the edge from being lost: the trigger writes it
//   *before* ringing, so a waiter that has not reached its `if` yet sees it and never blocks, and
//   nothing can run between that check and the `@` (a suspension is the only scheduling point).
//   Why the wakeup edge is a per-waiter event instead of `wait (w_state_[wd] != 0)` on the registry
//   (the form this backend used before): that wait references an associative array, and every
//   registration writes w_state_, which makes the kernel re-evaluate the condition of *all*
//   suspended waiters referencing the array. N concurrently waiting tasks therefore cost O(N²) in
//   a zero-time phase — $time frozen, simv pegged at 100% CPU, i.e. indistinguishable from a hang
//   (measured on VCS: 10⁴ tasks 8.6 s, 2·10⁴ tasks 45.8 s). An event element is observed in O(1),
//   keeping the same phase at 0.34 s for 10⁴ and 2.3 s for 10⁵ tasks.
//   Timeouts, the only part that needs a #delay, are owned by the persistent timer service below:
//   a #delay inside the waiter would have to be forked, and a join_none child reads its captured
//   ids only after the parent frame may already be gone.
//   `->ev` stays for the two users that genuinely want the level flag: the root-done handshake and
//   the same-slot cancel precedence test.
//
// ── package layout ──────────────────────────────────────────────────────────────────────────────
// This file is the aggregator: it owns the package header and the include list, nothing else. The
// fragments are in sv/, each with its own include guard and one subject:
//
//   weave_dpi.svh    imports and exports — the whole C++<->SV symbol table
//   weave_task.svh   process -> task identity of the calling process
//   weave_event.svh  event table, waiter registry, trigger/create/destroy
//   weave_time.svh   femtosecond durations, fs<->tick conversion, weave_now
//   weave_timer.svh  deadline heap and the persistent timer service (the only #delay)
//   weave_wait.svh   weave_sv_wait_ — the only blocking primitive — and the root-done chain
//   weave_fatal.svh  weave_sv_fatal_: the report that ends a run
//   weave_run.svh    weave_run: the one entry point a testbench calls
//   weave_edge.svh    class weave_edge   ┐
//   weave_notify.svh  class weave_notify ┘ the public classes
//
// Public or private is spelled by the name: a testbench may use everything that does not end in an
// underscore — weave_run, weave_edge, weave_notify, weave_s/ms/us/ns/ps/fs, weave_now — and no such
// name carries the weave_sv_ prefix, which marks the DPI symbol table. Every other identifier
// (package variable, function, task, class member) ends in one underscore and is weave's own
// business, and so does the DPI symbol on *both* sides of the boundary: the C++ backend declares the
// same suffixed names, so no import needs a c_name mapping.
//

`ifndef WEAVE_PKG_SV
`define WEAVE_PKG_SV

package weave_pkg;
  timeunit 1ps; timeprecision 1ps;

  `include "weave_dpi.svh"
  `include "weave_task.svh"
  `include "weave_event.svh"
  `include "weave_time.svh"
  `include "weave_timer.svh"
  `include "weave_wait.svh"
  `include "weave_fatal.svh"
  `include "weave_run.svh"
  `include "weave_edge.svh"
  `include "weave_notify.svh"

endpackage : weave_pkg;

`endif  // WEAVE_PKG_SV
