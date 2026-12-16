# Debug

**Header:** `<weave/debug.hpp>`

This page provides a read-only view of the task wait graph, the warning feed for exceptions that
were never retrieved, and the run's last resort. Nothing in this page is a synchronisation primitive: no call suspends, and nothing in
`weave::debug` changes library state, so it is safe to call from a failing test, a done callback, or
the harness chain (where no task context exists). The one entry that ends the run is
`weave::fatal`.

## At a glance

| Symbol | Suspends | Throws | Ends the run |
|---|---|---|---|
| `debug::snapshot()` | no | `std::bad_alloc` only | no |
| `debug::take_unretrieved_failures()` | no | `std::bad_alloc` only | no |
| `debug::dump(tag)` | no | never (`noexcept`) | no |
| `weave::fatal(why)` | no | never (`noexcept`, `[[noreturn]]`) | yes |

## `snapshot()`

```cpp
namespace weave::debug {

struct Waiter {
  int task_id = -1;
  std::string task_name;
  int ev_id = -1;        // -1 when the suspension has only a timer leg
  duration blocked_for;  // simulation time spent blocked
};

struct OwnerlessWaiter {
  std::string primitive;  // leaf wait label: "Event::wait", "sleep", ...
  int ev_id = -1;         // -1 for a timer-only wait
  duration blocked_for;
};

struct Snapshot {
  std::vector<Waiter> waiters;                    // task-id order
  std::vector<std::string> pending_tasks;         // created, not yet terminal
  std::vector<OwnerlessWaiter> ownerless_waiters; // registration order
};

Snapshot snapshot();

}  // namespace weave::debug
```

`snapshot()` is a pure export: no suspension, no state change. Only allocation may fail.

- `waiters` lists every task blocked right now, in task-id order, with the backend event id it is
  blocked on and how long it has been blocked in simulation time. `ev_id == -1` means the wait has
  only a timer leg (a `sleep`, a `wait_for` deadline), so there is no event that could wake it
  early.
- `pending_tasks` lists every task that was created but has not reached a terminal state, blocked
  or not. A task that has been scheduled but has not run yet appears here too. Names, not handles: a
  hang report is read, not driven.
- `ownerless_waiters` lists non-task processes blocked in an ownerless wait, in registration
  order. A wait is ownerless only when called with no task context; leaf waits
  (`sleep`/`wait_until`, `Event::wait`, `Pulse::wait`, `sv::Edge::wait`) and synchronization
  composite waits (`gather`, `Lock`, `Semaphore`, `Barrier`, `Queue`, `Condition`) are the calls
  that permit it. Called from a task, the same primitives produce ordinary owned waits. Ownerless
  waits have no task id and nothing can cancel them, so they stay out of the other two lists.
  `primitive` names the leaf wait that actually parked: `Lock::acquire` and `gather`, for example,
  both report `Event::wait`.

What a snapshot can and cannot tell you: the core knows which event each task is blocked on and for
how long, because every in-weave wait passes through the single blocking point. It does **not** know
who is supposed to wake that event — `Event` and `Pulse` are value objects and any party may
`set()`/`fire()` — so a snapshot describes a hang, it does not prove a cycle. Out-of-weave blocking
(a call the core does not drive) is invisible to both lists by construction.

## `take_unretrieved_failures()`

```cpp
struct UnretrievedFailure {
  int task_id = -1;
  std::string task_name;
  std::string what;  // the failure's what(); "non-std exception" for a foreign throw
};

std::vector<UnretrievedFailure> take_unretrieved_failures();
```

Returns every FAILED task whose exception has never been retrieved — awaited, gathered, or collected
by a combinator — nor reported before, and marks each as reported, so the report fires at most once
per task. This is the analogue of asyncio's "Task exception was never retrieved" warning. The
registered-test driver calls it after every test and logs the entries through `simlog`
(`"weave.registry"`, warning), so a failing task that nobody awaits shows up exactly once, between
that test's `[PASS]`/`[FAIL]` line and the next test's.
Reporting is **warning-only**: it does not fail the run.

