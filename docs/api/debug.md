# Debug

**Header:** `<weave/debug.hpp>`

This page provides a read-only view of the task wait graph, the warning for exceptions that were
never retrieved, and the run's last resort. Nothing in this page is a synchronisation primitive: no call suspends, and nothing in
`weave::debug` changes library state, so it is safe to call from a failing test, a done callback, or
the harness chain (where no task context exists). The one entry that ends the run is
`weave::fatal`.

## At a glance

| Symbol | Suspends | Throws | Ends the run |
|---|---|---|---|
| `debug::snapshot()` | no | `std::bad_alloc` only | no |
| `debug::dump(tag)` | no | never (`noexcept`) | no |
| `weave::fatal(why)` | no | never (`noexcept`, `[[noreturn]]`) | yes |

## `snapshot()`

```cpp
namespace weave::debug {

struct Waiter {
  int task_id = -1;
  std::string task_name;
  int ev_id = -1;        // -1 when the wait has no wake-up event and is timeout-only
  duration blocked_for;  // simulation time spent blocked
};

struct OwnerlessWaiter {
  std::string primitive;  // leaf wait label: "Event::wait", "sleep", ...
  int ev_id = -1;         // -1 for a timeout-only wait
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
  no wake-up event and ends only when its timeout expires (a `sleep`, a `wait_for` deadline).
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

## Unretrieved failure warnings

After every test, the registered-test driver sweeps FAILED tasks whose exception has never been
retrieved — not awaited, not gathered, not collected by a combinator — and that have not been
reported before. It marks each as reported, so the warning fires at most once per task, and logs
it through `simlog` (`"weave.registry"`, warning), between that test's `[PASS]`/`[FAIL]` line and
the next test's:

```text
[           0 ps][weave.registry][warning] [WARN] task 7 'worker': exception was never retrieved: boom
```

This is the analogue of asyncio's "Task exception was never retrieved". Reporting is
**warning-only**: it does not fail the run, and it does not consume the exception — a later
`await()` still rethrows it.

The sweep is pure bookkeeping: it does not suspend, needs no task context, and touches no
simulation state. It has no public entry point; the registered-test driver performs it
automatically.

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

## Example: an unretrieved failure warning

```cpp
WEAVE_TEST(debug_unretrieved_demo) {
  Task failing = create_task("failing", [] { throw std::runtime_error("boom"); });

  (void)wait({failing});  // landing is observed, the exception is not retrieved
  // After this test returns, the driver logs:
  // [WARN] task N 'failing': exception was never retrieved: boom
}
```

`failing` stays FAILED; the warning is not an error and the run still passes.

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
- [Tests](test.md) — the driver that performs the unretrieved-failure sweep.
- [Architecture: why contract violations are fatal](../architecture.md#why-contract-violations-are-fatal) — the contract of `weave::fatal`.
