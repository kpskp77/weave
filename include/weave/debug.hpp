#pragma once

// Diagnostic surface: a read-only view of the task wait graph, plus the run's last resort. Not a
// synchronisation primitive — nothing here suspends and nothing in the debug namespace changes
// library state, so it is safe to call from a failing test, a done callback, or the harness chain
// (where no task context exists). The one entry that ends the run is fatal(): it is not a query but
// the caller's own verdict, and it terminates through the backend's failure channel.
//
// What it can and cannot tell you: the core knows which event each task is blocked on and for how
// long (simulation time), because every in-weave wait passes through the single blocking point. It
// also knows the ownerless waits of processes that run no task body (no identity, but the wait is
// recorded all the same). It does NOT know who is supposed to wake that event — Event/Pulse are
// value objects and any party may set()/fire() — so a snapshot shows who is blocked right now and
// on what, not who will wake it: it can neither prove a cycle nor show that no further progress is
// possible (see the deadlock section of docs/architecture.md). Out-of-weave blocking (a call the
// core does not drive) is invisible to both lists by construction.

#include <cstdint>
#include <string>
#include <string_view>
#include <vector>
#include <weave/time.hpp>

namespace weave {
namespace debug {

// One task blocked at an in-weave blocking point at the moment of the snapshot.
struct Waiter {
  int task_id = -1;
  std::string task_name;
  // Backend wait-event id it is blocked on; -1 when the wait has only a timer leg (sleep,
  // wait_for's deadline) and therefore no event to be woken by.
  int ev_id = -1;
  duration blocked_for;  // How long it has been blocked, in simulation time
};

// One non-task process blocked in an ownerless wait. `primitive` names the leaf wait that
// actually parked ("Event::wait", "sleep", ...), which is all the core can say about it: it has
// no identity to report.
struct OwnerlessWaiter {
  std::string primitive;
  int ev_id = -1;  // -1 for a timer-only wait (sleep)
  duration blocked_for;
};

struct Snapshot {
  std::vector<Waiter> waiters;  // Every task blocked right now, in task-id order
  // Every task created but not yet terminal, blocked or not (a PENDING task has been scheduled and
  // has not run yet). Names, not handles: a hang report is read, not driven.
  std::vector<std::string> pending_tasks;
  // Non-task processes blocked in an ownerless wait, in registration order. A wait is ownerless
  // only when called with no task context; leaf waits (sleep / wait_until, Event / Pulse /
  // sv::Edge waits) and synchronization composite waits (gather, Lock, Semaphore, Barrier, Queue,
  // Condition) are the calls that permit it. Called from a task, the same primitives produce
  // ordinary owned waits. Ownerless waits have no task id and nothing can cancel them, so they
  // stay out of `waiters` and `pending_tasks`. `primitive` names the leaf wait that parked:
  // Lock::acquire and gather both report Event::wait. Out-of-weave blocking is invisible here as
  // well, because it never reached an in-weave blocking point.
  std::vector<OwnerlessWaiter> ownerless_waiters;
};

// Pure export: no suspension, no state change. Only allocation may fail (std::bad_alloc).
Snapshot snapshot();

// Takes a snapshot() and logs it through simlog ("weave.debug", info), every line prefixed with
// tag (null or empty falls back to "weave"): a summary line, one line per waiting task, one per
// ownerless waiter (each naming its backend event id or its timeout leg and elapsed femtoseconds),
// and one per live task by name. Same stream and sim-time stamp as the rest of the core trace, so
// SIMLOG_LEVEL controls it like any other module. Never suspends and never throws (allocation and
// formatting failures are swallowed), so it can be called while diagnosing a hang.
void dump(const char* tag = "weave") noexcept;

}  // namespace debug

// Ends the run on the caller's verdict that the simulation cannot continue. Writes
// `weave: fatal: <why> (task N '<name>')` through simlog at critical, dumps the wait graph through
// debug::dump("fatal"), flushes the sinks and terminates through the backend's own failure channel
// ($fatal / SC_REPORT_FATAL) — so the diagnosis reaches the simulator's transcript and no C++ frame
// unwinds into the kernel.
//
// The core terminates through the same path at the contract violations it can prove unrecoverable:
// Task::await() on itself, TaskGroup::wait() from one of its own children, shield() on the running
// task, a task-lifecycle composite wait with no task context, and defensively a blocking point
// reached after the task body returned. Those reports carry a `site <file:line>` clause; the public
// fatal() supplies the caller's wording and has no site.
//
// It does not throw: if it threw, the caller or a combinator above it could catch the exception,
// let the task finish normally and leave the run printing its pass marker (no task ever reaches
// FAILED) even though the caller declared the simulation cannot continue. A verdict that can be
// caught can be swallowed, so fatal() ends the run directly through the backend's failure channel
// instead of unwinding. Usable from any process context — a task body, a done callback, an
// ownerless testbench export — since it needs no task; the report names the executing task when
// there is one. The backend's failure channel needs the simulation kernel, so
// call it only from simulation code, never from static initialisation, a thread of your own, or
// after the run has stopped. `why` is one line; the report is truncated if it does not fit the
// fixed 1 KiB buffer.
[[noreturn]] void fatal(std::string_view why) noexcept;

}  // namespace weave