The walk is pure bookkeeping: no suspension, no task context needed, no simulation state touched.

## `dump()`

```cpp
void dump(const char* tag = "weave") noexcept;
```

Writes one line per waiter and one per live task, prefixed with `tag`, through `simlog`
(`"weave.debug"`, info) — the same stream and simulation-time stamp as the rest of the core trace,
so `SIMLOG_LEVEL` controls it like any other module. It never suspends and never throws (allocation
and formatting failures are swallowed), so it is safe to call while diagnosing a hang.

## `fatal()`

```cpp
[[noreturn]] void fatal(std::string_view why) noexcept;
```

Ends the run because the caller has decided the simulation cannot continue: a retry loop that cannot
converge, an assumption only the test can check. It writes
`weave: fatal: <why> (task N '<name>')` through `simlog` at critical, dumps the wait graph, flushes
the sinks and terminates through the backend's own failure channel (`$fatal` /
`SC_REPORT_FATAL`). The diagnosis reaches the simulator's transcript and no C++ frame unwinds into
the kernel.

It is deliberately **not** an exception: a `catch (...)` in the caller, or in a combinator above
it, would turn a run that cannot make progress into one that merely looks slow (no task reaches
FAILED, so the run still prints its pass marker). It is usable from any process context — a task
body, a done callback, an ownerless testbench export — since it needs no task; the report names the
executing task when there is one. The backend's failure channel needs the simulation kernel, so call
it only from simulation code, never from static initialisation, a thread of your own, or after the
run has stopped. `why` is one line; the report is truncated if it does not fit the fixed 1 KiB
buffer.

## Example: reading the wait graph

```cpp
#include <stdexcept>
#include <string>
#include <vector>
#include <weave/weave.hpp>

using namespace weave;
using namespace weave::literals;

WEAVE_TEST(debug_demo) {
  Task sleeper = create_task("sleeper", [] { sleep(100_ns); });

  sleep(1_ns);  // let the sleeper park first

  const debug::Snapshot snap = debug::snapshot();
  bool found = false;
  for (const debug::Waiter& w : snap.waiters) {
    if (w.task_name == "sleeper") {
      found = true;
      if (w.ev_id != -1) throw std::logic_error("debug_demo: sleep should be timer-only");
      if (w.blocked_for <= 0_fs) throw std::logic_error("debug_demo: wrong blocked_for");
    }
  }
  if (!found) throw std::logic_error("debug_demo: sleeper missing from the wait graph");

  debug::dump("debug_demo");  // one line per waiter, at info level
  sleeper.await();
}
```

## Example: the never-retrieved warning

```cpp
WEAVE_TEST(debug_unretrieved_demo) {
  Task failing = create_task("failing", [] { throw std::runtime_error("boom"); });

  (void)wait({failing});  // landing is observed, the exception is not retrieved

  const auto failures = debug::take_unretrieved_failures();
  if (failures.size() != 1) throw std::logic_error("debug_unretrieved_demo: wrong count");
  if (failures[0].task_name != "failing" || failures[0].what != "boom") {
    throw std::logic_error("debug_unretrieved_demo: wrong report");
  }
  if (!debug::take_unretrieved_failures().empty()) {
    throw std::logic_error("debug_unretrieved_demo: report fired twice");
  }
}
```

## Example: a run that must stop

```cpp
// Only in a run that cannot continue. The report names the executing task and the
// wait graph; the process terminates through the backend's failure channel.
if (!retry_converged) {
  weave::fatal("retry loop did not converge");
}
```

## Related

- [Concepts: a simulation process is a coroutine](../concepts.md#a-task-is-a-simulation-process).
- [Architecture: deadlocks](../architecture.md#deadlock-diagnostics-only-the-edges-the-core-can-see).
- [Task](task.md) — the lifecycle the snapshot reports.
- [Architecture: why contract violations are fatal](../architecture.md#why-contract-violations-are-fatal) — the contract of `weave::fatal`.
